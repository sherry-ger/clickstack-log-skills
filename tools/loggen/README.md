# loggen — deterministic multi-source log generator

Generates realistic, linked log streams for a fictional HR/payroll SaaS, for loading into
the skills' tables and (from J5) for planted-incident regression tests. Same seed, end and
duration → byte-identical output. Design: `spec.md` J.2.

```
config.yaml ──► Generator (seeded) ──► edge.log      nginx combined  → logs.nginx_access
                                   ├─► auth.ndjson   SSO logins      → logs.auth_events
                                   ├─► api.ndjson    API gateway     → logs.app_logs
                                   ├─► jobs.ndjson   job worker      → logs.app_logs
                                   ├─► traces.otlp.jsonl  OTLP spans → logs.otel_traces
                                   └─► ground_truth.json (run id, window, counts, planted malformed lines)
```

## Quickstart

```bash
python3 -m venv .venv && .venv/bin/pip install pyyaml
.venv/bin/python -m tools.loggen --config tools/loggen/examples/baseline.yaml \
    --end 2026-12-15T12:00:00Z --out out/loggen
```

Flags override the config: `--seed`, `--end` (ISO 8601 or `now`), `--duration` (`90m`,
`24h`, `7d`), `--out` (default `out/loggen`, gitignored). The baseline is about 250K lines
per 24h and runs in a second or two.

## Event model

- tenant → user (role, home IP, user agent) → daily session → request (`request_id`,
  `trace_id`, `span_id`) → optional job (`job_id`, same `trace_id`).
- A user's first request of the UTC day triggers an SSO login 5–120 s earlier, sometimes
  after a failure; that session id is on their API lines all day. Sessions already active
  when the window opens have no login line (the login fell before the window).
- Every API request also writes an edge line; some add static-asset lines. Crawler and
  scanner traffic comes from `bot_cidr`.
- Jobs write `queued` → `started` → `succeeded`/`failed`. States past `end` are not written.
- All names, domains and IPs are fictional (`.example`, RFC 5737).

## Traces (J4)

Each traced request becomes one OTLP JSON line (`traces.otlp.jsonl`) holding:

```
api-gateway  SERVER   "POST /v1/time_off"        span_id = the api log line's span_id
├─ api-gateway CLIENT   "INSERT hr.time_off"     30–70% of the request
└─ api-gateway PRODUCER "publish notifications"  (only when a job is queued)
   └─ job-worker CONSUMER "process notifications"  span_id = the job log lines' span_id
```

- **Kept:** every 5xx (root status Error), every failed job (worker status Error), and
  every request slower than its endpoint's p95. All other requests are sampled at
  `traces.sample_rate` (baseline 0.05), and their spans carry `SampleRate = 20`. The
  `otel_traces` source uses that column, so HyperDX counts and averages scale back up.
- Each trace's sampling draw and span details use an RNG seeded by its own trace_id.
  Traces never touch the log streams, and one trace being kept can't change another. A trace whose request is still in flight at `end` is dropped. A worker
  span is dropped if its job hasn't finished by `end`, the same rule as the job log lines.
- `counts.spans` in ground_truth.json is the number of spans, i.e. the expected rows in
  `otel_traces`. `traces` gives the trace count and the kept-reason breakdown.
- The planted malformed span has no `service.name`; the gateway routes it to dead letter.
- In HyperDX, the `otel_traces` source's `logSourceId` is `app_logs`, and `app_logs`'s
  `traceSourceId` is `otel_traces`. You can open a log line's trace, or a span's logs.
  The field mapping is below.

| Field | Value |
|---|---|
| kind / table | `trace` / `logs.otel_traces` |
| `timestampValueExpression`, `displayedTimestampValueExpression` | `Timestamp` |
| `durationExpression` / `durationPrecision` | `Duration` / `9` |
| `traceIdExpression` / `spanIdExpression` / `parentSpanIdExpression` | `TraceId` / `SpanId` / `ParentSpanId` |
| `spanNameExpression` / `spanKindExpression` / `implicitColumnExpression` | `SpanName` / `SpanKind` / `SpanName` |
| `serviceNameExpression` / `statusCodeExpression` / `statusMessageExpression` | `ServiceName` / `StatusCode` / `StatusMessage` |
| `eventAttributesExpression` / `resourceAttributesExpression` | `SpanAttributes` / `ResourceAttributes` |
| `spanEventsValueExpression` / `spanLinksValueExpression` | `Events` / `Links` |
| `sampleRateExpression` | `SampleRate` |
| `defaultTableSelectExpression` | `Timestamp, ServiceName, StatusCode, round(Duration / 1e6), SpanName` |
| `logSourceId` | the `app_logs` source |

## Load and clean up (J3)

```bash
# once: least-privilege user for row counts and cleanup → .env.loggen (mode 600, gitignored)
CLICKHOUSE_HOST=... CLICKHOUSE_ADMIN_PASSWORD=... .venv/bin/python -m tools.loggen.create_user

.venv/bin/python -m tools.loggen.load    --run out/loggen   # the repo's own Vector + otelcol configs
.venv/bin/python -m tools.loggen.cleanup --run out/loggen   # exact removal, base + rollups
```

- **load** runs temporary copies of `clickstack-nginx/ingestion/vector.yaml` (edge →
  `nginx_access`, ServiceName `edge`) and the json-generic `app_logs` / `auth_events`
  example configs, with only data dir, secrets path, inputs and dead-letter dir rewritten.
  Vector authenticates as the insert-only ingest user via a temporary secrets file that is
  deleted afterwards. It stops once ClickHouse holds every valid line, then checks loaded =
  expected, 0 Vector `ERROR` lines, dead letters = planted malformed lines, and that the
  password appears in no kept log. Results: `<run>/load_manifest.json`, logs in `<run>/load/`.
- Spans go through `common/ingestion/otel-traces-gateway.yaml` (`otelcol-contrib` from
  PATH, or `tools/otelcol/otelcol-contrib`). Only the queue and dead-letter paths are
  rewritten; it receives the ingest credentials through its environment.
  `logs.otel_traces` must exist: apply `common/schema/otel_traces.sql` first.
- **cleanup** deletes the run's base rows (its ServiceNames inside its window). Some rollups
  have no ServiceName, so for every materialized view on a touched table it deletes the
  affected UTC days from the view's target and re-runs the view's own SELECT over the
  remaining base rows. Exact for every rollup type; other data on those days is untouched.
  If it's interrupted, re-run it: every step deletes before it inserts.
  `logs.ioc_index` (clickstack-security) is shared by several tables; its rows carry the
  base table in `source`, and cleanup rebuilds one source at a time. Refreshable MVs (the
  security rules) are skipped; a full cleanup deletes the run's `logs.detections` rows
  after the base rows. A `--targets` cleanup keeps them: the remaining evidence would be
  re-detected with a new Timestamp and re-fire alerts.
- **Reloading the same files:** ClickHouse drops insert blocks identical to ones stored in
  the last hour (`replicated_deduplication_window_seconds = 3600`), even after cleanup, and
  loggen output is deterministic. `load` refuses a run loaded less than an hour ago;
  regenerate with a different `--end`/`--seed` instead.
- **`--follow` (live demos):** for a run whose `--end` is in the future. Lines dated up to
  now load at once, and each later line is appended to the agent's input file when its time
  comes (a trace line when its last span ends), so ClickHouse never holds a future-dated row.
  It runs until the run's end. Ctrl-C or SIGTERM stops the agents cleanly; then run cleanup.
  Used by `examples/demo_incident.yaml` (see `demo/DEMO_RUNBOOK.md`).
- Don't run cleanup while agents write to the same tables and days, and only for days
  inside the base tables' 30-day TTL (it refuses older windows).

## Scenarios and verify (J5)

```bash
.venv/bin/python -m tools.loggen --config tools/loggen/examples/incidents.yaml --end 2026-12-15T12:00:00Z
.venv/bin/python -m tools.loggen.load    --run out/loggen
.venv/bin/python -m tools.loggen.verify  --run out/loggen   # exit 1 if any check fails
.venv/bin/python -m tools.loggen.cleanup --run out/loggen
```

`incidents.yaml` is `extends: baseline.yaml` plus three scenarios. Each one starts `offset`
before `--end` (default 24 h window ending 12:00 UTC: attack 06:00, deploy 08:00, slow
09:30). `python -m tools.loggen.scenarios <config>` prints the timeline.

Two now-ending configs exist for live alert tests. Each is loaded with `--targets`, so only
the alert under test can fire:
- `spike_now.yaml` (J6): a deploy spike → the Service Overview 5xx alert; `--targets app_logs,traces`.
- `attack_now.yaml` (J8): the account takeover ending ~6 min before now → both detection
  alerts; `--targets auth_events,app_logs`.

| Scenario | What is planted |
|---|---|
| `deploy_spike` | api-gateway runs `version` for `duration`, then rolls back. Targeted endpoints return 5xx at `error_rate` during that time. |
| `slow_endpoint` | One endpoint is `factor`× slower (±20%) for `duration`. The time is spent in its db child span. |
| `account_takeover_exfil` | 1. `attempts` failed logins from `attacker_ip` over 8 min, across `usernames` real and invented usernames (plus edge 401s on `/sso/login`). 2. +20 s: one success for the tenant admin, from an IP the admin has never used. 3. +1 min: `exfil_requests` bank/employee reads over 10 min on that session. 4. +30 s: `POST /v1/payroll/reports/export`, whose `payroll_report_export` job shares the request's trace_id. |
| decoy: crawler | `requests` edge hits from one IP over 30 min around the attack. All 200, no auth events. |
| decoy: NAT | `logins` successful logins by one tenant's real users from one IP, with exactly `failures` failures: enough to trip a naive per-IP threshold, at a 0.77 success ratio. |

- **Isolation:** every scenario draws only from its own RNG. Every background line outside
  the scenario windows is identical to the same seed without scenarios. This was checked
  line by line: the only differing lines are in a window, carry a scenario IP, or are jobs
  of a request inside the spike window.
- **ground_truth.json:** gains `scenarios` (windows, planted counts, attacker/user/session,
  export request/trace/job ids, decoy counts), `expected_detections` (what J8's rules and
  J6's alert must find) and `expected_non_detections` (the two decoys). The same seed
  gives an identical file.
- **verify.py:** runs SQL against the live tables, scoped to the run. It asserts the exact
  planted counts plus the spec thresholds:
  - spike 5xx ≥ 0.8 × `error_rate` inside the window, < 1% outside it;
  - the new version is present exactly inside the window;
  - slow p95 inside ≥ factor/2 × outside, and no other hour > 2×;
  - attacker failures and distinct usernames match the plant, with exactly 1 admin success
    from a new IP;
  - the export job shares the request's trace_id, and the trace is in `otel_traces`;
  - crawler: 0 auth events; NAT: ratio ≥ 0.7.
- **verify.py --security (J7):** runs clickstack-security's own query files with the
  run's values. Checks:
  - `ioc_hunt.sql` per-source count and first/last seen for the attacker IP equal the raw
    tables and the planted arithmetic;
  - `entity_timeline.sql` for the admin reads stuffing → success → pii/bank → export → job;
  - each rule's detections are exactly the ground-truth entity, with no decoys and no
    duplicate keys.

  It waits up to `--wait` seconds (default 420) for the rules' 5-minute refresh.
- Only scenario logins write `/sso/login` edge lines; background SSO logins have none.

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
- Trace decisions use a second seeded RNG, so adding traces leaves the four log files
  byte-identical. A trace whose request is still in flight at `end` is dropped. A worker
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
- **Reloading the same files:** ClickHouse drops insert blocks identical to ones stored in
  the last hour (`replicated_deduplication_window_seconds = 3600`), even after cleanup, and
  loggen output is deterministic. `load` refuses a run loaded less than an hour ago;
  regenerate with a different `--end`/`--seed` instead.
- Don't run cleanup while agents write to the same tables and days, and only for days
  inside the base tables' 30-day TTL (it refuses older windows).

Scenarios and `verify.py` come in J5.

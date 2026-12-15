# loggen — deterministic multi-source log generator

Generates realistic, linked log streams for a fictional HR/payroll SaaS, for loading into
the skills' tables and (from J5) for planted-incident regression tests. Same seed, end and
duration → byte-identical output. Design: `spec.md` J.2.

```
config.yaml ──► Generator (seeded) ──► edge.log      nginx combined  → logs.nginx_access
                                   ├─► auth.ndjson   SSO logins      → logs.auth_events
                                   ├─► api.ndjson    API gateway     → logs.app_logs
                                   ├─► jobs.ndjson   job worker      → logs.app_logs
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

## Load and clean up (J3)

```bash
# once: least-privilege user for row counts and cleanup → .env.loggen (mode 600, gitignored)
CLICKHOUSE_HOST=... CLICKHOUSE_ADMIN_PASSWORD=... .venv/bin/python -m tools.loggen.create_user

.venv/bin/python -m tools.loggen.load    --run out/loggen   # Vector, the skills' own configs
.venv/bin/python -m tools.loggen.cleanup --run out/loggen   # exact removal, base + rollups
```

- **load** runs temporary copies of `clickstack-nginx/ingestion/vector.yaml` (edge →
  `nginx_access`, ServiceName `edge`) and the json-generic `app_logs` / `auth_events`
  example configs, with only data dir, secrets path, inputs and dead-letter dir rewritten.
  Vector authenticates as the insert-only ingest user via a temporary secrets file that is
  deleted afterwards. It stops once ClickHouse holds every valid line, then checks loaded =
  expected, 0 Vector `ERROR` lines, dead letters = planted malformed lines, and that the
  password appears in no kept log. Results: `<run>/load_manifest.json`, logs in `<run>/load/`.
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

Scenarios, traces and `verify.py` come in J4/J5.

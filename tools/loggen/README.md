# loggen — deterministic multi-source log generator

Generates realistic, linked log streams for a fictional HR/payroll SaaS, for loading into
the skills' tables and (from J5) for planted-incident regression tests. Same seed, end and
duration → byte-identical output. Design: `spec.md` J.2.

```
config.yaml ──► Generator (seeded) ──► edge.log      nginx combined  → logs.nginx_access
                                   ├─► auth.ndjson   SSO logins      → logs.auth_events
                                   ├─► api.ndjson    API gateway     → logs.app_logs
                                   ├─► jobs.ndjson   job worker      → logs.app_logs
                                   └─► ground_truth.json (run id, window, counts)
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

Scenarios, traces and `verify.py` come in J4/J5.

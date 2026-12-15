# json-generic worked examples

Two complete wizard outputs (SKILL.md Steps 2–3 and 8) for common JSON log shapes.
All values are fictional (RFC 5737 documentation IPs, `.example` domains).
Live-validated in J1 (JSON-type tables) and again in K5 on the canonical schema (2026-12-15).

| Table | Shape | Files |
|---|---|---|
| `logs.app_logs` | API-gateway request logs + async job-worker logs (Datadog-style NDJSON), sharing `trace_id` between a request and the job it queues | `app_logs.sample.ndjson`, `app_logs.table.sql`, `app_logs.vector.yaml` |
| `logs.auth_events` | SSO / identity-provider auth events: login, MFA, logout, password reset | `auth_events.sample.ndjson`, `auth_events.table.sql`, `auth_events.vector.yaml` |

- **`*.table.sql`:** the wizard's type hints as MATERIALIZED columns (ALTER-only). Apply in
  order: `common/schema/otel_logs_base.sql` (`__TABLE__` → the table), the `*.table.sql`, then
  `schema/rollup_mvs.sql` and `schema/ip_hourly.sql` with `json_generic` replaced by the table
  name (both tables have a client IP).
  - `app_logs`: `request_id`, `tenant_id`, `user_id`, `job_id`, `client_ip` (IPv6), `status`
    (UInt16), `duration_ms` (Float64).
  - `auth_events`: `tenant_id`, `user_id`, `username`, `session_id`, `client_ip`.
- **`*.vector.yaml`:** `ingestion/vector.yaml` with the mapping filled in: `timestamp` (RFC 3339),
  `level` → SeverityText/Number, `service` → ServiceName, and `trace_id`/`span_id` →
  TraceId/SpanId (app_logs only). Each has its own `data_dir`, API port (8691/8692) and metrics
  port (9601/9602), so both can run on one host.
- **Sample timestamps are fixed** (2026-12-15). The tables have a 30-day TTL, so replaying the
  samples later silently drops every row. Shift the timestamps to now first, as J1's test did.

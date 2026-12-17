# clickstack-json-generic

End-to-end ingestion for arbitrary NDJSON application logs with an unknown schema, on
ClickStack's canonical `otel_logs` schema.

Invoke with: `ingest json logs`, `set up generic json logging`,
`clickstack json-generic`, or any similar phrase.

```
 app.log (NDJSON, any shape)
       ├─ Vector ──────┐
       ├─ Fluent Bit ──┤  parse → flatten to dot keys → LogAttributes (Map, string values)
       └─ Fluentd ─────┘
                       ▼
        logs.<table> (canonical otel_logs + typed MATERIALIZED hint columns)
                       │
                       ├─ MVs → kv/key rollups, events per min, ip_hourly (if client_ip)
                       ▼
       HyperDX source · "JSON Generic Overview" dashboard · error-rate alert
```

**Status (2026-12-15, K5): live-validated.** All three agents produced identical
`LogAttributes` from the same input (apart from documented edge cases), the example hint
columns matched their keys, all 8 tiles run, and Search works on flattened keys and typed
columns.

---

## How this is different from nginx/apache/syslog

Those skills ship a fixed column set for one known log format. This skill ships **the canonical
base table**, created once per JSON source under a name you pick (`logs.json_generic` by
default; e.g. `logs.app_logs` for API logs and `logs.auth_events` for SSO events).

- **Every field** lands in `LogAttributes`, flattened: `{"user":{"id":7}}` becomes
  `LogAttributes['user.id'] = '7'`. HyperDX Search, Event Attributes and autocomplete work on
  every key with no setup (`LogAttributes.user.id:7`).
- **The fields you query hard** become typed MATERIALIZED columns, chosen by `SKILL.md`'s
  detection wizard: IDs (request, tenant, user, session, job), the client IP (`client_ip IPv6`,
  which also gets the IP-hunting rollup) and numerics (`status UInt16`, `duration_ms Float64`).
  A Map value is a String, so without a typed column HyperDX compares `status:>=500` as text.

The wizard also decides which field maps to Timestamp, Severity, ServiceName and trace context,
then generates a customized ingestion config. Every object name is derived from the table name,
so one skill serves many sources. `examples/` has two worked mappings.

### Flattening rules (all agents)

| JSON value | `LogAttributes` |
|---|---|
| nested object | dot keys (`user.geo.cc`) |
| string | as is |
| number / bool | text; integral floats without `.0` (`12.0` → `12`) |
| null | `''` |
| array | compact JSON, object keys sorted (`["a","b"]`, `[{"b":"x","z":1}]`) |
| empty object | dropped |

Edge cases where agents differ: Fluent Bit drops null keys and empty arrays and loses precision
on integers above 2^53; Fluent Bit and Fluentd print tiny/huge non-integral floats in exponent
form. Typed columns read `''`/`0` for missing keys, so a dropped null doesn't change them.

### JSON-type variant (opt-in)

`schema/json_type_variant.sql` keeps the previous design: `LogAttributes` as a native
`JSON(max_dynamic_paths = 128)` column with typed sub-columns per path and `Array(JSON)` queries.
It isn't the default because HyperDX Event Attributes, Lucene `LogAttributes.<key>` search and
the kv autocomplete rollup expect a Map, and it adds a dynamic-path budget to monitor
(`schema/monitor_dynamic_paths.sql`). Read its header before choosing it.

---

## Research basis for this design

- **NDJSON (one object per line) is the near-universal wire format** for log shipping.
- **Field structure is mostly flat** for popular application loggers (Pino, Winston, Bunyan, Go
  `slog`/zap/zerolog).
- **Elastic Common Schema (ECS)** nests 1–3 levels for namespacing (`host.name`,
  `error.{type,message}`); flattening turns those into the same dot keys ECS documents.
- **Docker/Kubernetes wrap logs in an envelope** (`{"log": "...", "stream": "stdout", "time":
  "..."}`). If the app itself emits JSON, that's a JSON string needing a second parse, handled by
  the commented variant at the bottom of `ingestion/vector.yaml`.
- **Deep/array-heavy nesting** (stats snapshots) is a metrics-dump shape, not a per-event log
  shape; arrays are kept as JSON text rather than exploded into indexed keys.

---

## Prerequisites

- **ClickHouse Cloud** service running (HTTPS, port 8443)
- **mcp-clickhouse** connected with `CLICKHOUSE_ALLOW_WRITE_ACCESS=true`
- **ClickStack MCP** connected (optional — skill degrades gracefully without it)
- Run `clickstack-setup` first (creates the `logs` database and the `clickstack_mv_definer` user)

---

## Schema overview

`logs.<table>` = `common/schema/otel_logs_base.sql` (`__TABLE__` → `<table>`) + the wizard's
hint columns (`schema/custom_table.sql`). The base gives `Timestamp`, `ServiceName`,
`SeverityText`/`SeverityNumber`, `Body` (the raw JSON line, text-indexed), `TraceId`/`SpanId`,
`LogAttributes`, `ResourceAttributes`, the HyperDX helper columns, map key/item text indexes and
`idx_timestamp`. TTL 30 days.

Hint columns for the two examples:

| Table | Typed columns |
|---|---|
| `app_logs` | `request_id`, `tenant_id` (LowCardinality), `user_id`, `job_id`, `client_ip` (IPv6), `status` (UInt16), `duration_ms` (Float64) |
| `auth_events` | `tenant_id` (LowCardinality), `user_id`, `username`, `session_id`, `client_ip` (IPv6) |

### Materialized views

| MV | Engine | Feeds |
|----|--------|-------|
| `<table>_kv_rollup_15m` | SummingMergeTree | HyperDX value autocomplete (registered on the source) |
| `<table>_key_rollup_15m` | SummingMergeTree | "Unique/Top Attribute Keys" tiles (schema discovery) |
| `<table>_events_per_min` | AggregatingMergeTree | Total Events, Events/min, Error Rate %, Events by Severity |
| `<table>_ip_hourly` | AggregatingMergeTree | IP hunting (only with a `client_ip` column; 90 days) |

Every MV has `DEFINER = clickstack_mv_definer SQL SECURITY DEFINER`; without it, inserts from
the insert-only `clickstack_ingest` user fail with code 497. Add domain rollups on your typed
columns with the per-minute `AggregatingMergeTree` pattern (`common/COMMON.md` §9).

---

## Ingestion

All three configs are **templates** with `CUSTOMIZE` comments marking what changes per
deployment; `SKILL.md`'s wizard fills them from a real sample. Out of the box they map `level` to
severity and `trace_id`/`span_id` to `TraceId`/`SpanId` when present.

### Vector (recommended)

```bash
# Vector >= 0.57 (tested on 0.64.0) does not expand ${VAR} in config files, so
# credentials come from a secrets file built from the .env clickstack-setup wrote.
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
sudo install -m 600 -o vector clickstack-secrets.json /etc/vector/   # owner = the user Vector runs as

# Edit the `include:` path (CUSTOMIZE). Default /var/log/app/app.log.
export JSON_SERVICE_NAME=myapp   # optional; read at runtime by VRL get_env_var()

vector --config .claude/skills/clickstack-json-generic/ingestion/vector.yaml
```

**Container-log double-encoding variant:** if your logs go through Docker/Kubernetes and the app
itself emits JSON, use the commented envelope-unwrapping variant at the bottom of `vector.yaml`.

### Fluent Bit / Fluentd

`ingestion/fluent-bit.conf` (+ `parsers.conf`, `severity_service.lua`) and
`ingestion/fluentd.conf` flatten with the same rules: Fluent Bit in Lua (with a small JSON
encoder for arrays, since its Lua has no cjson), Fluentd in a `record_transformer`.

### OTel Collector

No config ships. OTLP into the shared, managed `default.otel_logs` table is not offered
(`spec.md` §2).

---

## IP hunting (when a `client_ip` hint exists)

Same RunReveal design as nginx/apache/syslog: `<table>_ip_hourly` answers "when was this IP or
range seen?", then `idx_timestamp` prunes the raw read to those hours.

```sql
WITH IPv4CIDRToRange(toIPv4('203.0.113.0'), 24) AS r
SELECT Timestamp AS hour, sum(count) AS hits
FROM logs.auth_events_ip_hourly
WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2)
GROUP BY hour ORDER BY hour;
```

Single IP: `client_ip = toIPv6('203.0.113.77')`. Don't use
`isIPAddressInRange(toString(client_ip), …)`: IPv4 is stored as `::ffff:x.x.x.x`.

---

## Dashboard — JSON Generic Overview (8 tiles)

A STARTER dashboard, not a complete one.

| Tile | Purpose |
|------|---------|
| Total Events, Events/min | Generic volume KPIs |
| **Error Rate %** | Scalar KPI backing the optional alert below |
| Unique Service Names, Unique Attribute Keys | Generic cardinality gauges |
| Events by Severity | Stacked bar — flat "INFO" bar if no severity field was mapped (expected) |
| **Top Attribute Keys** | Schema discovery — which keys (flattened paths) exist in your data |
| Recent Logs | Raw event browsing |

Once you know your keys, add tiles on the typed columns or on `LogAttributes['key']` — see
`test/validate.sql` Section 2.

---

## Dashboard — Service Overview (request logs, 12 tiles)

Offered when the source has a status, a duration and an endpoint field (`SKILL.md` Step 6b),
from `mcp/service_overview.json`. Every tile counts only rows with `status > 0`.

| Tile | Purpose |
|------|---------|
| Requests, Avg req/s, Error rate % (5xx), p95 latency | KPIs |
| Requests/s, Error rate % over time | Trends (req/s is count ÷ bucket seconds) |
| Latency & 5xx by endpoint (p50/p95/p99, 5xx count and 5xx %, worst first), p95 by endpoint over time | Which endpoint is slow or failing |
| Top tenants | Requests, 5xx and p95 per tenant (needs a tenant column) |
| Slowest requests | Top 25 by duration with TraceId; a row click opens the trace |
| Queue wait p95 by job type, Job failures by type | Background jobs (needs job type/state/wait fields) |

---

## Alerts (optional)

| Alert | Condition | Window | Source |
|-------|-----------|--------|--------|
| High Error Rate | > 5% of events are ERROR/FATAL severity | 5 minutes | tile (JSON Generic Overview) |
| 5xx error rate | > 5% of requests return 5xx | 5 minutes | inline (with Service Overview) |

The severity alert is only useful if a real severity field was mapped — otherwise every event
is INFO and it never fires. `SKILL.md` tells the user this before offering it.

---

## Data source registration (required for Search)

The skill registers `logs.<table>` with `clickstack_save_source`. Mappings: Timestamp →
`Timestamp`, Body and default search (implicit) column → `Body`, Severity Text →
`SeverityText`, Service Name → `ServiceName`, event attributes → `LogAttributes`, resource
attributes → `ResourceAttributes`, and the kv rollup as the metadata MV. On the JSON-type
variant, leave out event attributes and the kv rollup.

Manual fallback (no MCP, or the tool errors): ClickHouse Cloud console → your service →
ClickStack/HyperDX tab → Team Settings → Sources → Add Source → `logs` database → your table →
the mappings above.

---

## Manual execution (no MCPs)

1. **Schema:** in the ClickHouse Cloud SQL editor, in order: `common/schema/otel_logs_base.sql`
   (`__TABLE__` → your table), your hint `ALTER` (`schema/custom_table.sql` patterns), then
   `schema/rollup_mvs.sql` and, with a `client_ip` column, `schema/ip_hourly.sql` (both with
   `json_generic` → your table).
2. **Dashboard:** create "JSON Generic Overview" in the HyperDX UI from `mcp/dashboard.json`
   (replace `<connectionId>` placeholders).
3. **Alert:** create it from `mcp/alerts.json`, only if a real severity field exists.
4. **Ingestion:** fill the chosen config's CUSTOMIZE points, then deploy.

---

## Validation

```sql
-- Rows arriving
SELECT count(), max(Timestamp) FROM logs.json_generic;

-- Discover your keys
SELECT attr_key, sum(count) AS occurrences
FROM logs.json_generic_key_rollup_15m
GROUP BY attr_key ORDER BY occurrences DESC LIMIT 50;
```

Run `test/validate.sql` via `mcp-clickhouse run_query`: Section 1 is generic, Section 2 has
worked `LogAttributes['key']` examples on the reference sample's fields.

---

## Pattern discovery and agentic debugging

`SKILL.md` Step 10 runs `clickstack_event_patterns` (top 5, last hour) on the new source, and
`clickstack_emerging_signals` (last hour vs the 24h before) once the table has more than 24h of
data. Mine the message field (`bodyExpression: "LogAttributes['message']"`), not `Body`:
`Body` is the whole JSON object, so Drain clusters on JSON shape and IDs. On one hour of
loggen `app_logs`, `Body` gave 42 noisy clusters; the message field gave 13 clean templates
(`GET <*> 200`, `job <*> succeeded`, `POST <*> 201`, ...).

The same MCP tools answer incident questions without SQL. Test setup (2026-12-15): a
`tools/loggen` run, seed 49, covering 2026-12-14 UTC, loaded into `app_logs`, `nginx_access` and
`otel_traces`. Two fresh agents were given only the question, the day's time range and the
ClickStack MCP. They were told not to read the repo or ground truth and to use builder tools
before `clickstack_sql`. Neither agent called `clickstack_sql`. Both answers match
`ground_truth.json`.

### "Why did 5xx spike?"

| # | Tool | Arguments | Finding |
|---|------|-----------|---------|
| 1 | `clickstack_list_sources` | — | candidate sources `app_logs`, `otel_traces` (linked) and `nginx_access` |
| 2 | `clickstack_describe_source` | otel_traces, app_logs, nginx_access | `status`, `duration_ms` typed; `endpoint`, `method`, `version` in LogAttributes |
| 3 | `clickstack_timeseries` | app_logs, day, 15m, by ServiceName, count where `status>=500` / `status>0` | only api-gateway serves HTTP; 87/563 at 20:00 and 28/597 at 20:15, against a baseline of 0–8 |
| 4 | `clickstack_timeseries` | app_logs, 19:50–20:40, 1m, api-gateway | 5xx in every minute from 20:00 to 20:19, then 0 |
| 5 | `clickstack_table` | app_logs, 20:00–20:20, by method+endpoint | all 115 5xx are on 3 endpoints; other endpoints have 0 |
| 6 | `clickstack_table` | same, `status>=500`, by status, tenant_id, version | 82×500, 19×503, 14×502; all 3 tenants; **every error is version 2026.12.2** |
| 7 | `clickstack_event_patterns` | app_logs, `bodyExpression` message, errors only | only access-line templates (`GET /v1/employees/{id} 500`); no exception text |
| 8 | `clickstack_service_health` | otel_traces, 20:00–20:20 vs the previous 20 min | error rate 16.2% vs 0.08%; new error groups first seen 20:00:22; p95 flat |
| 9 | `clickstack_trace_waterfall` | first error trace | HTTP 500 in 54 ms; its `SELECT hr.employees` child succeeded |
| 10 | `clickstack_event_deltas` | error spans vs ok spans, same window | no client, IP or tenant explains it |
| 11 | `clickstack_table` | traces, before/spike/after × DB span | `SELECT hr.employees`: 0 errors and normal latency in every phase |
| 12 | `clickstack_table` | app_logs, 10m × service × version | api-gateway runs only 2026.12.2 from 20:00 to 20:20 and 2026.12.1 before and after |
| 13 | `clickstack_table` | app_logs, day, by version, min/max Timestamp | 2026.12.2 first seen 20:00:00.191, last seen 20:19:59.530 |

**Answer:**
- **Service and window:** api-gateway, 2026-12-14 20:00–20:20 UTC.
- **Endpoints:** `GET /v1/employees`, `GET /v1/employees/{id}` and `PATCH /v1/employees/{id}`.
- **Size:** 115 errors out of 372 requests on those endpoints.
- **Cause:** a deploy of **2026.12.2** (up from 2026.12.1), rolled back after 20 minutes. The version window matches the error window to the second.
- **Ruled out:** the database (DB spans are clean, and the errors return fast) and any single tenant or client.

Ground truth matches on all five points: service api-gateway, versions 2026.12.1 → 2026.12.2, window 20:00–20:20, the 3 endpoints, and 115/372.

### "Why is GET /v1/payroll/runs slow?"

| # | Tool | Arguments | Finding |
|---|------|-----------|---------|
| 1 | `clickstack_list_sources` / `clickstack_describe_source` | otel_traces | Duration in ns; SpanKind and SpanAttributes |
| 2 | `clickstack_table` | otel_traces, day, by service, span, kind; count and p95 | `GET /v1/payroll/runs` (Server) has a single child, `SELECT hr.payroll_runs` (Client) |
| 3 | `clickstack_timeseries` | endpoint server spans, day, 30m; p50/p95/max | p95 3.1–4.8 s in the 21:30 and 22:00 buckets, against roughly 0.5–1.5 s the rest of the day |
| 4 | `clickstack_timeseries` | 21:15–22:45, 1m | slow from 21:31 to 22:13; back to about 100 ms from 22:15 |
| 5 | `clickstack_search` ×2 | window edges | no traffic from 21:04 to 21:31; first slow request 21:31:37, last 22:13:35, next fast one 22:15:04 |
| 6 | `clickstack_table` | api-gateway spans, during vs outside (per-item `where`) | endpoint p95 3.5 s vs 1.1 s; SELECT p95 3.0 s vs 0.6 s; other endpoints flat |
| 7 | `clickstack_trace_top_time_consuming_ops` | slow parents (>1 s) in the window, then baseline | `SELECT hr.payroll_runs` is 100% of child time; p50 1.5 s vs 194 ms |
| 8 | `clickstack_trace_waterfall` | 7.6 s trace, with logs | the SELECT takes 6.8 s of 7.6 s (90%) on pg-primary.internal.example |
| 9 | `clickstack_table` | sum of durations, during vs outside | the SELECT's share of request time is 90% during the window vs 51% outside; non-DB time is flat |
| 10 | `clickstack_event_deltas` | window vs baseline spans | no version, tenant or status shift, so not a deploy |
| 11 | `clickstack_emerging_signals` | app_logs, window vs 18:00–21:31 | no new log patterns |

**Answer:**
- **Window:** 21:31–22:13 UTC. The onset could be anywhere in the traffic gap that started at 21:04.
- **Size:** p95 about 3.3× normal. Requests still returned 200.
- **Scope:** no other endpoint was affected.
- **Where the time goes:** the `SELECT hr.payroll_runs` Postgres child span, which slowed about 5× and made up about 90% of request time.
- **Not the cause:** a deploy or a single tenant.

Ground truth: endpoint `GET /v1/payroll/runs`, window 21:30–22:15, slowness injected in the db span. All three match. The agent counted 82 slow requests from trace spans; the logs show 115. The difference is expected because the traces cover only a subset of requests.

---

## Extending this skill

- **A new hot field:** add a MATERIALIZED column (`schema/custom_table.sql` patterns). It
  applies to new rows; run `ALTER TABLE ... MATERIALIZE COLUMN <col>` to backfill.
- **Domain rollups:** once you know your fields, add MVs on the typed columns (e.g. requests
  per minute by `status`) with the pattern in `common/COMMON.md` §9, with the DEFINER clause.
- **Multiple JSON shapes:** prefer one table per shape; within one table, separate
  `ServiceName` values per shape keep tiles filterable.

---
name: clickstack-json-generic
description: >
  Set up end-to-end ingestion for arbitrary NDJSON application logs whose
  schema is unknown ahead of time, on ClickStack's canonical otel_logs schema.
  Inspects a sample log line, detects/confirms Timestamp/Severity/ServiceName
  field mappings and type hints for ID, IP and numeric fields, then creates a
  logs.<table> table (default json_generic; one table per JSON source) whose
  LogAttributes map holds the flattened JSON, with the hints as typed
  MATERIALIZED columns, plus rollup MVs (and an IP-hunting rollup when a client
  IP exists), a customized ingestion config (Vector/Fluent Bit/Fluentd), a
  starter "JSON Generic Overview" dashboard, and an optional error-rate alert,
  then optionally starts the Vector config on local log files so the dashboard
  fills in the same session.
  Trigger phrases: "ingest json logs", "set up generic json logging",
  "clickstack json-generic", "parse ndjson into clickhouse", "structured json
  log ingestion", "unknown schema json logs", "generic log ingestion"
---

# clickstack-json-generic

End-to-end ingestion for arbitrary NDJSON application logs with an unknown schema, on
ClickStack's canonical `otel_logs` schema. Every agent flattens the parsed JSON into
`LogAttributes` (dot keys, string values); the fields you query hard become typed
MATERIALIZED columns.

**Status (2026-12-15, K5): live-validated.**
- `json_generic`, `app_logs` and `auth_events` recreated on the canonical base. Vector, Fluent Bit
  and Fluentd produced identical `LogAttributes` from the same 23 lines (flat, nested, arrays,
  unicode), apart from documented edge cases (see "Flattening rules").
- The example hints (`examples/`) matched their keys; `ip_hourly` filled; all 8 dashboard tiles
  return data; Search works on flattened keys (`LogAttributes.user.geo.cc:"US"`) and typed
  columns (`status:>=500`); the error-rate alert is intact.
- The JSON-type variant (`schema/json_type_variant.sql`) is unchanged from D3/J1.

Read `common/COMMON.md` before touching this skill.

---

## How this skill differs from nginx/apache/syslog

Those skills ship a fixed column set for one known format. This skill ships the canonical base
table, created once per JSON source under a name you choose (`logs.json_generic` by default;
e.g. `logs.app_logs`, `logs.auth_events`), plus a **detection wizard** (Steps 2–3). The wizard
decides the field mappings and type hints from the user's real JSON, then bakes them into the
schema's hint columns and the ingestion config.

**Flattening rules** (identical in all three agents, so they agree):
- nested object → dot keys: `{"user":{"id":7}}` → `LogAttributes['user.id'] = '7'`
- string → as is; number/bool → text (`12.0` → `'12'`); null → `''`
- array → compact JSON text, object keys sorted: `'["a","b"]'`
- empty object → dropped

Known edge-case differences (not fixable in the agents): Fluent Bit drops null keys and empty
arrays, and loses precision on integers above 2^53; Fluent Bit and Fluentd print tiny/huge
non-integral floats in exponent form (`1e-06`, `1.0e-06`) where Vector writes `0.000001`.

---

## Step 1 — Check prerequisites

### mcp-clickhouse
Call `list_databases`. If it fails or is not connected, direct the user to
`clickstack-setup` first. Confirm write access:
```sql
CREATE DATABASE IF NOT EXISTS _mcp_write_test;
DROP DATABASE _mcp_write_test;
```
The `clickstack_mv_definer` user from `clickstack-setup` must exist (every MV uses it).

### ClickStack MCP (optional — graceful degradation)
Same pattern as every other skill — call `clickstack_list_sources`, degrade
to file-output mode if not connected.

---

## Step 2 — Get a sample log line from the user

Ask: "Paste one representative line of your JSON log (or point me at a file)."

Do not proceed to Step 3 without a real sample — guessing field names from a
description produces wrong mappings. If the user has a file, read a few lines
to check for:
- **Consistency**: do all sampled lines share the same top-level shape? If not, the table still
  works (each row's keys are independent) but dashboard tiles built for one shape won't apply to
  others. Consider one table per shape.
- **The container-log envelope gotcha** (see `ingestion/vector.yaml`'s
  commented variant): if the sample looks like
  `{"log": "...", "stream": "stdout", "time": "..."}` and the `log` field's
  value is ITSELF a JSON string, tell the user this is Docker/Kubernetes
  double-encoding and use the envelope variant instead of the default config.

Remember any file paths the user gives: Step 8b ships those same files.

**Then ask which table this source lands in.** Default `json_generic`. Prefer one
table per source (e.g. API logs → `app_logs`, SSO/auth events → `auth_events`):
different shapes, retention and access patterns. The name must match
`^[a-z][a-z0-9_]*$` and not collide with an existing table (`SHOW TABLES FROM logs`).
It's called `<table>` below.

**How the name is applied:** every object this skill creates is named after the table
(`<table>`, `<table>_kv_rollup_15m[_mv]`, `<table>_key_rollup_15m[_mv]`,
`<table>_events_per_min[_mv]`, `<table>_ip_hourly[_mv]`, dead-letter/buffer/position paths, the
Fluent Bit parser). Replace every `json_generic` with `<table>` in each file you execute or
output (schema/, ingestion/, mcp/, test/), e.g. `sed 's/json_generic/app_logs/g'`. Every
occurrence is table-derived, so the substitution is complete and safe. For the base schema,
replace `__TABLE__` in `common/schema/otel_logs_base.sql`.

---

## Step 3 — Detect field mappings and type hints, then confirm with the user

From the sample, propose mappings using these conventional-name heuristics, in priority order:

**Timestamp** — look for (in order): `time`, `timestamp`, `@timestamp`, `ts`,
`eventTime`, `datetime`. Detect the value shape (ISO 8601 string, epoch
seconds/millis/nanos, or a custom format like nginx's
`17/May/2015:08:05:32 +0000`) so the ingestion config's parse call is correct.

**Severity** — look for: `level`, `severity`, `loglevel`, `log_level`, `log.level`. The templates
map `level` (debug/info/warn/warning/error/critical/fatal, any case) to FATAL/21, ERROR/17,
WARN/13, INFO/9, DEBUG/5 (`common/COMMON.md` §4). Change the field name, or the mapping for
numeric scales (Pino 30=info). **If no severity field is found, tell the user explicitly**:
"No severity field detected — every row will be INFO. The error-rate alert (`mcp/alerts.json`)
won't be useful without one; skip it unless you add severity later."

**ServiceName** — look for: `service`, `app`, `application`, `logger`, `service.name`. If none
found, use a static value via `JSON_SERVICE_NAME` (same pattern as nginx/apache).

**Trace correlation** — look for `trace_id`, `traceId`, `trace.id`, `dd.trace_id` and
`span_id`/`spanId`/`span.id`. The templates map `trace_id`/`span_id` to `TraceId`/`SpanId` when
present; adjust names if they differ. Don't invent trace context that doesn't exist.

**Type hints → typed MATERIALIZED columns (propose; the user confirms).** Every field stays in
`LogAttributes` regardless. A Map value is a String, so HyperDX compiles
`LogAttributes.status:>=500` to a string comparison and SQL needs a cast for every aggregation.
Hint only what will be joined on, looked up exactly, or filtered/aggregated numerically:
- request: `request_id`, `requestId`, `req_id`, `x_request_id` → `String`
- tenant: `tenant_id`, `tenantId`, `org_id`, `account_id` → `LowCardinality(String)` (< ~10K values)
- user: `user_id`, `userId`, `usr.id`, `user.id`, plus login names `username`, `user.name`,
  `email` (failed logins for unknown accounts have no user id, only a name) → `String`
- session / job: `session_id`, `job_id` → `String`
- client IP: `client_ip`, `clientIp`, `src_ip`, `remote_ip`, `network.client.ip` → `IPv6` via
  `toIPv6OrDefault(...)`, **always named `client_ip`** (holds IPv4 and IPv6; feeds
  `schema/ip_hourly.sql`)
- numeric: status codes, counts, bytes → `UInt16`/`UInt64` via `to*OrZero`; durations →
  `Float64` via `toFloat64OrZero`

Column names are the key in snake_case with dots → underscores (`user.id` → `user_id`); never a
base column name. Don't hint `trace_id`/`span_id` (they're already `TraceId`/`SpanId`) or free
text. Patterns are in `schema/custom_table.sql`.

**Show the proposed mapping table to the user before writing any config.** Example:

| ClickStack column | Detected source field | Notes |
|---|---|---|
| Timestamp | `time` | format `%d/%b/%Y:%H:%M:%S %z` |
| SeverityText/Number | *(none found)* | INFO/9 for all rows |
| ServiceName | *(none found)* | static value via `JSON_SERVICE_NAME` |
| TraceId/SpanId | *(none found)* | left empty |
| `client_ip IPv6` | `remote_ip` | + `ip_hourly` rollup |
| `status UInt16` | `response` | numeric filters |
| Table | `json_generic` | default |

---

## Step 4 — Create schema

Run each file via `run_query`, statement by statement, in this order:

1. `common/schema/otel_logs_base.sql` with `__TABLE__` → `<table>` (canonical table, 30-day TTL).
2. `schema/custom_table.sql`: one `ALTER TABLE logs.<table> ADD COLUMN ...` with the Step 3
   hints (patterns in the file; `examples/*.table.sql` are complete outputs). Skip if no hints.
3. `schema/rollup_mvs.sql` with `json_generic` → `<table>`: kv + key rollups and events_per_min.
4. `schema/ip_hourly.sql` with `json_generic` → `<table>`, **only if a `client_ip` column exists**.

Every MV has `DEFINER = clickstack_mv_definer SQL SECURITY DEFINER`. Never drop it: without it,
inserts by the insert-only `clickstack_ingest` user fail with code 497 while the base-table row
still lands (partial write; agent retries duplicate).

Verify (exact-name match; `LIKE '<table>%'` would also catch e.g. `app_logs_scale`):
```sql
SELECT name, engine FROM system.tables
WHERE database = 'logs'
  AND match(name, '^<table>(_kv_rollup_15m|_key_rollup_15m|_events_per_min|_ip_hourly)?(_mv)?$')
ORDER BY name;
```
Expected: 7 objects, or 9 with `ip_hourly`.

**JSON-type variant (opt-in only):** if the user needs typed sub-columns inferred per path or
`Array(JSON)` queries, use `schema/json_type_variant.sql` instead of steps 1–2 and 4, and read
its header first: HyperDX Event Attributes, Lucene `LogAttributes.<key>` search and the kv
rollup don't work with it, and it needs `schema/monitor_dynamic_paths.sql` run periodically.

---

## Step 5 — Register the ClickStack data source (required for Search)

Same procedure as `clickstack-nginx/SKILL.md` Step 4: `clickstack_save_source` (update the
existing source if one points at the table), UI fallback only if it errors. Use
`name` and `tableName: <table>`, and:

| Field | Value |
|---|---|
| `timestampValueExpression`, `displayedTimestampValueExpression` | `Timestamp` |
| `bodyExpression`, `implicitColumnExpression` | `Body` |
| `serviceNameExpression` | `ServiceName` |
| `severityTextExpression` / `severityNumberExpression` | `SeverityText` / `SeverityNumber` |
| `traceIdExpression` / `spanIdExpression` | `TraceId` / `SpanId` |
| `eventAttributesExpression` / `resourceAttributesExpression` | `LogAttributes` / `ResourceAttributes` |
| `eventNameExpression` | `EventName` |
| `defaultTableSelectExpression` | `Timestamp, ServiceName, SeverityText, Body` |
| `metadataMaterializedViews` | `{"kvRollupTable": "<table>_kv_rollup_15m", "granularity": "15 minute"}` |

On the JSON-type variant, omit `eventAttributesExpression` and `metadataMaterializedViews`.

---

## Step 6 — Create dashboard

Call `clickstack_save_dashboard` with `mcp/dashboard.json` (8 tiles: KPIs, Error Rate %,
Events by Severity, Unique/Top Attribute Keys, Recent Logs) — a deliberately minimal STARTER.
Apply `json_generic` → `<table>`, name it after the source (e.g. "App Logs Overview"), drop the
`id` fields so it's created new, and replace `<connectionId>` placeholders with the real
connection id.

Tell the user: "This dashboard has generic KPIs plus a 'Top Attribute Keys' tile for schema
discovery. Once data is flowing, we can add tiles on your typed columns or on any key via
`LogAttributes['key']` — see `test/validate.sql` Section 2."

Verify: `clickstack_query_tiles` → every tile `ok` (empty is fine before data).

### Step 6b — Service Overview dashboard (offer only for request logs)

Offer this only when Step 3 hinted all three of: an HTTP **status** column (`UInt16`), a
**duration** column (ms, `Float64`) and an **endpoint** field (route template preferred over raw
path; combine method + route with `concat(...)` when both exist). Then build it from
`mcp/service_overview.json`:

1. Replace the tokens listed in its `_tokens` (`<logSourceId>`, `<connectionId>`,
   `__STATUS__`, `__DURATION__`, `__ENDPOINT__`, …).
2. Drop tiles and filters whose `_requires` names a group the source lacks: `tenant` (a tenant column) and
   `jobs` (job type, state with `started`/`failed`, and a queue-wait number).
3. `<traceSourceId>`: a trace source whose TraceId matches this source's. If there is none, drop
   the Slowest-requests `onClick` (the table still shows TraceId). If there is one, also set this
   log source's `traceSourceId`, and the trace source's `logSourceId`, with `clickstack_save_source`
   (a full replace: resend the described config), so HyperDX can pivot log ↔ trace.
4. Strip every `_`-prefixed key, name it "Service Overview — <table>", `clickstack_save_dashboard`.

Verify: `clickstack_query_tiles` → every tile `ok`. The Service and Tenant filters broadcast to
every tile (the SQL tiles take them through `$__filters`). Every tile counts only rows with
`status > 0`, so non-request lines in the same table (e.g. job lines) don't dilute the rates.

---

## Step 7 — Create alert (optional, conditional on severity mapping)

Only offer this if Step 3 found a real severity field. If not, tell the user why it's skipped
(see Step 3's note) and let them opt in anyway if they plan to add severity mapping later.

If proceeding: `clickstack_save_alert` using `mcp/alerts.json`, filling in real
`dashboardId`/`tileId` from Step 6.

### Step 7b — 5xx error-rate alert (with Step 6b)

If Step 6b ran, offer the `service_error_rate` entry of `mcp/alerts.json`. It is an **inline**
alert (`source: "inline"`): it carries its own chartConfig (5xx ÷ requests × 100, the same
formula as the dashboard's Error rate tile), so it doesn't break when the dashboard is edited.
Fill `<logSourceId>` and `__STATUS__`, then `clickstack_save_alert`. It needs no severity field.

---

## Step 8 — Output ingestion config, customized

Take the chosen tool's template, apply `json_generic` → `<table>`, and fill in the CUSTOMIZE
points from Step 3 before outputting it. `examples/` has two worked outputs (a Datadog-style API
log and an SSO auth log). Don't hand over the raw template if the user's field names differ.

**Vector (recommended):**
- Start from `ingestion/vector.yaml`; edit the CUSTOMIZE-marked VRL lines (steps 3–6). Leave
  step 7 (flattening) alone.
- If the container-log envelope gotcha applies, use the commented variant at the bottom.
- Fill the CUSTOMIZE `include:` path, then have the user build the secrets file
  (`python3 common/scripts/write_vector_secrets.py`, install at
  `/etc/vector/clickstack-secrets.json`, mode 600). Vector >= 0.57 does not expand `${VAR}`:
  never put credentials in the config or tell them to `export` them.
- Optional env var (read at runtime by VRL): `JSON_SERVICE_NAME`.
- Several pipelines on one host (one per table) each need their own `data_dir`, `api.address`
  port and `prometheus_exporter` port; `examples/` shows this.

**Fluent Bit:** `ingestion/fluent-bit.conf` + `parsers.conf` + `severity_service.lua` — edit the
Lua CUSTOMIZE points, the event-time `Time_Key`/`Time_Format` in `parsers.conf`, and the literal
`Path`. The Lua flattens with the same rules.

**Fluentd:** `ingestion/fluentd.conf` — legacy environments only; edit the CUSTOMIZE points (the
parser's `time_key`/`time_format`, ServiceName/trace, severity in FILTER 4).

**OTel Collector:** no config ships. Shipping OTLP into the shared managed `default.otel_logs`
table is not offered (`spec.md` §2).

**JSON-type variant:** in every agent, set LogAttributes to the parsed object instead of the
flattened one (Vector: `.LogAttributes = parsed` in step 7).

### Step 8b — Ship it now (Vector, logs on this machine)

Don't end on an empty dashboard. If the user pointed at a log file in Step 2, or has one on this
machine, offer: "Want me to start the collector now so the dashboard fills?" If yes:

1. Write the Step 8 config to `out/<table>/<table>.vector.yaml`.
2. Start it (detached; it keeps tailing until stopped; prints nothing secret):
   ```
   python3 common/scripts/ship_local.py start --config out/<table>/<table>.vector.yaml \
       --input <file> [--input <file2>] --work out/<table>/ship
   ```
   It moves data_dir, the include path and dead letters under `--work`, and uses the
   insert-only ingest user from `.env` (the secrets file is deleted once Vector is healthy).
   If `out/<table>/ship` exists from a table that was since dropped, delete it first: its read
   checkpoints would make Vector skip the history.
3. Poll with `run_query` every ~10 s, up to 2 min:
   `SELECT count(), max(Timestamp) FROM logs.<table>`. Done when the count is non-zero and stops
   jumping. If it stays 0, read `out/<table>/ship/vector.log` and the dead-letter file there; a
   dead-lettered line means the Step 3 mapping doesn't fit the real lines.
4. Report rows loaded, the time range, any dead-lettered lines, and the dashboard URL(s) from
   Step 6/6b with a time range covering the data. Then go straight to Step 10 (patterns).
5. Tell the user it's still running, and the stop command:
   `python3 common/scripts/ship_local.py stop --work out/<table>/ship`.

No local logs (evaluation)? The repo's synthetic generator writes API + job NDJSON in this
shape: `python -m tools.loggen --config tools/loggen/examples/baseline.yaml --duration 2h --out
out/<table>/sample`, then ship `out/<table>/sample/api.ndjson` and `jobs.ndjson`.
`python -m tools.loggen.tail` keeps such files growing in real time (see its header).

Production hosts follow Step 9 instead.

---

## Step 9 — Provide deployment instructions (production hosts)

1. Place the customized ingestion config on the log-producing host.
2. Set required environment variables.
3. Start the tool (commands in that tool's file header).
4. Wait 60–90 seconds for the first batch to flush.
5. Verify: `SELECT count(), max(Timestamp) FROM logs.<table>;`
6. Run `test/validate.sql` Section 1 via `run_query`.
7. Check the "Top Attribute Keys" tile: the keys you expected from your sample should appear,
   nested ones as dot keys.
8. Open the overview dashboard in HyperDX and confirm the tiles are populated.
9. Optionally write custom tiles for your fields (`test/validate.sql` Section 2).

## Step 10 — Pattern discovery (first look at the data)

Once rows are flowing and the Step 4 source is registered, give the user a first look at what
is in the table, using the ClickStack MCP builder tools (not `clickstack_sql`):

1. Get the source id: `clickstack_list_sources` → the `<table>` source.
2. `clickstack_event_patterns` on that source: `topN: 5`, `startTime` = now − 1h, `endTime` = now.
   Set `bodyExpression` to the message field from the Step 3 mapping, e.g.
   `"LogAttributes['message']"`, and `where: "LogAttributes['message'] != ''"`,
   `whereLanguage: "sql"`. `Body` holds the whole JSON object, so Drain on it clusters on JSON
   shape and IDs (42 noisy clusters on a loggen app_logs hour) instead of messages (13 clean
   templates such as `GET <*> 200`, `job <*> succeeded` with the message field). If there is no
   message field, use the most descriptive string attribute.
3. Only if the table holds more than 24h of data (`SELECT min(Timestamp) FROM logs.<table>` is
   older than now − 24h), also run `clickstack_emerging_signals` with the last hour as the current
   window (`currentStartTime` = now − 1h, `currentEndTime` = now) and the 24h before it as the
   baseline (`baselineStartTime` = now − 25h, `baselineEndTime` = now − 1h). With less history the
   baseline is mostly empty, so every pattern looks "new"; skip the call.
   Pass the same `bodyExpression` and `where` as step 2.
4. Report the 5 patterns (template, estimated count, share) and any emerging or disappeared
   patterns. Empty emerging/disappeared lists are a valid answer ("nothing new"). To show the raw
   rows behind a pattern, call `clickstack_search` with the same source and time range,
   `where` = the pattern's `whereSnippet`, `whereLanguage: "sql"`.

Counts are estimates from a sample; use `clickstack_table` when the user needs exact numbers.

---

## Fallback behaviour

Same three-tier fallback as every other skill (ClickStack MCP not connected /
mcp-clickhouse write denied / neither connected) — see any other skill's
SKILL.md for the exact pattern; identical here.

---

## Quick reference — files in this skill

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `common/schema/otel_logs_base.sql` | Canonical ClickStack `otel_logs` DDL (`__TABLE__` → `<table>`) | Yes (K5) |
| `schema/custom_table.sql` | Type-hint patterns → MATERIALIZED columns (ALTER-only) | Yes (K5, via the examples) |
| `schema/rollup_mvs.sql` | 3 MVs: kv + key rollups, events_per_min | Yes (K5) |
| `schema/ip_hourly.sql` | IP-hunting rollup, only with a `client_ip` column | Yes (K5: app_logs, auth_events) |
| `schema/json_type_variant.sql` | Opt-in variant: LogAttributes as a JSON column + paths-seen rollup | Yes (D3/J1) |
| `schema/monitor_dynamic_paths.sql` | JSON-type variant only: dynamic-path/file counts | No (queries only) |
| `examples/` | Sample lines, hint ALTERs and Vector configs for `app_logs` and `auth_events` | Yes (K5) |
| `ingestion/vector.yaml` | Vector template (recommended) | Yes (K5, Vector 0.64) |
| `ingestion/fluent-bit.conf` + `parsers.conf` + `severity_service.lua` | Fluent Bit template | Yes (K5, Fluent Bit 5.2.1) |
| `ingestion/fluentd.conf` | Fluentd template (legacy) | Yes (K5, Fluentd 1.20) |
| `mcp/dashboard.json` | 8-tile starter dashboard | Yes (K5: 8/8 tiles) |
| `mcp/service_overview.json` | Service Overview template (request logs: req/s, error rate, p50/95/99 by endpoint, tenants, slowest requests → trace, jobs) | Yes (J6: 12/12 tiles on app_logs) |
| `mcp/alerts.json` | Severity error-rate alert (tile) + 5xx error-rate alert (inline, with Service Overview) | Yes (D3 and J6, both confirmed firing) |
| `test/validate.sql` | Generic tile queries + worked `LogAttributes['key']` examples | Yes (K5) |
| `common/scripts/ship_local.py` | Step 8b: start/stop the generated Vector config on local files | Yes (J11i: 29.8k rows, live tail, 3/3 malformed dead-lettered) |

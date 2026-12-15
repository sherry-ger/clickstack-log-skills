---
name: clickstack-json-generic
description: >
  Set up end-to-end ingestion for arbitrary NDJSON application logs whose
  schema is unknown ahead of time, using ClickHouse's native JSON type.
  Inspects a sample log line, detects/confirms Timestamp/Severity/ServiceName
  field mappings and ID-field type hints, then creates a logs.<table> table
  (default json_generic; one table per JSON source), materialized
  views, a customized ingestion config, a starter "JSON Generic Overview"
  dashboard, and an optional error-rate alert.
  Trigger phrases: "ingest json logs", "set up generic json logging",
  "clickstack json-generic", "parse ndjson into clickhouse", "structured json
  log ingestion", "unknown schema json logs", "generic log ingestion"
---

# clickstack-json-generic

End-to-end ingestion for arbitrary NDJSON application logs with an unknown
schema, using ClickHouse's native `JSON` type instead of per-field typed
columns.

**Status:** live-validated.
- Table, MVs, dashboard and error-rate alert: applied live (D3, 2026-07).
- Vector, Fluent Bit and Fluentd: ingest live as `clickstack_ingest` (I4/I4b).
- Source registered with an implicit search column (I6).
- Per-source tables with ID type hints: `logs.app_logs` and `logs.auth_events` validated live (J1).
- Worked mappings for those two shapes are in `examples/`.

Read `common/COMMON.md` §12 (JSON Type Policy) before touching this skill —
it's the design basis for everything here.

---

## How this skill differs from nginx/apache/syslog

Those three skills ship a fixed, hand-typed schema for one known log format.
This skill ships one generic table schema, created once per JSON source under a
name you choose (`logs.json_generic` by default; e.g. `logs.app_logs`,
`logs.auth_events`), plus a **detection wizard** (this file, Steps 2–3). The wizard
decides field mappings from whatever the user's actual JSON looks like, then bakes
those mappings into the ingestion config before deployment. The schema never
changes between deployments except for optional type hints on ID fields; the
ingestion config's field-name CUSTOMIZE points do.

---

## Step 1 — Check prerequisites

### mcp-clickhouse
Call `list_databases`. If it fails or is not connected, direct the user to
`clickstack-setup` first. Confirm write access:
```sql
CREATE DATABASE IF NOT EXISTS _mcp_write_test;
DROP DATABASE _mcp_write_test;
```

### ClickHouse version check (required — this skill needs JSON type + index support)
```sql
SELECT version();
```
The `JSON` type is GA since 25.3. The `JSONAllPaths()` index expression used in
`schema/custom_table.sql` was added later (2026 releases) — if `CREATE TABLE`
fails specifically on the `idx_attrs_paths` `INDEX` line, remove it and tell
the user: "Your ClickHouse version doesn't support JSON path indexing yet —
the table will still work, just without accelerated path-presence filtering
over LogAttributes."

Also run this to check for `JSONAllValues` (the docs' companion function for
full-text search across every attribute value):
```sql
SELECT name FROM system.functions WHERE name ILIKE '%JSONAll%';
```
**Confirmed live 2026-07-09 on ClickHouse Cloud 26.2.1: only `JSONAllPaths`/
`JSONAllPathsWithTypes` exist — `JSONAllValues` does not.** `custom_table.sql`
does not include a `JSONAllValues`-based index at all (it would fail
`CREATE TABLE` with `UNKNOWN_FUNCTION` on this and likely most current
versions) — don't add one unless you've confirmed it exists on the target
version. Tell the user: "Full-text search over arbitrary attribute values has
no dedicated index yet — `Body`'s full-text index covers raw-line search;
once you know a specific hot path (via 'Top Attribute Paths'), add a targeted
index on that exact sub-column instead."

### ClickStack MCP (optional — graceful degradation)
Same pattern as every other skill — call `clickstack_list_sources`, degrade
to file-output mode if not connected.

---

## Step 2 — Get a sample log line from the user

Ask: "Paste one representative line of your JSON log (or point me at a file)."

Do not proceed to Step 3 without a real sample — guessing field names from a
description produces wrong mappings. If the user has a file, read a few lines
to check for:
- **Consistency**: do all sampled lines share the same top-level shape? If
  wildly inconsistent, tell the user the generic JSON type will still work
  (each row's paths are independent) but dashboard tiles built against one
  shape won't apply to others.
- **The container-log envelope gotcha** (see `ingestion/vector.yaml`'s
  commented variant): if the sample looks like
  `{"log": "...", "stream": "stdout", "time": "..."}` and the `log` field's
  value is ITSELF a JSON string, tell the user this is Docker/Kubernetes
  double-encoding and use the envelope variant instead of the default config.

**Then ask which table this source lands in.** Default `json_generic`. Prefer one
table per source (e.g. API logs → `app_logs`, SSO/auth events → `auth_events`).
Different sources have different shapes, retention and access patterns, and
separate tables give each its own 128 dynamic-path budget. The name must match
`^[a-z][a-z0-9_]*$` and not collide with an existing table (`SHOW TABLES FROM logs`).
It's called `<table>` below.

**How the name is applied:** every object this skill creates is named after the
table: `<table>`, `<table>_events_per_min[_mv]`, `<table>_paths_seen_15m[_mv]`,
dead-letter/buffer/position paths, and the Fluent Bit parser. Apply it by
replacing every `json_generic` with `<table>` in each file you execute or output
(schema/, ingestion/, mcp/, test/), e.g. `sed 's/json_generic/app_logs/g'`. Every
occurrence in those files is a table-derived name, so the substitution is complete
and safe. Skip it when `<table>` is `json_generic`.

---

## Step 3 — Detect field mappings, then confirm with the user

From the sample, propose mappings using these conventional-name heuristics,
in priority order:

**Timestamp** — look for (in order): `time`, `timestamp`, `@timestamp`, `ts`,
`eventTime`, `datetime`. Detect the value shape (ISO 8601 string, epoch
seconds/millis/nanos, or a custom format like nginx's
`17/May/2015:08:05:32 +0000`) so the ingestion config's parse call is correct.

**Severity** — look for: `level`, `severity`, `loglevel`, `log_level`,
`log.level` (ECS-style nested). If found, also detect the value vocabulary
(numeric like Pino's 30=info, or string like `"error"`/`"ERROR"`) so the
mapping to this project's SeverityText/SeverityNumber scale (FATAL/21,
ERROR/17, WARN/13, INFO/9, DEBUG/5 — see `common/COMMON.md` §4) is correct.
**If no severity field is found, tell the user explicitly**: "No severity
field detected — every row will default to INFO. The error-rate alert
(`mcp/alerts.json`) won't be useful without a real severity source; skip
creating it unless you want to add severity later."

**ServiceName** — look for: `service`, `app`, `application`, `logger`,
`service.name` (ECS-style). If none found, ask the user for a static value —
same pattern as nginx/apache's `*_SERVICE_NAME` env var, not a schema gap.

**Trace correlation (optional, but ask — this matters for the project's
correlation-consistency goal)** — look for: `trace_id`, `traceId`, `trace.id`,
`dd.trace_id` (Datadog), and `span_id`/`spanId`/`span.id`. If found, map them
to `TraceId`/`SpanId` so this table can be correlated with other tables and OTel
trace data via the same columns. In Vector: `.TraceId = string(parsed.trace_id) ?? ""`.
If not found, leave empty; don't invent trace context that doesn't exist.

**ID fields → JSON type hints (propose; the user confirms).** Look for identifiers
that will be joined on or searched for exactly:
- request: `request_id`, `requestId`, `req_id`, `x_request_id`
- tenant: `tenant_id`, `tenantId`, `org_id`, `account_id`
- user: `user_id`, `userId`, `usr.id`, `user.id`, plus login names `username`,
  `user.name`, `email` (failed logins for unknown accounts have no user id, only a
  name)
- session: `session_id`, `sessionId`
- job: `job_id`, `jobId`
- client IP: `client_ip`, `clientIp`, `src_ip`, `remote_ip`, `network.client.ip`
- `trace_id` / `span_id` (they stay in LogAttributes as well as TraceId/SpanId)

Propose each as a type hint on the JSON column, which makes it a real sub-column
outside the 128 dynamic-path budget:
`LogAttributes JSON(max_dynamic_paths = 128, request_id String, tenant_id LowCardinality(String), ...)`.
- **Types:** `String` for IDs and IPs (IPv4 and IPv6 both fit, and the value stays
  exactly searchable); `LowCardinality(String)` for tenant/org IDs (< ~10K values,
  COMMON.md §8).
- **Nested paths** use dot names (`usr.id String`).
- **Don't hint** free text or rarely-queried fields; hints are for join and lookup
  keys.
- **Missing values:** a hinted path absent from a row reads as `''`, which is what
  IOC lookups want.

**Show the proposed mapping table to the user before writing any config.**
Example:

| ClickStack column | Detected source field | Notes |
|---|---|---|
| Timestamp | `time` | format `%d/%b/%Y:%H:%M:%S %z` |
| SeverityText/Number | *(none found)* | defaults to INFO/9 for all rows |
| ServiceName | *(none found)* | ask user for a static value |
| TraceId/SpanId | *(none found)* | left empty |
| Type hints | *(none found)* | no ID fields to hint |
| Table | `json_generic` | default |

---

## Step 4 — Create schema (identical regardless of the detected mapping)

### 4a. Create database
```sql
CREATE DATABASE IF NOT EXISTS logs;
```

### 4b. Create main table
Execute `schema/custom_table.sql` via `run_query`, with `json_generic` → `<table>`
applied and the Step 3 type hints added inside `JSON(max_dynamic_paths = 128, ...)`.
Two independent
version-dependent failure points to handle separately:
- If the `idx_attrs_paths` (`JSONAllPaths`) `INDEX` line fails: remove it and
  retry (older ClickHouse version — see Step 1's version check).
- If the `merge_max_dynamic_subcolumns_in_wide_part`/`..._compact_part`
  `SETTINGS` fail: remove those two settings and retry (requires 25.8+; the
  column-level `max_dynamic_paths = 128` cap still applies without them, just
  without the extra merge-time consolidation — see that file's comment).

Verify:
```sql
SHOW CREATE TABLE logs.<table>;
```
Confirm: type hints present as proposed; core columns present (Timestamp/TraceId/SpanId/TraceFlags/
SeverityText/SeverityNumber/ServiceName/Body), `LogAttributes
JSON(max_dynamic_paths = 128)` present — NOT bare `JSON` (that would mean the
128 cap didn't apply, defaulting to ClickHouse's own 1024, which is called out
as problematic on Cloud — see `common/COMMON.md` §12).

### 4c. Create materialized views
Execute `schema/rollup_mvs.sql` via `run_query` (with `json_generic` → `<table>`).

Verify (exact-name match, because a `LIKE '<table>%'` would also catch unrelated
tables such as `app_logs_scale`):
```sql
SELECT name, engine FROM system.tables
WHERE database = 'logs'
  AND match(name, '^<table>(_events_per_min|_paths_seen_15m)?(_mv)?$') ORDER BY name;
```
Expected: 5 rows (see `rollup_mvs.sql` footer).

### 4d. Tell the user about ongoing monitoring
This isn't a one-time setup check — path cardinality can grow as the source
application's log shape evolves. Tell the user: "Run
`schema/monitor_dynamic_paths.sql` periodically (not just now) to check actual
dynamic-path/file counts and decide whether 128 needs adjusting for your real
data." Don't run it yourself right now unless the user asks — there's no data
yet at this point in setup, so it would return nothing useful.

---

## Step 5 — Register the ClickStack data source (required for Search)

Same procedure as `clickstack-nginx/SKILL.md` Step 4 (Path B column): register with
`clickstack_save_source`, UI fallback only if it errors. Use `name` and `tableName: <table>`, and
Service Name → `ServiceName` (here it does identify the emitting service). Two differences:
**omit `eventAttributesExpression`**, because `LogAttributes` here is a `JSON` column, not the
Map that field expects (its paths stay queryable in SQL as `LogAttributes.<path>`). Also omit
`metadataMaterializedViews`: `json_generic_paths_seen_15m` is a path inventory, not a kv rollup.

---

## Step 6 — Create dashboard

Call `clickstack_save_dashboard` using `mcp/dashboard.json` (7 tiles,
including a real "Error Rate %" scalar tile — a live validation pass found the
original 6-tile draft had no valid alert target and added this tile; see that
file's `_note`) — this is a deliberately minimal STARTER dashboard, not a
complete one. Apply `json_generic` → `<table>`, name it after the source (e.g.
"App Logs Overview"), drop the `id` field so it's created new, and replace
`<connectionId>` placeholders with the real connection id.

After creation, tell the user: "This dashboard has generic KPIs plus a 'Top
Attribute Paths' tile for schema discovery. Once you've ingested real data,
check that tile, then we can add custom tiles for your actual fields using
`LogAttributes.<path>` dot notation — see `test/validate.sql`'s worked
examples for the pattern."

Verify: `clickstack_get_dashboard` → confirm 7 tiles; `clickstack_query_tile`
→ each tile (empty OK before data).

---

## Step 7 — Create alert (optional, conditional on severity mapping)

Only offer this if Step 3 found a real severity field. If not, tell the user
why it's skipped (see Step 3's note) and let them opt in anyway if they plan
to add severity mapping later.

If proceeding: `clickstack_save_alert` using `mcp/alerts.json`, filling in
real `dashboardId`/`tileId` from Step 6.

---

## Step 8 — Output ingestion config, customized

This is the step that makes this skill "dynamic": take the chosen tool's
template config, apply `json_generic` → `<table>`, and fill in the CUSTOMIZE points
from Step 3's confirmed mapping before outputting it. `examples/` has two worked
outputs (a Datadog-style API log and an SSO auth log) — don't just hand over the raw template file
as-is if the user's field names differ from the reference sample.

**Vector (recommended — cleanest LogAttributes population, see
`ingestion/severity_service.lua`'s note on why Fluent Bit/Fluentd are more
awkward here):**
- Start from `ingestion/vector.yaml`, edit the CUSTOMIZE-marked VRL lines to
  match Step 3's mapping, output the result.
- If the container-log envelope gotcha applies, use the commented variant at
  the bottom of that file instead.
- Fill the CUSTOMIZE `include:` path, then have the user build the secrets file
  (`python3 common/scripts/write_vector_secrets.py`, install at
  `/etc/vector/clickstack-secrets.json`, mode 600). Vector >= 0.57 does not expand
  `${VAR}`: never put credentials in the config or tell them to `export` them.
- Optional env var (read at runtime by VRL): `JSON_SERVICE_NAME`
- Several json-generic pipelines on one host (one per table) each need their own
  `data_dir`, `api.address` port and `prometheus_exporter` port; `examples/` shows this.

**Fluent Bit:** `ingestion/fluent-bit.conf` + `parsers.conf` +
`severity_service.lua` — edit the Lua CUSTOMIZE points, the event-time
`Time_Key`/`Time_Format` in `parsers.conf`, and the literal `Path`. LogAttributes
gets the full original object (a Lua table becomes a nested map; no cjson needed).

**Fluentd:** `ingestion/fluentd.conf` — legacy environments only, edit the ERB
CUSTOMIZE points.

**Do not offer `ingestion/otel-collector.yaml`.** It's the shelved Path A config (OTLP →
shared `otel_logs`), kept for history; it passes `validate` but has never sent live data.
If the user asks for it, explain why it was shelved (`spec.md` §2).

---

## Step 9 — Provide deployment instructions

1. Place the customized ingestion config on the log-producing host.
2. Set required environment variables.
3. Start the tool (same commands as other skills — see that tool's file header).
4. Wait 60–90 seconds for the first batch to flush.
5. Verify: `SELECT count(), max(Timestamp) FROM logs.<table>;`
6. Run `test/validate.sql`'s Section 1 (generic) queries via `run_query`.
7. Check the "Top Attribute Paths" tile / query — confirm the paths you
   expected from your sample actually appear.
8. Open the overview dashboard in HyperDX and confirm the tiles are populated.
9. Optionally: write custom tiles for your real fields (Section 2 of
   `test/validate.sql` has worked examples against the reference sample).

---

## Fallback behaviour

Same three-tier fallback as every other skill (ClickStack MCP not connected /
mcp-clickhouse write denied / neither connected) — see any other skill's
SKILL.md for the exact pattern; identical here.

---

## Quick reference — files in this skill

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `examples/` | Sample lines + wizard-output Vector configs for `app_logs` (API/job NDJSON) and `auth_events` (SSO NDJSON) | Yes (J1) |
| `schema/custom_table.sql` | `logs.json_generic` table DDL, JSON type (rename per Step 2) | Yes (except idx_attrs_values, removed — see file) |
| `schema/rollup_mvs.sql` | 2 MVs: generic events/min + schema-discovery paths-seen | Yes |
| `schema/monitor_dynamic_paths.sql` | Ongoing: check dynamic-path/file counts, adjust `max_dynamic_paths` | No (queries only; not exercised at real scale yet) |
| `ingestion/vector.yaml` | Vector pipeline template (recommended) | Yes (I4, Vector 0.64.0, reference sample) |
| `ingestion/fluent-bit.conf` + `parsers.conf` + `severity_service.lua` | Fluent Bit pipeline template | Yes (I4b, Fluent Bit 5.2.1, reference sample) |
| `ingestion/fluentd.conf` | Fluentd pipeline template (legacy) | Yes (I4b, Fluentd 1.20, reference sample) |
| `ingestion/otel-collector.yaml` | Shelved Path A, validate-only, not offered | No |
| `mcp/dashboard.json` | 7-tile starter dashboard (FINAL) | Yes |
| `mcp/alerts.json` | 1 conditional error-rate alert (FINAL) | Yes — confirmed firing with real test data |
| `test/validate.sql` | Generic tile queries + worked LogAttributes.<path> examples | Partial — Section 1 verified live, Section 2 queries not individually re-run

---
name: clickstack-nginx
description: >
  Set up end-to-end Nginx access log ingestion into ClickStack Cloud. Offers two
  live-validated ingestion paths: Path B (a typed logs.nginx_access table via
  Vector/Fluent Bit/Fluentd) and Path C (an OTel-shaped logs.nginx_otel_logs
  table via an OTel Collector gateway). Creates the table, materialized views,
  an ingestion config, a Nginx Overview dashboard, and error-rate alerts.
  Trigger phrases: "set up nginx logs", "ingest nginx access logs",
  "nginx clickstack", "nginx log ingestion", "parse nginx logs into clickhouse",
  "nginx observability", "nginx dashboard clickstack", "clickstack nginx"
---

# clickstack-nginx

End-to-end Nginx access log ingestion for ClickStack Cloud.

**Two supported paths, both live-validated.** Path B builds a typed `logs.nginx_access` table
fed by Vector/Fluent Bit/Fluentd; Path C builds an OTel-shaped `logs.nginx_otel_logs` table
fed by an OTel Collector gateway. Each has its own table, MVs, dashboard, and alerts, and they
coexist without touching each other. **Step 2 asks the user to choose before anything is
created** — don't assume Path B. (A third path, Path A → the shared `otel_logs` table, was
researched and shelved; see Step 2.)

Read `common/COMMON.md` at the start for schema conventions, severity mappings,
and codec/index rules that apply across all skills.

---

## Step 1 — Check prerequisites

### mcp-clickhouse
Call `list_databases`. If it fails or is not connected:
- Tell the user to run the `clickstack-setup` skill first, or follow the
  manual connection instructions in `.claude/skills/clickstack-setup/README.md`.
- Do not proceed until write access is confirmed.

Confirm write access:
```sql
CREATE DATABASE IF NOT EXISTS _mcp_write_test;
DROP DATABASE _mcp_write_test;
```
If this fails, tell the user to set `CLICKHOUSE_ALLOW_WRITE_ACCESS=true` in their
mcp-clickhouse configuration and restart the MCP server.

### ClickStack MCP (optional — graceful degradation)
Call `clickstack_list_sources`. If it fails or is not connected:
- Note to the user: "ClickStack MCP not connected — will skip dashboard and alert
  creation. Dashboard and alert definitions will be output as files for manual
  creation via the HyperDX UI."
- Direct them to run `/clickstack-setup` to connect the ClickStack MCP:
  `claude mcp add clickstack --transport http https://mcp.clickhouse.cloud/clickstack --header "x-service-id: <ID>"`
  then `/mcp` in Claude Code to complete OAuth.
- Continue with schema and ingestion config steps regardless.

---

## Step 2 — Ask the user these questions

Ask all questions before taking any action. **Question 1 (the path) gates everything
downstream** — do not create any table, MV, dashboard, alert, or ingestion config until
it's answered, because each path has its own set of all five.

1. **Which ingestion path?** (ask this first — it determines every artifact below)

   | | **Path B** — typed table | **Path C** — OTel gateway |
   |---|---|---|
   | Table | `logs.nginx_access` | `logs.nginx_otel_logs` |
   | Parsed fields | dedicated typed columns (`remote_addr IPv4`, `status UInt16`, …) | inside `LogAttributes Map(...)` |
   | Ingestion agent | Vector / Fluent Bit / Fluentd | OTel Collector |
   | Query performance | better (typed columns, targeted indexes) | good, but map lookups + casts |
   | Latency tiles/alert | yes, with extended log format | **no** — pipeline captures no `request_time` |
   | GeoIP / Top Countries | yes (Vector transform) | off by default — a commented-out `geoip` processor in `otel-gateway.yaml` enables it, but the Top Countries tile is omitted from the Path C dashboard until you do |
   | Best when | you want the fastest queries and richest tiles | you're standardizing on OTel Collector as the agent across log types |

   - Default: **Path B**
   - **Both** is a valid answer — the two are designed to coexist (separate tables, MVs,
     dashboards, and alert IDs; nothing is shared or overwritten). Run Steps 3–8 once per
     chosen path.
   - Path C's tradeoff is structural, not tunable: the OTel `clickhouse` exporter inserts a
     fixed column list, so typed columns are unreachable. Say this plainly if the user asks
     why Path C has no typed columns.

   **Do not offer Path A** (OTel Collector → the shared `otel_logs` table). It was
   researched and deliberately shelved — everything from every log type lands in one shared
   table. `ingestion/otel-collector.yaml` and `schema/otel_materialized_cols.sql` remain in
   this skill for institutional memory only. If the user explicitly asks for Path A, explain
   why it was shelved (see `spec.md` §2 and `otel-native-migration-feasibility.md`) and
   point them at Path C, which uses the same agent without the shared-table problem.

2. **Ingestion tool?** — only ask if the user chose Path B; Path C is OTel Collector by
   definition.
   - Vector (recommended — native ClickHouse sink, disk buffer, VRL parsing)
   - Fluent Bit (K8s DaemonSet deployments)
   - Fluentd (legacy environments only)
   - Default: Vector

3. **Nginx log format?**
   - Combined (default nginx format — `$remote_addr - $remote_user [$time_local] ...`)
   - Extended (combined + `$request_time $upstream_response_time`) — enables latency tiles
     **on Path B only**; Path C's parser has no `request_time` capture group, so extended
     format buys it nothing today
   - JSON (separate fields via `log_format json_access`) — **Path B only**; Path C's
     `otel-gateway.yaml` ships a combined-format regex only
   - Default: combined

4. **Nginx log file path?**
   - Default: `/var/log/nginx/access.log`

5. **Retention period?**
   - Default: 30 days
   - If user specifies a different value, substitute in the TTL line of `custom_table.sql`

6. **ServiceName?**
   - Default: `nginx`
   - If the user has multiple nginx instances, suggest using the hostname or
     virtual host name
   - Path B: set via the `NGINX_SERVICE_NAME` env var in the ingestion config
   - Path C: **not env-driven** — edit the `resource` processor's
     `service.name` value in `otel-gateway.yaml` directly (it's a literal `nginx`)

---

## Step 3 — Create schema

Run the sub-step for the path chosen in Step 2. If the user chose **both**, run both —
the two tables and their MV sets are independent and safe to create side by side.

### 3a. Create database (both paths)
```sql
CREATE DATABASE IF NOT EXISTS logs;
```

### 3b. Create main table — Path B
Execute `schema/custom_table.sql` via `run_query`.

If the user specified a non-default retention period, substitute the TTL interval
before executing:
```sql
-- Replace: TTL toDateTime(Timestamp) + INTERVAL 30 DAY
-- With:    TTL toDateTime(Timestamp) + INTERVAL <N> DAY
```

Verify:
```sql
SHOW CREATE TABLE logs.nginx_access;
```
Confirm: all typed columns present, `idx_lower_body` index present, ORDER BY and TTL correct.

### 3c. Create materialized views — Path B
Execute `schema/rollup_mvs.sql` via `run_query`.

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'nginx_%'
ORDER BY name;
```
Expected: 12 rows (nginx_access + 5 MVs + 6 target tables — see rollup_mvs.sql footer for full list).

### 3d. Create main table — Path C
Execute `schema/otel_gateway_table.sql` via `run_query`.

**Do not add, remove, or rename any column.** The 15 columns are dictated by the OTel
`clickhouse` exporter's fixed `INSERT` statement; the exporter runs a `DESC TABLE` check at
startup and refuses to start on any mismatch. `create_schema: false` in the exporter config
means this project owns the engine, ORDER BY, TTL, and indexes — not the column set.

If the user specified a non-default retention period, substitute the TTL interval as in 3b.

Verify:
```sql
DESC TABLE logs.nginx_otel_logs;
```
Confirm: exactly 15 columns, `Timestamp DateTime64(9)` first, `LogAttributes` /
`ResourceAttributes` / `ScopeAttributes` all `Map(LowCardinality(String), String)`.

### 3e. Create materialized views — Path C
Execute `schema/otel_gateway_rollup_mvs.sql` via `run_query`.

These read `LogAttributes['...']` with explicit casts rather than typed columns. There are
**3** analytical MVs, not Path B's 4 — no latency rollup exists, because neither the gateway's
regex nor nginx's combined format captures a request-time field. Don't add one; there's
nothing to aggregate.

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'nginx_otel_%'
ORDER BY name;
```
Expected: `nginx_otel_logs` + 3 MVs + 3 target tables.

---

## Step 4 — Register the ClickStack data source (required for Search)

**Why this step exists:** the dashboard and alerts (Steps 5–6) work regardless of this
step — they query `logs.nginx_access` directly via `connectionId`, not `sourceId`. But
the HyperDX **Search** tab, and the builder-style query tools
(`clickstack_timeseries`/`clickstack_table`/`clickstack_search`), only work against
registered sources. Skip this step and the user will get a working dashboard but see
*nothing* when they go looking for their nginx logs in Search — this is the single
biggest point of confusion for a first-time user, so don't treat it as optional.

**Register it with `clickstack_save_source`.** Live-validated 2026-12-15 on managed ClickStack:
both create and full-replace update are honored, even though the tool's own description says
managed instances accept only the `disabled` toggle.

**This step is per-table, so it's per-path:** `nginx_access` for Path B, `nginx_otel_logs` for
Path C, both if the user chose both.

1. Call `clickstack_list_sources`. Take the `connectionId` and look for a source whose `table`
   is `logs.<table>` (match on table, not name).
2. Call `clickstack_save_source`. Omit `id` to create; pass the existing source's `id` to fix
   its mappings. An update is a **full replace**, so always send every field below:

   | Field | Path B (`nginx_access`) | Path C (`nginx_otel_logs`) |
   |---|---|---|
   | `kind` / `databaseName` / `tableName` | `log` / `logs` / `nginx_access` | `log` / `logs` / `nginx_otel_logs` |
   | `timestampValueExpression`, `displayedTimestampValueExpression` | `Timestamp` | `Timestamp` |
   | `defaultTableSelectExpression` | `Timestamp, ServiceName, SeverityText, Body` | same |
   | `bodyExpression`, `implicitColumnExpression` | `Body` | `Body` |
   | `severityTextExpression` / `severityNumberExpression` | `SeverityText` / `SeverityNumber` | same |
   | `serviceNameExpression` | `ServiceName` | `ServiceName` |
   | `traceIdExpression` / `spanIdExpression` | `TraceId` / `SpanId` | same |
   | `eventAttributesExpression` | `LogAttributes` | `LogAttributes` |
   | `resourceAttributesExpression` | omit | `ResourceAttributes` |
   | `metadataMaterializedViews` | `{"kvRollupTable": "nginx_access_kv_rollup_15m", "granularity": "15 minute"}` | omit (no kv rollup on Path C) |

   `implicitColumnExpression` matters most. Without it every bare-text search (a term with no
   field name) fails with "Can not search bare text without an implicit column set". `Body`
   carries a `lower(Body)` text index, so it's the right column.
3. Re-call `clickstack_list_sources` and confirm `keyColumns` shows `body`, `severityText` and
   `serviceName`. Once rows are flowing, `clickstack_search` with a bare term must return rows.

**Fallback if `clickstack_save_source` errors** (quote the exact error in the final report):
have the user register it in the UI. ClickHouse Cloud console → your service → ClickStack/HyperDX tab → Team Settings → Sources → Add Source → `logs` database →
`<nginx_access | nginx_otel_logs>` table → Timestamp `Timestamp`, Body `Body`, default search
(implicit) column `Body`, Severity Text `SeverityText`, Service Name `ServiceName`. Then confirm
with `clickstack_list_sources`.

If the user wants to defer this entirely (e.g. running unattended), proceed to Step 5 —
nothing downstream depends on it — but flag clearly in the final report that Search will
be empty until this step is completed.

---

## Step 5 — Create dashboard

If ClickStack MCP is connected, call `clickstack_save_dashboard` with the definition for the
chosen path. If the user chose both, save both — they are separate dashboards with separate
IDs, and neither modifies the other.

| Path | Definition file | Dashboard name | Tiles |
|------|-----------------|----------------|-------|
| B | `mcp/dashboard.json` | "Nginx Overview" | 20 |
| C | `mcp/otel_gateway_dashboard.json` | "Nginx Overview (OTel Gateway)" | 18 |

**Path C is 18 tiles, not 20, by design.** P95 Latency and Top Countries are deliberately
omitted — the data for them doesn't exist in this pipeline (see the Step 2 comparison table).
They're recorded in the file's `_omitted_tiles` field. Don't "restore" them as always-null
tiles.

If `clickstack_save_dashboard` returns an error, examine the error, adjust the tile/query
shape, and retry. Document any schema corrections in `setup/mcp_tool_schemas.md` for future
skills.

After creation, verify:
```
clickstack_get_dashboard  →  confirm the dashboard exists with the expected tile count
clickstack_query_tile     →  run each tile (empty results are OK before data ingestion)
```

If ClickStack MCP is not connected:
- Output the contents of the path's dashboard file to the user with instructions:
  "Save this file and use the HyperDX API or UI to create the dashboard manually."

---

## Step 6 — Create alerts

If ClickStack MCP is connected:

First, call `clickstack_get_webhook` and show the user available webhook destinations.
Ask which webhook to use for alert notifications (or `null` to skip notifications).

Then call `clickstack_save_alert` twice, using the definition file for the chosen path. Both
files' `tileId`/`dashboardId` values point at that path's own dashboard from Step 5 — if you
re-created the dashboard rather than reusing the recorded ID, substitute the new IDs.

**Path B** — `mcp/alerts.json`:
1. High 5xx Error Rate — fires if 5xx rate > 5% in 5 min
2. High P95 Latency — fires if P95 > 2000ms in 5 min
   Note to user: "This alert will not fire until extended log format is configured
   (combined format has no request_time field)."

**Path C** — `mcp/otel_gateway_alerts.json`:
1. High 5xx Error Rate — fires if 5xx rate > 5% in 5 min (direct equivalent of Path B's)
2. 4xx Client Error Spike — fires if 4xx > 10/min in 5 min
   Note to user: "Path C has no latency alert — the pipeline captures no request_time field,
   so Path B's P95 alert has no equivalent here. This 4xx alert stands in its place. Tune the
   10/min threshold to your normal 404 floor; bot-heavy sites sit well above it at baseline."

Both files also carry a third, **non-implementable** parse-failure entry (`alert_dead_letter`).
Do not attempt to create it via `clickstack_save_alert` — the dead letter is a local file, not
a table, so no tile can be built over it. Surface the Prometheus rule in the file to the user
instead.

Verify:
```
clickstack_get_alert  →  confirm both alerts exist for the chosen path
```

If ClickStack MCP is not connected:
- Output the contents of the path's alert file with instructions for manual creation.

---

## Step 7 — Output ingestion config

Based on the path and tool chosen in Step 2. The first three are Path B; the OTel Collector
gateway is Path C.

**Vector (default, Path B):**
- Output the contents of `ingestion/vector.yaml`
- Fill the CUSTOMIZE `include:` path with the user's log path, then tell them to build
  the secrets file (`python3 common/scripts/write_vector_secrets.py`, install at
  `/etc/vector/clickstack-secrets.json`, mode 600). Vector >= 0.57 does not expand
  `${VAR}`: never put credentials in the config or tell them to `export` them.
- Optional env vars (read at runtime by VRL): `NGINX_SERVICE_NAME`, `NGINX_SERVICE_HOST`
- If extended log format: remind them to uncomment the `request_time` line in the
  VRL transform and add `$request_time` to their nginx `log_format`
- If JSON format: direct them to the commented JSON variant at the bottom of the file

**Fluent Bit (Path B):**
- Output `ingestion/fluent-bit.conf`, `ingestion/parsers.conf`, `ingestion/severity.lua`
- Tell the user to update the two path placeholders in fluent-bit.conf:
  `Parsers_File` and `script` (absolute paths required), and fill the CUSTOMIZE `Path`
  (Fluent Bit `${VAR}` has no default syntax, so the log path is a literal)
- Set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`; optional
  `NGINX_SERVICE_NAME`, `NGINX_SERVICE_HOST`

**Fluentd (Path B):**
- Output `ingestion/fluentd.conf`
- Remind the user this is for legacy environments; Vector is recommended
- Set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `NGINX_LOG_PATH`, `NGINX_SERVICE_NAME`

**OTel Collector gateway (Path C):**
- Output `ingestion/otel-gateway.yaml`
- Tell the user to set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`,
  `CLICKHOUSE_PASSWORD`, `NGINX_LOG_PATH`, `NGINX_SERVICE_HOST`
- Requires `otelcol-contrib` (the contrib distro — the core distro has neither the
  `clickhouse` exporter nor the `filelog` receiver). Validated against **0.167.0** (re-validated 2026-12-14; originally 0.156.0); the
  config uses current-generation syntax that older versions reject.
- The exporter writes to `logs.nginx_otel_logs` over **HTTPS on port 8443** — the same
  interface `mcp-clickhouse` uses. Confirmed live; the native `tcp://`/`clickhouse://`
  protocol is not needed.
- `create_schema: false` is deliberate — the table from Step 3d must already exist. The
  exporter will fail at startup if it doesn't.
- The commented-out `geoip` processor near the bottom enables country data if the user has a
  MaxMind DB (set `GEOIP_DB_PATH`); the Top Countries tile then needs adding back, reading the
  `geo.*` keys documented inline.

**Do not offer `ingestion/otel-collector.yaml`** — that's the shelved Path A config (OTLP →
shared `otel_logs`). It stays in the repo for history. Path C's `otel-gateway.yaml` is the
supported OTel Collector option.

---

## Step 8 — Provide deployment instructions

Tell the user:

1. Place the ingestion config on the host running nginx (or in a sidecar/DaemonSet).
2. Set the required environment variables.
3. Start the ingestion tool:
   - Vector: `vector --config /path/to/vector.yaml`
   - Fluent Bit: `fluent-bit -c /path/to/fluent-bit.conf --parser /path/to/parsers.conf`
   - Fluentd: `fluentd -c /path/to/fluentd.conf`
   - OTel Collector gateway (Path C): `otelcol-contrib --config /path/to/otel-gateway.yaml`
4. Wait 60–90 seconds for the first batch to flush.
5. Verify data is flowing — substitute the chosen path's table:
   ```sql
   SELECT count(), max(Timestamp) FROM logs.nginx_access;      -- Path B
   SELECT count(), max(Timestamp) FROM logs.nginx_otel_logs;   -- Path C
   ```
6. Run the validation queries in `test/validate.sql` via `run_query` to confirm
   all dashboard tiles have data. These are written against Path B's typed columns — on
   Path C, translate each to `LogAttributes['...']` with explicit casts (the
   `otel_gateway_dashboard.json` tile SQL is the working reference for how each field maps).
7. Open the path's dashboard in HyperDX ("Nginx Overview" for Path B, "Nginx Overview (OTel
   Gateway)" for Path C) and confirm tiles are populated.
8. If the Step 4 source was registered, open the HyperDX **Search** tab and confirm
   nginx logs appear there too — this is a separate check from #7, since Search and
   the dashboard use different query paths. If Step 4 was deferred, Search will be
   empty; that's expected, not a bug — remind the user it'll populate once they
   complete the registration in Step 4.

---

## Fallback behaviour

In every fallback below, "the path's files" means the Path B set or the Path C set per the
Step 2 answer — see the file table below for which is which.

### ClickStack MCP not connected
- Steps 4–6 are skipped.
- Output the path's dashboard and alert files with manual creation instructions
  (`mcp/dashboard.json` + `mcp/alerts.json` for Path B; `mcp/otel_gateway_dashboard.json` +
  `mcp/otel_gateway_alerts.json` for Path C).
- All other steps proceed normally.

### mcp-clickhouse write access denied
- Step 3 is skipped.
- Output the path's schema files with instructions: "Execute these SQL files in your
  ClickHouse Cloud console SQL editor." Path B: `schema/custom_table.sql` +
  `schema/rollup_mvs.sql`. Path C: `schema/otel_gateway_table.sql` +
  `schema/otel_gateway_rollup_mvs.sql`.
- Continue with Steps 4–8 as normal.
- On Path C, stress that the table must exist **before** the collector starts —
  `create_schema: false` means the exporter won't create it and will fail at startup.

### Neither MCP connected
- Output all of the path's files: schema DDL, MV DDL, dashboard, alerts, and the chosen
  ingestion config.
- Provide a numbered manual checklist covering all steps.
- Remind the user to run the `clickstack-setup` skill after connecting the MCPs.

---

## Quick reference — files in this skill

### Path B — typed `logs.nginx_access` table (default)

| File | Purpose |
|------|---------|
| `schema/custom_table.sql` | `logs.nginx_access` table + dead letter table DDL |
| `schema/rollup_mvs.sql` | 6 MVs: 2 metadata + 4 analytical |
| `ingestion/vector.yaml` | Vector pipeline (recommended) |
| `ingestion/fluent-bit.conf` | Fluent Bit pipeline |
| `ingestion/parsers.conf` | Fluent Bit nginx combined parser |
| `ingestion/severity.lua` | Fluent Bit Lua enrichment filter |
| `ingestion/fluentd.conf` | Fluentd pipeline (legacy) |
| `mcp/dashboard.json` | 20-tile "Nginx Overview" dashboard |
| `mcp/alerts.json` | 2 threshold alerts (5xx rate, P95 latency) |

### Path C — OTel-shaped `logs.nginx_otel_logs` table

| File | Purpose |
|------|---------|
| `schema/otel_gateway_table.sql` | `logs.nginx_otel_logs` — the exporter's fixed 15 columns |
| `schema/otel_gateway_rollup_mvs.sql` | 3 map-based analytical MVs (no latency rollup) |
| `ingestion/otel-gateway.yaml` | OTel Collector gateway → `clickhouse` exporter |
| `mcp/otel_gateway_dashboard.json` | 18-tile "Nginx Overview (OTel Gateway)" dashboard |
| `mcp/otel_gateway_alerts.json` | 2 threshold alerts (5xx rate, 4xx spike) |

### Shared

| File | Purpose |
|------|---------|
| `test/sample_access.log` | 20 realistic test log lines |
| `test/validate.sql` | One SQL query per dashboard tile (Path B column names) |

### Shelved — Path A, kept for history, not offered to users

| File | Purpose |
|------|---------|
| `ingestion/otel-collector.yaml` | OTLP → shared `otel_logs` table |
| `schema/otel_materialized_cols.sql` | Materialized columns on shared `otel_logs` |

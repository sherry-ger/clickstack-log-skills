---
name: clickstack-nginx
description: >
  Set up end-to-end Nginx access log ingestion into ClickStack Cloud. Creates
  the logs.nginx_access table, materialized views, ingestion configs
  (Vector/Fluent Bit/Fluentd/OTel), a 20-tile Nginx Overview dashboard, and
  error-rate + latency alerts.
  Trigger phrases: "set up nginx logs", "ingest nginx access logs",
  "nginx clickstack", "nginx log ingestion", "parse nginx logs into clickhouse",
  "nginx observability", "nginx dashboard clickstack", "clickstack nginx"
---

# clickstack-nginx

End-to-end Nginx access log ingestion for ClickStack Cloud.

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

Ask all questions before taking any action.

1. **Ingestion tool?**
   - Vector (recommended — native ClickHouse sink, disk buffer, VRL parsing)
   - Fluent Bit (K8s DaemonSet deployments)
   - Fluentd (legacy environments only)
   - OTel Collector (Path A — if trace correlation needed)
   - Default: Vector

2. **Schema path?**
   - Path B: custom `logs.nginx_access` table (recommended — better query performance)
   - Path A: OTel-native `otel_logs` table (if already running an OTel pipeline)
   - Default: Path B

3. **Nginx log format?**
   - Combined (default nginx format — `$remote_addr - $remote_user [$time_local] ...`)
   - Extended (combined + `$request_time $upstream_response_time`) — enables latency tiles
   - JSON (separate fields via `log_format json_access`)
   - Default: combined

4. **Nginx log file path?**
   - Default: `/var/log/nginx/access.log`

5. **Retention period?**
   - Default: 30 days
   - If user specifies a different value, substitute in the TTL line of `custom_table.sql`

6. **ServiceName?**
   - Default: `nginx`
   - If the user has multiple nginx instances, suggest using the hostname or
     virtual host name (set via `NGINX_SERVICE_NAME` env var in the ingestion config)

---

## Step 3 — Create schema (Path B)

Skip this step if the user chose Path A (direct them to `schema/otel_materialized_cols.sql`).

### 3a. Create database
```sql
CREATE DATABASE IF NOT EXISTS logs;
```

### 3b. Create main table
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

### 3c. Create materialized views
Execute `schema/rollup_mvs.sql` via `run_query`.

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'nginx_%'
ORDER BY name;
```
Expected: 12 rows (nginx_access + 5 MVs + 6 target tables — see rollup_mvs.sql footer for full list).

---

## Step 4 — Register the ClickStack data source (required for Search)

**Why this step exists:** the dashboard and alerts (Steps 5–6) work regardless of this
step — they query `logs.nginx_access` directly via `connectionId`, not `sourceId`. But
the HyperDX **Search** tab, and the builder-style query tools
(`clickstack_timeseries`/`clickstack_table`/`clickstack_search`), only work against
registered sources. Skip this step and the user will get a working dashboard but see
*nothing* when they go looking for their nginx logs in Search — this is the single
biggest point of confusion for a first-time user, so don't treat it as optional.

**Currently no working way to register a source via API — MCP or REST.** Investigated
thoroughly (see `setup/data_source_registration.md`): no MCP tool exists, and the
documented REST path (`POST /api/v2/sources`) 404s against this managed ClickStack service
today. Likely a bug or rollout gap rather than a permanent limitation (revisit later) — for
now, don't offer the user an automated path; go straight to manual UI registration.

Call `clickstack_list_sources` and check whether a source backed by `logs.nginx_access`
already exists (compare against the table/database, not just by name). If it already
exists, skip to Step 5.

**If not found**, tell the user, verbatim in substance:
> To see nginx logs in HyperDX's Search tab (the dashboard already works without
> this), the table needs to be registered as a data source — there's no API for this,
> only the UI:
> 1. Open the HyperDX UI (ClickHouse Cloud console → your service → the ClickStack/HyperDX tab)
> 2. Go to **Team Settings → Sources** (or **Data Sources**)
> 3. Click **Add Source**
> 4. Choose the `logs` database → `nginx_access` table
> 5. Set the key columns when prompted:
>    - Timestamp column: `Timestamp`
>    - Body column: `Body`
>    - Severity Text column: `SeverityText`
>    - Service Name column: `ServiceName`
> 6. Save, then let me know — I'll confirm it's picked up.

Wait for the user's confirmation, then re-call `clickstack_list_sources` to verify the
new source appears. Once it does, call `clickstack_describe_source` on it once to confirm
the column mapping matches `custom_table.sql`.

If the user wants to defer this entirely (e.g. running unattended), proceed to Step 5 —
nothing downstream depends on it — but flag clearly in the final report that Search will
be empty until this step is completed.

---

## Step 5 — Create dashboard

If ClickStack MCP is connected:

Call `clickstack_save_dashboard` using the structure in `mcp/dashboard.json`.

**Important:** `mcp/dashboard.json` is a DRAFT. The parameter schema was not
validated against the live MCP before Task B2. If `clickstack_save_dashboard`
returns an error, examine the error, adjust the tile/query shape, and retry.
Document any schema corrections in `setup/mcp_tool_schemas.md` for future skills.

After creation, verify:
```
clickstack_get_dashboard  →  confirm "Nginx Overview" exists with 20 tiles
clickstack_query_tile     →  run each tile (empty results are OK before data ingestion)
```

If ClickStack MCP is not connected:
- Output the contents of `mcp/dashboard.json` to the user with instructions:
  "Save this file and use the HyperDX API or UI to create the dashboard manually."

---

## Step 6 — Create alerts

If ClickStack MCP is connected:

First, call `clickstack_get_webhook` and show the user available webhook destinations.
Ask which webhook to use for alert notifications (or `null` to skip notifications).

Then call `clickstack_save_alert` twice using the structures in `mcp/alerts.json`:
1. Error Rate alert (`alert_error_rate`) — fires if 5xx rate > 5% in 5 min
2. P95 Latency alert (`alert_p95_latency`) — fires if P95 > 2000ms in 5 min
   Note to user: "This alert will not fire until extended log format is configured
   (combined format has no request_time field)."

Verify:
```
clickstack_get_alert  →  confirm both alerts exist
```

If ClickStack MCP is not connected:
- Output the contents of `mcp/alerts.json` with instructions for manual creation.

---

## Step 7 — Output ingestion config

Based on the user's answer in Step 2:

**Vector (default):**
- Output the contents of `ingestion/vector.yaml`
- Tell the user to set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`,
  `CLICKHOUSE_PASSWORD`, `NGINX_LOG_PATH`, `NGINX_SERVICE_NAME`
- If extended log format: remind them to uncomment the `request_time` line in the
  VRL transform and add `$request_time` to their nginx `log_format`
- If JSON format: direct them to the commented JSON variant at the bottom of the file

**Fluent Bit:**
- Output `ingestion/fluent-bit.conf`, `ingestion/parsers.conf`, `ingestion/severity.lua`
- Tell the user to update the two path placeholders in fluent-bit.conf:
  `Parsers_File` and `script` (absolute paths required)
- Set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `NGINX_LOG_PATH`, `NGINX_SERVICE_NAME`

**Fluentd:**
- Output `ingestion/fluentd.conf`
- Remind the user this is for legacy environments; Vector is recommended
- Set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `NGINX_LOG_PATH`, `NGINX_SERVICE_NAME`

**OTel Collector (Path A):**
- Output `ingestion/otel-collector.yaml`
- Tell the user to set env vars: `CLICKSTACK_OTLP_ENDPOINT`, `CLICKHOUSE_USER`,
  `CLICKHOUSE_PASSWORD`, `NGINX_LOG_PATH`
- Remind them that Path A writes to `otel_logs`, not `logs.nginx_access`, and
  the dashboard tiles will need to be adjusted accordingly

---

## Step 8 — Provide deployment instructions

Tell the user:

1. Place the ingestion config on the host running nginx (or in a sidecar/DaemonSet).
2. Set the required environment variables.
3. Start the ingestion tool:
   - Vector: `vector --config /path/to/vector.yaml`
   - Fluent Bit: `fluent-bit -c /path/to/fluent-bit.conf --parser /path/to/parsers.conf`
   - Fluentd: `fluentd -c /path/to/fluentd.conf`
   - OTel Collector: `otelcol-contrib --config /path/to/otel-collector.yaml`
4. Wait 60–90 seconds for the first batch to flush.
5. Verify data is flowing:
   ```sql
   SELECT count(), max(Timestamp) FROM logs.nginx_access;
   ```
6. Run the validation queries in `test/validate.sql` via `run_query` to confirm
   all dashboard tiles have data.
7. Open "Nginx Overview" in HyperDX and confirm tiles are populated.
8. If the Step 4 source was registered, open the HyperDX **Search** tab and confirm
   nginx logs appear there too — this is a separate check from #7, since Search and
   the dashboard use different query paths. If Step 4 was deferred, Search will be
   empty; that's expected, not a bug — remind the user it'll populate once they
   complete the registration in Step 4.

---

## Fallback behaviour

### ClickStack MCP not connected
- Steps 4–6 are skipped.
- Output `mcp/dashboard.json` and `mcp/alerts.json` as files with manual creation instructions.
- All other steps proceed normally.

### mcp-clickhouse write access denied
- Steps 3 is skipped.
- Output `schema/custom_table.sql` and `schema/rollup_mvs.sql` as files with instructions:
  "Execute these SQL files in your ClickHouse Cloud console SQL editor."
- Continue with Steps 4–8 as normal.

### Neither MCP connected
- Output all files: `schema/custom_table.sql`, `schema/rollup_mvs.sql`,
  `mcp/dashboard.json`, `mcp/alerts.json`, and the chosen ingestion config.
- Provide a numbered manual checklist covering all steps.
- Remind the user to run the `clickstack-setup` skill after connecting the MCPs.

---

## Quick reference — files in this skill

| File | Purpose |
|------|---------|
| `schema/custom_table.sql` | `logs.nginx_access` table + dead letter table DDL |
| `schema/otel_materialized_cols.sql` | Path A: materialized cols on `otel_logs` |
| `schema/rollup_mvs.sql` | 6 MVs: 2 metadata + 4 analytical |
| `ingestion/vector.yaml` | Vector pipeline (recommended) |
| `ingestion/fluent-bit.conf` | Fluent Bit pipeline |
| `ingestion/parsers.conf` | Fluent Bit nginx combined parser |
| `ingestion/severity.lua` | Fluent Bit Lua enrichment filter |
| `ingestion/fluentd.conf` | Fluentd pipeline (legacy) |
| `ingestion/otel-collector.yaml` | OTel Collector pipeline (Path A) |
| `mcp/dashboard.json` | 20-tile Nginx Overview dashboard (DRAFT) |
| `mcp/alerts.json` | 2 threshold alerts (DRAFT) |
| `test/sample_access.log` | 20 realistic test log lines |
| `test/validate.sql` | One SQL query per dashboard tile |

---
name: clickstack-apache
description: >
  Set up end-to-end Apache HTTP Server access log ingestion into ClickStack
  Cloud. Creates the logs.apache_access table, materialized views, ingestion
  configs (Vector/Fluent Bit/Fluentd/OTel), an "Apache Overview" dashboard, and
  error-rate + latency alerts.
  Trigger phrases: "set up apache logs", "ingest apache access logs",
  "apache clickstack", "apache log ingestion", "parse apache logs into clickhouse",
  "apache observability", "apache dashboard clickstack", "clickstack apache"
---

# clickstack-apache

End-to-end Apache HTTP Server access log ingestion for ClickStack Cloud.

**Status:** schema (`custom_table.sql`, `rollup_mvs.sql`, `otel_materialized_cols.sql`)
and all draft artifacts below (ingestion configs, dashboard, alerts) are authored and
in this directory, but **none of it has been applied to or validated against live
ClickHouse Cloud** — deliberately, per user instruction. Before running this skill for
real, treat every ingestion config and `mcp/*.json` file as needing the same live
validation nginx went through in Phases B/C (see `prompt_plan.md`) — do not assume
they work as-is.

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
- Direct them to run `/clickstack-setup` to connect it.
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
   - Path B: custom `logs.apache_access` table (recommended — better query performance)
   - Path A: OTel-native `otel_logs` table (if already running an OTel pipeline).
     Note: materialized columns for Path A (`schema/otel_materialized_cols.sql`) are
     intentionally identical to clickstack-nginx's — both log types share the same
     generic OTel-semantic-convention column names on the shared table (see
     `spec.md` §6). Running both skills' Path A setup is safe/idempotent.
   - Default: Path B

3. **Apache log format?**
   - Combined (default — `%h %l %u %t "%r" %>s %b "%{Referer}i" "%{User-agent}i"`)
   - Combined + `%D` (adds latency in microseconds — enables P95 tiles/alert)
   - vhost_combined (`%v` prefix — enables `http_host` without a static value)
   - Default: combined

4. **Apache log file path?**
   - Debian/Ubuntu default: `/var/log/apache2/access.log`
   - RHEL/CentOS/Fedora default: `/var/log/httpd/access_log`
   - Ask which distro/path applies — do not assume Debian's path.

5. **Retention period?**
   - Default: 30 days
   - If user specifies a different value, substitute in the TTL line of `custom_table.sql`

6. **ServiceName?**
   - Default: `apache`
   - If the user has multiple apache instances, suggest hostname or vhost name
     (set via `APACHE_SERVICE_NAME` env var in the ingestion config)

---

## Step 3 — Create schema (Path B)

Skip this step if the user chose Path A (direct them to `schema/otel_materialized_cols.sql`
— and mention it's shared with clickstack-nginx's copy, safe to run either/both).

### 3a. Create database
```sql
CREATE DATABASE IF NOT EXISTS logs;
```

### 3b. Create main table
Execute `schema/custom_table.sql` via `run_query`.

If the user specified a non-default retention period, substitute the TTL interval
before executing (same pattern as `custom_table.sql`'s TTL line).

Verify:
```sql
SHOW CREATE TABLE logs.apache_access;
```
Confirm: all typed columns present, `idx_lower_body`/`idx_log_attr_key`/`idx_log_attr_items`/
`idx_trace_id` indexes present, `enable_block_number_column`/`enable_block_offset_column`
settings present (see `common/COMMON.md` §3/§5 — these were gaps found and fixed in
nginx's schema after it was already live; apache's schema has them from the start).

### 3c. Create materialized views
Execute `schema/rollup_mvs.sql` via `run_query`.

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'apache_%'
ORDER BY name;
```
Expected: 12 rows (apache_access + 5 MVs + 6 target tables — see `rollup_mvs.sql`
footer for the full list and expected engines).

---

## Step 4 — Register the ClickStack data source (required for Search)

Identical situation and procedure as `clickstack-nginx/SKILL.md` Step 4 — see that
file for the full explanation of why this matters and the exact steps. Summary:

- The dashboard and alerts (Steps 5–6) work regardless — they query `logs.apache_access`
  directly via `connectionId`, not `sourceId`.
- HyperDX's **Search** tab does not work without a registered source.
- **Currently no working API path — MCP or REST.** Investigated thoroughly (see
  `setup/data_source_registration.md`): no MCP tool exists, and the documented REST path
  (`POST /api/v2/sources`) 404s against this managed ClickStack service today. Likely a bug
  or rollout gap rather than a permanent limitation (revisit later) — for now, don't offer
  the user an automated path here.
- Go straight to the manual UI path: ClickHouse Cloud console → your service → ClickStack/
  HyperDX tab → Team Settings → Sources → Add Source → `logs` database → `apache_access`
  table → key columns (Timestamp, Body, SeverityText, ServiceName).

---

## Step 5 — Create dashboard

If ClickStack MCP is connected:

Call `clickstack_save_dashboard` using the structure in `mcp/dashboard.json`.

**Important:** `mcp/dashboard.json` is a DRAFT, written directly against the
already-corrected schema (unlike nginx's original draft, which needed a live fix —
see `prompt_plan.md` Task C1 addendum #2). It has **not** been executed even once.
Replace every `"<connectionId>"` placeholder with the real connection id from
`clickstack_list_sources` before calling `clickstack_save_dashboard`. If the call
returns an error, examine it, adjust the tile/query shape, and retry — document any
correction needed in `setup/mcp_tool_schemas.md` for future skills.

After creation, verify:
```
clickstack_get_dashboard  →  confirm "Apache Overview" exists with 20 tiles
clickstack_query_tile     →  run each tile (empty results are OK before data ingestion)
```

If ClickStack MCP is not connected:
- Output the contents of `mcp/dashboard.json` with instructions: "Save this file and
  use the HyperDX API or UI to create the dashboard manually."

---

## Step 6 — Create alerts

If ClickStack MCP is connected:

First, call `clickstack_get_webhook` and show the user available webhook destinations.
Ask which webhook to use for alert notifications (or `null` to skip notifications).

Then call `clickstack_save_alert` twice using the structures in `mcp/alerts.json`,
filling in the real `dashboardId`/`tileId` values from Step 5's response (the draft
file has placeholders, not real IDs):
1. Error Rate alert (`alert_error_rate`) — fires if 5xx rate > 5% in 5 min
2. P95 Latency alert (`alert_p95_latency`) — fires if P95 > 2000ms in 5 min
   Note to user: "This alert will not fire until you add %D to your Apache
   LogFormat (combined format has no latency field)."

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
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `APACHE_LOG_PATH`, `APACHE_SERVICE_NAME`, `APACHE_SERVICE_HOST`
- If `%D` format: remind them to uncomment the `request_time_us` line in the VRL
  transform and add `%D` to their Apache `LogFormat` directive
- Mention: no JSON log format variant exists for apache (unlike nginx) — Apache has
  no built-in JSON-escaping LogFormat directive.

**Fluent Bit:**
- Output `ingestion/fluent-bit.conf`, `ingestion/parsers.conf`, `ingestion/severity.lua`
- Tell the user to update the two path placeholders in fluent-bit.conf:
  `Parsers_File` and `script` (absolute paths required)
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `APACHE_LOG_PATH`, `APACHE_SERVICE_NAME`

**Fluentd:**
- Output `ingestion/fluentd.conf`
- Remind the user this is for legacy environments; Vector is recommended
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `APACHE_LOG_PATH`, `APACHE_SERVICE_NAME`

**OTel Collector (Path A):**
- Output `ingestion/otel-collector.yaml`
- Env vars: `CLICKSTACK_OTLP_ENDPOINT`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `APACHE_LOG_PATH`
- Remind them Path A writes to `otel_logs`, not `logs.apache_access` — and that if
  clickstack-nginx's Path A is already set up, the materialized columns are already
  shared (Step 2 note above).

---

## Step 8 — Provide deployment instructions

Tell the user:

1. Place the ingestion config on the host running apache (or in a sidecar/DaemonSet).
2. Set the required environment variables.
3. Start the ingestion tool:
   - Vector: `vector --config /path/to/vector.yaml`
   - Fluent Bit: `fluent-bit -c /path/to/fluent-bit.conf --parser /path/to/parsers.conf`
   - Fluentd: `fluentd -c /path/to/fluentd.conf`
   - OTel Collector: `otelcol-contrib --config /path/to/otel-collector.yaml`
4. Wait 60–90 seconds for the first batch to flush.
5. Verify data is flowing:
   ```sql
   SELECT count(), max(Timestamp) FROM logs.apache_access;
   ```
6. Run the validation queries in `test/validate.sql` via `run_query` to confirm
   all dashboard tiles have data.
7. Open "Apache Overview" in HyperDX and confirm tiles are populated.
8. If the Step 4 source was registered, open the HyperDX Search tab and confirm
   apache logs appear there too. If deferred, that's expected to be empty — not a bug.

---

## Fallback behaviour

### ClickStack MCP not connected
- Steps 5–6 are skipped.
- Output `mcp/dashboard.json` and `mcp/alerts.json` as files with manual creation instructions.
- All other steps proceed normally.

### mcp-clickhouse write access denied
- Step 3 is skipped.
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

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `schema/custom_table.sql` | `logs.apache_access` table DDL | No |
| `schema/otel_materialized_cols.sql` | Path A: materialized cols on `otel_logs` (shared with nginx) | No |
| `schema/rollup_mvs.sql` | 6 MVs: 2 metadata + 4 analytical | No |
| `ingestion/vector.yaml` | Vector pipeline (recommended) | No |
| `ingestion/fluent-bit.conf` | Fluent Bit pipeline | No |
| `ingestion/parsers.conf` | Fluent Bit apache combined parser | No |
| `ingestion/severity.lua` | Fluent Bit Lua enrichment filter | No |
| `ingestion/fluentd.conf` | Fluentd pipeline (legacy) | No |
| `ingestion/otel-collector.yaml` | OTel Collector pipeline (Path A) | No |
| `mcp/dashboard.json` | 20-tile Apache Overview dashboard (DRAFT) | No |
| `mcp/alerts.json` | 2 threshold alerts (DRAFT) | No |
| `test/sample_access.log` | 20 realistic test log lines | No (static data, no verification needed) |
| `test/validate.sql` | One SQL query per dashboard tile | No |

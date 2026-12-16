---
name: clickstack-nginx
description: >
  Set up end-to-end Nginx access log ingestion into ClickStack Cloud. Creates
  logs.nginx_access on ClickStack's canonical otel_logs schema plus typed
  MATERIALIZED columns, rollup MVs, an ingestion config (Vector, Fluent Bit,
  Fluentd or OTel Collector — all live-validated, all writing the same table),
  a Nginx Overview dashboard, and error-rate alerts.
  Trigger phrases: "set up nginx logs", "ingest nginx access logs",
  "nginx clickstack", "nginx log ingestion", "parse nginx logs into clickhouse",
  "nginx observability", "nginx dashboard clickstack", "clickstack nginx"
---

# clickstack-nginx

End-to-end Nginx access log ingestion for ClickStack Cloud.

**One table, four agents.** `logs.nginx_access` uses ClickStack's canonical `otel_logs`
schema (`common/schema/otel_logs_base.sql`, from the ClickStack schema docs). Every agent
— Vector, Fluent Bit, Fluentd, OTel Collector — emits the parsed fields into `LogAttributes`
under OTel semantic-convention keys; ClickHouse derives typed columns (`status UInt16`,
`request_uri`, `remote_addr`, …) from those keys as MATERIALIZED columns. The agent choice
changes nothing downstream: same table, MVs, dashboard, alerts and source. Live parity test
2026-12-15: all four agents produced identical rows, column for column.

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

1. **Ingestion agent?**
   - Vector (recommended — native ClickHouse sink, disk buffer, VRL parsing)
   - OTel Collector (`otelcol-contrib`) — when the user standardizes on OTel as the agent
   - Fluent Bit (K8s DaemonSet deployments)
   - Fluentd (legacy environments only)
   - Default: Vector

   **Do not offer** OTLP into the shared, managed `default.otel_logs` table. Every log type
   would land in one table (see `spec.md` §2). The OTel Collector option here writes
   `logs.nginx_access` directly via the `clickhouse` exporter.

2. **Nginx log format?**
   - Combined (default nginx format — `$remote_addr - $remote_user [$time_local] ...`)
   - With timing (`$request_time`, `$upstream_response_time`) — enables the latency tile
     and alert. Easiest with Vector + nginx JSON `log_format` (Sub-case A at the bottom of
     `vector.yaml`); the other agents have a commented capture to enable.
   - JSON (`log_format json_access`) — Vector only (commented variant in `vector.yaml`)
   - Default: combined

3. **Nginx log file path?**
   - Default: `/var/log/nginx/access.log`

4. **Retention period?**
   - Default: 30 days
   - Substitute in the TTL line of `common/schema/otel_logs_base.sql` before running it

5. **ServiceName?**
   - Default: `nginx`, set via `NGINX_SERVICE_NAME` (every agent reads it)
   - If the user has multiple nginx instances, suggest the hostname or virtual host name

---

## Step 3 — Create schema

Run these in order via `run_query` (split each file on `;`):

1. `CREATE DATABASE IF NOT EXISTS logs;`
2. `common/schema/otel_logs_base.sql` with `__TABLE__` replaced by `nginx_access` (and the
   TTL substituted if the user chose a non-default retention). **Do not change its columns**:
   the OTel `clickhouse` exporter inserts this exact column set, and HyperDX expects it.
3. `schema/custom_table.sql` — typed MATERIALIZED columns + their indexes. Its header lists
   the `LogAttributes` keys every agent emits.
4. `schema/rollup_mvs.sql` — kv/key rollups for HyperDX field discovery + 4 analytical MVs.

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'nginx_%'
ORDER BY name;
```
Expected: 15 rows (`nginx_access` + 7 MVs + 7 target tables — see the rollup_mvs.sql footer).

Never insert into the MATERIALIZED columns. ClickHouse rejects that in an explicit column
list; with `input_format_skip_unknown_fields=1` (what every agent here uses) it ignores the
value and recomputes it from `LogAttributes`.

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

1. Call `clickstack_list_sources`. Take the `connectionId` and look for a source whose `table`
   is `logs.nginx_access` (match on table, not name).
2. Call `clickstack_save_source`. Omit `id` to create; pass the existing source's `id` to fix
   its mappings. An update is a **full replace**, so always send every field below:

   | Field | Value |
   |---|---|
   | `kind` / `name` / `databaseName` / `tableName` | `log` / `nginx_access` / `logs` / `nginx_access` |
   | `timestampValueExpression`, `displayedTimestampValueExpression` | `Timestamp` |
   | `defaultTableSelectExpression` | `Timestamp, ServiceName, SeverityText, Body` |
   | `bodyExpression`, `implicitColumnExpression` | `Body` |
   | `severityTextExpression` / `severityNumberExpression` | `SeverityText` / `SeverityNumber` |
   | `serviceNameExpression` | `ServiceName` |
   | `traceIdExpression` / `spanIdExpression` | `TraceId` / `SpanId` |
   | `eventAttributesExpression` / `resourceAttributesExpression` | `LogAttributes` / `ResourceAttributes` |
   | `eventNameExpression` | `EventName` |
   | `metadataMaterializedViews` | `{"kvRollupTable": "nginx_access_kv_rollup_15m", "granularity": "15 minute"}` |

`implicitColumnExpression` matters most. Without it every bare-text search (a term with no
   field name) fails with "Can not search bare text without an implicit column set". `Body`
   carries a `lower(Body)` text index, so it's the right column.
3. Re-call `clickstack_list_sources` and confirm `keyColumns` shows `body`, `severityText` and
   `serviceName`. Once rows are flowing, `clickstack_search` with a bare term must return rows.

**Fallback if `clickstack_save_source` errors** (quote the exact error in the final report):
have the user register it in the UI. ClickHouse Cloud console → your service → ClickStack/HyperDX tab → Team Settings → Sources → Add Source → `logs` database →
`nginx_access` table → Timestamp `Timestamp`, Body `Body`, default search
(implicit) column `Body`, Severity Text `SeverityText`, Service Name `ServiceName`. Then confirm
with `clickstack_list_sources`.

If the user wants to defer this entirely (e.g. running unattended), proceed to Step 5 —
nothing downstream depends on it — but flag clearly in the final report that Search will
be empty until this step is completed.

---

## Step 5 — Create dashboard

If ClickStack MCP is connected, call `clickstack_save_dashboard` with `mcp/dashboard.json`
("Nginx Overview", 20 tiles). The tiles query the typed columns, so they work the same for
every agent.

If `clickstack_save_dashboard` returns an error, examine the error, adjust the tile/query
shape, and retry. Document any schema corrections in `setup/mcp_tool_schemas.md` for future
skills.

After creation, verify:
```
clickstack_get_dashboard  →  confirm the dashboard exists with the expected tile count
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

Then call `clickstack_save_alert` twice with `mcp/alerts.json`. Its `tileId`/`dashboardId`
values point at the dashboard from Step 5 — if you re-created the dashboard rather than
reusing the recorded ID, substitute the new IDs.

1. High 5xx Error Rate — fires if 5xx rate > 5% in 5 min
2. High P95 Latency — fires if P95 > 2000ms in 5 min
   Note to user: "This alert will not fire until the log format includes $request_time
   (combined format has no timing field)."

The file also carries a third, **non-implementable** parse-failure entry (`alert_dead_letter`).
Do not attempt to create it via `clickstack_save_alert` — the dead letter is a local file, not
a table, so no tile can be built over it. Surface the Prometheus rule in the file to the user
instead.

Verify:
```
clickstack_get_alert  →  confirm both alerts exist for the chosen path
```

If ClickStack MCP is not connected:
- Output the contents of `mcp/alerts.json` with instructions for manual creation.

---

## Step 7 — Output ingestion config

Based on the agent chosen in Step 2. All four write `logs.nginx_access` with the same
`LogAttributes` keys; never edit a key name in one agent without the others and
`schema/custom_table.sql`.

**Vector (default):**
- Output the contents of `ingestion/vector.yaml`
- Fill the CUSTOMIZE `include:` path with the user's log path, then tell them to build
  the secrets file (`python3 common/scripts/write_vector_secrets.py`, install at
  `/etc/vector/clickstack-secrets.json`, mode 600). Vector >= 0.57 does not expand
  `${VAR}`: never put credentials in the config or tell them to `export` them.
- Optional env vars (read at runtime by VRL): `NGINX_SERVICE_NAME`, `NGINX_SERVICE_HOST`
- If timing or JSON format: direct them to the commented JSON variants at the bottom of the
  file (Sub-case A emits `http.server.request.duration`)

**Fluent Bit:**
- Output `ingestion/fluent-bit.conf`, `ingestion/parsers.conf`, `ingestion/severity.lua`
- Tell the user to update the two path placeholders in fluent-bit.conf:
  `Parsers_File` and `script` (absolute paths required), and fill the CUSTOMIZE `Path`
  (Fluent Bit `${VAR}` has no default syntax, so the log path is a literal)
- Set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`; optional
  `NGINX_SERVICE_NAME`, `NGINX_SERVICE_HOST`

**Fluentd:**
- Output `ingestion/fluentd.conf`
- Remind the user this is for legacy environments; Vector is recommended
- Set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `NGINX_LOG_PATH`, `NGINX_SERVICE_NAME`

**OTel Collector:**
- Output `ingestion/otel-gateway.yaml`
- Tell the user to set env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`,
  `CLICKHOUSE_PASSWORD`, `NGINX_LOG_PATH`; optional `NGINX_SERVICE_NAME`, `NGINX_SERVICE_HOST`
- Requires `otelcol-contrib` (the core distro has neither the `clickhouse` exporter nor the
  `file_log` receiver). Validated against **0.167.0** (2026-12-15).
- The exporter writes over **HTTPS on port 8443**; the native protocol is not needed.
- `create_schema: false` is deliberate — the table from Step 3 must already exist, or the
  exporter fails at startup.
- The commented-out `geoip` processor enables country data with a MaxMind DB
  (`GEOIP_DB_PATH`); it needs the two key renames documented inline.

---

## Step 8 — Provide deployment instructions

Tell the user:

1. Place the ingestion config on the host running nginx (or in a sidecar/DaemonSet).
2. Set the required environment variables.
3. Start the ingestion tool:
   - Vector: `vector --config /path/to/vector.yaml`
   - Fluent Bit: `fluent-bit -c /path/to/fluent-bit.conf --parser /path/to/parsers.conf`
   - Fluentd: `fluentd -c /path/to/fluentd.conf`
   - OTel Collector: `otelcol-contrib --config /path/to/otel-gateway.yaml`
4. Wait 60–90 seconds for the first batch to flush.
5. Verify data is flowing:
   ```sql
   SELECT count(), max(Timestamp), countIf(status = 0) AS unparsed_status
   FROM logs.nginx_access;
   ```
   `unparsed_status` must be 0 — a non-zero value means an agent is not emitting
   `http.response.status_code` into `LogAttributes`.
6. Run the validation queries in `test/validate.sql` via `run_query` to confirm
   all dashboard tiles have data.
7. Open "Nginx Overview" in HyperDX and confirm tiles are populated.
8. If the Step 4 source was registered, open the HyperDX **Search** tab and confirm
   nginx logs appear there too — this is a separate check from #7, since Search and
   the dashboard use different query paths. If Step 4 was deferred, Search will be
   empty; that's expected, not a bug — remind the user it'll populate once they
   complete the registration in Step 4.

## Step 9 — Pattern discovery (first look at the data)

Once rows are flowing and the Step 4 source is registered, give the user a first look at what
is in the table, using the ClickStack MCP builder tools (not `clickstack_sql`):

1. Get the source id: `clickstack_list_sources` → the `nginx_access` source.
2. `clickstack_event_patterns` on that source: `topN: 5`, `startTime` = now − 1h, `endTime` = now.
   Use `where: "status >= 400"`, `whereLanguage: "sql"`. An access-log line differs
   mainly by IP, path and user agent, so unfiltered patterns come back grouped by browser family,
   and mining `request_uri` gives one cluster per ID-bearing path. Filtered to errors, the
   patterns separate scanners (e.g. `GET <*> 404 ... "python-requests/..."` probing `/.env`,
   `/.git/config`) from real client errors (live-checked 2026-12-15 on a loggen run).
3. Only if the table holds more than 24h of data (`SELECT min(Timestamp) FROM logs.nginx_access` is
   older than now − 24h), also run `clickstack_emerging_signals` with the last hour as the current
   window (`currentStartTime` = now − 1h, `currentEndTime` = now) and the 24h before it as the
   baseline (`baselineStartTime` = now − 25h, `baselineEndTime` = now − 1h). With less history the
   baseline is mostly empty, so every pattern looks "new"; skip the call.
   Pass the same `where` filter as step 2. On access logs this finds new request or client
   shapes (a new scanner, user agent or method), **not** error-rate changes. See the limit below.
4. Report the 5 patterns (template, estimated count, share) and any emerging or disappeared
   patterns. Empty emerging/disappeared lists are a valid answer ("nothing new"). To show the raw
   rows behind a pattern, call `clickstack_search` with the same source and time range,
   `where` = the pattern's `whereSnippet`, `whereLanguage: "sql"`.

**Limit (live-tested 2026-12-15):** in an access-log line the status code is one token among
many varying ones (IP, path, user agent), so a 5xx spike does not form its own pattern. On a loggen
run with 378 planted 5xx (30% of three endpoints for 20 min), `clickstack_emerging_signals` as
above returned no emerging pattern. Truncating with `maxBodyChars` (90 / 100 / 120) flagged the
spike only at some cut lengths, so don't rely on it. For "are errors up?", count on the typed
column: `clickstack_timeseries` with `where: "status >= 500"`, or the Step 6 alerts.

Counts are estimates from a sample; use `clickstack_table` when the user needs exact numbers.

---

## Fallback behaviour

### ClickStack MCP not connected
- Steps 4–6 are skipped.
- Output `mcp/dashboard.json` + `mcp/alerts.json` with manual creation instructions.
- All other steps proceed normally.

### mcp-clickhouse write access denied
- Step 3 is skipped.
- Output the schema files with instructions: "Execute these SQL files in your ClickHouse
  Cloud console SQL editor, in this order": `common/schema/otel_logs_base.sql` (with
  `__TABLE__` → `nginx_access`), `schema/custom_table.sql`, `schema/rollup_mvs.sql`.
- Continue with Steps 4–8 as normal. The table must exist **before** any agent starts.

### Neither MCP connected
- Output all files: schema DDL, MV DDL, dashboard, alerts, and the chosen ingestion config.
- Provide a numbered manual checklist covering all steps.
- Remind the user to run the `clickstack-setup` skill after connecting the MCPs.

---

## Quick reference — files in this skill

| File | Purpose |
|------|---------|
| `common/schema/otel_logs_base.sql` | Canonical ClickStack `otel_logs` DDL (`__TABLE__` → `nginx_access`) |
| `schema/custom_table.sql` | Typed MATERIALIZED columns + indexes; documents the `LogAttributes` keys |
| `schema/rollup_mvs.sql` | 7 MVs: 2 metadata (kv/key rollup) + 4 analytical + `_ip_hourly` (IP hunting) |
| `ingestion/vector.yaml` | Vector pipeline (recommended) |
| `ingestion/otel-gateway.yaml` | OTel Collector → `clickhouse` exporter |
| `ingestion/fluent-bit.conf` | Fluent Bit pipeline |
| `ingestion/parsers.conf` | Fluent Bit nginx combined parser |
| `ingestion/severity.lua` | Fluent Bit Lua filter: builds `LogAttributes`, severity |
| `ingestion/fluentd.conf` | Fluentd pipeline (legacy) |
| `mcp/dashboard.json` | 20-tile "Nginx Overview" dashboard |
| `mcp/alerts.json` | 2 threshold alerts (5xx rate, P95 latency) |
| `test/sample_access.log` | 20 realistic test log lines |
| `test/validate.sql` | One SQL query per dashboard tile |

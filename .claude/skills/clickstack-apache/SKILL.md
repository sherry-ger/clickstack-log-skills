---
name: clickstack-apache
description: >
  Set up end-to-end Apache HTTP Server access log ingestion into ClickStack
  Cloud. Creates logs.apache_access on ClickStack's canonical otel_logs schema
  plus typed MATERIALIZED columns, rollup MVs, an ingestion config
  (Vector/Fluent Bit/Fluentd), an "Apache Overview" dashboard, and error-rate +
  latency alerts.
  Trigger phrases: "set up apache logs", "ingest apache access logs",
  "apache clickstack", "apache log ingestion", "parse apache logs into clickhouse",
  "apache observability", "apache dashboard clickstack", "clickstack apache"
---

# clickstack-apache

End-to-end Apache HTTP Server access log ingestion for ClickStack Cloud.

**Model:** same as `clickstack-nginx`. `logs.apache_access` uses ClickStack's canonical
`otel_logs` schema (`common/schema/otel_logs_base.sql`). Every agent emits the parsed fields
into `LogAttributes` under OTel semantic-convention keys, and ClickHouse derives the typed
columns (`status`, `request_uri`, `request_time_us`, …) from those keys as MATERIALIZED
columns. `schema/custom_table.sql` lists the key set.

**Status (2026-12-15, K3): live-validated.** Vector, Fluent Bit and Fluentd produced
identical rows, column for column. All 20 dashboard tiles run (Top Countries is empty without
GeoIP), Search works, and the IP-hunting rollup and queries return the right rows. The dashboard (`6a4ec7216d6d0c3f88309b7e`) and alerts exist and read the typed
columns, whose names did not change.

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
   - Default: Vector

   **Do not offer** OTLP into the shared, managed `default.otel_logs` table: every log type
   would land in one table (`spec.md` §2). There is no OTel Collector config for apache yet.
   If the user needs one, adapt `clickstack-nginx/ingestion/otel-gateway.yaml` (same regex
   and key set, with `logs_table_name: apache_access`).

2. **Apache log format?**
   - Combined (default — `%h %l %u %t "%r" %>s %b "%{Referer}i" "%{User-agent}i"`)
   - Combined + `%D` (adds latency in microseconds — enables P95 tiles/alert)
   - vhost_combined (`%v` prefix — enables `http_host` without a static value)
   - Default: combined

3. **Apache log file path?**
   - Debian/Ubuntu default: `/var/log/apache2/access.log`
   - RHEL/CentOS/Fedora default: `/var/log/httpd/access_log`
   - Ask which distro/path applies — do not assume Debian's path.

4. **Retention period?**
   - Default: 30 days
   - Substitute in the TTL line of `common/schema/otel_logs_base.sql` before running it

5. **ServiceName?**
   - Default: `apache`
   - If the user has multiple apache instances, suggest hostname or vhost name
     (set via `APACHE_SERVICE_NAME` env var in the ingestion config)

---

## Step 3 — Create schema

Run these in order via `run_query` (split each file on `;`):

1. `CREATE DATABASE IF NOT EXISTS logs;`
2. `common/schema/otel_logs_base.sql` with `__TABLE__` → `apache_access` (TTL substituted if
   needed). Do not change its columns.
3. `schema/custom_table.sql` — typed MATERIALIZED columns + indexes.
4. `schema/rollup_mvs.sql`.

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'apache_%'
ORDER BY name;
```
Expected: 15 rows (`apache_access` + 7 MVs + 7 target tables).

Never insert into the MATERIALIZED columns. With `input_format_skip_unknown_fields=1`, which
every agent here uses, ClickHouse ignores such a value and recomputes it.

---

## Step 4 — Register the ClickStack data source (required for Search)

Same procedure as `clickstack-nginx/SKILL.md` Step 4: register with `clickstack_save_source`,
UI fallback only if it errors. The dashboard and alerts work without it; Search and bare-text
queries don't. Use the same field table with `name`/`tableName: apache_access` and
`metadataMaterializedViews: {"kvRollupTable": "apache_access_kv_rollup_15m", "granularity":
"15 minute"}`. Every other field is identical.

---

## Step 5 — Create dashboard

If ClickStack MCP is connected:

Call `clickstack_save_dashboard` using the structure in `mcp/dashboard.json`.

The tiles query the typed columns, so they work the same for every agent. Replace every
`"<connectionId>"` placeholder with the real connection id from `clickstack_list_sources`
before calling `clickstack_save_dashboard`.

After creation, verify:
```
clickstack_get_dashboard  →  confirm "Apache Overview" exists with the expected tile count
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

Then call `clickstack_save_alert` twice with `mcp/alerts.json`. Its `tileId`/`dashboardId`
values point at the dashboard from Step 5 — if you re-created the dashboard rather than
reusing the recorded ID, substitute the new IDs.

1. High 5xx Error Rate — fires if 5xx rate > 5% in 5 min
2. High P95 Latency — fires if P95 > 2000ms in 5 min
   Note to user: "This alert will not fire until you add %D to your Apache
   LogFormat (combined format has no latency field)."

The file also carries a third, **non-implementable** parse-failure entry (`alert_dead_letter`).
Do not attempt to create it via `clickstack_save_alert`. The dead letter is a local file, not a
table. Surface the Prometheus rule in the file to the user instead.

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
- Fill the CUSTOMIZE `include:` path with the user's log path (Q answers), then
  tell them to build the secrets file (`python3 common/scripts/write_vector_secrets.py`,
  install at `/etc/vector/clickstack-secrets.json`, mode 600). Vector >= 0.57 does not
  expand `${VAR}`, so never put credentials in the config or tell them to `export` them.
- Optional env vars (read at runtime by VRL): `APACHE_SERVICE_NAME`, `APACHE_SERVICE_HOST`
- If `%D` format: remind them to uncomment the `http.server.request.duration` lines in
  the VRL transform (they convert µs → seconds) and add `%D` to their Apache `LogFormat`
- Mention: no JSON log format variant exists for apache (unlike nginx) — Apache has
  no built-in JSON-escaping LogFormat directive.

**Fluent Bit:**
- Output `ingestion/fluent-bit.conf`, `ingestion/parsers.conf`, `ingestion/severity.lua`
- Tell the user to update the two path placeholders in fluent-bit.conf:
  `Parsers_File` and `script` (absolute paths required), and fill the CUSTOMIZE `Path`
  (Fluent Bit `${VAR}` has no default syntax, so the log path is a literal)
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`; optional
  `APACHE_SERVICE_NAME`, `APACHE_SERVICE_HOST`

**Fluentd:**
- Output `ingestion/fluentd.conf`
- Remind the user this is for legacy environments; Vector is recommended
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `APACHE_LOG_PATH`, `APACHE_SERVICE_NAME`

All three write the same `LogAttributes` keys. Never rename a key in one agent without
changing the others and `schema/custom_table.sql`.

---

## Step 8 — Provide deployment instructions

Tell the user:

1. Place the ingestion config on the host running apache (or in a sidecar/DaemonSet).
2. Set the required environment variables.
3. Start the ingestion tool:
   - Vector: `vector --config /path/to/vector.yaml`
   - Fluent Bit: `fluent-bit -c /path/to/fluent-bit.conf --parser /path/to/parsers.conf`
   - Fluentd: `fluentd -c /path/to/fluentd.conf`
4. Wait 60–90 seconds for the first batch to flush.
5. Verify data is flowing:
   ```sql
   SELECT count(), max(Timestamp), countIf(status = 0) AS unparsed_status
   FROM logs.apache_access;   -- unparsed_status must be 0
   ```
6. Run the validation queries in `test/validate.sql` via `run_query` to confirm
   all dashboard tiles have data.
7. Open "Apache Overview" in HyperDX and confirm tiles are populated.
8. If the Step 4 source was registered, open the HyperDX Search tab and confirm
   apache logs appear there too. If deferred, that's expected to be empty — not a bug.

## Step 9 — Pattern discovery (first look at the data)

Once rows are flowing and the Step 4 source is registered, give the user a first look at what
is in the table, using the ClickStack MCP builder tools (not `clickstack_sql`):

1. Get the source id: `clickstack_list_sources` → the `apache_access` source.
2. `clickstack_event_patterns` on that source: `topN: 5`, `startTime` = now − 1h, `endTime` = now.
   Use `where: "status >= 400"`, `whereLanguage: "sql"`. An access-log line differs
   mainly by IP, path and user agent, so unfiltered patterns come back grouped by browser family,
   and mining `request_uri` gives one cluster per ID-bearing path. Filtered to errors, the
   patterns separate scanners (e.g. `GET <*> 404 ... "python-requests/..."` probing `/.env`,
   `/.git/config`) from real client errors (live-checked 2026-12-15 on a loggen run).
3. Only if the table holds more than 24h of data (`SELECT min(Timestamp) FROM logs.apache_access` is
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
- Steps 5–6 are skipped.
- Output `mcp/dashboard.json` and `mcp/alerts.json` as files with manual creation instructions.
- All other steps proceed normally.

### mcp-clickhouse write access denied
- Step 3 is skipped.
- Output the schema files with instructions: "Execute these in your ClickHouse Cloud
  console SQL editor, in this order": `common/schema/otel_logs_base.sql` (`__TABLE__` →
  `apache_access`), `schema/custom_table.sql`, `schema/rollup_mvs.sql`.
- Continue with Steps 4–8 as normal.

### Neither MCP connected
- Output all files: `common/schema/otel_logs_base.sql`, `schema/custom_table.sql`, `schema/rollup_mvs.sql`,
  `mcp/dashboard.json`, `mcp/alerts.json`, and the chosen ingestion config.
- Provide a numbered manual checklist covering all steps.
- Remind the user to run the `clickstack-setup` skill after connecting the MCPs.

---

## Quick reference — files in this skill

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `common/schema/otel_logs_base.sql` | Canonical ClickStack `otel_logs` DDL (`__TABLE__` → `apache_access`) | Yes (K3 apply) |
| `schema/custom_table.sql` | Typed MATERIALIZED columns + indexes; documents the `LogAttributes` keys | Yes (K3 apply) |
| `schema/rollup_mvs.sql` | 7 MVs: 2 metadata + 4 analytical + `_ip_hourly` (IP hunting) | Yes (K3 apply) |
| `ingestion/vector.yaml` | Vector pipeline (recommended) | Yes (K3, 2026-12-15) |
| `ingestion/fluent-bit.conf` | Fluent Bit pipeline | Yes (K3, 2026-12-15) |
| `ingestion/parsers.conf` | Fluent Bit apache combined parser | Yes (K3, 2026-12-15) |
| `ingestion/severity.lua` | Fluent Bit Lua filter: builds `LogAttributes`, severity | Yes (K3, 2026-12-15) |
| `ingestion/fluentd.conf` | Fluentd pipeline (legacy) | Yes (K3, 2026-12-15) |
| `mcp/dashboard.json` | 20-tile Apache Overview dashboard | Yes (created) |
| `mcp/alerts.json` | 2 threshold alerts | Yes (created) |
| `test/sample_access.log` | 20 realistic test log lines | n/a |
| `test/validate.sql` | One SQL query per dashboard tile | No |

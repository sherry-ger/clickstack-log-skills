---
name: clickstack-syslog
description: >
  Set up end-to-end syslog ingestion into ClickStack Cloud, covering both
  wire-protocol syslog (RFC 3164/5424 over UDP/TCP) and the SSH Auth
  sub-variant (tailing /var/log/auth.log or /var/log/secure directly). Creates
  the logs.syslog table, materialized views, ingestion configs (Vector/Fluent
  Bit/Fluentd/OTel), a "Syslog Overview" dashboard (with an SSH Auth section
  when relevant), and error-rate + brute-force alerts.
  Trigger phrases: "set up syslog", "ingest syslog", "syslog clickstack",
  "syslog log ingestion", "ssh auth logs", "ssh brute force detection",
  "auth.log clickstack", "parse syslog into clickhouse", "clickstack syslog"
---

# clickstack-syslog

End-to-end syslog ingestion for ClickStack Cloud, with an SSH Auth sub-variant.

**Status:** schema (`custom_table.sql`, `rollup_mvs.sql`, `otel_materialized_cols.sql`)
and all draft artifacts below (ingestion configs, dashboard, alerts) are authored and
in this directory, but **none of it has been applied to or validated against live
ClickHouse Cloud** — same starting point nginx and apache went through in their
Phase A. Before running this skill for real, treat every ingestion config and
`mcp/*.json` file as needing live validation — do not assume they work as-is.

Read `common/COMMON.md` at the start for schema conventions, severity mappings,
and codec/index rules that apply across all skills.

---

## Step 0 — Determine which variant the user needs

Ask (or infer from their phrasing) which of these applies — they share one schema
(`logs.syslog`) but have different ingestion paths and different dashboard scope:

- **Generic wire-protocol syslog** — a network listener (rsyslog/syslog-ng forwarding
  RFC 3164/5424 over UDP/TCP). Default assumption if unspecified.
- **SSH Auth** — tailing `/var/log/auth.log` (Debian/Ubuntu) or `/var/log/secure`
  (RHEL/CentOS) directly on an SSH server. Triggered by mentions of SSH, auth.log,
  brute force, or login security.
- **Both** — deploy the generic listener on log-aggregation infrastructure AND the
  SSH Auth tail on SSH-exposed hosts. Same table, both dashboard sections active.

This choice affects Steps 2, 7, and 8 below, not the schema (Step 3 is identical
either way).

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
   - Vector (recommended — native `syslog` source for wire-protocol, `file` source
     for SSH Auth, disk buffer, VRL parsing)
   - Fluent Bit (K8s DaemonSet deployments — wire-protocol only; adapt the SSH Auth
     regex from `vector-ssh-auth.yaml` into a `tail` input if Fluent Bit is required
     for that sub-variant)
   - Fluentd (legacy environments only — wire-protocol, RFC 3164 only)
   - OTel Collector (Path A — if trace correlation needed; wire-protocol only)
   - Default: Vector

2. **Schema path?**
   - Path B: custom `logs.syslog` table (recommended)
   - Path A: OTel-native `otel_logs` table. Note: syslog's materialized column
     names (`schema/otel_materialized_cols.sql`) are NOT shared with nginx/apache
     (different domain — HTTP vs syslog) but do follow the same unprefixed-name
     principle for future syslog-family skills (journald, auditd) to reuse.
   - Default: Path B

3. **RFC version (wire-protocol only)?**
   - RFC 3164 (BSD, older, most common default — rsyslog/syslog-ng out of the box)
   - RFC 5424 (newer, structured data support)
   - Default: RFC 3164. Fluent Bit and Fluentd configs default to 3164 and require
     switching a parser directive for 5424 — mention this if the user picks 5424.

4. **Log source path/address?**
   - Wire-protocol: listen address (default `0.0.0.0:6514` TCP)
   - SSH Auth: `/var/log/auth.log` (Debian/Ubuntu) or `/var/log/secure` (RHEL/CentOS/
     Fedora) — ask which distro applies, do not assume Debian's path

5. **Retention period?**
   - Default: 30 days
   - If SSH Auth is in scope, mention that security-relevant logs often warrant
     longer retention — ask if they want to override the TTL for compliance reasons.

6. **ServiceName?**
   - Wire-protocol default: `syslog`
   - SSH Auth default: `ssh-auth`
   - If multiple hosts/instances, suggest a per-host value

---

## Step 3 — Create schema (Path B)

Identical regardless of variant chosen in Step 0 — one table serves both.

Skip this step if the user chose Path A (direct them to `schema/otel_materialized_cols.sql`).

### 3a. Create database
```sql
CREATE DATABASE IF NOT EXISTS logs;
```

### 3b. Create main table
Execute `schema/custom_table.sql` via `run_query`.

If the user specified a non-default retention period, substitute the TTL interval
before executing.

Verify:
```sql
SHOW CREATE TABLE logs.syslog;
```
Confirm: all typed columns present (`facility`, `facility_code`, `priority`,
`severity_code`, `hostname`, `appname`, `procid`, `msgid`, `structured_data`,
`message`), `idx_lower_body`/`idx_log_attr_key`/`idx_log_attr_items`/`idx_message`
indexes present, `enable_block_number_column`/`enable_block_offset_column` settings
present.

### 3c. Create materialized views
Execute `schema/rollup_mvs.sql` via `run_query`.

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'syslog%'
ORDER BY name;
```
Expected: 13 rows (`syslog` + 6 target tables + 6 MVs — see `rollup_mvs.sql`
footer for the full list and expected engines). Note `syslog_top_senders_per_hour`
buckets by `toStartOfMinute` despite its name — see the bug-fix comment in
`rollup_mvs.sql` (same live-discovered bug as nginx/apache's equivalent MV,
fixed proactively here before this skill's first deployment).

---

## Step 4 — Register the ClickStack data source (required for Search)

Same situation as clickstack-nginx/apache — see either skill's README for the full
explanation. Summary:

- The dashboard and alerts (Steps 5–6) work regardless — they query `logs.syslog`
  directly via `connectionId`, not `sourceId`.
- HyperDX's **Search** tab does not work without a registered source.
- **No working automated path today** — no MCP tool, and the documented REST path
  (`POST /api/v2/sources`) 404s against this managed ClickStack service. Likely a
  bug or rollout gap (see `setup/data_source_registration.md`) — the manual UI path
  itself is confirmed fully functional (verified end-to-end for nginx/apache:
  `clickstack_search` and `clickstack_describe_source` both work correctly once a
  source is registered via the UI).
- Manual path: ClickHouse Cloud console → your service → ClickStack/HyperDX tab →
  Team Settings → Sources → Add Source → `logs` database → `syslog` table → key
  columns: Timestamp → `Timestamp`, Body → `Body`, Severity Text → `SeverityText`,
  **Service Name → `appname`** (NOT `ServiceName`, unlike nginx/apache — `ServiceName`
  here is just a static ingestion-pipeline label (`"syslog"`/`"ssh-auth"`), while
  `appname` is what actually identifies the emitting program (`sshd`, `cron`,
  `kernel`, ...). Same rule as nginx/apache — Service Name maps to whatever answers
  "what produced this" — just a different column, since syslog's schema splits
  hostname/appname/ServiceName three ways. See README.md's "Data source
  registration" section for the full reasoning, including the related
  `SeverityText` caveat for the SSH Auth sub-variant.

---

## Step 5 — Create dashboard

If ClickStack MCP is connected:

Call `clickstack_save_dashboard` using the structure in `mcp/dashboard.json`
("Syslog Overview", 16 tiles — 11 general + 5 SSH Auth). Replace every
`"<connectionId>"` placeholder with the real connection id from
`clickstack_list_sources` before calling.

If the user only wants the generic wire-protocol variant (Step 0), you may still
create all 16 tiles — the SSH Auth tiles (`appname = 'sshd'` filter) will simply
show empty for non-SSH deployments, which is documented as expected in
`mcp/dashboard.json`'s `_hyperdx_limitations`. Don't omit them by default; only
drop them if the user explicitly asks for a leaner dashboard.

After creation, verify:
```
clickstack_get_dashboard  →  confirm "Syslog Overview" exists with 16 tiles
clickstack_query_tile     →  run each tile (empty results are OK before data ingestion)
```

If ClickStack MCP is not connected:
- Output the contents of `mcp/dashboard.json` with instructions for manual creation.

---

## Step 6 — Create alerts

If ClickStack MCP is connected:

First, call `clickstack_get_webhook` and show the user available webhook destinations.

Then call `clickstack_save_alert` twice using the structures in `mcp/alerts.json`,
filling in the real `dashboardId`/`tileId` values from Step 5's response:
1. Error Rate alert (`alert_error_rate`) — fires if severity_code<=3 rate > 5% in 5 min
2. SSH Brute-Force alert (`alert_ssh_brute_force`) — fires if failed SSH logins > 50
   (aggregate across all hosts, not per-host — see `mcp/alerts.json`'s `_description`
   for why) in 5 min. Skip this alert if the user only wants the generic wire-protocol
   variant with no SSH Auth component.

Verify:
```
clickstack_get_alert  →  confirm both alerts exist (or just the error-rate one)
```

If ClickStack MCP is not connected:
- Output the contents of `mcp/alerts.json` with instructions for manual creation.

---

## Step 7 — Output ingestion config

Based on the variant (Step 0) and tool (Step 2) chosen:

**Wire-protocol + Vector (default):**
- Output `ingestion/vector.yaml`
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `SYSLOG_LISTEN_ADDR`, `SYSLOG_MODE`, `SYSLOG_SERVICE_NAME`
- Point their rsyslog/syslog-ng senders at this host:port
  (`*.* @@<host>:6514` for TCP in rsyslog)

**SSH Auth + Vector:**
- Output `ingestion/vector-ssh-auth.yaml` (a SEPARATE file from vector.yaml —
  different source type entirely, not a flag/variant of the same config)
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `SSH_AUTH_LOG_PATH`, `SYSLOG_SERVICE_NAME`
- Mention the BSD-timestamp year-assumption caveat in that file's header comment.

**Wire-protocol + Fluent Bit:**
- Output `ingestion/fluent-bit.conf`, `ingestion/parsers.conf`, `ingestion/severity.lua`
- Tell the user to update the two path placeholders (`Parsers_File`, `script`)
- If RFC 5424: change the `[INPUT]` Parser directive from `syslog-rfc3164` to
  `syslog-rfc5424`
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `SYSLOG_LISTEN_PORT`, `SYSLOG_SERVICE_NAME`

**Wire-protocol + Fluentd:**
- Output `ingestion/fluentd.conf`
- Remind the user this is RFC 3164 only and for legacy environments; Vector is recommended
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `SYSLOG_LISTEN_PORT`, `SYSLOG_SERVICE_NAME`

**Wire-protocol + OTel Collector (Path A):**
- Output `ingestion/otel-collector.yaml`
- Env vars: `CLICKSTACK_OTLP_ENDPOINT`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `SYSLOG_LISTEN_ADDR`, `SYSLOG_PROTOCOL`
- Flag the naming-caveat comment at the top of the file (syslogreceiver's attribute
  spellings aren't fully consistent across versions — the transform defensively
  handles both observed spellings, but tell the user to verify against their
  collector version).

---

## Step 8 — Provide deployment instructions

Tell the user:

1. Place the ingestion config on the log-aggregation host (wire-protocol) or the
   SSH-exposed host (SSH Auth tail).
2. Set the required environment variables.
3. Start the ingestion tool:
   - Vector: `vector --config /path/to/vector.yaml` (or `vector-ssh-auth.yaml`)
   - Fluent Bit: `fluent-bit -c /path/to/fluent-bit.conf --parser /path/to/parsers.conf`
   - Fluentd: `fluentd -c /path/to/fluentd.conf`
   - OTel Collector: `otelcol-contrib --config /path/to/otel-collector.yaml`
4. For wire-protocol: point senders at the listener (rsyslog/syslog-ng config change).
   For SSH Auth: no sender config needed — it's a direct file tail.
5. Wait 60–90 seconds for the first batch to flush.
6. Verify data is flowing:
   ```sql
   SELECT count(), max(Timestamp) FROM logs.syslog;
   ```
7. Run `test/validate.sql` (and `test/validate_ssh.sql` if SSH Auth is in scope)
   via `run_query` to confirm all dashboard tiles have data.
8. Open "Syslog Overview" in HyperDX and confirm tiles are populated.
9. If the Step 4 source was registered, open the HyperDX Search tab and confirm
   syslog entries appear there too. If deferred, that's expected to be empty — not a bug.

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
  `mcp/dashboard.json`, `mcp/alerts.json`, and the chosen ingestion config(s).
- Provide a numbered manual checklist covering all steps.
- Remind the user to run the `clickstack-setup` skill after connecting the MCPs.

---

## Quick reference — files in this skill

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `schema/custom_table.sql` | `logs.syslog` table DDL (covers both variants) | No |
| `schema/otel_materialized_cols.sql` | Path A: materialized cols on `otel_logs` | No |
| `schema/rollup_mvs.sql` | 6 MVs: 2 metadata + 4 analytical (per-minute bucketing throughout) | No |
| `ingestion/vector.yaml` | Vector pipeline, wire-protocol syslog (recommended) | No |
| `ingestion/vector-ssh-auth.yaml` | Vector pipeline, SSH Auth file tail (separate config) | No |
| `ingestion/fluent-bit.conf` | Fluent Bit pipeline, wire-protocol only | No |
| `ingestion/parsers.conf` | Fluent Bit RFC 3164/5424 parser definitions | No |
| `ingestion/severity.lua` | Fluent Bit Lua enrichment filter | No |
| `ingestion/fluentd.conf` | Fluentd pipeline, wire-protocol RFC 3164 only (legacy) | No |
| `ingestion/otel-collector.yaml` | OTel Collector pipeline (Path A), wire-protocol only | No |
| `mcp/dashboard.json` | 16-tile Syslog Overview dashboard incl. SSH Auth section (DRAFT) | No |
| `mcp/alerts.json` | 2 threshold alerts: error rate + SSH brute-force (DRAFT) | No |
| `test/sample_syslog.log` | 20 reference wire-protocol lines (replay over the wire, not a file-tail fixture) | No (static data) |
| `test/validate.sql` | One SQL query per general dashboard tile | No |
| `test/validate_ssh.sql` | One SQL query per SSH Auth tile, using real `sample_logs/SSH.log` data | No |

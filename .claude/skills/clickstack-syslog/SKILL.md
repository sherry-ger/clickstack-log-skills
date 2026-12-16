---
name: clickstack-syslog
description: >
  Set up end-to-end syslog ingestion into ClickStack Cloud, covering both
  wire-protocol syslog (RFC 3164/5424 over UDP/TCP) and the SSH Auth
  sub-variant (tailing /var/log/auth.log or /var/log/secure directly). Creates
  logs.syslog on ClickStack's canonical otel_logs schema plus typed MATERIALIZED
  columns (including SSH user / result / source IP), rollup MVs, an ingestion
  config (Vector, Fluent Bit, Fluentd or OTel Collector — all writing the same
  table), a 16-tile "Syslog Overview" dashboard (with an SSH Auth section), and
  error-rate + brute-force alerts.
  Trigger phrases: "set up syslog", "ingest syslog", "syslog clickstack",
  "syslog log ingestion", "ssh auth logs", "ssh brute force detection",
  "auth.log clickstack", "parse syslog into clickhouse", "clickstack syslog"
---

# clickstack-syslog

End-to-end syslog ingestion for ClickStack Cloud, with an SSH Auth sub-variant.

**One table, every agent.** `logs.syslog` uses ClickStack's canonical `otel_logs` schema
(`common/schema/otel_logs_base.sql`). Every agent writes the parsed fields into `LogAttributes`
under the syslog-native keys the OTel syslog receiver uses (`hostname`, `appname`,
`severity_code`, `message`, …). ClickHouse derives typed columns from them, plus the SSH
columns `ssh_auth_result`, `ssh_user` and `client_ip`, which are extracted from `message` in
ClickHouse so every agent gets them. `schema/custom_table.sql` lists the keys. The agent choice
changes nothing downstream.

**Status (2026-12-15, K4): live-validated.** All agents (Vector ×2, Fluent Bit, Fluentd, OTel
Collector) produced identical typed columns from the same input. SSH columns match a ground
truth, all 16 tiles run, Search works, and `syslog_ip_hourly` is populated.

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

1. **Ingestion agent?**
   - Vector (recommended — native `syslog` source for wire-protocol, `file` source for
     SSH Auth, disk buffer, VRL parsing)
   - OTel Collector (`otelcol-contrib`) — covers both variants in one config; pick it when
     the user standardizes on OTel as the agent
   - Fluent Bit (K8s DaemonSet deployments — wire-protocol only)
   - Fluentd (legacy environments only — wire-protocol, RFC 3164 only)
   - Default: Vector

   **Do not offer** OTLP into the shared, managed `default.otel_logs` table: every log type
   would land in one table (`spec.md` §2).

2. *(Reserved — the old path question. Numbering is kept so later references still match.)*

3. **RFC version (wire-protocol only)?**
   - RFC 3164 (BSD, older, most common default — rsyslog/syslog-ng out of the box)
   - RFC 5424 (newer, structured data support)
   - Default: RFC 3164. Fluent Bit and Fluentd configs default to 3164 and require
     switching a parser directive for 5424 — mention this if the user picks 5424.

4. **Log source path/address?**
   - Wire-protocol: **are the senders on this same host, or remote?**
     - Same host → keep the default `127.0.0.1:6514`.
     - Remote → bind to this host's **private** interface IP (e.g. `10.0.0.5:6514`),
       never `0.0.0.0` and never a public IP. Recommend the TLS variant of the OTel
       Collector config (`otel-gateway.yaml`, commented `tls:` block, verified on 0.167.0); senders then
       need TLS too (rsyslog `gtls` driver / syslog-ng `tls()`). Explain why: syslog TCP
       has no authentication, so anyone who can reach the port can forge `sshd` lines
       that fire or mask the brute-force alert. See the README's "Network exposure".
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
   - Vector/Fluent Bit/Fluentd: `SYSLOG_SERVICE_NAME`. OTel Collector:
     `SYSLOG_SERVICE_NAME` / `SSH_SERVICE_NAME`, one per pipeline.

7. **Sender timezone? (OTel Collector + RFC 3164 only — ask, don't skip)**
   - RFC 3164 timestamps carry no timezone, and the collector's two receivers assume
     *different* ones by default: the `syslog` receiver reads them as **UTC**, while
     `file_log`'s parser reads them as **local**. On a non-UTC host that silently puts
     the two pipelines hours apart for the same instant, and pushes wire-protocol data
     outside every recent-window alert.
   - Set `SYSLOG_TIMEZONE` to the IANA zone the senders actually stamp in. `Local`
     matches the SSH pipeline and is usually right when senders share the collector's
     zone; the `UTC` default is right when senders emit UTC (rsyslog's default on most
     distros). Confirm rather than inherit.
   - Not applicable to RFC 5424 (its timestamps carry an offset) or to the other agents.

---

## Step 3 — Create schema

One table serves wire-protocol and SSH Auth alike, whatever the agent. Run in order via
`run_query` (split each file on `;`):

1. `CREATE DATABASE IF NOT EXISTS logs;`
2. `common/schema/otel_logs_base.sql` with `__TABLE__` → `syslog`. If SSH Auth is in scope
   and the user wants longer retention, substitute the TTL here. Do not change its columns.
3. `schema/custom_table.sql` — typed MATERIALIZED columns (syslog fields + SSH
   `ssh_auth_result`/`ssh_user`/`client_ip`) and indexes.
4. `schema/rollup_mvs.sql` — 7 MVs, including `syslog_ip_hourly` (SSH source-IP hunting;
   see `clickstack-nginx/README.md` "IP hunting" for the query pattern).

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'syslog%'
ORDER BY name;
```
Expected: 15 rows (`syslog` + 7 target tables + 7 MVs — see the `rollup_mvs.sql` footer).
`syslog_top_senders_per_hour` buckets by minute despite its name (see the comment in
`rollup_mvs.sql`). Every MV must carry `DEFINER = clickstack_mv_definer SQL SECURITY DEFINER`.
Without it, ingest fails with 403 while the base-table rows are still written.

---

## Step 4 — Register the ClickStack data source (required for Search)

Same procedure as `clickstack-nginx/SKILL.md` Step 4: register with `clickstack_save_source`,
UI fallback only if it errors. Use the same fields with `name: syslog_ssh`, `tableName: syslog`,
and these differences:

| Field | Value |
|---|---|
| `serviceNameExpression` | `appname` |
| `defaultTableSelectExpression` | `Timestamp, ServiceName, SeverityText, hostname, appname, Body` |
| `metadataMaterializedViews` | `{"kvRollupTable": "syslog_kv_rollup_15m", "granularity": "15 minute"}` |

**Why Service Name → `appname`, not `ServiceName`:** on syslog, `ServiceName` is a static
pipeline label (`syslog` / `ssh-auth`); `appname` identifies the emitting program (`sshd`,
`cron`, `kernel`).

---

## Step 5 — Create dashboard

If ClickStack MCP is connected, call `clickstack_save_dashboard` with `mcp/dashboard.json`
("Syslog Overview", 16 tiles: 11 general + 5 SSH Auth). The tiles read the typed columns, so
they work the same for every agent.

Replace every `"<connectionId>"` placeholder with the real connection id from
`clickstack_list_sources` before calling.

If the user only wants the generic wire-protocol variant (Step 0), you may still
create all 16 tiles — the SSH Auth tiles (`appname = 'sshd'` filter) will simply
show empty for non-SSH deployments, which is documented as expected in
`mcp/dashboard.json`'s `_hyperdx_limitations`. Don't omit them by default; only
drop them if the user explicitly asks for a leaner dashboard.

After creation, verify:
```
clickstack_get_dashboard  →  confirm the dashboard exists with 16 tiles
clickstack_query_tile     →  run each tile (empty results are OK before data ingestion)
```

If ClickStack MCP is not connected:
- Output `mcp/dashboard.json` with instructions for manual creation.

---

## Step 6 — Create alerts

If ClickStack MCP is connected:

First, call `clickstack_get_webhook` and show the user available webhook destinations.

Then call `clickstack_save_alert` twice with `mcp/alerts.json`, filling in the real
`dashboardId`/`tileId` values from Step 5's response:
1. Error Rate alert — fires if the severity_code<=3 rate is > 5% in 5 min
2. SSH Brute-Force alert — fires if failed SSH logins > 50 in 5 min, aggregated across all
   hosts (see the alert file's `_description`). Skip it if there is no SSH Auth component.

The file also carries one **non-implementable** parse-failure entry (the OTel Collector dead
letter). Do not create it with `clickstack_save_alert`: the dead letter is a local file, not a
table. Surface its Prometheus rule to the user instead. Vector's SSH dead letter
(`/var/log/vector/ssh_auth_dead_letter_*.log`) has no metric; tell the user to watch the file.

Verify:
```
clickstack_get_alert  →  confirm both alerts exist (or just the error-rate one)
```

**If live-firing these to prove they work,** note two timing facts already established
rather than rediscovering them: HyperDX evaluates on FIXED clock-aligned windows, and a
single test batch ages out between ticks — so cluster test data inside one window and keep
feeding it each minute. The error-rate alert also needs wire-protocol data:
SSH failures derive `severity_code` 4 (WARN), so they inflate the denominator without
touching the numerator and cannot raise the error rate on their own.

If ClickStack MCP is not connected:
- Output `mcp/alerts.json` with instructions for manual creation.

---

## Step 7 — Output ingestion config

Based on the variant (Step 0) and agent (Step 2 Q1). All configs write `logs.syslog` with the
same `LogAttributes` keys. Never rename a key in one agent without the others and
`schema/custom_table.sql`.

**Wire-protocol + Vector (default):**
- Output `ingestion/vector.yaml`
- Set `mode:`/`address:` (CUSTOMIZE) from the Q4 answer: 127.0.0.1 for local senders,
  a private interface IP for remote ones. Have the user build the secrets file
  (`python3 common/scripts/write_vector_secrets.py`, install at
  `/etc/vector/clickstack-secrets.json`, mode 600). Vector >= 0.57 does not expand
  `${VAR}`: never put credentials in the config or tell them to `export` them.
- Optional env var (read at runtime by VRL): `SYSLOG_SERVICE_NAME`
- Point their rsyslog/syslog-ng senders at this host:port
  (`*.* @@<host>:6514` for TCP in rsyslog)

**SSH Auth + Vector:**
- Output `ingestion/vector-ssh-auth.yaml` (a SEPARATE file from vector.yaml —
  different source type entirely, not a flag/variant of the same config)
- Fill the CUSTOMIZE `include:` path (/var/log/auth.log or /var/log/secure) and use
  the same secrets file as above.
- Optional env var (read at runtime by VRL): `SYSLOG_SERVICE_NAME`
- Mention the BSD-timestamp year-assumption caveat in that file's header comment.

**Wire-protocol + Fluent Bit:**
- Output `ingestion/fluent-bit.conf`, `ingestion/parsers.conf`, `ingestion/severity.lua`
- Tell the user to update the two path placeholders (`Parsers_File`, `script`)
- If RFC 5424: change the `[INPUT]` Parser directive from `syslog-rfc3164` to
  `syslog-rfc5424`
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`; optional
  `SYSLOG_SERVICE_NAME`
- Listener is literal (CUSTOMIZE): `Listen 127.0.0.1`, `Port 6514`. For remote senders edit
  `Listen` to a private interface IP

**Wire-protocol + Fluentd:**
- Output `ingestion/fluentd.conf`
- Remind the user this is RFC 3164 only and for legacy environments; Vector is recommended
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `SYSLOG_LISTEN_PORT`, `SYSLOG_BIND_ADDR` (default `127.0.0.1`), `SYSLOG_SERVICE_NAME`

**OTel Collector — covers BOTH variants in one file:**
- Output `ingestion/otel-gateway.yaml`
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `SYSLOG_LISTEN_ADDR`, `SYSLOG_PROTOCOL`, `SYSLOG_TIMEZONE`, `SYSLOG_SERVICE_NAME`,
  `SSH_AUTH_LOG_PATH`, `SSH_SERVICE_NAME`; TLS variant adds `SYSLOG_TLS_CERT`, `SYSLOG_TLS_KEY`,
  and optionally `SYSLOG_TLS_CLIENT_CA` (uncomment the `tls:` block)
- Two pipelines, one table: a `syslog` receiver (TCP listener) and a `file_log` receiver
  (auth.log tail), each with its own parsing, both into `logs.syslog`,
  distinguished by `ServiceName`. If the user only wants one variant, tell them to delete
  the other pipeline from `service.pipelines` rather than running a second collector.
- Requires `otelcol-contrib` (the contrib distro — core has none of these components).
  Validated against **0.167.0** (re-validated 2026-12-14; originally 0.156.0).
- Writes over **HTTPS :8443**, the same interface `mcp-clickhouse` uses. The native
  `tcp://`/`clickhouse://` protocol is not needed.
- `create_schema: false` is deliberate — the Step 3 table must already exist or the
  exporter hard-fails at startup.
- **Point out the timezone setting** (Step 2 Q7). The default splits the two pipelines'
  clocks on a non-UTC host.
- **Point out the replay warning in the file's header.** Combined with the 30-day TTL,
  replaying logs older than the TTL inserts them and ClickHouse immediately drops the
  whole part, with every success metric reporting success — verified live. Raise or drop
  the TTL before any historical backfill.
- Attribute names in the transform were confirmed by observation on 0.156.0 and re-confirmed
  on 0.167.0 (2026-12-14), not
  guessed — see the findings block in the file's header if the user is on a different
  version and something doesn't map.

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
   - OTel Collector: `otelcol-contrib --config /path/to/otel-gateway.yaml`
4. For wire-protocol: point senders at the listener (rsyslog/syslog-ng config change).
   For SSH Auth: no sender config needed — it's a direct file tail.
5. Wait 60–90 seconds for the first batch to flush.
6. Verify data is flowing:
   ```sql
   SELECT ServiceName, count(), max(Timestamp), countIf(hostname = '') AS unparsed
   FROM logs.syslog GROUP BY ServiceName;
   ```
   `unparsed` must be 0. With the OTel Collector, a large gap between the two pipelines'
   `max(Timestamp)` means `SYSLOG_TIMEZONE` is wrong.
7. Run `test/validate.sql` (and `test/validate_ssh.sql` if SSH Auth is in scope)
   via `run_query` to confirm all dashboard tiles have data.
8. Open "Syslog Overview" in HyperDX and confirm tiles are populated.
9. If the Step 4 source was registered, open the HyperDX Search tab and confirm
   syslog entries appear there too. If deferred, that's expected to be empty — not a bug.

## Step 9 — Pattern discovery (first look at the data)

Once rows are flowing and the Step 4 source is registered, give the user a first look at what
is in the table, using the ClickStack MCP builder tools (not `clickstack_sql`):

1. Get the source id: `clickstack_list_sources` → the `syslog_ssh` source.
2. `clickstack_event_patterns` on that source: `topN: 5`, `startTime` = now − 1h, `endTime` = now.
   Leave `bodyExpression` unset: syslog `Body` is the free-text message, which is what
   Drain clusters well (e.g. `Failed password for <*> from <*> port <*> ssh2`). Add
   `where: "SeverityNumber >= 17"`, `whereLanguage: "sql"` for an errors-only view.
3. Only if the table holds more than 24h of data (`SELECT min(Timestamp) FROM logs.syslog` is
   older than now − 24h), also run `clickstack_emerging_signals` with the last hour as the current
   window (`currentStartTime` = now − 1h, `currentEndTime` = now) and the 24h before it as the
   baseline (`baselineStartTime` = now − 25h, `baselineEndTime` = now − 1h). With less history the
   baseline is mostly empty, so every pattern looks "new"; skip the call.
   Use the same `where` filter as step 2, if any.
4. Report the 5 patterns (template, estimated count, share) and any emerging or disappeared
   patterns. Empty emerging/disappeared lists are a valid answer ("nothing new"). To show the raw
   rows behind a pattern, call `clickstack_search` with the same source and time range,
   `where` = the pattern's `whereSnippet`, `whereLanguage: "sql"`.

Counts are estimates from a sample; use `clickstack_table` when the user needs exact numbers.

---

## Fallback behaviour

### ClickStack MCP not connected
- Steps 4–6 are skipped.
- Output `mcp/dashboard.json` + `mcp/alerts.json` with manual creation instructions.
- All other steps proceed normally.

### mcp-clickhouse write access denied
- Step 3 is skipped.
- Output the schema files with instructions: "Execute these in your ClickHouse Cloud console
  SQL editor, in this order": `common/schema/otel_logs_base.sql` (`__TABLE__` → `syslog`),
  `schema/custom_table.sql`, `schema/rollup_mvs.sql`.
- Continue with Steps 4–8 as normal. The table must exist **before** any agent starts.

### Neither MCP connected
- Output all files: schema DDL, MV DDL, dashboard, alerts, and the chosen ingestion config(s).
- Provide a numbered manual checklist covering all steps.
- Remind the user to run the `clickstack-setup` skill after connecting the MCPs.

---

## Quick reference — files in this skill

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `common/schema/otel_logs_base.sql` | Canonical ClickStack `otel_logs` DDL (`__TABLE__` → `syslog`) | Yes (K4 apply) |
| `schema/custom_table.sql` | Typed MATERIALIZED columns (syslog + SSH) + indexes; documents the keys | Yes (K4 apply) |
| `schema/rollup_mvs.sql` | 7 MVs: 2 metadata + 4 analytical + `syslog_ip_hourly` | Yes (K4 apply) |
| `mcp/dashboard.json` | 16-tile "Syslog Overview" incl. SSH Auth section | Yes (K4: 16/16 tiles) |
| `mcp/alerts.json` | 2 threshold alerts + 1 Prometheus dead-letter rule (OTel Collector) | Yes (D2, both confirmed firing) |
| `ingestion/vector.yaml` | Vector, wire-protocol syslog (recommended) | Yes (K4) |
| `ingestion/vector-ssh-auth.yaml` | Vector, SSH Auth file tail (separate config) | Yes (K4) |
| `ingestion/otel-gateway.yaml` | OTel Collector, both variants in one file | Yes (K4) |
| `ingestion/fluent-bit.conf` + `parsers.conf` + `severity.lua` | Fluent Bit, wire-protocol only | Yes (K4) |
| `ingestion/fluentd.conf` | Fluentd, wire-protocol RFC 3164 only (legacy) | Yes (K4) |
| `test/sample_syslog.log` | 20 reference wire-protocol lines (replay over the wire) | n/a |
| `test/validate.sql` | One SQL query per general dashboard tile | Yes (K4) |
| `test/validate_ssh.sql` | One SQL query per SSH Auth tile | Yes (K4) |

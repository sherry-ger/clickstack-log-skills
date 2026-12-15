---
name: clickstack-syslog
description: >
  Set up end-to-end syslog ingestion into ClickStack Cloud, covering both
  wire-protocol syslog (RFC 3164/5424 over UDP/TCP) and the SSH Auth
  sub-variant (tailing /var/log/auth.log or /var/log/secure directly). Offers
  two live-validated ingestion paths: Path B (a typed logs.syslog table via
  Vector/Fluent Bit/Fluentd) and Path C (an OTel-shaped logs.syslog_otel_logs
  table via an OTel Collector gateway). Creates the table, materialized views,
  an ingestion config, a 16-tile "Syslog Overview" dashboard (with an SSH Auth
  section), and error-rate + brute-force alerts.
  Trigger phrases: "set up syslog", "ingest syslog", "syslog clickstack",
  "syslog log ingestion", "ssh auth logs", "ssh brute force detection",
  "auth.log clickstack", "parse syslog into clickhouse", "clickstack syslog"
---

# clickstack-syslog

End-to-end syslog ingestion for ClickStack Cloud, with an SSH Auth sub-variant.

**Two supported paths, both live-validated.** Path B builds a typed `logs.syslog` table
fed by Vector/Fluent Bit/Fluentd; Path C builds an OTel-shaped `logs.syslog_otel_logs`
table fed by an OTel Collector gateway. Each has its own table, MVs, dashboard, and
alerts, and they coexist without touching each other. **Step 2 asks the user to choose
before anything is created** — don't assume Path B. (A third path, Path A → the shared
`otel_logs` table, was researched and shelved; see Step 2.)

**Status:** Path B live-validated against ClickHouse Cloud in Task D2 (schema, dashboard,
and both alerts applied and confirmed firing with real test data). Path C live-validated
in Phase H — table, two-pipeline gateway config, 4 rollup MVs, a 16-tile dashboard, and
2 alerts, each verified against live ClickHouse Cloud. Path C reaches **full 16-tile and
both-alert parity** with Path B; nothing was omitted.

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

Ask all questions before taking any action. **Question 1 (the path) gates everything
downstream** — do not create any table, MV, dashboard, alert, or ingestion config until
it's answered, because each path has its own set of all five.

1. **Which ingestion path?** (ask this first — it determines every artifact below)

   | | **Path B** — typed table (default) | **Path C** — OTel gateway |
   |---|---|---|
   | Table | `logs.syslog` | `logs.syslog_otel_logs` |
   | Parsed fields | dedicated typed columns (`hostname`, `appname`, `severity_code`, `message`, …) | inside `LogAttributes Map(...)` |
   | Ingestion agent | Vector / Fluent Bit / Fluentd | OTel Collector (`otelcol-contrib`) |
   | Both variants (wire + SSH Auth) | yes — two Vector configs | yes — two pipelines, one collector |
   | Query performance | better — typed columns, `ORDER BY` clusters by hostname/appname | good, but map lookups + casts; no per-host clustering |
   | Dashboard / alerts | 16 tiles, 2 alerts | 16 tiles, 2 alerts — **full parity** |
   | Best when | you want the fastest queries | you're standardizing on OTel Collector as the agent across log types |

   - Default: **Path B**
   - **Both** is a valid answer — the two are designed to coexist (separate tables, MVs,
     dashboards, and alert IDs; nothing shared or overwritten). Run Steps 3–8 once per
     chosen path.
   - Unlike `clickstack-nginx`'s Path C, syslog's loses no tiles and no alerts. Its real
     costs are the missing typed columns and the loss of hostname/appname sort locality.
   - Path C's missing typed columns are a hard constraint, not tunable: the OTel
     `clickhouse` exporter inserts a fixed 15-column list and validates the table at
     startup. Say so plainly if the user asks.

   **Do not offer Path A** (OTel Collector → the shared `otel_logs` table). It was
   researched and deliberately shelved — every log type would land in one shared table.
   `ingestion/otel-collector.yaml` and `schema/otel_materialized_cols.sql` remain in this
   skill for institutional memory only. If the user explicitly asks for Path A, explain
   why it was shelved (see `spec.md` §2 and `otel-native-migration-feasibility.md`) and
   point them at Path C, which uses the same agent without the shared-table problem.

2. **Ingestion tool?** — only ask if the user chose Path B; Path C is OTel Collector by
   definition.
   - Vector (recommended — native `syslog` source for wire-protocol, `file` source
     for SSH Auth, disk buffer, VRL parsing)
   - Fluent Bit (K8s DaemonSet deployments — wire-protocol only; adapt the SSH Auth
     regex from `vector-ssh-auth.yaml` into a `tail` input if Fluent Bit is required
     for that sub-variant)
   - Fluentd (legacy environments only — wire-protocol, RFC 3164 only)
   - Default: Vector

3. **RFC version (wire-protocol only)?**
   - RFC 3164 (BSD, older, most common default — rsyslog/syslog-ng out of the box)
   - RFC 5424 (newer, structured data support)
   - Default: RFC 3164. Fluent Bit and Fluentd configs default to 3164 and require
     switching a parser directive for 5424 — mention this if the user picks 5424.

4. **Log source path/address?**
   - Wire-protocol: **are the senders on this same host, or remote?**
     - Same host → keep the default `127.0.0.1:6514`.
     - Remote → bind to this host's **private** interface IP (e.g. `10.0.0.5:6514`),
       never `0.0.0.0` and never a public IP. Recommend the TLS variant for Path C
       (`otel-gateway.yaml`, commented `tls:` block, verified on 0.167.0); senders then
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
   - Path B: `SYSLOG_SERVICE_NAME` env var. Path C: `SYSLOG_SERVICE_NAME` /
     `SSH_SERVICE_NAME` env vars, one per pipeline.

7. **Sender timezone? (Path C + RFC 3164 only — ask, don't skip)**
   - RFC 3164 timestamps carry no timezone, and Path C's two receivers assume
     *different* ones by default: the `syslog` receiver reads them as **UTC**, while
     `file_log`'s parser reads them as **local**. On a non-UTC host that silently puts
     the two pipelines hours apart for the same instant, and pushes wire-protocol data
     outside every recent-window alert.
   - Set `SYSLOG_TIMEZONE` to the IANA zone the senders actually stamp in. `Local`
     matches the SSH pipeline and is usually right when senders share the collector's
     zone; the `UTC` default is right when senders emit UTC (rsyslog's default on most
     distros). Confirm rather than inherit.
   - Not applicable to RFC 5424 (its timestamps carry an offset) or to Path B.

---

## Step 3 — Create schema

Run the sub-steps for the path chosen in Step 2 Q1. If the user chose **both**, run both —
the two tables and their MV sets are independent and safe to create side by side.

Within a path, the schema is identical regardless of the variant chosen in Step 0 — one
table serves wire-protocol and SSH Auth alike, on both paths.

### 3a. Create database (both paths)
```sql
CREATE DATABASE IF NOT EXISTS logs;
```

### 3b. Create main table — Path B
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

### 3c. Create materialized views — Path B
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

### 3d. Create main table — Path C
Execute `schema/otel_gateway_table.sql` via `run_query`.

**Do not add, remove, or rename any column.** The 15 columns are dictated by the OTel
`clickhouse` exporter's fixed `INSERT`; the exporter runs a `DESC TABLE` check at startup
and refuses to start on any mismatch. `create_schema: false` means this project owns the
engine, ORDER BY, TTL, and indexes — not the column set.

If the user specified a non-default retention period, substitute the TTL interval as in 3b.
Flag that this matters more here than on Path B: see the replay warning in Step 7.

Verify:
```sql
DESC TABLE logs.syslog_otel_logs;
```
Confirm: exactly 15 columns, `Timestamp DateTime64(9)` first, all three attribute maps
`Map(LowCardinality(String), String)`.

### 3e. Create materialized views — Path C
Execute `schema/otel_gateway_rollup_mvs.sql` via `run_query`.

**4** analytical MVs, not Path B's 6 — the 2 metadata/autocomplete rollups aren't ported,
because every syslog field already lives in an indexed `LogAttributes` map. The
`_per_min` names are deliberate: Path B's `_per_hour` table is minute-bucketed too, and
that name is a known misnomer kept there for continuity.

Verify:
```sql
SELECT name, engine
FROM system.tables
WHERE database = 'logs' AND name LIKE 'syslog_otel%'
ORDER BY name;
```
Expected: 9 rows (`syslog_otel_logs` + 4 target tables + 4 MVs).

---

## Step 4 — Register the ClickStack data source (required for Search)

Same situation as clickstack-nginx/apache — see either skill's README for the full
explanation. **Per-table, so per-path:** register `syslog` for Path B,
`syslog_otel_logs` for Path C, both if the user chose both. Summary:

- The dashboard and alerts (Steps 5–6) work regardless — they query the table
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
- **Path C differs on that last point.** `appname` is not a column on
  `logs.syslog_otel_logs` — it's a `LogAttributes` entry — so it cannot be chosen as the
  Service Name key column. Map **Service Name → `ServiceName`** there, accepting that it
  carries the pipeline label (`syslog` / `ssh-auth`) rather than the emitting program.
  Everything else is the same: Timestamp → `Timestamp`, Body → `Body`, Severity Text →
  `SeverityText`. Program-level filtering on Path C is done with
  `LogAttributes['appname']` in queries, which the dashboard tiles already do.

---

## Step 5 — Create dashboard

If ClickStack MCP is connected, call `clickstack_save_dashboard` with the definition for
the chosen path. If the user chose both, save both — separate dashboards, separate IDs,
neither modifies the other.

| Path | Definition file | Dashboard name | Tiles |
|------|-----------------|----------------|-------|
| B | `mcp/dashboard.json` | "Syslog Overview" | 16 (11 general + 5 SSH Auth) |
| C | `mcp/otel_gateway_dashboard.json` | "Syslog Overview (OTel Gateway)" | 16 (11 general + 5 SSH Auth) |

Path C is at **full tile parity** — nothing omitted. Its rollup-backed tiles read the
real typed `severity_code` column on the MVs; its base-table tiles cast it out of the map
with `toUInt8OrDefault(LogAttributes['severity_code'], toUInt8(6))`. Keep the type-matched
default: a bare `6` infers its own type and ClickHouse rejects the mismatch.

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
- Output the path's dashboard file with instructions for manual creation.

---

## Step 6 — Create alerts

If ClickStack MCP is connected:

First, call `clickstack_get_webhook` and show the user available webhook destinations.

Then call `clickstack_save_alert` twice, using the definition file for the chosen path
(`mcp/alerts.json` for Path B, `mcp/otel_gateway_alerts.json` for Path C), filling in the
real `dashboardId`/`tileId` values from Step 5's response:
1. Error Rate alert — fires if severity_code<=3 rate > 5% in 5 min
2. SSH Brute-Force alert — fires if failed SSH logins > 50 (aggregate across all hosts,
   not per-host — see the alert file's `_description` for why) in 5 min. Skip this alert
   if the user only wants the generic wire-protocol variant with no SSH Auth component.

Both paths ship the same two alerts — **full parity, no substitution**, unlike
`clickstack-nginx`'s Path C where the P95 latency alert had no equivalent.

Each file also carries a third, **non-implementable** parse-failure entry
(`alert_dead_letter`). Do not attempt to create it via `clickstack_save_alert` — the dead
letter is a local file, not a table, so no tile can be built over it. Surface the
Prometheus rule in the file to the user instead.

Verify:
```
clickstack_get_alert  →  confirm both alerts exist (or just the error-rate one)
```

**If live-firing these to prove they work,** note two timing facts already established
rather than rediscovering them: HyperDX evaluates on FIXED clock-aligned windows, and a
single test batch ages out between ticks — so cluster test data inside one window and keep
feeding it each minute. On Path C the error-rate alert also needs wire-protocol data:
SSH failures derive `severity_code` 4 (WARN), so they inflate the denominator without
touching the numerator and cannot raise the error rate on their own.

If ClickStack MCP is not connected:
- Output the path's alert file with instructions for manual creation.

---

## Step 7 — Output ingestion config

Based on the path (Step 2 Q1), variant (Step 0), and tool (Step 2 Q2) chosen. The first
four are Path B; the OTel Collector gateway is Path C and covers both variants in one file.

**Wire-protocol + Vector (default, Path B):**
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

**OTel Collector gateway (Path C) — covers BOTH variants in one file:**
- Output `ingestion/otel-gateway.yaml`
- Env vars: `CLICKHOUSE_HOST`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`,
  `SYSLOG_LISTEN_ADDR`, `SYSLOG_PROTOCOL`, `SYSLOG_TIMEZONE`, `SYSLOG_SERVICE_NAME`,
  `SSH_AUTH_LOG_PATH`, `SSH_SERVICE_NAME`; TLS variant adds `SYSLOG_TLS_CERT`, `SYSLOG_TLS_KEY`,
  and optionally `SYSLOG_TLS_CLIENT_CA` (uncomment the `tls:` block)
- Two pipelines, one table: a `syslog` receiver (TCP listener) and a `file_log` receiver
  (auth.log tail), each with its own parsing, both into `logs.syslog_otel_logs`,
  distinguished by `ServiceName`. If the user only wants one variant, tell them to delete
  the other pipeline from `service.pipelines` rather than running a second collector.
- Requires `otelcol-contrib` (the contrib distro — core has none of these components).
  Validated against **0.167.0** (re-validated 2026-12-14; originally 0.156.0).
- Writes over **HTTPS :8443**, the same interface `mcp-clickhouse` uses. The native
  `tcp://`/`clickhouse://` protocol is not needed.
- `create_schema: false` is deliberate — the Step 3d table must already exist or the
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

**Do not offer `ingestion/otel-collector.yaml`** — that's the shelved Path A config
(OTLP → shared `otel_logs`). It stays in the repo for history. Path C's
`otel-gateway.yaml` is the supported OTel Collector option.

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
   - OTel Collector gateway (Path C): `otelcol-contrib --config /path/to/otel-gateway.yaml`
4. For wire-protocol: point senders at the listener (rsyslog/syslog-ng config change).
   For SSH Auth: no sender config needed — it's a direct file tail.
5. Wait 60–90 seconds for the first batch to flush.
6. Verify data is flowing — substitute the chosen path's table:
   ```sql
   SELECT count(), max(Timestamp) FROM logs.syslog;             -- Path B
   SELECT count(), max(Timestamp) FROM logs.syslog_otel_logs;   -- Path C
   ```
   On Path C also confirm both pipelines landed and that their clocks agree — a large
   gap between the two `max(Timestamp)` values means `SYSLOG_TIMEZONE` is wrong:
   ```sql
   SELECT ServiceName, count(), max(Timestamp)
   FROM logs.syslog_otel_logs GROUP BY ServiceName;
   ```
7. Run `test/validate.sql` (and `test/validate_ssh.sql` if SSH Auth is in scope)
   via `run_query` to confirm all dashboard tiles have data. These are written against
   Path B's typed columns — on Path C, translate each to `LogAttributes['...']` with
   explicit casts; the tile SQL in `mcp/otel_gateway_dashboard.json` is the working
   reference for every field mapping.
8. Open the path's dashboard in HyperDX ("Syslog Overview" for Path B, "Syslog Overview
   (OTel Gateway)" for Path C) and confirm tiles are populated.
9. If the Step 4 source was registered, open the HyperDX Search tab and confirm
   syslog entries appear there too. If deferred, that's expected to be empty — not a bug.

---

## Fallback behaviour

In every fallback below, "the path's files" means the Path B set or the Path C set per
the Step 2 Q1 answer — see the file tables below for which is which.

### ClickStack MCP not connected
- Steps 5–6 are skipped.
- Output the path's dashboard and alert files with manual creation instructions
  (`mcp/dashboard.json` + `mcp/alerts.json` for Path B; `mcp/otel_gateway_dashboard.json`
  + `mcp/otel_gateway_alerts.json` for Path C).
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
  ingestion config(s).
- Provide a numbered manual checklist covering all steps.
- Remind the user to run the `clickstack-setup` skill after connecting the MCPs.

---

## Quick reference — files in this skill

### Path B — typed `logs.syslog` table (default)

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `schema/custom_table.sql` | `logs.syslog` table DDL (covers both variants) | Yes (D2) |
| `schema/rollup_mvs.sql` | 6 MVs: 2 metadata + 4 analytical (per-minute bucketing throughout) | Yes (D2) |
| `mcp/dashboard.json` | 16-tile "Syslog Overview" incl. SSH Auth section | Yes (D2) |
| `mcp/alerts.json` | 2 threshold alerts: error rate + SSH brute-force | Yes (D2, both confirmed firing) |
| `ingestion/vector.yaml` | Vector pipeline, wire-protocol syslog (recommended) | Yes (I4, Vector 0.64.0) |
| `ingestion/vector-ssh-auth.yaml` | Vector pipeline, SSH Auth file tail (separate config) | Yes (I4, Vector 0.64.0) |
| `ingestion/fluent-bit.conf` | Fluent Bit pipeline, wire-protocol only | Yes (I4b, Fluent Bit 5.2.1; RFC 3164 + 5424) |
| `ingestion/parsers.conf` | Fluent Bit RFC 3164/5424 parser definitions | **No** |
| `ingestion/severity.lua` | Fluent Bit Lua enrichment filter | **No** |
| `ingestion/fluentd.conf` | Fluentd pipeline, wire-protocol RFC 3164 only (legacy) | Yes (I4b, Fluentd 1.20) |

Path B's schema, dashboard, and alerts are live-validated; its **ingestion configs are
not** — they were authored but never run against a live sender. Treat them as needing
verification on first deployment. (Path C's config, by contrast, was built by observing
the real receiver output and run end-to-end.)

### Path C — OTel-shaped `logs.syslog_otel_logs` table

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `schema/otel_gateway_table.sql` | `logs.syslog_otel_logs` — the exporter's fixed 15 columns | Yes (H1) |
| `schema/otel_gateway_rollup_mvs.sql` | 4 map-based analytical MVs | Yes (H3, parity-checked vs Path B) |
| `ingestion/otel-gateway.yaml` | OTel Collector gateway, both variants in one file | Yes (H2, both pipelines end-to-end) |
| `mcp/otel_gateway_dashboard.json` | 16-tile "Syslog Overview (OTel Gateway)" | Yes (H4, all 16 tiles) |
| `mcp/otel_gateway_alerts.json` | 2 threshold alerts: error rate + SSH brute-force | Yes (H5, both confirmed firing) |

### Shared

| File | Purpose | Live-verified? |
|------|---------|-----------------|
| `test/sample_syslog.log` | 20 reference wire-protocol lines (replay over the wire, not a file-tail fixture) | n/a (static data) |
| `test/validate.sql` | One SQL query per general dashboard tile (Path B column names) | No |
| `test/validate_ssh.sql` | One SQL query per SSH Auth tile, using real `sample_logs/SSH.log` data | No |

### Shelved — Path A, kept for history, not offered to users

| File | Purpose |
|------|---------|
| `ingestion/otel-collector.yaml` | OTLP → shared `otel_logs`, wire-protocol only |
| `schema/otel_materialized_cols.sql` | Materialized columns on shared `otel_logs` |

# clickstack-syslog

End-to-end syslog ingestion for ClickStack Cloud, with an SSH Auth sub-variant.

Invoke with: `set up syslog`, `ingest syslog logs`, `ssh auth logs`, `syslog clickstack`,
or any similar phrase.

**Status:** Path B's schema, dashboard, and alerts were applied to live ClickHouse
Cloud and validated in Task D2 (both alerts confirmed firing). Path B's two **Vector**
configs were live-validated on Vector 0.64.0 in I4 (2026-12-14). The Fluent Bit and Fluentd
configs were live-validated in I4b (Fluent Bit 5.2.1, Fluentd 1.20). Path C was built and validated end-to-end in Phase H: table,
gateway config (both pipelines), 4 rollup MVs, 16-tile dashboard, and 2 alerts, all
live-verified.

---

## Choose a path first

This skill offers **two ingestion paths**. Both are live-validated, both are permanent
options, and they coexist — separate tables, MVs, dashboards, and alert IDs, so you can
run one or both. The skill asks which you want before creating anything.

| | **Path B** — typed table (default) | **Path C** — OTel gateway |
|---|---|---|
| Table | `logs.syslog` | `logs.syslog_otel_logs` |
| Parsed fields | dedicated typed columns | inside `LogAttributes Map(...)` |
| Ingestion agent | Vector / Fluent Bit / Fluentd | OTel Collector (`otelcol-contrib`) |
| Both variants | yes — two Vector configs | yes — two pipelines, one collector, one file |
| Dashboard | 16 tiles | 16 tiles — **full parity** |
| Alerts | 2 | 2 — **full parity, no substitution** |
| `ORDER BY` locality | clusters by hostname/appname | cannot — they're map entries, not columns |
| Ingestion config proven? | **no** (see Status above) | yes, end-to-end |
| Pick it when | you want the fastest queries | you're standardizing on OTel Collector as the agent across log types |

Unlike `clickstack-nginx`, syslog's Path C loses **no tiles and no alerts**. Its real
costs are the missing typed columns and the loss of hostname/appname sort locality. That
column loss is a hard constraint, not a tunable one: the OTel `clickhouse` exporter
inserts a fixed 15-column list and validates the table with `DESC TABLE` at startup.

**Path A (OTel Collector → the shared `otel_logs` table) was researched and shelved** —
every log type would land in one shared table. `ingestion/otel-collector.yaml` and
`schema/otel_materialized_cols.sql` remain in the repo for institutional memory, but the
skill does not offer them. See `otel-native-migration-feasibility.md` and `spec.md` §2.
Path C uses the same agent without the shared-table problem.

---

## What this skill creates

### Path B

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.syslog` — one table for both wire-protocol syslog and the SSH Auth sub-variant |
| **6 Materialized views** | 2 metadata rollups (HyperDX autocomplete) + 4 analytical rollups |
| **Ingestion configs** | Vector (recommended, two variants), Fluent Bit, Fluentd |
| **Dashboard** | "Syslog Overview" — 16 tiles: 11 general + 5 SSH Auth section |
| **Alerts** | Error Rate >5% and SSH Brute-Force (>50 failed logins/5min) |

### Path C

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.syslog_otel_logs` — the OTel exporter's fixed 15 columns, both variants |
| **4 Materialized views** | analytical rollups only; no metadata rollups (attributes already live in an indexed map) |
| **Ingestion config** | `otel-gateway.yaml` — one collector, two pipelines (`syslog` TCP + `file_log` tail) |
| **Dashboard** | "Syslog Overview (OTel Gateway)" — 16 tiles, full parity |
| **Alerts** | Error Rate >5% and SSH Brute-Force (>50 failed logins/5min) — full parity |

**Not automated — a required manual step (same as nginx/apache):** registering
`logs.syslog` as a HyperDX data source, so it shows up in the **Search** tab. The
REST API that's supposed to support this currently doesn't work against managed
ClickStack — looks like a bug, not a permanent limitation. The manual UI path
itself is confirmed fully working (verified end-to-end for nginx/apache — see
`setup/data_source_registration.md`). See "Data source registration" below.

**Reference note:** the schema and main dashboard follow a Grafana "Syslog
Dashboard" screenshot the user provided — filters on Appname/Hostname/Severity +
free-text Query, a severity-stacked count panel, and a Time/appname/hostname/
severity_code/message table. All of that is represented here. The SSH Auth
section is an additional sub-variant on top, not part of that reference.

---

## Two variants, one schema

| | Wire-protocol syslog | SSH Auth |
|---|---|---|
| **Source** | Network listener (rsyslog/syslog-ng forward RFC 3164/5424 over UDP/TCP) | Direct file tail: `/var/log/auth.log` or `/var/log/secure` |
| **Has `<PRI>` prefix?** | Yes — facility/severity decoded from it | No — the local log daemon writes these without it |
| **`facility`/`priority`/`severity_code`** | Populated from `<PRI>` | Default to `''`/`0`/`0` — `SeverityText` is heuristic instead (message-content match) |
| **Ingestion config** | `ingestion/vector.yaml` | `ingestion/vector-ssh-auth.yaml` (separate file — different source type) |
| **Dashboard tiles** | 11 general tiles | +5 SSH Auth section tiles (`appname = 'sshd'` filter) |

No schema changes between the two — same `logs.syslog` table, same rollups. The
SSH Auth tiles extract attacker IP / target username / auth result at **query
time** via `regexpExtract`/`multiIf` on `message`, not via dedicated columns.

---

## Prerequisites

- **ClickHouse Cloud** service running (HTTPS, port 8443)
- **mcp-clickhouse** connected with `CLICKHOUSE_ALLOW_WRITE_ACCESS=true`
- **ClickStack MCP** connected (optional — skill degrades gracefully without it)
- Run `clickstack-setup` first to validate both connections and create the `logs` database

---

## Schema overview

### `logs.syslog` (Path B — custom table)

| Column | Type | Notes |
|--------|------|-------|
| `Timestamp` | `DateTime64(9)` | Event time from log |
| `ServiceName` | `LowCardinality(String)` | `syslog` or `ssh-auth` by default |
| `SeverityText` | `LowCardinality(String)` | From `severity_code` (wire) or message heuristic (SSH Auth) |
| `Body` | `String` | Original raw log line — full-text indexed |
| `facility` / `facility_code` | `LowCardinality(String)` / `UInt8` | From `<PRI>`; empty/0 for SSH Auth |
| `priority` | `UInt8` | Raw `<PRI>` value; 0 for SSH Auth |
| `severity_code` | `UInt8` | Raw syslog 0-7 level; 0 (unknown) for SSH Auth |
| `hostname` | `LowCardinality(String)` | Sending host |
| `appname` | `LowCardinality(String)` | Sending process (`sshd` for SSH Auth) |
| `procid` | `LowCardinality(String)` | Process ID |
| `msgid` | `LowCardinality(String)` | RFC 5424 only; empty for RFC 3164 and SSH Auth |
| `structured_data` | `String` | Raw RFC 5424 SD-ELEMENT text; empty otherwise |
| `message` | `String` | Parsed message content (distinct from `Body`, the full raw line) |

**TTL:** 30 days (configurable — see `schema/custom_table.sql`; consider a longer
retention for SSH Auth given its security relevance)
**Indexes:** full-text on `Body` and `message`, `LogAttributes` key/value, set on
`hostname`/`appname`/`severity_code` — all verified against ClickStack's own
`otel_logs` schema from the start (see `common/COMMON.md` §3/§5), matching
nginx/apache's corrected pattern rather than needing a live fix.

### Materialized views

| MV | Engine | Feeds |
|----|--------|-------|
| `syslog_kv_rollup_15m` | SummingMergeTree | HyperDX value autocomplete |
| `syslog_key_rollup_15m` | SummingMergeTree | HyperDX key autocomplete |
| `syslog_events_per_min` | AggregatingMergeTree | Volume + severity-stacked tiles |
| `syslog_by_host_per_min` | AggregatingMergeTree | Top Hosts / Top Apps tiles |
| `syslog_errors_per_min` | AggregatingMergeTree | Error rate tile, alert |
| `syslog_top_senders_per_hour` | AggregatingMergeTree | (reserved; not currently used by any tile) |

All bucket by `toStartOfMinute`, **including `syslog_top_senders_per_hour`
despite its name** — that MV originally used `toStartOfHour` (ported from
nginx/apache's identical pattern) and was fixed proactively before this skill's
first deployment, after the same bug was found live in nginx/apache on
2026-07-08 (a dashboard time-range picker narrower than "since the top of the
hour" would have excluded fresh data entirely). See the bug-fix comment in
`schema/rollup_mvs.sql`.

---

## Ingestion paths

### Network exposure — read before exposing a listener

Every wire-protocol config here binds to **`127.0.0.1:6514` by default**, so out of the
box only same-host senders can reach it.

- **Syslog over TCP has no authentication.** Anyone who can reach the port can write log
  lines, including forged `sshd` entries that fire the brute-force alert, or bury a real
  attack in noise.
- **Port 6514 is the IANA syslog-over-TLS port, but these listeners are plaintext** unless
  you configure TLS. Don't assume encryption because of the port number.
- **Remote senders:** bind to a **private** interface IP (the `address:` line in Vector's
  config, `SYSLOG_LISTEN_ADDR=10.0.0.5:6514` for the OTel gateway, `SYSLOG_BIND_ADDR` for Fluentd, the `Listen` line for
  Fluent Bit). Never use `0.0.0.0` on an internet-facing host. Restrict the port to known
  sender IPs with a firewall or security group.
- **TLS (Path C):** uncomment the `tls:` block under the `syslog` receiver in
  `otel-gateway.yaml` and set `SYSLOG_TLS_CERT` / `SYSLOG_TLS_KEY`. Add
  `SYSLOG_TLS_CLIENT_CA` for mutual TLS, so only senders holding a cert signed by that CA
  can connect. Use `client_ca_file`, not `ca_file`: since otelcol-contrib 0.167 a server TLS
  block with `ca_file` but no `client_ca_file` is rejected at startup. Verified 2026-12-14
  on 0.167.0: TLS lines land, and plaintext connections to the TLS port are rejected.
- The OTel collector's own metrics endpoint (`:8888`) also binds to `127.0.0.1`.

### Path B — Vector (recommended)

**Wire-protocol:**
```bash
# Vector >= 0.57 (tested on 0.64.0) does not expand ${VAR} in config files, so
# credentials come from a secrets file built from the .env clickstack-setup wrote.
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
sudo install -m 600 -o vector clickstack-secrets.json /etc/vector/   # owner = the user Vector runs as

# Edit `mode:` and `address:` (CUSTOMIZE). Default tcp on 127.0.0.1:6514; for
# remote senders use a PRIVATE interface IP, see "Network exposure".
export SYSLOG_SERVICE_NAME=syslog   # optional; read at runtime by VRL get_env_var()

vector --config .claude/skills/clickstack-syslog/ingestion/vector.yaml
```
Point senders at this host:port — rsyslog example (`/etc/rsyslog.d/50-clickstack.conf`):
```
*.* @@<this-host>:6514
```

**SSH Auth (separate config, different source type):**
```bash
# Vector >= 0.57 (tested on 0.64.0) does not expand ${VAR} in config files, so
# credentials come from a secrets file built from the .env clickstack-setup wrote.
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
sudo install -m 600 -o vector clickstack-secrets.json /etc/vector/   # owner = the user Vector runs as

# Edit the `include:` path (CUSTOMIZE). Default /var/log/auth.log; /var/log/secure
# on RHEL/CentOS. Unparseable lines go to /var/log/vector/ssh_auth_dead_letter_*.log.
export SYSLOG_SERVICE_NAME=ssh-auth   # optional; read at runtime by VRL get_env_var()

vector --config .claude/skills/clickstack-syslog/ingestion/vector-ssh-auth.yaml
```

### Path B — Fluent Bit (K8s DaemonSets, wire-protocol only)

```bash
fluent-bit \
  -c .claude/skills/clickstack-syslog/ingestion/fluent-bit.conf \
  --parser .claude/skills/clickstack-syslog/ingestion/parsers.conf
```
Defaults to RFC 3164 — switch the `[INPUT]` Parser directive to `syslog-rfc5424`
for RFC 5424 senders. For SSH Auth via Fluent Bit, port the regex from
`vector-ssh-auth.yaml` into a `tail` input + regex parser (same pattern as
nginx/apache's `fluent-bit.conf`) — not provided as a separate file here.

### Path B — Fluentd (legacy environments, wire-protocol RFC 3164 only)

```bash
fluentd -c .claude/skills/clickstack-syslog/ingestion/fluentd.conf
```

### Path C — OTel Collector gateway (both variants, one config)

```bash
export CLICKHOUSE_HOST=abc123.us-east-1.aws.clickhouse.cloud
export CLICKHOUSE_USER=clickstack_ingest   # insert-only user from clickstack-setup — never `default`
export CLICKHOUSE_PASSWORD=<password>
export SYSLOG_LISTEN_ADDR=127.0.0.1:6514   # remote senders: a PRIVATE interface IP — see "Network exposure"
export SYSLOG_TIMEZONE=Local            # see the timezone warning below
export SSH_AUTH_LOG_PATH=/var/log/auth.log

otelcol-contrib --config .claude/skills/clickstack-syslog/ingestion/otel-gateway.yaml
```

One collector, two pipelines, one table — a `syslog` receiver for the TCP listener and a
`file_log` receiver for the auth-log tail, distinguished by `ServiceName`
(`syslog` / `ssh-auth`). Running only one variant means deleting the other pipeline from
`service.pipelines`, not running a second collector.

**Requirements and gotchas, all found during live validation:**

- Needs the **contrib** distro; validated on **0.167.0** (re-validated 2026-12-14; originally 0.156.0). Note `file_log` is the current
  name — `filelog` is a deprecated alias that logs a startup warning.
- **The table must exist before the collector starts.** `create_schema: false` means the
  exporter won't create it and hard-fails at startup on a missing or mismatched table.
- Writes over HTTPS **:8443**, the same interface `mcp-clickhouse` uses.
- The attribute mapping was built by observing the receiver's real output, not from docs:
  it emits `proc_id`/`msg_id` (snake_case), a numeric `facility` plus a separate
  `facility_text` name (the reverse of Path B's naming, so the config swaps them), and
  **no `severity_code` at all** — that's derived as `priority - facility*8`. The receiver
  also sets its own `SeverityText`/`SeverityNumber` using syslog-native values (`crit`/18)
  that conflict with `common/COMMON.md` §4, so the config overrides them.

> **⚠ Timezone: the two pipelines disagree by default.** RFC 3164 timestamps carry no
> timezone. The `syslog` receiver reads them as **UTC**; `file_log`'s parser reads them as
> **local**. On a non-UTC host that puts the two pipelines hours apart for the same
> instant and pushes wire data outside every recent-window alert. Set `SYSLOG_TIMEZONE`
> deliberately — `Local` matches the SSH pipeline. Not applicable to RFC 5424.

> **⚠ Replaying old logs silently destroys them.** The receiver back-dates a
> year-less BSD timestamp to the most recent *past* occurrence. Combined with the table's
> 30-day TTL, replaying an archive inserts every row and ClickHouse then drops the whole
> part immediately — while the exporter, the collector logs, and
> `otelcol_exporter_sent_log_records` all report success. Verified live: 20 rows in, 0
> rows left, no error anywhere. Raise or drop the TTL **before** any historical backfill.

**Dead letter:** the `routing` connector sends unparseable lines to a local file with
`Body` intact. It catches both pipelines — the syslog receiver emits a no-attribute record
for a line missing `<PRI>`, and `file_log`'s regex parser does the same for a non-match.

### Path A — OTel Collector → shared `otel_logs` (shelved, not offered)

`ingestion/otel-collector.yaml` and `schema/otel_materialized_cols.sql` target ClickStack's
managed OTLP endpoint and the **shared** `otel_logs` table. Feasible and officially
supported, but deliberately rejected: every log type would land in one table. Kept for
institutional memory; **not** presented as an option by the skill. Full research in
`otel-native-migration-feasibility.md`; decision in `spec.md` §2.

Note Path C does **not** inherit Path A's cross-log-type search or trace-correlation
benefit — same `Body`+`LogAttributes` shape, but a per-log-type table.

---

## Dashboard — Syslog Overview (16 tiles, both paths)

| Section | Tiles |
|---------|-------|
| KPIs | Total Events, Events/min, Error Rate % + alert, Critical/Emergency Count, Unique Hosts, Unique Apps |
| Volume/Severity | Events/min by Severity (stacked bar — the main reference-dashboard panel), Severity Distribution, Top Hosts, Top Apps, Recent Critical/Error Logs |
| SSH Auth | Failed Logins/min + alert, Auth Success vs Failure, Top Attacking IPs, Top Attempted Usernames, Auth by User |

SSH Auth tiles filter on `appname = 'sshd'` and will show empty for deployments
without SSH Auth ingestion active — that's expected, not a bug.

**Path C is at full parity: all 16 tiles, none omitted** (unlike `clickstack-nginx`'s
Path C, which loses two). Its tiles read `LogAttributes['hostname' | 'appname' | 'message']`
instead of typed columns, and the SSH tiles keep the same `regexpExtract`/`multiIf`
query-time extraction. Rollup-backed tiles still read a real typed `severity_code` column
off the MVs.

**Why the rollups keep `severity_code` rather than using `SeverityNumber`:** the core
`SeverityNumber` column is generally the better source on Path C (no map lookup, no cast),
and `SeverityNumber >= 17` is exactly equivalent to `severity_code <= 3`. But
`common/COMMON.md` §4 collapses two raw codes into one number (0 EMERG and 1 ALERT → 21;
2 CRIT and 3 ERR → 17), and two tiles need the finer scale — "Critical/Emergency Count"
(`severity_code <= 2`) and "Severity Distribution" (`GROUP BY severity_code`). So the raw
code is carried in the map and the rollups key on it.

### HyperDX limitations

Same general limitations as nginx/apache (see either README) — no geomap, no
multi-value stat, no dashboard template variables (Appname/Hostname/Severity
filtering from the Grafana reference is done via separate saved searches, not
in-dashboard dropdowns).

---

## Alerts

Identical on both paths — **full parity, no substitution needed** (unlike
`clickstack-nginx`'s Path C, where the P95 latency alert had no equivalent):

| Alert | Condition | Window |
|-------|-----------|--------|
| High Error Rate | > 5% of events at severity_code <= 3 (EMERG/ALERT/CRIT/ERR) | 5 minutes |
| SSH Brute-Force Spike | > 50 failed SSH logins (aggregate across all hosts) | 5 minutes |

The brute-force alert is aggregate-only, not per-host — a single alert tile
evaluates one scalar series, the same constraint nginx/apache's alerts operate
under. For a true per-host threshold (the original design intent per
`prompt_plan.md`), watch "Top Attacking IPs" during an active spike or create
one alert per host manually.

Both paths also document a **parse-failure** alert that can't be built through ClickStack
at all: the dead letter is a local file, not a table, so no tile or saved search can be
built over it. Each alerts file carries a Prometheus rule instead.

**If you live-fire these to prove they work**, two things that cost time otherwise:
HyperDX evaluates on FIXED clock-aligned windows (not a rolling last-N-minutes), so test
data must be clustered inside one window and kept flowing — a single batch ages out
between ticks. And on Path C the error-rate alert needs wire-protocol data: SSH failures
derive `severity_code` 4 (WARN), so they inflate the denominator without touching the
numerator and can't raise the error rate on their own.

Webhook wiring: call `clickstack_get_webhook` to list available destinations, then
set `webhookId` in the path's alerts file before executing `clickstack_save_alert`. There
is no API to create a webhook destination — that's a one-time manual step in the HyperDX
UI (`spec.md` Known Gaps §8).

---

## Data source registration (required for Search)

Same situation as clickstack-nginx/apache: dashboards/alerts work immediately via
`connectionId`, but HyperDX's Search tab needs the table registered as a
source. **This is per-table, so running both paths means two registrations** —
`logs.syslog` and `logs.syslog_otel_logs`. **Currently no working way to automate this** —
no MCP tool, and the
documented REST path (`POST /api/v2/sources`) 404s against this managed ClickStack
service today (likely a bug or rollout gap, not permanent — see
`setup/data_source_registration.md`, which also documents that the manual UI path
itself is confirmed fully functional). For now, this is a manual, one-time UI step:

1. Open the HyperDX UI (ClickHouse Cloud console → your service → the ClickStack/HyperDX tab)
2. **Team Settings → Sources** (or **Data Sources**) → **Add Source**
3. Database `logs`, table `syslog` (Path B) or `syslog_otel_logs` (Path C)
4. Key columns: Timestamp → `Timestamp`, Body → `Body`, Severity Text → `SeverityText`,
   **Service Name → `appname`** on Path B (NOT `ServiceName` — see note below)
5. Save

**Path C differs on the Service Name mapping.** `appname` is not a column on
`logs.syslog_otel_logs` — it's a `LogAttributes` entry — so it can't be selected as a key
column. Map **Service Name → `ServiceName`** there, accepting that it carries the pipeline
label (`syslog` / `ssh-auth`) rather than the emitting program. Program-level filtering is
still available via `LogAttributes['appname']` in queries, which every dashboard tile
already uses. This is a concrete, if minor, cost of Path C's map-based schema: the Search
tab's Service Name facet becomes less useful for syslog than it is on Path B.

**Why `appname`, not `ServiceName` (unlike nginx/apache):** nginx/apache's `ServiceName` column
genuinely identifies the emitting instance (set via an env var per deployment), so it's the right
fit for HyperDX's Service Name field there. For syslog, `ServiceName` is just a static
ingestion-pipeline label — `"syslog"` for every wire-protocol event and `"ssh-auth"` for every SSH
Auth event, regardless of whether the actual sender was `sshd`, `cron`, `kernel`, or `myapp`. It
can't distinguish individual programs. `appname` is the column that actually answers "what
produced this event," which is what the Service Name field is for. Same underlying rule as
nginx/apache (map Service Name to whatever answers "what produced this"), different column,
because syslog's schema has a real hostname/appname/ServiceName three-way split that nginx/apache
doesn't. The `ServiceName` column still exists and remains searchable/filterable directly in
HyperDX — it's just not the best fit for the dedicated Service Name facet.

**Severity Text caveat for the SSH Auth sub-variant:** `SeverityText` is correctly derived from
the real `severity_code` for wire-protocol syslog (5 tiers: FATAL/ERROR/WARN/INFO/DEBUG). For SSH
Auth specifically it's necessarily coarse — only ever `WARN` or `INFO`, since there's no `<PRI>`
to derive real severity from, so a single failed login and a 94-attempt brute-force burst both
show as `WARN`. That's an inherent ceiling of message-content heuristics, not a wrong column
choice — leave `SeverityText` mapped as-is; tightening it would mean changing the ingestion
heuristic (e.g. escalating to `ERROR` above a per-host failure-rate threshold), not remapping this
field.

---

## Manual execution (no MCPs)

Use the file set for your path:

| Step | Path B | Path C |
|------|--------|--------|
| 1. Schema | `schema/custom_table.sql`, then `schema/rollup_mvs.sql` | `schema/otel_gateway_table.sql`, then `schema/otel_gateway_rollup_mvs.sql` |
| 2. Dashboard | `mcp/dashboard.json` → "Syslog Overview" | `mcp/otel_gateway_dashboard.json` → "Syslog Overview (OTel Gateway)" |
| 3. Alerts | `mcp/alerts.json` | `mcp/otel_gateway_alerts.json` |
| 4. Ingestion | `ingestion/vector.yaml` + `vector-ssh-auth.yaml` (or fluent-bit / fluentd) | `ingestion/otel-gateway.yaml` (both variants) |

Run the SQL in the ClickHouse Cloud SQL editor; build the dashboard and alerts in the
HyperDX UI from the JSON files (replace `<connectionId>` placeholders first). On Path C
the schema step is not optional-ordered — the table must exist before the collector starts.

---

## Validation

After ingestion starts:

```sql
-- Confirm rows are arriving (substitute syslog_otel_logs on Path C)
SELECT count(), max(Timestamp) FROM logs.syslog;

-- Confirm MVs are populated
SELECT name, engine FROM system.tables
WHERE database = 'logs' AND name LIKE 'syslog%';
```

**Path C only — confirm both pipelines landed and their clocks agree.** A large gap
between the two `max(Timestamp)` values means `SYSLOG_TIMEZONE` is set wrong (see the
timezone warning above), not that one pipeline is down:

```sql
SELECT ServiceName, count(), min(Timestamp), max(Timestamp)
FROM logs.syslog_otel_logs GROUP BY ServiceName;
```

Run `test/validate.sql` for general tiles and `test/validate_ssh.sql` for the SSH
Auth section via `mcp-clickhouse run_query` to validate each dashboard tile
independently. **Both are written against Path B's typed columns** — on Path C, translate
each to `LogAttributes['...']` with explicit casts; the tile SQL in
`mcp/otel_gateway_dashboard.json` is the working reference for every field mapping.
Full-text search test (identical on both paths — `Body` holds the raw line either way):

```sql
SELECT count() FROM logs.syslog
WHERE lower(Body) LIKE '%authentication failure%';
```

`test/validate_ssh.sql` is designed to run against real data — load
`sample_logs/SSH.log` (genuine SSH brute-force log data, BSD syslog format) via
`vector-ssh-auth.yaml` rather than synthetic test rows, since the regex
extraction logic needs realistic message text to validate meaningfully.

---

## Extending this skill

- **RFC 5424 senders:** switch the RFC version in Step 2, and for Fluent Bit
  change the `[INPUT]` Parser directive to `syslog-rfc5424`. Fluentd's built-in
  `syslog` input covers RFC 3164 only — switch to Vector or Fluent Bit for 5424
  if you don't already run Fluentd. On Path C set `SYSLOG_PROTOCOL=rfc5424`; that also
  makes `SYSLOG_TIMEZONE` irrelevant (5424 timestamps carry an offset) and adds `msg_id`,
  `version`, and `structured_data` to `LogAttributes`.
- **Longer retention for SSH Auth:** edit the TTL interval in `custom_table.sql`
  (Path B) or `otel_gateway_table.sql` (Path C) — security-relevant logs often need
  longer retention than general syslog. On Path C this doubles as protection against the
  silent-replay-loss trap described above.
- **journald / auditd:** if a future skill covers these, it can reuse
  `otel_materialized_cols.sql`'s unprefixed key names (`hostname`, `appname`,
  `facility`, ...) directly per the naming principle established here. On Path C the same
  key names are already what `otel-gateway.yaml` writes into `LogAttributes`, so a
  journald/auditd pipeline landing in its own `<type>_otel_logs` table would be
  query-compatible with syslog's tiles.
- **Per-host brute-force alerting:** the current alert is aggregate-only; for
  true per-host thresholds, create one alert per known host manually, or extend
  `syslog_by_host_per_min` (Path B) / `syslog_otel_by_host_per_min` (Path C) with a
  dedicated `failed_ssh_logins` column and MV.
- **Add Path C for another log type:** apache and json-generic each need their own
  `<type>_otel_logs` table plus an additional pipeline on the same collector —
  deliberately deferred to a future phase, see `spec.md`'s Path C adoption plan.

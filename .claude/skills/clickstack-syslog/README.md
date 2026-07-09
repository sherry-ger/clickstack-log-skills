# clickstack-syslog

End-to-end syslog ingestion for ClickStack Cloud, with an SSH Auth sub-variant.

Invoke with: `set up syslog`, `ingest syslog logs`, `ssh auth logs`, `syslog clickstack`,
or any similar phrase.

**Status:** schema + all drafts authored; **nothing has been applied to or tested
against live ClickHouse Cloud yet** — same starting point nginx and apache went
through before their live validation pass. Treat every file here as correct in
intent, not yet proven.

---

## What this skill creates

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.syslog` — one table for both wire-protocol syslog and the SSH Auth sub-variant |
| **6 Materialized views** | 2 metadata rollups (HyperDX autocomplete) + 4 analytical rollups |
| **Ingestion configs** | Vector (recommended, two variants), Fluent Bit, Fluentd, OTel Collector |
| **Dashboard** | "Syslog Overview" — 16 tiles: 11 general + 5 SSH Auth section |
| **Alerts** | Error Rate >5% and SSH Brute-Force (>50 failed logins/5min) |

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

### Path B — Vector (recommended)

**Wire-protocol:**
```bash
export CLICKHOUSE_HOST=abc123.us-east-1.aws.clickhouse.cloud
export CLICKHOUSE_USER=default
export CLICKHOUSE_PASSWORD=<password>

export SYSLOG_LISTEN_ADDR=0.0.0.0:6514
export SYSLOG_MODE=tcp
export SYSLOG_SERVICE_NAME=syslog

vector --config .claude/skills/clickstack-syslog/ingestion/vector.yaml
```
Point senders at this host:port — rsyslog example (`/etc/rsyslog.d/50-clickstack.conf`):
```
*.* @@<this-host>:6514
```

**SSH Auth (separate config, different source type):**
```bash
export CLICKHOUSE_HOST=abc123.us-east-1.aws.clickhouse.cloud
export CLICKHOUSE_USER=default
export CLICKHOUSE_PASSWORD=<password>

export SSH_AUTH_LOG_PATH=/var/log/auth.log   # /var/log/secure on RHEL/CentOS
export SYSLOG_SERVICE_NAME=ssh-auth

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

### Path A — OTel Collector (trace correlation, wire-protocol only)

```bash
export CLICKSTACK_OTLP_ENDPOINT=https://abc123.us-east-1.aws.clickhouse.cloud:4318
export CLICKHOUSE_USER=default
export CLICKHOUSE_PASSWORD=<password>
export SYSLOG_LISTEN_ADDR=0.0.0.0:6514

otelcol-contrib --config .claude/skills/clickstack-syslog/ingestion/otel-collector.yaml
```
Path A writes to `otel_logs`, not `logs.syslog`. The materialized columns
(`schema/otel_materialized_cols.sql`) use their own generic names (not shared
with nginx/apache — different domain) but follow the same unprefixed-naming
principle for future syslog-family skills to reuse.

---

## Dashboard — Syslog Overview (16 tiles)

| Section | Tiles |
|---------|-------|
| KPIs | Total Events, Events/min, Error Rate % + alert, Critical/Emergency Count, Unique Hosts, Unique Apps |
| Volume/Severity | Events/min by Severity (stacked bar — the main reference-dashboard panel), Severity Distribution, Top Hosts, Top Apps, Recent Critical/Error Logs |
| SSH Auth | Failed Logins/min + alert, Auth Success vs Failure, Top Attacking IPs, Top Attempted Usernames, Auth by User |

SSH Auth tiles filter on `appname = 'sshd'` and will show empty for deployments
without SSH Auth ingestion active — that's expected, not a bug.

### HyperDX limitations

Same general limitations as nginx/apache (see either README) — no geomap, no
multi-value stat, no dashboard template variables (Appname/Hostname/Severity
filtering from the Grafana reference is done via separate saved searches, not
in-dashboard dropdowns).

---

## Alerts

| Alert | Condition | Window |
|-------|-----------|--------|
| High Error Rate | > 5% of events at severity_code <= 3 (EMERG/ALERT/CRIT/ERR) | 5 minutes |
| SSH Brute-Force Spike | > 50 failed SSH logins (aggregate across all hosts) | 5 minutes |

The brute-force alert is aggregate-only, not per-host — a single alert tile
evaluates one scalar series, the same constraint nginx/apache's alerts operate
under. For a true per-host threshold (the original design intent per
`prompt_plan.md`), watch "Top Attacking IPs" during an active spike or create
one alert per host manually.

Webhook wiring: call `clickstack_get_webhook` to list available destinations, then
set `webhookId` in `mcp/alerts.json` before executing `clickstack_save_alert`.

---

## Data source registration (required for Search)

Same situation as clickstack-nginx/apache: dashboards/alerts work immediately via
`connectionId`, but HyperDX's Search tab needs `logs.syslog` registered as a
source. **Currently no working way to automate this** — no MCP tool, and the
documented REST path (`POST /api/v2/sources`) 404s against this managed ClickStack
service today (likely a bug or rollout gap, not permanent — see
`setup/data_source_registration.md`, which also documents that the manual UI path
itself is confirmed fully functional). For now, this is a manual, one-time UI step:

1. Open the HyperDX UI (ClickHouse Cloud console → your service → the ClickStack/HyperDX tab)
2. **Team Settings → Sources** (or **Data Sources**) → **Add Source**
3. Database `logs`, table `syslog`
4. Key columns: Timestamp → `Timestamp`, Body → `Body`, Severity Text → `SeverityText`,
   **Service Name → `appname`** (NOT `ServiceName` — see note below)
5. Save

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

1. **Schema:** run `schema/custom_table.sql` then `schema/rollup_mvs.sql` in the
   ClickHouse Cloud SQL editor.
2. **Dashboard:** create "Syslog Overview" in HyperDX UI using `mcp/dashboard.json`
   as a reference (replace `<connectionId>` placeholders first).
3. **Alerts:** create alerts in HyperDX UI using `mcp/alerts.json` as reference.
4. **Ingestion:** deploy the chosen config file(s) with env vars set.

---

## Validation

After ingestion starts:

```sql
-- Confirm rows are arriving
SELECT count(), max(Timestamp) FROM logs.syslog;

-- Confirm MVs are populated
SELECT name, count() AS rows FROM system.tables
WHERE database = 'logs' AND name LIKE 'syslog%';
```

Run `test/validate.sql` for general tiles and `test/validate_ssh.sql` for the SSH
Auth section via `mcp-clickhouse run_query` to validate each dashboard tile
independently. Full-text search test:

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
  if you don't already run Fluentd.
- **Longer retention for SSH Auth:** edit the TTL interval in `custom_table.sql`
  — security-relevant logs often need longer retention than general syslog.
- **journald / auditd:** if a future skill covers these, it can reuse
  `otel_materialized_cols.sql`'s unprefixed key names (`hostname`, `appname`,
  `facility`, ...) directly per the naming principle established here.
- **Per-host brute-force alerting:** the current alert is aggregate-only; for
  true per-host thresholds, create one alert per known host manually, or extend
  `syslog_by_host_per_min` with a dedicated `failed_ssh_logins` column and MV.

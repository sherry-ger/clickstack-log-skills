# clickstack-syslog

End-to-end syslog ingestion for ClickStack Cloud, with an SSH Auth sub-variant.

Invoke with: `set up syslog`, `ingest syslog logs`, `ssh auth logs`, `syslog clickstack`,
or any similar phrase.

Same model as `clickstack-nginx`: one table on ClickStack's canonical `otel_logs` schema.
Every agent writes the parsed syslog fields into `LogAttributes`, and ClickHouse derives typed
columns from them, including the SSH user, auth result and source IP.

```
 wire syslog (TCP/UDP, <PRI>)          /var/log/auth.log | /var/log/secure
   ├─ Vector (vector.yaml) ───────┐      ├─ Vector (vector-ssh-auth.yaml) ─┐
   ├─ Fluent Bit ─────────────────┤      └─ OTel Collector (file_log) ─────┤
   ├─ Fluentd (RFC 3164) ─────────┤                                        │
   └─ OTel Collector (syslog) ────┤   same LogAttributes keys              │
                                  ▼   (schema/custom_table.sql)            ▼
        logs.syslog (canonical otel_logs + typed MATERIALIZED columns, incl. ssh_* / client_ip)
                                  │
                                  ├─ MVs → kv/key rollups, events/host/errors per min, top senders, ip_hourly
                                  ▼
          HyperDX source "syslog_ssh" · "Syslog Overview" dashboard · 2 alerts
```

**Status (2026-12-15, K4): live-validated.** All five configs produced identical typed columns
from the same input, SSH columns match a ground truth, all 16 tiles run, Search works, and the
IP-hunting rollup is populated.

---

## What this skill creates

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.syslog` — canonical ClickStack `otel_logs` schema + 13 typed MATERIALIZED columns, both variants |
| **7 Materialized views** | 2 metadata rollups (HyperDX autocomplete) + 4 analytical rollups + IP-hunting rollup |
| **Ingestion configs** | Vector (two configs), Fluent Bit, Fluentd, OTel Collector (one config, both variants) |
| **Dashboard** | "Syslog Overview" — 16 tiles: 11 general + 5 SSH Auth section |
| **Alerts** | Error Rate >5% and SSH Brute-Force (>50 failed logins/5min), plus a Prometheus dead-letter rule for the OTel Collector |

**Data source registration:** the skill registers `logs.syslog` as a HyperDX data source with
`clickstack_save_source`, so it shows up in **Search**. See "Data source registration" below.

**Reference note:** the main dashboard follows a Grafana "Syslog Dashboard" screenshot the
user provided: filters on Appname/Hostname/Severity + free-text Query, a severity-stacked
count panel, and a Time/appname/hostname/severity_code/message table. The SSH Auth section is
an addition on top.

---

## Two variants, one table

| | Wire-protocol syslog | SSH Auth |
|---|---|---|
| **Source** | Network listener (rsyslog/syslog-ng forward RFC 3164/5424 over UDP/TCP) | Direct file tail: `/var/log/auth.log` or `/var/log/secure` |
| **Has `<PRI>` prefix?** | Yes — facility/severity decoded from it | No — the local log daemon writes these without it |
| **`facility` / `facility_code` / `priority`** | From `<PRI>` | `''` / `0` / `0` |
| **`severity_code`** | From `<PRI>` | Heuristic: 4 for failed/invalid logins, else 6 |
| **`ServiceName`** | `syslog` (`SYSLOG_SERVICE_NAME`) | `ssh-auth` |
| **Agents** | Vector, Fluent Bit, Fluentd, OTel Collector | Vector (`vector-ssh-auth.yaml`), OTel Collector |

The SSH columns (`ssh_auth_result`, `ssh_user`, `client_ip`) are derived in ClickHouse from
`message` on any `appname = 'sshd'` row. A wire-forwarded sshd line gets them too, not only the
auth.log tail.

---

## Prerequisites

- **ClickHouse Cloud** service running (HTTPS, port 8443)
- **mcp-clickhouse** connected with `CLICKHOUSE_ALLOW_WRITE_ACCESS=true`
- **ClickStack MCP** connected (optional — skill degrades gracefully without it)
- Run `clickstack-setup` first to validate both connections and create the `logs` database

---

## Schema overview

`logs.syslog` = `common/schema/otel_logs_base.sql` (`__TABLE__` → `syslog`) + `schema/custom_table.sql`.
The base gives `Timestamp`, `ServiceName`, `SeverityText`/`SeverityNumber`, `Body` (the raw line,
text-indexed), `LogAttributes`, `ResourceAttributes` and the HyperDX helper columns. TTL 30 days.

Typed columns, all `MATERIALIZED` from `LogAttributes` (agents never send them):

| `LogAttributes` key | Column | Type | Notes |
|---|---|---|---|
| `hostname` | `hostname` | `LowCardinality(String)` | Sending host |
| `appname` | `appname` | `LowCardinality(String)` | Sending program (`sshd`, `CRON`, …) |
| `procid` | `procid` | `LowCardinality(String)` | `''` when absent |
| `msgid` | `msgid` | `LowCardinality(String)` | RFC 5424 only |
| `facility` | `facility` | `LowCardinality(String)` | Name, e.g. `auth` |
| `facility_code` | `facility_code` | `UInt8` | 0–23 |
| `priority` | `priority` | `UInt8` | Raw PRI 0–191 |
| `severity_code` | `severity_code` | `UInt8` | Syslog 0–7. **Defaults to 6 when missing**: 0 would read as EMERG |
| `structured_data` | `structured_data` | `String` | RFC 5424 SD |
| `message` | `message` | `String` | Text after the header (`Body` is the whole raw line) |
| (derived) | `ssh_auth_result` | `LowCardinality(String)` | `failure` / `success` / `invalid_user` / `''` |
| (derived) | `ssh_user` | `String` | Target user of a failed/accepted/invalid-user line |
| (derived) | `client_ip` | `IPv6` | Peer IP of any sshd `<ip> port <n>` line; `::` otherwise |

**Indexes:** text on `message` (plus the base `Body` text index), set on `hostname`/`appname`
(200) and `severity_code` (8), and `idx_timestamp` minmax from the base schema. The canonical
`ORDER BY` no longer sorts by hostname/appname; the set indexes cover those filters.

### Materialized views

| MV | Engine | Feeds |
|----|--------|-------|
| `syslog_kv_rollup_15m` | SummingMergeTree | HyperDX value autocomplete |
| `syslog_key_rollup_15m` | SummingMergeTree | HyperDX key autocomplete |
| `syslog_events_per_min` | AggregatingMergeTree | Volume + severity-stacked tiles, error-rate alert |
| `syslog_by_host_per_min` | AggregatingMergeTree | Top Hosts / Top Apps tiles |
| `syslog_errors_per_min` | AggregatingMergeTree | Error breakdown |
| `syslog_top_senders_per_hour` | AggregatingMergeTree | (reserved; buckets per minute despite the name) |
| `syslog_ip_hourly` | AggregatingMergeTree | IP hunting: hours each SSH peer IP was seen (90 days) |

Every MV carries `DEFINER = clickstack_mv_definer SQL SECURITY DEFINER`. Without it, inserts
from the insert-only `clickstack_ingest` user fail with code 497 while the base-table write
still lands.

---

## Ingestion

### Network exposure — read before exposing a listener

Every wire-protocol config binds to **`127.0.0.1:6514` by default**, so out of the box only
same-host senders can reach it.

- **Syslog over TCP has no authentication.** Anyone who can reach the port can write log
  lines, including forged `sshd` entries that fire the brute-force alert, or bury a real
  attack in noise.
- **Port 6514 is the IANA syslog-over-TLS port, but these listeners are plaintext** unless
  you configure TLS. Don't assume encryption because of the port number.
- **Remote senders:** bind to a **private** interface IP (the `address:` line in Vector's
  config, `SYSLOG_LISTEN_ADDR=10.0.0.5:6514` for the OTel Collector, `SYSLOG_BIND_ADDR` for
  Fluentd, the `Listen` line for Fluent Bit). Never use `0.0.0.0` on an internet-facing host.
  Restrict the port to known sender IPs with a firewall or security group.
- **TLS (OTel Collector):** uncomment the `tls:` block under the `syslog` receiver in
  `otel-gateway.yaml` and set `SYSLOG_TLS_CERT` / `SYSLOG_TLS_KEY`. Add `SYSLOG_TLS_CLIENT_CA`
  for mutual TLS. Use `client_ca_file`, not `ca_file`: since otelcol-contrib 0.167 a server TLS
  block with `ca_file` but no `client_ca_file` is rejected at startup.
- The OTel Collector's own metrics endpoint (`:8888`) also binds to `127.0.0.1`.

Point senders at the listener — rsyslog example (`/etc/rsyslog.d/50-clickstack.conf`):
```
*.* @@<this-host>:6514
```

### Vector (recommended)

```bash
# Vector >= 0.57 (tested on 0.64.0) does not expand ${VAR} in config files, so
# credentials come from a secrets file built from the .env clickstack-setup wrote.
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
sudo install -m 600 -o vector clickstack-secrets.json /etc/vector/   # owner = the user Vector runs as

# Wire-protocol: edit `mode:` and `address:` (CUSTOMIZE). Default tcp on 127.0.0.1:6514.
export SYSLOG_SERVICE_NAME=syslog   # optional; read at runtime by VRL get_env_var()
vector --config .claude/skills/clickstack-syslog/ingestion/vector.yaml

# SSH Auth: edit the `include:` path (CUSTOMIZE). Default /var/log/auth.log;
# /var/log/secure on RHEL/CentOS. Unparseable lines go to /var/log/vector/ssh_auth_dead_letter_*.log.
vector --config .claude/skills/clickstack-syslog/ingestion/vector-ssh-auth.yaml
```

### Fluent Bit (K8s DaemonSets, wire-protocol only)

```bash
fluent-bit \
  -c .claude/skills/clickstack-syslog/ingestion/fluent-bit.conf \
  --parser .claude/skills/clickstack-syslog/ingestion/parsers.conf
```
Defaults to RFC 3164 — switch the `[INPUT]` Parser directive to `syslog-rfc5424` for RFC 5424
senders. Update the absolute `script` path to `severity.lua`. For SSH Auth, use Vector or the
OTel Collector.

### Fluentd (legacy environments, wire-protocol RFC 3164 only)

```bash
fluentd -c .claude/skills/clickstack-syslog/ingestion/fluentd.conf
```

### OTel Collector (both variants, one config)

```bash
export CLICKHOUSE_HOST=abc123.us-east-1.aws.clickhouse.cloud
export CLICKHOUSE_USER=clickstack_ingest   # insert-only user from clickstack-setup — never `default`
export CLICKHOUSE_PASSWORD=<password>
export SYSLOG_LISTEN_ADDR=127.0.0.1:6514   # remote senders: a PRIVATE interface IP — see "Network exposure"
export SYSLOG_TIMEZONE=Local               # see the timezone warning below
export SSH_AUTH_LOG_PATH=/var/log/auth.log

otelcol-contrib --config .claude/skills/clickstack-syslog/ingestion/otel-gateway.yaml
```

One collector, two pipelines (`syslog` TCP receiver + `file_log` auth-log tail), both writing
`logs.syslog`, distinguished by `ServiceName` (`syslog` / `ssh-auth`). To run one variant, delete
the other pipeline from `service.pipelines`.

**Requirements and gotchas, all found during live validation:**

- Needs the **contrib** distro; validated on **0.167.0**. `file_log` is the current receiver
  name — `filelog` is a deprecated alias that logs a startup warning.
- **The table must exist before the collector starts.** `create_schema: false` means the
  exporter won't create it and hard-fails at startup on a missing table.
- The receiver emits `proc_id`/`msg_id`, a numeric `facility` plus a `facility_text` name, and
  **no severity code**. The config renames and swaps these to the table's keys and derives
  `severity_code = priority - facility*8`. It also overrides the receiver's syslog-native
  `SeverityText`/`SeverityNumber` with the `common/COMMON.md` §4 mapping.

> **⚠ Timezone: the two pipelines disagree by default.** RFC 3164 timestamps carry no
> timezone. The `syslog` receiver reads them as **UTC**; `file_log`'s parser reads them as
> **local**. On a non-UTC host that puts the two pipelines hours apart for the same instant
> and pushes wire data outside every recent-window alert. Set `SYSLOG_TIMEZONE` deliberately —
> `Local` matches the SSH pipeline. Not applicable to RFC 5424.

> **⚠ Replaying old logs silently destroys them.** The receiver back-dates a year-less BSD
> timestamp to the most recent *past* occurrence. With the 30-day TTL, replaying an archive
> inserts every row and ClickHouse then drops the part immediately, while the exporter and
> `otelcol_exporter_sent_log_records` report success. Raise or drop the TTL **before** any
> historical backfill.

**Dead letter:** the `routing` connector sends unparseable lines (no `<PRI>`, or a `file_log`
regex miss) to a local file with `Body` intact.

OTLP into the shared, managed `default.otel_logs` table is not offered (`spec.md` §2).

---

## IP hunting (single IP or CIDR)

RunReveal's design, same as nginx/apache: no projection and no index on `client_ip`. The
`syslog_ip_hourly` rollup (one row per IP, hour and `ServiceName`, sorted by `client_ip`, kept 90
days) answers "when was this IP or range seen?", then `idx_timestamp` prunes the raw read to
those hours. Only sshd lines have a `client_ip`.

```sql
-- Step 1: when was this range seen?
WITH IPv4CIDRToRange(toIPv4('198.51.100.0'), 24) AS r
SELECT Timestamp AS hour, ServiceName, sum(count) AS hits
FROM logs.syslog_ip_hourly
WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2)
GROUP BY hour, ServiceName ORDER BY hour;

-- Step 2: raw sshd rows, only in those hours
WITH IPv4CIDRToRange(toIPv4('198.51.100.0'), 24) AS r
SELECT Timestamp, hostname, client_ip, ssh_auth_result, ssh_user, message
FROM logs.syslog
WHERE toStartOfHour(Timestamp) IN (
        SELECT Timestamp FROM logs.syslog_ip_hourly
        WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2))
  AND client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2)
ORDER BY Timestamp DESC LIMIT 1000;
```

- Single IP: `client_ip = toIPv6('198.51.100.7')`. IPv6 CIDR:
  `client_ip BETWEEN (IPv6CIDRToRange(toIPv6('2001:db8::'), 32)).1 AND (…).2`.
- **Gotcha:** `isIPAddressInRange(toString(client_ip), '10.0.0.0/8')` returns 0 for IPv4,
  because the stored form is `::ffff:10.x.x.x`. Use the range form above.
- Never put `ngrambf_v1` / `tokenbf_v1` / text indexes on an `IPv6` column: before 26.10 they
  silently drop matches.

---

## Dashboard — Syslog Overview (16 tiles)

| Section | Tiles |
|---------|-------|
| KPIs | Total Events, Events/min, Error Rate % + alert, Critical/Emergency Count, Unique Hosts, Unique Apps |
| Volume/Severity | Events/min by Severity (stacked bar), Severity Distribution, Top Hosts, Top Apps, Recent Critical/Error Logs |
| SSH Auth | Failed Logins/min + alert, Auth Success vs Failure, Top Attacking IPs, Top Attempted Usernames, Auth by User |

SSH Auth tiles filter on `appname = 'sshd'` and read the typed `ssh_auth_result` / `ssh_user` /
`client_ip` columns. "Failed" means any `Failed <method>` line (password, publickey, none).
They show empty without sshd data — expected, not a bug.

### HyperDX limitations

No geomap, no multi-value stat, no dashboard template variables (Appname/Hostname/Severity
filtering from the Grafana reference is done in Search or via saved searches).

---

## Alerts

| Alert | Condition | Window |
|-------|-----------|--------|
| High Error Rate | > 5% of events at severity_code <= 3 (EMERG/ALERT/CRIT/ERR) | 5 minutes |
| SSH Brute-Force Spike | > 50 failed SSH logins (aggregate across all hosts) | 5 minutes |

The brute-force alert is aggregate-only: one alert tile evaluates one scalar series. For a
per-host threshold, watch "Top Attacking IPs" during a spike or create one alert per host.

Parse failures can't be alerted through ClickStack: the dead letters are local files, not
tables. `mcp/alerts.json` carries a Prometheus rule for the OTel Collector's dead letter. Vector's
SSH dead letter (`/var/log/vector/ssh_auth_dead_letter_*.log`) has no metric; watch the file.

**If you live-fire these:** HyperDX evaluates FIXED clock-aligned windows, so test data must be
clustered inside one window and kept flowing. SSH failures have `severity_code` 4 (WARN), so
they inflate the error-rate denominator without touching the numerator.

Webhook wiring: call `clickstack_get_webhook` to list destinations, then set `webhookId` in
`mcp/alerts.json` before `clickstack_save_alert`. Creating a webhook destination is a manual
step in the HyperDX UI (`spec.md` Known Gaps §8).

---

## Data source registration (required for Search)

Dashboards and alerts work immediately via `connectionId`, but HyperDX's Search tab needs
`logs.syslog` registered as a source. The skill does it with `clickstack_save_source` (SKILL.md
Step 4). Mappings: Timestamp → `Timestamp`, Body → `Body`, default search (implicit) column →
`Body`, Severity Text → `SeverityText`, event attributes → `LogAttributes`, resource attributes →
`ResourceAttributes`, and **Service Name → `appname`** (not `ServiceName`).

Manual fallback (no MCP, or the tool errors):

1. Open the HyperDX UI (ClickHouse Cloud console → your service → the ClickStack/HyperDX tab)
2. **Team Settings → Sources** → **Add Source**
3. Database `logs`, table `syslog`
4. Set the mappings above, including the default search column `Body`
5. Save

**Why `appname`, not `ServiceName`:** for syslog, `ServiceName` is a static pipeline label
(`syslog` or `ssh-auth`) regardless of whether the sender was `sshd`, `cron` or `kernel`.
`appname` answers "what produced this event", which is what the Service Name facet is for.
`ServiceName` is still searchable directly.

**Severity Text for SSH Auth** is coarse (only `WARN` or `INFO`): there's no `<PRI>`, so a single
failed login and a 94-attempt burst both show `WARN`. Use `ssh_auth_result` for anything finer.

---

## Manual execution (no MCPs)

1. **Schema:** in the ClickHouse Cloud SQL editor and in this order, run
   `common/schema/otel_logs_base.sql` (`__TABLE__` → `syslog`), then `schema/custom_table.sql`,
   then `schema/rollup_mvs.sql`. The table must exist before any agent starts.
2. **Dashboard:** create "Syslog Overview" in the HyperDX UI from `mcp/dashboard.json`
   (replace `<connectionId>` placeholders first).
3. **Alerts:** create them from `mcp/alerts.json`.
4. **Ingestion:** deploy the chosen config(s) with env vars set.

---

## Validation

```sql
-- Rows arriving and parsed (unparsed must be 0)
SELECT ServiceName, count(), max(Timestamp), countIf(hostname = '') AS unparsed
FROM logs.syslog GROUP BY ServiceName;

-- The 15 objects exist
SELECT name, engine FROM system.tables WHERE database = 'logs' AND name LIKE 'syslog%';
```

With the OTel Collector running both pipelines, a large gap between the two `max(Timestamp)`
values means `SYSLOG_TIMEZONE` is wrong, not that a pipeline is down.

Run `test/validate.sql` (general tiles) and `test/validate_ssh.sql` (SSH Auth tiles) via
`mcp-clickhouse run_query`. `validate_ssh.sql` is meant for real data: load the repo's
`sample_logs/SSH.log` via `vector-ssh-auth.yaml`.

---

## Extending this skill

- **RFC 5424 senders:** switch the RFC version in Step 2; for Fluent Bit change the `[INPUT]`
  Parser to `syslog-rfc5424`; for the OTel Collector set `SYSLOG_PROTOCOL=rfc5424` (which also
  makes `SYSLOG_TIMEZONE` irrelevant). Fluentd's `syslog` input covers RFC 3164 only.
- **Longer retention for SSH Auth:** change the TTL in `otel_logs_base.sql` before creating the
  table (`ALTER TABLE logs.syslog MODIFY TTL …` afterwards). `syslog_ip_hourly` already keeps 90
  days.
- **SSH Auth via Fluent Bit / Fluentd:** add a `tail` input with the regex from
  `vector-ssh-auth.yaml` and emit the same `LogAttributes` keys. The SSH columns need nothing.
- **journald / auditd:** a future skill can reuse these key names (`hostname`, `appname`,
  `facility`, …) so its tables are query-compatible with syslog's tiles.
- **Per-host brute-force alerting:** create one alert per host, or add a `failed_ssh_logins`
  column to `syslog_by_host_per_min`.

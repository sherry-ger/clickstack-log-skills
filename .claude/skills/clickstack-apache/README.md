# clickstack-apache

End-to-end Apache HTTP Server access log ingestion for ClickStack Cloud.

Invoke with: `set up apache logs`, `ingest apache access logs`, `apache clickstack`, or any similar phrase.

**Status:** schema + all drafts authored; **nothing has been applied to or tested
against live ClickHouse Cloud yet** (deliberate — schema/dashboard authoring came
first, live validation is a separate follow-up). Every file here should be treated
the way clickstack-nginx's Phase A drafts were: correct in intent, not yet proven.

---

## What this skill creates

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.apache_access` — typed columns for all Apache combined log fields |
| **6 Materialized views** | 2 metadata rollups (HyperDX autocomplete) + 4 analytical rollups |
| **Ingestion configs** | Vector (recommended), Fluent Bit, Fluentd, OTel Collector |
| **Dashboard** | "Apache Overview" — 20 tiles across 5 sections |
| **Alerts** | Error Rate >5% and P95 Latency >2000ms (5-min windows) |

**Not automated — a required manual step (same as nginx):** registering
`logs.apache_access` as a HyperDX data source, so it shows up in the **Search**
tab. The REST API that's supposed to support this currently doesn't work against
managed ClickStack — looks like a bug, not a permanent limitation. This is a real
gap in the "point at your logs and it works" promise, not a minor rough edge. See
"Data source registration" below.

**Reference note:** the Grafana dashboard originally used as a starting reference
(`20465_rev1.json`, "Apache HTTP server") is a Prometheus mod_status exporter
dashboard — it measures live process state (workers, scoreboard, CPU load), not
access-log fields. None of those panels exist here; this dashboard follows the
access-log pattern established for nginx instead. Only "Load" and "Response time"
concepts from that reference translate, and Response time needs `%D` in your
Apache LogFormat.

---

## Prerequisites

- **ClickHouse Cloud** service running (HTTPS, port 8443)
- **mcp-clickhouse** connected with `CLICKHOUSE_ALLOW_WRITE_ACCESS=true`
- **ClickStack MCP** connected (optional — skill degrades gracefully without it)
- Run `clickstack-setup` first to validate both connections and create the `logs` database

---

## Schema overview

### `logs.apache_access` (Path B — custom table)

| Column | Type | Notes |
|--------|------|-------|
| `Timestamp` | `DateTime64(9)` | Event time from log |
| `ServiceName` | `LowCardinality(String)` | Set via `APACHE_SERVICE_NAME` env var |
| `SeverityText` | `LowCardinality(String)` | Derived: 5xx→ERROR, 4xx→WARN, else INFO |
| `Body` | `String` | Original raw log line — full-text indexed |
| `remote_addr` | `IPv4` | Client IP |
| `request_method` | `LowCardinality(String)` | GET, POST, etc. |
| `request_uri` | `String` | Path + query string |
| `status` | `UInt16` | HTTP status code |
| `body_bytes_sent` | `UInt64` | Response size in bytes |
| `request_time_us` | `UInt32` | Microseconds (0 unless `%D` is in your LogFormat) |
| `http_host` | `LowCardinality(String)` | Virtual host (empty unless `vhost_combined` format) |
| `http_user_agent` | `String` | User-Agent header |
| `http_referer` | `String` | Referer header |
| `TraceId` / `SpanId` | `String` | OTel trace context (empty if not configured) |

Unlike nginx, there is **no `upstream_response_time` column** — that's an
nginx-specific reverse-proxy concept with no Apache equivalent.

**TTL:** 30 days (configurable — see `schema/custom_table.sql`)
**Indexes:** full-text on `Body`, `LogAttributes` key/value, `TraceId`, text on
`request_uri`, bloom_filter on `remote_addr`, set on `status`, minmax on `request_time_us`
— all verified against ClickStack's own `otel_logs` schema from the start (see
`common/COMMON.md` §3/§5), unlike nginx's schema which needed a live correction.

### Materialized views

| MV | Engine | Feeds |
|----|--------|-------|
| `apache_access_kv_rollup_15m` | SummingMergeTree | HyperDX value autocomplete |
| `apache_access_key_rollup_15m` | SummingMergeTree | HyperDX key autocomplete |
| `apache_requests_per_min` | AggregatingMergeTree | Request volume + error rate tiles |
| `apache_errors_per_min` | AggregatingMergeTree | Error breakdown tiles |
| `apache_latency_per_min` | AggregatingMergeTree | P95/P99 latency tiles |
| `apache_top_urls_per_hour` | AggregatingMergeTree | Top URLs tiles |

These follow ClickStack's MV registration convention (`Timestamp`/`count`/
`<fn>__<column>`, see `common/COMMON.md` §9) from the start — nginx's rollups
needed a live migration to reach this state; apache's don't.

---

## Ingestion paths

### Path B — Vector (recommended)

Reads Apache combined log format directly. Parses with `parse_apache_log`, maps
all fields to schema columns, derives severity from status code.

```bash
# Vector >= 0.57 (tested on 0.64.0) does not expand ${VAR} in config files, so
# credentials come from a secrets file built from the .env clickstack-setup wrote.
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
sudo install -m 600 -o vector clickstack-secrets.json /etc/vector/   # owner = the user Vector runs as

# Edit the `include:` path (CUSTOMIZE). Default /var/log/apache2/access.log;
# RHEL/CentOS/Fedora use /var/log/httpd/access_log.
export APACHE_SERVICE_NAME=apache   # optional; read at runtime by VRL get_env_var()

vector --config .claude/skills/clickstack-apache/ingestion/vector.yaml
```

No JSON log format variant is provided — Apache has no built-in JSON-escaping
`LogFormat` directive the way nginx does.

### Path B — Fluent Bit (K8s DaemonSets)

```bash
fluent-bit \
  -c .claude/skills/clickstack-apache/ingestion/fluent-bit.conf \
  --parser .claude/skills/clickstack-apache/ingestion/parsers.conf
```

Update the two absolute path placeholders in `fluent-bit.conf` (`Parsers_File` and `script`).

### Path B — Fluentd (legacy environments)

```bash
fluentd -c .claude/skills/clickstack-apache/ingestion/fluentd.conf
```

### Path A — OTel Collector (shelved)

> **Shelved — not offered by the skill.** Path A sends to ClickStack's shared `otel_logs`
> table, which this project rejected (`spec.md` §2). The config passes `otelcol-contrib
> validate` on 0.167.0 but has never sent live data. Kept for reference only.

```bash
export CLICKSTACK_OTLP_ENDPOINT=https://abc123.us-east-1.aws.clickhouse.cloud:4318
export CLICKHOUSE_USER=clickstack_ingest   # insert-only user from clickstack-setup — never `default`
export CLICKHOUSE_PASSWORD=<password>
export APACHE_LOG_PATH=/var/log/apache2/access.log

otelcol-contrib --config .claude/skills/clickstack-apache/ingestion/otel-collector.yaml
```

Path A writes to `otel_logs`, not `logs.apache_access`. The materialized columns
(`schema/otel_materialized_cols.sql`) use the same generic names as clickstack-nginx's
copy and are safe/idempotent to run alongside it — see `spec.md` §6.

---

## Dashboard — Apache Overview (20 tiles)

| Section | Tiles |
|---------|-------|
| KPIs | Total Requests, Avg Req/min, Error Rate % + alert, P95 Latency + alert, Unique Visitors, Bytes Sent, Bot Traffic % |
| Request Volume | Req/min by status category (stacked bar), Status distribution (table), Bytes over time |
| Errors | 5xx/min, 4xx/min |
| Top Lists | Top URLs, Top URLs by errors, Top IPs, Top UAs, Top Referers, By Host, Top Countries* |
| Log Explorer | Recent Error Logs |

*Top Countries requires GeoIP enrichment — not built into `vector.yaml` here by
default; port the commented block from `clickstack-nginx/ingestion/vector.yaml`.

### HyperDX limitations

Same as clickstack-nginx (see that skill's README) — no geomap, no multi-value
stat, no dashboard template variables. P95 Latency additionally requires `%D` in
your Apache LogFormat (combined format has no latency field at all).

---

## Alerts

| Alert | Condition | Window |
|-------|-----------|--------|
| High 5xx Error Rate | > 5% of requests return 5xx | 5 minutes |
| High P95 Latency | P95 > 2000ms | 5 minutes (requires `%D` in LogFormat) |

Webhook wiring: call `clickstack_get_webhook` to list available destinations, then
set `webhookId` in `mcp/alerts.json` before executing `clickstack_save_alert`.

---

## Data source registration (required for Search)

Same situation as clickstack-nginx: dashboards/alerts work immediately via
`connectionId`, but HyperDX's Search tab needs `logs.apache_access` registered as
a source. **Currently no working way to automate this** — no MCP tool, and the
documented REST path (`POST /api/v2/sources`) 404s against this managed ClickStack
service today (likely a bug or rollout gap, not permanent — see
`setup/data_source_registration.md`, revisit later). For now, this is a manual,
one-time UI step:

1. Open the HyperDX UI (ClickHouse Cloud console → your service → the ClickStack/HyperDX tab)
2. **Team Settings → Sources** (or **Data Sources**) → **Add Source**
3. Database `logs`, table `apache_access`
4. Key columns: Timestamp → `Timestamp`, Body → `Body`, Severity Text → `SeverityText`,
   Service Name → `ServiceName`
5. Save

---

## Manual execution (no MCPs)

1. **Schema:** run `schema/custom_table.sql` then `schema/rollup_mvs.sql` in the
   ClickHouse Cloud SQL editor.
2. **Dashboard:** create "Apache Overview" in HyperDX UI using `mcp/dashboard.json`
   as a reference (replace `<connectionId>` placeholders first).
3. **Alerts:** create alerts in HyperDX UI using `mcp/alerts.json` as reference.
4. **Ingestion:** deploy the chosen config file with env vars set.

---

## Validation

After ingestion starts:

```sql
-- Confirm rows are arriving
SELECT count(), max(Timestamp) FROM logs.apache_access;

-- Confirm MVs are populated
SELECT name, count() AS rows FROM system.tables
WHERE database = 'logs' AND name LIKE 'apache_%';
```

Run `test/validate.sql` queries via `mcp-clickhouse run_query` to validate each
dashboard tile independently. Full-text search test:

```sql
SELECT count() FROM logs.apache_access
WHERE lower(Body) LIKE '%api/v1%';
```

---

## Extending this skill

- **Add GeoIP enrichment:** port the commented `geoip_enrich`/`geoip_flatten`
  block from `clickstack-nginx/ingestion/vector.yaml`; tile #19 (Top Countries)
  will then return data.
- **Enable latency tiles:** add `%D` to your Apache `LogFormat` directive,
  uncomment the `request_time_us` line in `vector.yaml`. Tile #4 and alert #2 activate.
- **Enable http_host:** switch to `vhost_combined` LogFormat (`%v` prefix) and
  parse the extra field, or set a static `APACHE_SERVICE_HOST` value.
- **Multiple apache instances:** set different `APACHE_SERVICE_NAME` values per
  instance. Filter by `ServiceName` in HyperDX to see per-instance breakdowns.

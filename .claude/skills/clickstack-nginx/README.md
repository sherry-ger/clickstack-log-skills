# clickstack-nginx

End-to-end Nginx access log ingestion for ClickStack Cloud.

Invoke with: `set up nginx logs`, `ingest nginx access logs`, `nginx clickstack`, or any similar phrase.

---

## What this skill creates

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.nginx_access` — typed columns for all nginx combined log fields |
| **Dead letter table** | `logs.nginx_access_dead_letter` — local file sink (see vector.yaml) |
| **6 Materialized views** | 2 metadata rollups (HyperDX autocomplete) + 4 analytical rollups |
| **Ingestion configs** | Vector (recommended), Fluent Bit, Fluentd, OTel Collector |
| **Dashboard** | "Nginx Overview" — 20 tiles across 5 sections |
| **Alerts** | Error Rate >5% and P95 Latency >2000ms (5-min windows) |

**Not automated — a required manual step:** registering `logs.nginx_access` as a
HyperDX data source, so it shows up in the **Search** tab. There's no MCP tool for this,
and the REST API that's supposed to support it (`POST /api/v2/sources`) currently
doesn't work against managed ClickStack — looks like a bug, not an intentional
limitation (see `setup/data_source_registration.md`). The dashboard and alerts work
without it, but Search stays empty until you do it manually. This is a real gap in the
"point at your logs and it works" promise, not a minor rough edge — see
[Data source registration](#data-source-registration-required-for-search) below.

---

## Prerequisites

- **ClickHouse Cloud** service running (HTTPS, port 8443)
- **mcp-clickhouse** connected with `CLICKHOUSE_ALLOW_WRITE_ACCESS=true`
- **ClickStack MCP** connected (optional — skill degrades gracefully without it)
- Run `clickstack-setup` first to validate both connections and create the `logs` database

---

## Schema overview

### `logs.nginx_access` (Path B — custom table)

Typed columns for all nginx combined log fields:

| Column | Type | Notes |
|--------|------|-------|
| `Timestamp` | `DateTime64(9)` | Event time from log |
| `ServiceName` | `LowCardinality(String)` | Set via `NGINX_SERVICE_NAME` env var |
| `SeverityText` | `LowCardinality(String)` | Derived: 5xx→ERROR, 4xx→WARN, else INFO |
| `Body` | `String` | Original raw log line — full-text indexed |
| `remote_addr` | `IPv4` | Client IP |
| `request_method` | `LowCardinality(String)` | GET, POST, etc. |
| `request_uri` | `String` | Path + query string |
| `status` | `UInt16` | HTTP status code |
| `body_bytes_sent` | `UInt64` | Response size in bytes |
| `request_time` | `Float32` | Seconds (0 for combined format; needs `$request_time`) |
| `http_host` | `LowCardinality(String)` | Virtual host |
| `http_user_agent` | `String` | User-Agent header |
| `http_referer` | `String` | Referer header |
| `TraceId` / `SpanId` | `String` | OTel trace context (empty if not configured) |

**TTL:** 30 days (configurable — see `schema/custom_table.sql`)  
**Indexes:** full-text on `Body`, text on `request_uri`, bloom_filter on `remote_addr`, set on `status`, minmax on `request_time`

### Materialized views

| MV | Engine | Feeds |
|----|--------|-------|
| `nginx_access_kv_rollup_15m` | SummingMergeTree | HyperDX value autocomplete |
| `nginx_access_key_rollup_15m` | SummingMergeTree | HyperDX key autocomplete |
| `nginx_requests_per_min` | SummingMergeTree | Request volume + error rate tiles |
| `nginx_errors_per_min` | SummingMergeTree | Error breakdown tiles |
| `nginx_latency_per_min` | AggregatingMergeTree | P95/P99 latency tiles |
| `nginx_top_urls_per_hour` | SummingMergeTree | Top URLs tiles |

---

## Ingestion paths

### Path B — Vector (recommended)

Reads nginx combined log format directly. Parses with `parse_nginx_log`, maps all
fields to schema columns, derives severity from status code.

**Dead letter handling:** parse failures are routed to a local file
(`/var/log/vector/nginx_dead_letter_YYYY-MM-DD.log`) rather than dropped or sent to
ClickHouse. A `clickstack_nginx_parse_errors_total` Prometheus counter is emitted at
`localhost:8686/metrics`.

```bash
# Required
export CLICKHOUSE_HOST=abc123.us-east-1.aws.clickhouse.cloud
export CLICKHOUSE_USER=default
export CLICKHOUSE_PASSWORD=<password>

# Optional
export NGINX_LOG_PATH=/var/log/nginx/access.log   # default
export NGINX_SERVICE_NAME=nginx                    # default

vector --config .claude/skills/clickstack-nginx/ingestion/vector.yaml
```

**JSON log format variant:** see the commented section at the bottom of `vector.yaml`.
Two sub-cases: separate fields (configure `log_format json_access` in nginx.conf — recommended)
or combined `request` field (uses `split()` not regex for throughput).

### Path B — Fluent Bit (K8s DaemonSets)

```bash
fluent-bit \
  -c .claude/skills/clickstack-nginx/ingestion/fluent-bit.conf \
  --parser .claude/skills/clickstack-nginx/ingestion/parsers.conf
```

Update the two absolute path placeholders in `fluent-bit.conf` (`Parsers_File` and `script`).

### Path B — Fluentd (legacy environments)

```bash
fluentd -c .claude/skills/clickstack-nginx/ingestion/fluentd.conf
```

Fluentd is recommended only for environments that already run it. Use Vector for new deployments.

### Path A — OTel Collector (trace correlation)

```bash
export CLICKSTACK_OTLP_ENDPOINT=https://abc123.us-east-1.aws.clickhouse.cloud:4318
export CLICKHOUSE_USER=default
export CLICKHOUSE_PASSWORD=<password>
export NGINX_LOG_PATH=/var/log/nginx/access.log

otelcol-contrib --config .claude/skills/clickstack-nginx/ingestion/otel-collector.yaml
```

Path A writes to `otel_logs`, not `logs.nginx_access`. Dashboard tile SQL will need
adjusting for the `otel_logs` schema.

---

## Dashboard — Nginx Overview (20 tiles)

| Section | Tiles |
|---------|-------|
| KPIs | Total Requests, Req/min, Error Rate % + alert, P95 Latency + alert, Unique Visitors, Bytes Sent, Bot Traffic % |
| Request Volume | Req/min by status category (stacked area), Status distribution (bar), Bytes over time |
| Errors | 5xx/min, 4xx/min |
| Top Lists | Top URLs, Top URLs by errors, Top IPs, Top UAs, Top Referers, By Host, Top Countries* |
| Log Explorer | Recent Error Logs |

*Top Countries requires the GeoIP dictionary from `common/enrichment/geoip.sql`.

### HyperDX limitations

- No geomap — Top Countries uses a table instead
- No multi-value stat — 7 individual KPI tiles instead of one grouped panel
- No latency heatmap — P95 timeseries tiles removed (combined format has no `request_time`)
- No dashboard template variables — filter by host/service requires separate saved searches

---

## Alerts

| Alert | Condition | Window |
|-------|-----------|--------|
| High 5xx Error Rate | > 5% of requests return 5xx | 5 minutes |
| High P95 Latency | P95 > 2000ms | 5 minutes (requires extended log format) |

Webhook wiring: call `clickstack_get_webhook` to list available destinations, then
set `webhook_id` in `mcp/alerts.json` before executing `clickstack_save_alert`.

---

## Manual execution (no MCPs)

If MCPs are not available, execute steps manually:

1. **Schema:** run `schema/custom_table.sql` then `schema/rollup_mvs.sql` in the
   ClickHouse Cloud SQL editor.
2. **Dashboard:** create "Nginx Overview" in HyperDX UI using `mcp/dashboard.json`
   as a reference for tile queries and layout.
3. **Alerts:** create alerts in HyperDX UI using `mcp/alerts.json` as reference.
4. **Ingestion:** deploy the chosen config file with env vars set.

---

## Data source registration (required for Search)

The dashboard and alerts work immediately after schema + ingestion setup — they query
`logs.nginx_access` directly by connection, not by source. **HyperDX's Search tab does
not**: it only searches registered data sources, and `logs.nginx_access` isn't one
automatically.

There's no MCP tool for this **and no REST API either**, confirmed by downloading and
parsing the real managed-ClickStack OpenAPI spec directly — `.../clickstack/sources`
supports `GET` only, no `POST` (see `setup/data_source_registration.md` for the full
investigation, including a dead end chasing a self-hosted-HyperDX-only API that doesn't
apply here). This is a one-time manual step:

1. Open the HyperDX UI (ClickHouse Cloud console → your service → the ClickStack/HyperDX tab)
2. **Team Settings → Sources** (or **Data Sources**) → **Add Source**
3. Database `logs`, table `nginx_access`
4. Key columns: Timestamp → `Timestamp`, Body → `Body`, Severity Text → `SeverityText`,
   Service Name → `ServiceName`
5. Save

Without either path, dashboards/alerts are fully functional but Search will show nothing
for nginx. See `setup/data_source_registration.md` for the full investigation.

---

## Validation

After ingestion starts:

```bash
# Confirm rows are arriving
SELECT count(), max(Timestamp) FROM logs.nginx_access;

# Confirm MVs are populated
SELECT name, count() AS rows FROM system.tables
WHERE database = 'logs' AND name LIKE 'nginx_%';
```

Run `test/validate.sql` queries via `mcp-clickhouse run_query` to validate each
dashboard tile independently. Full-text search test:

```sql
SELECT count() FROM logs.nginx_access
WHERE lower(Body) LIKE '%api/v1%';
```

---

## Extending this skill

- **Add GeoIP enrichment:** follow `common/enrichment/geoip.sql` to create the
  dictionary, then tile #19 (Top Countries) will return data.
- **Enable latency tiles:** add `$request_time` to your nginx `log_format` directive,
  uncomment `request_time` lines in `vector.yaml`. Tiles #4 and alert #2 activate.
- **Multiple nginx instances:** set different `NGINX_SERVICE_NAME` values per instance.
  Filter by `ServiceName` in HyperDX to see per-instance breakdowns.
- **nginx+ status API JSON:** see planning note in `SKILL.md` — this is a separate
  skill (`clickstack-nginxplus`, planned).

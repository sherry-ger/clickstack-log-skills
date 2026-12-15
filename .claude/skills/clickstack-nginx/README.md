# clickstack-nginx

End-to-end Nginx access log ingestion for ClickStack Cloud: one table on ClickStack's
canonical `otel_logs` schema, four interchangeable agents, rollup MVs, a 20-tile dashboard and
two alerts.

Invoke with: `set up nginx logs`, `ingest nginx access logs`, `nginx clickstack`, or any similar phrase.

---

## Architecture

```
 nginx access.log
       │
       ├─ Vector ──────────┐
       ├─ OTel Collector ──┤   every agent emits the same OTel semconv keys
       ├─ Fluent Bit ──────┤   into LogAttributes (see schema/custom_table.sql)
       └─ Fluentd ─────────┘
                           ▼
            logs.nginx_access  (canonical otel_logs columns
                                + typed MATERIALIZED columns: status, request_uri, …)
                 │
                 ├─ MVs → kv/key rollups (HyperDX field discovery)
                 │        requests / errors / latency per min, top URLs per hour
                 ▼
     HyperDX source "nginx_access" · "Nginx Overview" dashboard · 2 alerts
```

The agent is a deployment choice only. Nothing downstream (table, MVs, dashboard, alerts,
source) depends on it. Live parity test 2026-12-15: the same 21-line input through all four
agents produced 20 identical rows each, column for column, plus 1 dead-lettered garbage line each.

Not offered: OTLP into the shared, managed `default.otel_logs` table. Every log type would land in
one table (`spec.md` §2).

---

## What this skill creates

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.nginx_access` — canonical ClickStack `otel_logs` schema + 16 typed MATERIALIZED columns |
| **7 Materialized views** | 2 metadata rollups (HyperDX field discovery) + 4 analytical rollups + IP-hunting rollup |
| **Ingestion configs** | Vector (recommended), OTel Collector, Fluent Bit, Fluentd |
| **Dead letter** | local file per agent (unparseable lines never reach ClickHouse) |
| **Data source** | `nginx_access`, registered via `clickstack_save_source` (Search works) |
| **Dashboard** | "Nginx Overview" — 20 tiles across 5 sections |
| **Alerts** | Error Rate >5% and P95 Latency >2000ms (5-min windows) |

---

## Prerequisites

- **ClickHouse Cloud** service running (HTTPS, port 8443)
- **mcp-clickhouse** connected with `CLICKHOUSE_ALLOW_WRITE_ACCESS=true`
- **ClickStack MCP** connected (optional — skill degrades gracefully without it)
- Run `clickstack-setup` first to validate both connections and create the `logs` database

---

## Schema

Built in three steps:

1. `common/schema/otel_logs_base.sql` (`__TABLE__` → `nginx_access`): the ClickStack
   `otel_logs` schema from the ClickStack schema docs. It includes `Timestamp DateTime64(9)`,
   trace context, severity, `ServiceName`, `Body`, the three attribute maps, `EventName`, the
   stock `__hdx_materialized_*` columns, text indexes on `lower(Body)` and the map keys/values,
   and `ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)` with a 30-day TTL.
2. `schema/custom_table.sql`: the typed columns, MATERIALIZED from `LogAttributes`.
3. `schema/rollup_mvs.sql`: the MVs.

### LogAttributes keys → typed columns

| `LogAttributes` key | Column | Type |
|---|---|---|
| `client.address` | `remote_addr` | `String` |
| `client.address` (same key) | `client_ip` | `IPv6` — CIDR hunting, see "IP hunting" |
| `user.name` | `remote_user` | `LowCardinality(String)` |
| `http.request.method` | `request_method` | `LowCardinality(String)` |
| `url.path` (with query) | `request_uri` | `String` |
| `http.version` | `http_version` | `LowCardinality(String)` |
| `http.response.status_code` | `status` | `UInt16` |
| `http.response.body.size` | `body_bytes_sent` | `UInt64` |
| `http.request.header.referer` | `http_referer` | `String` |
| `user_agent.original` | `http_user_agent` | `String` |
| `server.address` | `http_host` | `LowCardinality(String)` |
| `http.server.request.duration` (s) | `request_time` | `Float32` |
| `nginx.upstream.response_time` (s) | `upstream_response_time` | `Float32` |
| `geo.country.iso_code` / `geo.country.name` / `geo.locality.name` / `geo.location.lat` / `.lon` | `country_code` / `country_name` / `city_name` / `latitude` / `longitude` | |

**Why typed columns are needed when the map already holds the data:** HyperDX compiles a
filter on `LogAttributes.k` into a string comparison, so `status >= 500` on the map compares
`'500'` lexically. Every map read also decompresses the whole map. A typed column gives numeric
filters and cheap reads. The dashboard, alerts and MVs all use the typed columns.

Severity is derived from the status: 5xx → ERROR (17), 4xx → WARN (13), else INFO (9).
`"-"` for user/referer becomes `""`, and a `-` byte count becomes `0`. All four agents apply
these rules the same way.

**Indexes added on top of the base:** text on `request_uri`, bloom_filter on `remote_addr`,
set on `status` and `country_code`, minmax on `request_time`.

### Materialized views

| MV target | Feeds |
|----|-------|
| `nginx_access_kv_rollup_15m` / `nginx_access_key_rollup_15m` | HyperDX field/value discovery (source `metadataMaterializedViews`) |
| `nginx_requests_per_min` | Request volume + error-rate tiles |
| `nginx_errors_per_min` | 5xx/4xx tiles |
| `nginx_latency_per_min` | P95/P99 latency |
| `nginx_top_urls_per_hour` | Top URL tiles |
| `nginx_access_ip_hourly` | IP hunting: hours each IP was seen (90 days) |

---

## Ingestion

### Vector (recommended)

Parses with `parse_nginx_log`, builds `LogAttributes`, derives severity. Parse failures go to
`/var/log/vector/nginx_dead_letter_YYYY-MM-DD.log`, and a `clickstack_nginx_parse_errors_total`
counter is exported at `127.0.0.1:9598/metrics`.

```bash
# Vector >= 0.57 (tested on 0.64.0) does not expand ${VAR} in config files, so
# credentials come from a secrets file built from the .env clickstack-setup wrote.
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
sudo install -m 600 -o vector clickstack-secrets.json /etc/vector/   # owner = the user Vector runs as

# Edit the `include:` path (CUSTOMIZE). Default /var/log/nginx/access.log.
export NGINX_SERVICE_NAME=nginx            # optional
export NGINX_SERVICE_HOST=shop.example.com # optional → server.address / http_host

vector --config .claude/skills/clickstack-nginx/ingestion/vector.yaml
```

JSON `log_format` and timing fields: see the commented variants at the bottom of `vector.yaml`.
Sub-case A emits `http.server.request.duration`, which turns on the latency tile and alert.

### OTel Collector

```bash
export CLICKHOUSE_HOST=abc123.us-east-1.aws.clickhouse.cloud
export CLICKHOUSE_USER=clickstack_ingest   # insert-only user from clickstack-setup — never `default`
export CLICKHOUSE_PASSWORD=<password>
export NGINX_LOG_PATH=/var/log/nginx/access.log
export NGINX_SERVICE_NAME=nginx            # optional
export NGINX_SERVICE_HOST=shop.example.com # optional

otelcol-contrib --config .claude/skills/clickstack-nginx/ingestion/otel-gateway.yaml
```

- Needs **otelcol-contrib** (`clickhouse` exporter, `file_log` receiver, routing connector).
  Validated on 0.167.0.
- Writes over HTTPS :8443. `create_schema: false`: the table must exist before the collector starts.
- Lines the regex can't parse are routed to `/var/log/otelcol/nginx_dead_letter.json`.
- Adds one extra key, `log.file.name`. It is harmless.
- GeoIP: a commented `geoip` processor; it needs the two key renames documented inline.

### Fluent Bit (K8s DaemonSets)

```bash
fluent-bit \
  -c .claude/skills/clickstack-nginx/ingestion/fluent-bit.conf \
  --parser .claude/skills/clickstack-nginx/ingestion/parsers.conf
```

Update the absolute path placeholders in `fluent-bit.conf` (`Parsers_File`, `script`).
`severity.lua` builds `LogAttributes`.

### Fluentd (legacy environments)

```bash
fluentd -c .claude/skills/clickstack-nginx/ingestion/fluentd.conf
```

Use it only where Fluentd already runs. It needs `fluent-plugin-record-modifier`.

---

## IP hunting (single IP or CIDR)

This is RunReveal's design. `nginx_access` has no projection and no index on `client_ip`. A bloom
filter can't serve CIDR ranges, and a projection disables distributed index analysis and
bypasses the table's skip indexes. Instead:

- `client_ip IPv6` (MATERIALIZED from `client.address`) holds IPv4 and IPv6. A bad value becomes
  `::` instead of failing the query. `isIPAddressInRange(remote_addr, …)` on the String column
  **throws** on an empty value.
- `nginx_access_ip_hourly` (rollup MV): one row per IP, hour and service, sorted by `client_ip`, kept
  90 days, longer than the raw logs.

```sql
-- Step 1: when was this range seen? (a key-range read on the rollup)
WITH IPv4CIDRToRange(toIPv4('203.0.113.0'), 24) AS r
SELECT Timestamp AS hour, sum(count) AS hits
FROM logs.nginx_access_ip_hourly
WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2)
GROUP BY hour ORDER BY hour;

-- Step 2: raw rows, only in those hours (idx_timestamp prunes to them)
WITH IPv4CIDRToRange(toIPv4('203.0.113.0'), 24) AS r
SELECT Timestamp, remote_addr, request_method, request_uri, status, Body
FROM logs.nginx_access
WHERE toStartOfHour(Timestamp) IN (
        SELECT Timestamp FROM logs.nginx_access_ip_hourly
        WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2))
  AND client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2)
ORDER BY Timestamp DESC LIMIT 1000;
```

- Single IP: `client_ip = toIPv6('203.0.113.7')`. IPv6 CIDR:
  `client_ip BETWEEN (IPv6CIDRToRange(toIPv6('2001:db8::'), 32)).1 AND (…).2`.
- **Gotcha:** `isIPAddressInRange(toString(client_ip), '10.0.0.0/8')` returns 0 for IPv4,
  because the stored form is `::ffff:10.x.x.x`. Use the range form above.
- HyperDX Lucene `remote_addr:"203.0.113.7"` still works for exact IPs (bloom filter on
  `remote_addr`). For CIDR in HyperDX, switch the filter to SQL and use `client_ip BETWEEN …`.
- `idx_timestamp` (minmax on `Timestamp`, in the base schema) makes raw `Timestamp` filters prune.
  On 26.8 the `toStartOfFiveMinutes(Timestamp)` sort key alone doesn't: measured 2442/2442 →
  4/2442 granules for a 1-hour window.

---

## Dashboard — Nginx Overview (20 tiles)

| Section | Tiles |
|---------|-------|
| KPIs | Total Requests, Req/min, Error Rate % + alert, P95 Latency + alert, Unique Visitors, Bytes Sent, Bot Traffic % |
| Request Volume | Req/min by status category, Status distribution, Bytes over time |
| Errors | 5xx/min, 4xx/min |
| Top Lists | Top URLs, Top URLs by errors, Top IPs, Top UAs, Top Referers, By Host, Top Countries* |
| Log Explorer | Recent Error Logs |

*Top Countries stays empty until an agent enriches with GeoIP (`geo.*` keys).

HyperDX limitations: no geomap (a table is used instead), no multi-value stat (7 KPI tiles),
and P95 stays empty with combined format.

---

## Alerts

| Alert | Condition | Window |
|-------|-----------|--------|
| High 5xx Error Rate | > 5% of requests return 5xx | 5 minutes |
| High P95 Latency | P95 > 2000ms | 5 minutes (needs `$request_time` in the log format) |

Parse failures can't be alerted through ClickStack: the dead letter is a local file. Instead,
`mcp/alerts.json` carries a Prometheus rule (Vector's `clickstack_nginx_parse_errors_total`;
for the collector, `otelcol_exporter_sent_log_records_total{exporter="file/dead_letter"}`).

Webhook wiring: call `clickstack_get_webhook`, then set `webhookId` before `clickstack_save_alert`.
Creating a webhook destination is a one-time manual step in the HyperDX UI.

---

## Data source registration (required for Search)

The dashboard and alerts query the table by connection, so they don't need a source. HyperDX
**Search** does. The skill registers `nginx_access` with `clickstack_save_source`. Mappings:

- Timestamp → `Timestamp`
- Body and the implicit search column → `Body`
- Severity → `SeverityText` / `SeverityNumber`
- Service → `ServiceName`
- Event/resource attributes → `LogAttributes` / `ResourceAttributes`
- kv rollup → `nginx_access_kv_rollup_15m`

Manual fallback: HyperDX → **Team Settings → Sources → Add Source** → `logs.nginx_access`,
with the mappings above. Without the implicit column, every bare-text search fails with
"Can not search bare text without an implicit column set".

Search examples that work (validated): `status:>=500` (numeric, on the typed column),
`LogAttributes.server.address:"shop.example.com"`, a bare term such as `timeout`.

---

## Manual execution (no MCPs)

1. Schema, in the ClickHouse Cloud SQL editor and in this order:
   `common/schema/otel_logs_base.sql` (`__TABLE__` → `nginx_access`), then
   `schema/custom_table.sql`, then `schema/rollup_mvs.sql`.
2. Dashboard: `mcp/dashboard.json` → create "Nginx Overview" in the HyperDX UI.
3. Alerts: `mcp/alerts.json`.
4. Ingestion: the agent config of your choice.

---

## Validation

```sql
SELECT count(), max(Timestamp), countIf(status = 0) AS unparsed_status
FROM logs.nginx_access;                 -- unparsed_status must be 0

SELECT name, engine FROM system.tables
WHERE database = 'logs' AND name LIKE 'nginx_%';   -- 15 rows
```

`test/validate.sql` has one query per dashboard tile.

---

## Extending this skill

- **GeoIP:** enable it in the agent (Vector enrichment table or the collector's `geoip`
  processor) to fill the `geo.*` keys, or enrich at query time with `common/enrichment/geoip.sql`.
- **Latency:** add `$request_time` (and `$upstream_response_time`) to the nginx `log_format`,
  then emit `http.server.request.duration` / `nginx.upstream.response_time`. Vector JSON
  Sub-case A does this already. The P95 tile and alert then fill in.
- **A new field:** emit it under a semconv key in every agent. If you filter or aggregate on
  it, add a MATERIALIZED column in `custom_table.sql`.
- **Multiple nginx instances:** set a different `NGINX_SERVICE_NAME` per instance and filter on
  `ServiceName`.
- **nginx+ status API JSON:** a separate skill (`clickstack-nginxplus`, planned).

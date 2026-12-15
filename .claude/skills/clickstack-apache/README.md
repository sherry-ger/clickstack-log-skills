# clickstack-apache

End-to-end Apache HTTP Server access log ingestion for ClickStack Cloud.

Invoke with: `set up apache logs`, `ingest apache access logs`, `apache clickstack`, or any similar phrase.

Same model as `clickstack-nginx`: one table on ClickStack's canonical `otel_logs` schema.
Every agent writes the parsed fields into `LogAttributes` under OTel semantic-convention keys,
and ClickHouse derives typed columns from them.

```
 apache access.log
       ├─ Vector ──────┐
       ├─ Fluent Bit ──┤  same semconv LogAttributes keys (schema/custom_table.sql)
       └─ Fluentd ─────┘
                       ▼
        logs.apache_access (canonical otel_logs + typed MATERIALIZED columns)
                       │
                       ├─ MVs → kv/key rollups, requests/errors/latency per min, top URLs
                       ▼
       HyperDX source "apache_access" · "Apache Overview" dashboard · 2 alerts
```

**Status (2026-12-15, K3):** schema applied live and the source updated. The agent configs
were ported but are **not yet re-validated live**; their pre-port versions passed I4/I4b.

---

## What this skill creates

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.apache_access` — canonical ClickStack `otel_logs` schema + 16 typed MATERIALIZED columns |
| **7 Materialized views** | 2 metadata rollups (HyperDX autocomplete) + 4 analytical rollups + IP-hunting rollup |
| **Ingestion configs** | Vector (recommended), Fluent Bit, Fluentd |
| **Dashboard** | "Apache Overview" — 20 tiles across 5 sections |
| **Alerts** | Error Rate >5% and P95 Latency >2000ms (5-min windows) |

**Data source registration:** the skill registers `logs.apache_access` as a HyperDX data
source with `clickstack_save_source`, so it shows up in **Search**. See "Data source
registration" below for the mappings and the manual UI fallback.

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

Built in three steps:

1. `common/schema/otel_logs_base.sql` (`__TABLE__` → `apache_access`): the ClickStack
   `otel_logs` schema (core columns, attribute maps, text indexes,
   `ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)`, 30-day TTL).
2. `schema/custom_table.sql`: the typed columns, MATERIALIZED from `LogAttributes`.
3. `schema/rollup_mvs.sql`.

| `LogAttributes` key | Column | Type |
|---|---|---|
| `client.address` (`%h`) | `remote_addr` | `String` |
| `client.address` (same key) | `client_ip` | `IPv6` — CIDR hunting, see "IP hunting" |
| `user.name` (`%u`) | `remote_user` | `LowCardinality(String)` |
| `http.request.method` | `request_method` | `LowCardinality(String)` |
| `url.path` (with query) | `request_uri` | `String` |
| `http.version` | `http_version` | `LowCardinality(String)` |
| `http.response.status_code` (`%>s`) | `status` | `UInt16` |
| `http.response.body.size` (`%b`) | `body_bytes_sent` | `UInt64` |
| `http.request.header.referer` | `http_referer` | `String` |
| `user_agent.original` | `http_user_agent` | `String` |
| `server.address` (`APACHE_SERVICE_HOST` or `%v`) | `http_host` | `LowCardinality(String)` |
| `http.server.request.duration` (`%D`, emitted in **seconds**) | `request_time_us` (µs) | `UInt32` |
| `geo.*` (GeoIP enrichment) | `country_code`, `country_name`, `city_name`, `latitude`, `longitude` | |

Agents emit `%D` in seconds (the semconv unit), and the column converts it back to
microseconds, the unit the dashboard and MVs use.

Unlike nginx, there is **no `upstream_response_time`** column; it is an nginx reverse-proxy concept.

**Indexes added on top of the base:** text on `request_uri`, bloom_filter on `remote_addr`,
set on `status` and `country_code`, minmax on `request_time_us`.

### Materialized views

| MV | Engine | Feeds |
|----|--------|-------|
| `apache_access_kv_rollup_15m` | SummingMergeTree | HyperDX value autocomplete |
| `apache_access_key_rollup_15m` | SummingMergeTree | HyperDX key autocomplete |
| `apache_requests_per_min` | AggregatingMergeTree | Request volume + error rate tiles |
| `apache_errors_per_min` | AggregatingMergeTree | Error breakdown tiles |
| `apache_latency_per_min` | AggregatingMergeTree | P95/P99 latency tiles |
| `apache_top_urls_per_hour` | AggregatingMergeTree | Top URLs tiles |
| `apache_access_ip_hourly` | AggregatingMergeTree | IP hunting: hours each IP was seen (90 days) |

These follow ClickStack's MV registration convention (`Timestamp`/`count`/
`<fn>__<column>`, see `common/COMMON.md` §9).

---

## Ingestion

### Vector (recommended)

Reads Apache combined log format directly. Parses with `parse_apache_log`, builds
`LogAttributes`, derives severity from status code.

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

### Fluent Bit (K8s DaemonSets)

```bash
fluent-bit \
  -c .claude/skills/clickstack-apache/ingestion/fluent-bit.conf \
  --parser .claude/skills/clickstack-apache/ingestion/parsers.conf
```

Update the two absolute path placeholders in `fluent-bit.conf` (`Parsers_File` and `script`).

### Fluentd (legacy environments)

```bash
fluentd -c .claude/skills/clickstack-apache/ingestion/fluentd.conf
```

### OTel Collector

There is no apache collector config. Adapt `clickstack-nginx/ingestion/otel-gateway.yaml`
(same combined regex and key set, `logs_table_name: apache_access`). OTLP into the shared,
managed `default.otel_logs` table is not offered (`spec.md` §2).

---

## IP hunting (single IP or CIDR)

This is RunReveal's design. `apache_access` has no projection and no index on `client_ip`. A bloom
filter can't serve CIDR ranges, and a projection disables distributed index analysis and
bypasses the table's skip indexes. Instead:

- `client_ip IPv6` (MATERIALIZED from `client.address`) holds IPv4 and IPv6. A bad value becomes
  `::` instead of failing the query. `isIPAddressInRange(remote_addr, …)` on the String column
  **throws** on an empty value.
- `apache_access_ip_hourly` (rollup MV): one row per IP, hour and service, sorted by `client_ip`, kept
  90 days, longer than the raw logs.

```sql
-- Step 1: when was this range seen? (a key-range read on the rollup)
WITH IPv4CIDRToRange(toIPv4('203.0.113.0'), 24) AS r
SELECT Timestamp AS hour, sum(count) AS hits
FROM logs.apache_access_ip_hourly
WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2)
GROUP BY hour ORDER BY hour;

-- Step 2: raw rows, only in those hours (idx_timestamp prunes to them)
WITH IPv4CIDRToRange(toIPv4('203.0.113.0'), 24) AS r
SELECT Timestamp, remote_addr, request_method, request_uri, status, Body
FROM logs.apache_access
WHERE toStartOfHour(Timestamp) IN (
        SELECT Timestamp FROM logs.apache_access_ip_hourly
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

Dashboards and alerts work immediately via `connectionId`, but HyperDX's Search tab needs
`logs.apache_access` registered as a source.

The skill registers it for you with the ClickStack MCP's `clickstack_save_source`
(SKILL.md source-registration step), live-validated on managed ClickStack 2026-12-15.
Mappings: Timestamp → `Timestamp`, Body → `Body`, default search (implicit) column → `Body`,
Severity Text → `SeverityText`, Service Name → `ServiceName`, event attributes → `LogAttributes`.

Manual fallback (no MCP, or the tool errors):

1. Open the HyperDX UI (ClickHouse Cloud console → your service → the ClickStack/HyperDX tab)
2. **Team Settings → Sources** → **Add Source**
3. Database `logs`, table `apache_access`
4. Set the mappings above, including the default search column `Body`
5. Save

Without it, dashboards and alerts still work, but Search shows nothing. A source registered
without the implicit column fails every bare-text search with "Can not search bare text
without an implicit column set"; fix it by re-saving with `Body` set.

---

## Manual execution (no MCPs)

1. **Schema:** in the ClickHouse Cloud SQL editor and in this order, run
   `common/schema/otel_logs_base.sql` (`__TABLE__` → `apache_access`), then
   `schema/custom_table.sql`, then `schema/rollup_mvs.sql`.
2. **Dashboard:** create "Apache Overview" in HyperDX UI using `mcp/dashboard.json`
   as a reference (replace `<connectionId>` placeholders first).
3. **Alerts:** create alerts in HyperDX UI using `mcp/alerts.json` as reference.
4. **Ingestion:** deploy the chosen config file with env vars set.

---

## Validation

After ingestion starts:

```sql
-- Confirm rows are arriving and parsed (unparsed_status must be 0)
SELECT count(), max(Timestamp), countIf(status = 0) AS unparsed_status FROM logs.apache_access;

-- Confirm the 15 objects exist
SELECT name, engine FROM system.tables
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

- **Add GeoIP enrichment:** copy the commented `enrichment_tables` + `geoip_enrich`
  block from `clickstack-nginx/ingestion/vector.yaml` (writes the `geo.*` keys);
  tile #19 (Top Countries) will then return data.
- **Enable latency tiles:** add `%D` to your Apache `LogFormat` directive and
  uncomment the `http.server.request.duration` lines in the agent. Tile #4 and alert #2 activate.
- **Enable http_host:** switch to `vhost_combined` LogFormat (`%v` prefix) and emit it
  as `server.address`, or set a static `APACHE_SERVICE_HOST` value.
- **A new field:** emit it under a semconv key in every agent. If you filter or aggregate
  on it, add a MATERIALIZED column in `custom_table.sql`.
- **Multiple apache instances:** set different `APACHE_SERVICE_NAME` values per
  instance. Filter by `ServiceName` in HyperDX to see per-instance breakdowns.

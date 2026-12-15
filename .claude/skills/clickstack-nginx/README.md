# clickstack-nginx

End-to-end Nginx access log ingestion for ClickStack Cloud.

Invoke with: `set up nginx logs`, `ingest nginx access logs`, `nginx clickstack`, or any similar phrase.

---

## Choose a path first

This skill offers **two ingestion paths**. Both are live-validated against ClickHouse Cloud,
both are permanent options, and they coexist — separate tables, MVs, dashboards, and alert IDs,
so you can run one or both. The skill asks which you want before creating anything.

| | **Path B** — typed table (default) | **Path C** — OTel gateway |
|---|---|---|
| Table | `logs.nginx_access` | `logs.nginx_otel_logs` |
| Parsed fields | dedicated typed columns | inside `LogAttributes Map(...)` |
| Ingestion agent | Vector / Fluent Bit / Fluentd | OTel Collector (`otelcol-contrib`) |
| Query performance | better — typed columns, targeted indexes | good, but map lookups + casts |
| Dashboard | 20 tiles | 18 tiles |
| Latency (P95) | yes, with extended log format | **no** — no `request_time` captured |
| GeoIP / Top Countries | yes | off by default (commented `geoip` processor) |
| Pick it when | you want the fastest queries and richest tiles | you're standardizing on OTel Collector as the agent across log types |

**Path C's missing typed columns are a hard constraint, not a design choice.** The OTel
`clickhouse` exporter inserts a fixed 15-column list and validates the table with `DESC TABLE`
at startup, so `remote_addr IPv4` / `status UInt16` are simply unreachable through it. If you
need typed-column performance or a latency alert, use Path B.

**Path A (OTel Collector → the shared `otel_logs` table) was researched and shelved** — every
log type would land in one shared table. `ingestion/otel-collector.yaml` and
`schema/otel_materialized_cols.sql` remain in the repo for institutional memory, but the skill
does not offer them. See `otel-native-migration-feasibility.md` and `spec.md` §2. Path C uses
the same agent without the shared-table problem.

---

## What this skill creates

### Path B

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.nginx_access` — typed columns for all nginx combined log fields |
| **Dead letter table** | `logs.nginx_access_dead_letter` — local file sink (see vector.yaml) |
| **6 Materialized views** | 2 metadata rollups (HyperDX autocomplete) + 4 analytical rollups |
| **Ingestion configs** | Vector (recommended), Fluent Bit, Fluentd |
| **Dashboard** | "Nginx Overview" — 20 tiles across 5 sections |
| **Alerts** | Error Rate >5% and P95 Latency >2000ms (5-min windows) |

### Path C

| Resource | Detail |
|----------|--------|
| **ClickHouse table** | `logs.nginx_otel_logs` — the OTel exporter's fixed 15 columns |
| **Dead letter** | local file via the collector's `file/dead_letter` exporter (no table) |
| **3 Materialized views** | map-based analytical rollups — no latency rollup (nothing to aggregate) |
| **Ingestion config** | `otel-gateway.yaml` — OTel Collector gateway, `clickhouse` exporter |
| **Dashboard** | "Nginx Overview (OTel Gateway)" — 18 tiles (P95 Latency and Top Countries omitted) |
| **Alerts** | Error Rate >5% and 4xx Spike >10/min (5-min windows) |

**Not automated — a required manual step:** registering the table (`logs.nginx_access` on
Path B, `logs.nginx_otel_logs` on Path C — both if you run both) as a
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

### Materialized views (Path B)

| MV | Engine | Feeds |
|----|--------|-------|
| `nginx_access_kv_rollup_15m` | SummingMergeTree | HyperDX value autocomplete |
| `nginx_access_key_rollup_15m` | SummingMergeTree | HyperDX key autocomplete |
| `nginx_requests_per_min` | SummingMergeTree | Request volume + error rate tiles |
| `nginx_errors_per_min` | SummingMergeTree | Error breakdown tiles |
| `nginx_latency_per_min` | AggregatingMergeTree | P95/P99 latency tiles |
| `nginx_top_urls_per_hour` | SummingMergeTree | Top URLs tiles |

### `logs.nginx_otel_logs` (Path C — OTel gateway table)

The column list is **dictated by the OTel `clickhouse` exporter**, not by this project — the
exporter's `INSERT` uses a fixed 15-column list and runs `DESC TABLE` at startup, refusing to
start on any mismatch. Adding, removing, or renaming a column breaks ingestion.

Columns in the exporter's required order:

| # | Column | Type | Notes |
|---|--------|------|-------|
| 1 | `Timestamp` | `DateTime64(9)` | Event time from log |
| 2–3 | `TraceId` / `SpanId` | `String` | OTel trace context (empty if not configured) |
| 4 | `TraceFlags` | `UInt8` | |
| 5 | `SeverityText` | `LowCardinality(String)` | Derived: 5xx→ERROR, 4xx→WARN, else INFO |
| 6 | `SeverityNumber` | `UInt8` | 17 / 13 / 9 respectively |
| 7 | `ServiceName` | `LowCardinality(String)` | From the `resource` processor's `service.name` |
| 8 | `Body` | `String` | Original raw log line — full-text indexed |
| 9 | `ResourceSchemaUrl` | `LowCardinality(String)` | |
| 10 | `ResourceAttributes` | `Map(LowCardinality(String), String)` | |
| 11–13 | `ScopeSchemaUrl` / `ScopeName` / `ScopeVersion` | | Scope metadata |
| 14 | `ScopeAttributes` | `Map(LowCardinality(String), String)` | |
| 15 | `LogAttributes` | `Map(LowCardinality(String), String)` | **All parsed nginx fields live here** |

**Engine:** `MergeTree`, `ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, negate(toUnixTimestamp64Nano(Timestamp)))`

Parsed fields are read out of the map with explicit casts, e.g.:

```sql
SELECT toUInt16OrDefault(LogAttributes['http.response.status_code'], toUInt16(0)) AS status,
       LogAttributes['client.address'] AS ip,
       LogAttributes['url.path']       AS request_uri
FROM logs.nginx_otel_logs;
```

Note the `toUInt16(0)` default rather than a bare `0` — a literal `0` infers as `UInt8` and
ClickHouse rejects the mismatch. Keys written by the pipeline: `client.address`,
`http.request.method`, `url.path`, `http.response.status_code`, `http.response.body.size`,
`user_agent.original`, `http.request.header.referer`, `http.version`, `http.host`.

**Indexes:** 8 `text()` indexes — `Body` (lowercased), `TraceId`, and keys+values of all three
attribute maps.

### Materialized views (Path C)

| MV | Engine | Feeds |
|----|--------|-------|
| `nginx_otel_requests_per_min` | AggregatingMergeTree | Request volume + error rate tiles |
| `nginx_otel_errors_per_min` | AggregatingMergeTree | 5xx/4xx breakdown tiles |
| `nginx_otel_top_urls_per_min` | AggregatingMergeTree | Top URLs tiles |

No latency rollup and no metadata/autocomplete rollups — the former has no source field, the
latter is unnecessary because every attribute already lives in an indexed map.

---

## Ingestion paths

### Path B — Vector (recommended)

Reads nginx combined log format directly. Parses with `parse_nginx_log`, maps all
fields to schema columns, derives severity from status code.

**Dead letter handling:** parse failures are routed to a local file
(`/var/log/vector/nginx_dead_letter_YYYY-MM-DD.log`) rather than dropped or sent to
ClickHouse. A `clickstack_nginx_parse_errors_total` Prometheus counter is emitted at
`127.0.0.1:9598/metrics` (the `parse_error_metrics` sink).

```bash
# Vector >= 0.57 (tested on 0.64.0) does not expand ${VAR} in config files, so
# credentials come from a secrets file built from the .env clickstack-setup wrote.
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
sudo install -m 600 -o vector clickstack-secrets.json /etc/vector/   # owner = the user Vector runs as

# Edit the `include:` path (CUSTOMIZE). Default /var/log/nginx/access.log.
export NGINX_SERVICE_NAME=nginx   # optional; read at runtime by VRL get_env_var()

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

### Path C — OTel Collector gateway

```bash
export CLICKHOUSE_HOST=abc123.us-east-1.aws.clickhouse.cloud
export CLICKHOUSE_USER=clickstack_ingest   # insert-only user from clickstack-setup — never `default`
export CLICKHOUSE_PASSWORD=<password>
export NGINX_LOG_PATH=/var/log/nginx/access.log
export NGINX_SERVICE_HOST=shop.example.com     # written to LogAttributes['http.host']

otelcol-contrib --config .claude/skills/clickstack-nginx/ingestion/otel-gateway.yaml
```

Writes to `logs.nginx_otel_logs` over HTTPS **:8443** — the same interface `mcp-clickhouse`
uses. The native `tcp://`/`clickhouse://` protocol is not required (confirmed live).

**Requirements and gotchas, all found during live validation:**

- Needs the **contrib** distro (`otelcol-contrib`) — the core distro has neither the
  `clickhouse` exporter nor the `filelog` receiver. Validated on **0.167.0** (re-validated 2026-12-14; originally 0.156.0); the config uses
  current-generation syntax that older versions reject.
- **The table must exist before the collector starts.** `create_schema: false` means the
  exporter won't create it, and it hard-fails at startup on a missing or mismatched table.
- `ServiceName` is **not** env-driven here — edit the `resource` processor's `service.name`
  literal in the YAML. (`NGINX_SERVICE_NAME` is a Path B variable.)
- Combined format only. The regex has no `request_time` group, so extended format buys nothing
  and JSON format isn't handled.

**Dead letter handling:** the `routing` connector splits records whose
`http.response.status_code` is nil (i.e. the regex didn't match) into a separate pipeline that
writes to a local file (`/var/log/otelcol/nginx_dead_letter.json`) with the raw `Body` intact.
Monitor it via the collector's own Prometheus telemetry — see the rule in
`mcp/otel_gateway_alerts.json`.

**GeoIP:** off by default. A commented-out `geoip` processor near the bottom of the YAML enables
it given a MaxMind DB (`GEOIP_DB_PATH`). It writes `geo.country.iso_code`, `geo.country_name`,
`geo.city_name`, `geo.location.lat`, `geo.location.lon` into `LogAttributes` — note these differ
from Vector's flat `country_code`/`country_name`/`city_name` keys, so the omitted Top Countries
tile needs new SQL, not a copy of Path B's.

### Path A — OTel Collector → shared `otel_logs` (shelved, not offered)

`ingestion/otel-collector.yaml` and `schema/otel_materialized_cols.sql` target ClickStack's
managed OTLP endpoint and the **shared** `otel_logs` table. This path is feasible and officially
supported, but was deliberately rejected: every log type in the project would land in one shared
table. The files are kept for institutional memory and are **not** presented as an option by the
skill. Full research in `otel-native-migration-feasibility.md`; decision recorded in `spec.md` §2.

Note that Path C does **not** inherit Path A's cross-log-type search or trace-correlation
benefit — it has the same `Body`+`LogAttributes` shape but a per-log-type table. Its value is
standardizing the ingestion agent, not schema fidelity or correlation.

---

## Dashboard — Nginx Overview (Path B, 20 tiles)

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

## Dashboard — Nginx Overview (OTel Gateway) (Path C, 18 tiles)

The same tile set as Path B, with queries rewritten for `LogAttributes[...]` map access, minus
two tiles:

| Omitted tile | Why |
|--------------|-----|
| P95 Latency | No latency-equivalent field exists in this pipeline |
| Top Countries | GeoIP enrichment is off by default (see Path C above) |

Both are recorded in `mcp/otel_gateway_dashboard.json`'s `_omitted_tiles` field rather than
shipped as permanently-null tiles. Tiles read from the three `nginx_otel_*_per_min` rollups where
an aggregate exists and from `logs.nginx_otel_logs` directly otherwise.

---

## Alerts

### Path B

| Alert | Condition | Window |
|-------|-----------|--------|
| High 5xx Error Rate | > 5% of requests return 5xx | 5 minutes |
| High P95 Latency | P95 > 2000ms | 5 minutes (requires extended log format) |

### Path C

| Alert | Condition | Window |
|-------|-----------|--------|
| High 5xx Error Rate | > 5% of requests return 5xx | 5 minutes |
| 4xx Client Error Spike | > 10 4xx per minute | 5 minutes |

Path C has **no latency alert** — the pipeline captures no `request_time`, so Path B's P95 alert
has no equivalent. The 4xx spike alert stands in its place, catching broken routes after a deploy
and path-scanning bots. Tune the 10/min threshold to your normal 404 floor; bot-heavy sites sit
well above it at baseline. If you need a latency alert, use Path B.

Both paths also document a **parse-failure** alert that can't be built through ClickStack at all:
the dead letter is a local file, not a table, so no tile or saved search can be built over it.
Each alerts file carries a Prometheus rule instead — on Vector's
`clickstack_nginx_parse_errors_total` for Path B, on the collector's
`otelcol_exporter_sent_log_records_total{exporter="file/dead_letter"}` for Path C.

Webhook wiring: call `clickstack_get_webhook` to list available destinations, then
set `webhookId` in the path's alerts file before executing `clickstack_save_alert`. There's no
API to create a webhook destination — that's a one-time manual step in the HyperDX UI (see
`spec.md` Known Gaps §8).

---

## Manual execution (no MCPs)

If MCPs are not available, execute steps manually. Use the file set for your path:

| Step | Path B | Path C |
|------|--------|--------|
| 1. Schema | `schema/custom_table.sql`, then `schema/rollup_mvs.sql` | `schema/otel_gateway_table.sql`, then `schema/otel_gateway_rollup_mvs.sql` |
| 2. Dashboard | `mcp/dashboard.json` → "Nginx Overview" | `mcp/otel_gateway_dashboard.json` → "Nginx Overview (OTel Gateway)" |
| 3. Alerts | `mcp/alerts.json` | `mcp/otel_gateway_alerts.json` |
| 4. Ingestion | `ingestion/vector.yaml` (or fluent-bit / fluentd) | `ingestion/otel-gateway.yaml` |

Run the SQL in the ClickHouse Cloud SQL editor; create the dashboard and alerts in the HyperDX UI
using the JSON files as the reference for tile queries, layout, and thresholds. On Path C, the
schema step is not optional-ordered — the table must exist before the collector starts.

---

## Data source registration (required for Search)

The dashboard and alerts work immediately after schema + ingestion setup — they query the table
directly by connection, not by source. **HyperDX's Search tab does
not**: it only searches registered data sources, and neither `logs.nginx_access` nor
`logs.nginx_otel_logs` is one automatically. **This is per-table, so running both paths means two
registrations.**

There's no MCP tool for this **and no REST API either**, confirmed by downloading and
parsing the real managed-ClickStack OpenAPI spec directly — `.../clickstack/sources`
supports `GET` only, no `POST` (see `setup/data_source_registration.md` for the full
investigation, including a dead end chasing a self-hosted-HyperDX-only API that doesn't
apply here). This is a one-time manual step:

1. Open the HyperDX UI (ClickHouse Cloud console → your service → the ClickStack/HyperDX tab)
2. **Team Settings → Sources** (or **Data Sources**) → **Add Source**
3. Database `logs`, table `nginx_access` (Path B) or `nginx_otel_logs` (Path C)
4. Key columns: Timestamp → `Timestamp`, Body → `Body`, Severity Text → `SeverityText`,
   Service Name → `ServiceName` — identical for both paths, since Path C carries the same core
   columns and only differs in where the parsed fields live
5. Save

Without either path, dashboards/alerts are fully functional but Search will show nothing
for nginx. See `setup/data_source_registration.md` for the full investigation.

---

## Validation

After ingestion starts (substitute `nginx_otel_logs` for `nginx_access` on Path C):

```sql
-- Confirm rows are arriving
SELECT count(), max(Timestamp) FROM logs.nginx_access;

-- Confirm MVs are populated
SELECT name, engine FROM system.tables
WHERE database = 'logs' AND name LIKE 'nginx_%';
```

Run `test/validate.sql` queries via `mcp-clickhouse run_query` to validate each
dashboard tile independently. **These are written against Path B's typed columns** — on Path C,
translate each to `LogAttributes['...']` with explicit casts; the tile SQL in
`mcp/otel_gateway_dashboard.json` is the working reference for every field mapping.

Full-text search test (identical on both paths — `Body` holds the raw line either way):

```sql
SELECT count() FROM logs.nginx_access
WHERE lower(Body) LIKE '%api/v1%';
```

---

## Extending this skill

- **Add GeoIP enrichment (Path B):** follow `common/enrichment/geoip.sql` to create the
  dictionary, then tile #19 (Top Countries) will return data.
- **Add GeoIP enrichment (Path C):** uncomment the `geoip` processor in `otel-gateway.yaml`, set
  `GEOIP_DB_PATH`, add it to the pipeline's processor list, then add a Top Countries tile reading
  the `geo.*` `LogAttributes` keys (not Vector's flat key names).
- **Enable latency tiles (Path B):** add `$request_time` to your nginx `log_format` directive,
  uncomment `request_time` lines in `vector.yaml`. Tiles #4 and alert #2 activate.
- **Enable latency on Path C:** requires editing `otel-gateway.yaml`'s regex to capture the field,
  casting it in the `transform` processor, adding a latency rollup MV, and adding the tile/alert —
  none of which ship today. Path B is the shorter route if latency matters.
- **Multiple nginx instances:** Path B — set different `NGINX_SERVICE_NAME` values per instance.
  Path C — edit the `resource` processor's `service.name` per instance. Filter by `ServiceName`
  in HyperDX to see per-instance breakdowns either way.
- **Add Path C for another log type:** apache/syslog/json-generic each need their own
  `<type>_otel_logs` table plus an additional pipeline on the same collector — deliberately
  deferred to a future phase, see `spec.md`'s Path C adoption plan.
- **nginx+ status API JSON:** see planning note in `SKILL.md` — this is a separate
  skill (`clickstack-nginxplus`, planned).

# ClickStack Log Skills — Common Schema Conventions

All skills in this project inherit these conventions. When in conflict, the skill-specific
SKILL.md takes precedence; when a rule is silent, fall back here.

---

## 1. Ingestion — one table per log type, every agent writes it

Each log type gets **one** table, `logs.<type>` (`nginx_access`, `apache_access`, `syslog`,
`json_generic`, `app_logs`, ...), on ClickStack's canonical `otel_logs` schema (§2). Every
supported agent writes that same table:

| Agent | Delivery | Skills |
|-------|----------|--------|
| Vector | `clickhouse` sink, HTTPS `JSONEachRow` | all four (plus `vector-ssh-auth.yaml` for syslog) |
| Fluent Bit | `http` output, `JSONEachRow` | all four |
| Fluentd | `http` output, `JSONEachRow` | all four |
| OTel Collector (gateway) | `clickhouse` exporter, `create_schema: false`, `logs_table_name: <type>` | nginx, syslog (`ingestion/otel-gateway.yaml`) |

Why the canonical schema: the OTel `clickhouse` exporter's `INSERT` has a fixed column list
(the 15 `otel_logs` columns), so it can only write an `otel_logs`-shaped table. Putting every
agent on that shape means one table, one dashboard and one set of alerts per log type,
whichever agent the user runs, and HyperDX's native attribute features (facets,
autocomplete, row panel) work everywhere. Fast typed filters come back through MATERIALIZED
columns (§2), which every agent gets for free.

**Shared `otel_logs` via ClickStack's managed OTLP endpoint: shelved, do not offer.** It works,
but every log type lands in one shared table. See `spec.md` §2.

---

## 2. The canonical table

The DDL is `common/schema/otel_logs_base.sql` (replace `__TABLE__`). It mirrors ClickStack's
documented `otel_logs` schema column for column, plus one addition, `idx_timestamp` (§5).

**What agents write:**

| Column | Content |
|--------|---------|
| `Timestamp` | Event time from the log line. Never arrival time. |
| `TraceId`, `SpanId`, `TraceFlags` | From the log when present (json-generic maps `trace_id`/`span_id`); otherwise empty/0. |
| `SeverityText`, `SeverityNumber` | Per §4. |
| `ServiceName` | The service label the user chose (syslog: the emitting program). |
| `Body` | The original log line (see note). Full-text indexed. |
| `LogAttributes` | **Every parsed field**, as strings, under OTel semantic-convention keys where one exists (§13), otherwise the source's own field name. |
| `ResourceAttributes`, `Scope*`, `EventName` | Written by the OTel Collector; empty from the other agents. |

`Body` note: Vector, Fluent Bit and Fluentd write the raw line for HTTP and JSON logs. For
wire syslog they rebuild it as `host app[pid]: message` (the parsed line without `<PRI>`); the
OTel `syslog` receiver keeps the raw line. Typed columns are identical either way.

**Typed columns — MATERIALIZED from `LogAttributes`.** Each skill's `schema/custom_table.sql`
is an `ALTER TABLE ... ADD COLUMN` list run after the base DDL:

```sql
ALTER TABLE logs.nginx_access
    ADD COLUMN IF NOT EXISTS status    UInt16 MATERIALIZED toUInt16OrZero(LogAttributes['http.response.status_code']) CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS client_ip IPv6   MATERIALIZED toIPv6OrDefault(LogAttributes['client.address'])         CODEC(ZSTD(3));
```

Rules:
- Add a typed column for any field that dashboards, alerts or detections filter or aggregate
  on. HyperDX compiles `LogAttributes.k:x` to a **string** comparison, so numeric ranges
  (`status:>=500`) need the typed column.
- Casts are always `*OrZero` / `*OrDefault`; a bad value becomes 0/empty, never an insert error.
- **Agents never write MATERIALIZED or ALIAS columns.** ClickHouse computes them (and ignores
  values sent for them under `input_format_skip_unknown_fields`).
- Changing an expression on a live table: `MODIFY COLUMN` then `MATERIALIZE COLUMN` to
  backfill existing parts.
- json-generic flattens nested JSON into dot keys (`{"user":{"id":7}}` →
  `LogAttributes['user.id']`) and its wizard turns ID/IP/numeric hints into typed columns.

---

## 3. Table settings

Exactly ClickStack's `otel_logs` settings (in `otel_logs_base.sql`):

```sql
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY   -- the only setting a skill changes (retention)
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1,
         enable_block_number_column = 1, enable_block_offset_column = 1
```

No per-log-type sort key: the table stays byte-for-byte the documented shape so HyperDX and
the exporter treat it like `otel_logs`. Filters on typed columns use skip indexes (§5) instead.

`enable_block_number_column`/`enable_block_offset_column` persist `_block_number`/
`_block_offset` across merges — HyperDX's live tail needs them to paginate stably.

**TTL trap:** rows older than the TTL are inserted, then their part is dropped at once while
every layer reports success. Raise the TTL before backfilling old logs.

---

## 4. Severity Mappings

Scale used everywhere: FATAL 21, ERROR 17, WARN 13, INFO 9, DEBUG 5.

### HTTP status → SeverityText / SeverityNumber
| Status range | SeverityText | SeverityNumber |
|-------------|-------------|---------------|
| 5xx | `ERROR` | 17 |
| 4xx | `WARN` | 13 |
| 3xx, 2xx, 1xx | `INFO` | 9 |

### Syslog severity → SeverityText / SeverityNumber
| Syslog level | SeverityText | SeverityNumber |
|-------------|-------------|---------------|
| 0 EMERG, 1 ALERT | `FATAL` | 21 |
| 2 CRIT, 3 ERR | `ERROR` | 17 |
| 4 WARNING | `WARN` | 13 |
| 5 NOTICE, 6 INFO | `INFO` | 9 |
| 7 DEBUG | `DEBUG` | 5 |

### Application `level` field (json-generic)
Upper-cased; `WARNING` → `WARN`, `CRITICAL` → `FATAL`; `FATAL`/`ERROR`/`WARN`/`DEBUG` map to
the scale above; anything else, or a missing field, is `INFO`/9. Numeric scales (e.g. Pino
`30` = info) need a per-source mapping in the agent config.

---

## 5. Indexes

**In the base schema (every table, do not remove):** the `otel_logs` text indexes —
`idx_trace_id`, `idx_session_id`, key and key=value indexes on all three attribute maps,
`idx_lower_body` (`lower(Body)`, `splitByNonAlpha`) — plus:

```sql
INDEX idx_timestamp Timestamp TYPE minmax GRANULARITY 1
```

Not in ClickStack's DDL. A filter on raw `Timestamp` does not prune through the
`toStartOfFiveMinutes(Timestamp)` sort key (ClickHouse 26.8); HyperDX adds the bucket filter
itself, but raw-SQL tiles, alerts and detection SQL don't. Measured on 20M rows: a 1-hour
`Timestamp` filter read 4/2442 granules with the index vs 2442/2442 without.

**Per skill, on typed columns** (in `custom_table.sql`):

| Index type | Use case | Example |
|-----------|----------|---------|
| `text(tokenizer = 'splitByNonAlpha')` | Free-text column | `request_uri`, `message` |
| `bloom_filter(0.01) GRANULARITY 1` | High-cardinality point lookup | `remote_addr`, `request_id` |
| `set(N) GRANULARITY 1` | Low-cardinality equality; `N` = real max distinct | `status` → `set(64)`, `severity_code` → `set(8)`, `country_code` → `set(256)` |
| `minmax GRANULARITY 1` | Numeric ranges | `request_time` |

- No `GRANULARITY` on `text(...)` indexes (they map terms to rows, not granules).
- Always write `bloom_filter(0.01)` explicitly; never `set(0)`.
- **No index on `client_ip`.** IP lookups go through the `ip_hourly` rollup (§9).

---

## 6. Codec Conventions

The base schema uses `ZSTD(3)` on every non-trivial column and `Delta(8), ZSTD(3)` on
`Timestamp` (as `otel_logs`). Typed MATERIALIZED columns use `CODEC(ZSTD(3))`. Rollup tables
use `Delta(4), ZSTD(1)` on their `DateTime` bucket and `ZSTD(1)` elsewhere.

---

## 7. Nullable / Default Policy

- **No `Nullable` columns.** Use `DEFAULT ''` for strings, `DEFAULT 0` for numerics.
- Missing map keys read as `''`, which the `*OrZero`/`*OrDefault` casts turn into 0/empty.

---

## 8. LowCardinality Policy

Use `LowCardinality(String)` for typed string columns with **fewer than ~10,000 unique
values**: `request_method`, `http_version`, `http_host`, `hostname`, `appname`, `facility`,
`country_code`, `tenant_id`, `ssh_auth_result`.

Do **not** use it for `request_uri`, `http_user_agent`, `http_referer`, `remote_addr`,
`message` or IDs — high-cardinality or unbounded. Referer and user agent look small in dev and
blow past the limit in production.

**Never on numeric types.** ClickHouse Cloud rejects `LowCardinality(UInt16)` with
`Code: 455 SUSPICIOUS_TYPE_FOR_LOW_CARDINALITY`.

---

## 9. Materialized Views

**Every MV runs as `clickstack_mv_definer`:**

```sql
CREATE MATERIALIZED VIEW logs.<name>_mv TO logs.<name>
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS SELECT ...
```

Without it the view runs with the inserting user's rights. The insert-only
`clickstack_ingest` user has no `SELECT` on the source columns, so the base rows are written,
the MV push fails (HTTP 403 / code 497), and the agent retries — duplicating base rows while
the rollups miss them. Both users come from `clickstack-setup` Step 4b. Check with
`python3 common/scripts/lint_mv_definer.py`.

**Bucket column:** always named `Timestamp`.

### Metadata rollups (every table)
`{table}_kv_rollup_15m` and `{table}_key_rollup_15m` (template:
`common/templates/metadata_rollup_mvs.sql.j2`). They power HyperDX attribute autocomplete;
each source sets `metadataMaterializedViews.kvRollupTable` to the kv rollup.
`SummingMergeTree(count)`.

### IP-hunting rollup (every table with a client IP)
`{table}_ip_hourly` — the RunReveal design. One row per `(client_ip, hour, ServiceName)` with a
`count`; `AggregatingMergeTree`, `ORDER BY (client_ip, Timestamp, ServiceName)`, monthly
partitions, 90-day TTL (outlives the base table). The MV skips rows with no parseable IP
(`client_ip = ::`). Hunt an IP or CIDR range there, then read the matching hours from the
base table. No projection, no skip index on `client_ip`. Present on `nginx_access`, `apache_access`, `syslog` (SSH source
IP), `app_logs`, `auth_events`; optional for other json-generic tables
(`clickstack-json-generic/schema/ip_hourly.sql`).

### Analytical rollups (per log type) — ClickStack MV registration convention
Follow the convention from the Dec 2025 ClickStack release
(https://clickhouse.com/blog/whats-new-in-clickstack-december-2025, Beta) so a rollup can be
registered against a source for query acceleration:

```sql
CREATE TABLE logs.<name>
(
    Timestamp     DateTime                              CODEC(Delta(4), ZSTD(1)),
    <dimension>   LowCardinality(String)                CODEC(ZSTD(1)),
    count         SimpleAggregateFunction(sum, UInt64)  CODEC(ZSTD(1)),
    <fn>__<col>   AggregateFunction(<fn>, <type>)       -- e.g. quantile_0_95__request_time
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, <dimensions...>)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;
```

- Read the typed columns in the MV `SELECT`, not `LogAttributes['...']`.
- Plain row count → `count SimpleAggregateFunction(sum, UInt64)`, filled with `count()` (or
  `countIf(...)` for a pre-filtered rollup). A second count in the same row gets its own
  clearly named `SimpleAggregateFunction(sum, UInt64)` column; HyperDX only auto-detects `count`.
- Other aggregates → `<fn>__<column>` with `-State` in the MV and `-Merge` on read.
- Read by re-aggregating (`sum(count)`, `quantileMerge(0.95)(...)`), never `FINAL`.
- Keep registered views per source under ~10. Registration is a HyperDX UI step.

---

## 10. INSERT Conventions

- **Batch inserts only:** 10K–100K rows per INSERT. Never row-by-row.
- **Async inserts** for agents: `async_insert=1&wait_for_async_insert=0`.
- **No `OPTIMIZE TABLE`** in production code paths.
- **No `ALTER TABLE UPDATE`** in hot paths.

---

## 11. Database

All log tables live in the `logs` database (`otel_logs_base.sql` creates it).

---

## 12. JSON Type Policy

**Default: no `JSON` columns.** Every table, json-generic included, stores parsed fields in
`LogAttributes Map(LowCardinality(String), String)`; hot fields become typed MATERIALIZED
columns (§2). That's what the OTel exporter writes and what HyperDX's attribute features read.

The tradeoff: map values are strings, so a numeric field without a typed column needs a cast
in SQL (`toFloat64OrZero(LogAttributes['latency'])`). The `JSON` type keeps numbers numeric
automatically.

**Opt-in variant:** `clickstack-json-generic/schema/json_type_variant.sql` keeps a native-`JSON`
table for users who want that. It is not written by the OTel Collector and gets no HyperDX
attribute autocomplete. If you use it:
- Set `max_dynamic_paths` explicitly — `128` for unknown structure, `0` for thousands of
  distinct paths. Never rely on the bare-type default (1024), which is a known problem in
  Cloud (per-path files per part → merge memory and Keeper pressure). Paths beyond the cap go
  to shared storage, still queryable.
- On 25.8+, also set `merge_max_dynamic_subcolumns_in_wide_part` /
  `merge_max_dynamic_subcolumns_in_compact_part` to the same value.
- Use inline type hints for hot paths: `JSON(max_dynamic_paths=128, user_id UInt64)`.
- Monitor path counts with `clickstack-json-generic/schema/monitor_dynamic_paths.sql`.

---

## 13. OTel Semantic Conventions

Parsed fields go into `LogAttributes` under these keys where one exists, so the same concept
has the same key in every table and every agent:

| OTel attribute key | Typed column (nginx/apache) | Type |
|-------------------|-----------------------------|------|
| `http.response.status_code` | `status` | `UInt16` |
| `http.request.method` | `request_method` | `LowCardinality(String)` |
| `url.path` | `request_uri` | `String` |
| `http.version` | `http_version` | `LowCardinality(String)` |
| `client.address` | `remote_addr`, `client_ip` | `String`, `IPv6` |
| `user.name` | `remote_user` | `LowCardinality(String)` |
| `http.response.body.size` | `body_bytes_sent` | `UInt64` |
| `http.request.header.referer` | `http_referer` | `String` |
| `user_agent.original` | `http_user_agent` | `String` |
| `server.address` | `http_host` | `LowCardinality(String)` |
| `http.server.request.duration` | `request_time` (nginx), `request_time_us` (apache) | `Float32`, `UInt32` |
| `geo.country.iso_code` etc. | `country_code`, ... | `LowCardinality(String)` |

Typed column names are shared, never skill-prefixed (`status`, not `nginx_status`). Keys with
no OTel convention keep the source's name (syslog `hostname`/`appname`, nginx
`nginx.upstream.response_time`, json-generic's own field paths).

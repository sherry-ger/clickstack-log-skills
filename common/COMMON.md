# ClickStack Log Skills — Common Schema Conventions

All skills in this project inherit these conventions. When in conflict, the skill-specific
SKILL.md takes precedence; when a rule is silent, fall back here.

---

## 1. Ingestion Paths

**Path B — Custom direct-to-ClickHouse (recommended for most users)**
Logs flow through Vector / Fluent Bit / Fluentd → dedicated table (e.g. `logs.nginx_access`).
Raw line in `Body`, parsed fields as dedicated typed columns. Better query performance
and compression; no automatic OTel trace correlation. Live in all four skills.

**Path C — OTel Collector gateway, dedicated per-log-type table**
One OTel Collector, one pipeline per log type, each ending in its own `clickhouse` exporter
pointed at that log type's own OTel-shaped table (e.g. `logs.nginx_otel_logs`) — never the
shared `otel_logs`. Raw line in `Body`, parsed fields in `LogAttributes` map. The column set is
fixed by the exporter's `INSERT` statement, so typed columns are structurally unreachable —
accepted tradeoff, not a gap to close. Choose it to standardize on OTel Collector as the
ingestion agent. Live in `clickstack-nginx`; other skills in a future phase.

**Path A — OTel-native, shared `otel_logs` table: SHELVED, do not offer.**
Logs flow through OTel Collector → ClickStack's managed OTLP endpoint → the standard, *shared*
`otel_logs` table. Feasible and officially supported, but deliberately rejected: every log type
lands in one shared table. Path A artifacts still present in `clickstack-nginx`
(`ingestion/otel-collector.yaml`, `schema/otel_materialized_cols.sql`) and the §13 semantic
conventions below are retained for institutional memory only. See `spec.md` §2 and
`otel-native-migration-feasibility.md`. Point users asking for OTel Collector at **Path C**.

---

## 2. Core Columns (all tables)

| Column | Type | Notes |
|--------|------|-------|
| `Timestamp` | `DateTime64(9) CODEC(Delta(8), ZSTD(1))` | Event time. Primary sort dimension. Never use server arrival time. |
| `ServiceName` | `LowCardinality(String) CODEC(ZSTD(1))` | Service identifier. Used by HyperDX for grouping. |
| `SeverityText` | `LowCardinality(String) CODEC(ZSTD(1))` | Log level text. See §4 for mappings. |
| `SeverityNumber` | `UInt8` | Numeric severity. See §4. |
| `Body` | `String CODEC(ZSTD(1))` | **Required.** Raw original log line. Full-text indexed (see §5). |
| `LogAttributes` | `Map(LowCardinality(String), String) CODEC(ZSTD(1))` | Dynamic/overflow attributes. |

**Trace context columns: which tables carry them** (checked against `system.columns`, 2026-12-15):

| Column | Type | Tables |
|--------|------|--------|
| `TraceId` | `String CODEC(ZSTD(1))` | HTTP and app tables: `nginx_access`, `apache_access`, every json-generic table (`json_generic`, `app_logs`, `auth_events`, ...), and the OTel tables (`*_otel_logs`) |
| `SpanId` | `String CODEC(ZSTD(1))` | same as `TraceId` |
| `TraceFlags` | `UInt8` | same as `TraceId` |
| `ResourceAttributes` | `Map(LowCardinality(String), String) CODEC(ZSTD(1))` | OTel tables only (`*_otel_logs`) |
| `ScopeAttributes` | `Map(LowCardinality(String), String) CODEC(ZSTD(1))` | ClickStack's own `otel_logs` only |

**`logs.syslog` deliberately has no `TraceId`/`SpanId`.** Syslog never carries trace context,
so an always-empty column would only add noise. Syslog rows correlate with other sources by
host, IP and user, not by trace. On HTTP tables the columns are empty unless the access-log
format includes a trace header; on json-generic tables they're populated when the wizard maps
a trace field (SKILL.md Step 3).

---

## 3. Table Settings (all Path B tables)

```sql
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, <log-type-key>, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY  -- change INTERVAL value to adjust retention
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1
```

`<log-type-key>` is the highest-cardinality field commonly filtered in WHERE clauses for
that log type (e.g. `status` for HTTP logs, `appname`/`hostname` for syslog).

**Provenance:** this is the exact `ENGINE`/`PARTITION BY`/`TTL`/`SETTINGS` pattern ClickStack's
own `otel_logs` table uses (verified against
https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas), with one
intentional extension: `otel_logs`' `ORDER BY` is only `(toStartOfFiveMinutes(Timestamp),
ServiceName, Timestamp)` since it's a generic table with no per-log-type typed column. Path B
tables have one (`status`, `hostname`, etc.), and it belongs before the trailing `Timestamp` for
the same reason `ServiceName` does — same-value rows cluster together within each 5-minute bucket,
which both compresses better (`LowCardinality` RLE) and lets the sparse primary index skip granules
for `WHERE <log-type-key> = X` filters.

`enable_block_number_column`/`enable_block_offset_column` persist the `_block_number`/
`_block_offset` virtual columns across merges — required for HyperDX's live-tail feature to
paginate stably. Include on every Path B table, not just `otel_logs`.

---

## 4. Severity Mappings

### HTTP status → SeverityText / SeverityNumber
| Status range | SeverityText | SeverityNumber |
|-------------|-------------|---------------|
| 5xx | `ERROR` | 17 |
| 4xx | `WARN` | 13 |
| 3xx, 2xx, 1xx | `INFO` | 9 |

VRL expression:
```rust
.SeverityText = if .status >= 500 { "ERROR" } else if .status >= 400 { "WARN" } else { "INFO" }
.SeverityNumber = if .status >= 500 { 17 } else if .status >= 400 { 13 } else { 9 }
```

### Syslog severity → SeverityText / SeverityNumber
| Syslog level | SeverityText | SeverityNumber |
|-------------|-------------|---------------|
| 0 EMERG | `FATAL` | 21 |
| 1 ALERT | `FATAL` | 21 |
| 2 CRIT | `ERROR` | 17 |
| 3 ERR | `ERROR` | 17 |
| 4 WARNING | `WARN` | 13 |
| 5 NOTICE | `INFO` | 9 |
| 6 INFO | `INFO` | 9 |
| 7 DEBUG | `DEBUG` | 5 |

VRL expression (after `parse_syslog`):
```rust
.SeverityText = if .severity == "emerg" || .severity == "alert" { "FATAL" }
    else if .severity == "crit" || .severity == "err" { "ERROR" }
    else if .severity == "warning" { "WARN" }
    else if .severity == "debug" { "DEBUG" }
    else { "INFO" }
```

---

## 5. Indexes

### Required on every table
```sql
-- Full-text search on the raw log line
INDEX idx_lower_body lower(Body) TYPE text(tokenizer = 'splitByNonAlpha') GRANULARITY 1

-- Attribute key/value search — matches otel_logs' idx_log_attr_key / idx_log_attr_items.
-- LogAttributeItems is a zero-storage ALIAS column (add it alongside LogAttributes):
--   LogAttributeItems Array(String) ALIAS arrayMap((arr) -> concat(arr.1, '=', arr.2), LogAttributes::Array(Tuple(String, String)))
INDEX idx_log_attr_key   mapKeys(LogAttributes) TYPE text(tokenizer = 'array') GRANULARITY 1
INDEX idx_log_attr_items LogAttributeItems      TYPE text(tokenizer = 'array') GRANULARITY 1

-- Trace correlation lookup, if the table carries TraceId (optional — see §2 nginx/apache pattern).
-- No cost when TraceId is empty.
INDEX idx_trace_id TraceId TYPE text(tokenizer = 'array') GRANULARITY 1
```
The `LogAttributes`/`TraceId` indexes above are lifted verbatim from ClickStack's own `otel_logs`
schema (same source as §3) — apply them to every Path B table, not just when convenient.

### Optional per log type
| Index type | Use case | Syntax |
|-----------|----------|--------|
| `text(tokenizer='splitByNonAlpha')` | Free-text column (request_uri, message) | `INDEX idx_col col TYPE text(tokenizer='splitByNonAlpha') GRANULARITY 1` |
| `text(tokenizer='array')` | Map keys/values | `INDEX idx_keys mapKeys(LogAttributes) TYPE text(tokenizer='array') GRANULARITY 1` |
| `bloom_filter(0.01)` | High-cardinality point lookup (IP, trace_id) | `INDEX idx_col col TYPE bloom_filter(0.01) GRANULARITY 1` |
| `set(0)` | Low-cardinality equality filter (status code, method) | `INDEX idx_col col TYPE set(0) GRANULARITY 1` |
| `minmax` | Numeric range scans (latency, bytes) | `INDEX idx_col col TYPE minmax GRANULARITY 1` |

---

## 6. Codec Conventions

| Data type | Recommended codec |
|-----------|------------------|
| `DateTime64` (monotone) | `CODEC(Delta(8), ZSTD(1))` |
| `LowCardinality(String)` | `CODEC(ZSTD(1))` |
| `String` (arbitrary text) | `CODEC(ZSTD(1))` |
| `Map(...)` | `CODEC(ZSTD(1))` |
| `UInt64`, `Float64` (monotone counters) | `CODEC(Delta(8), ZSTD(1))` |
| `UInt16`, `UInt8` (status codes, severity) | `CODEC(ZSTD(1))` |
| `IPv4` | `CODEC(ZSTD(1))` |
| `Float32` (latency) | `CODEC(ZSTD(1))` |

---

## 7. Nullable / Default Policy

- **No `Nullable` columns.** Use `DEFAULT ''` for strings, `DEFAULT 0` for numerics.
- This matches the `otel_logs` convention and avoids null-handling overhead in queries.

---

## 8. LowCardinality Policy

Use `LowCardinality(T)` for **String** columns with **fewer than ~10,000 unique values**:
- `ServiceName`, `SeverityText`, `request_method`, `http_version`, `http_host`, `appname`, `hostname`, `facility_name`

Do **not** use `LowCardinality` for: `Body`, `request_uri`, `http_user_agent`, `http_referer`,
`remote_addr` — these are high-cardinality or unbounded. `http_referer` and `http_user_agent` in
particular look low-cardinality in dev but easily exceed the dictionary limit in production traffic.

**Do not use `LowCardinality` on numeric types** (e.g. `status UInt16`). ClickHouse Cloud rejects
this by default — `Code: 455. SUSPICIOUS_TYPE_FOR_LOW_CARDINALITY` — since it has no benefit for
numeric columns and is disabled unless `allow_suspicious_low_cardinality_types` is explicitly set.
Confirmed live against ClickHouse `26.2.1.474` while applying `logs.nginx_access` (Task C1). Use
plain `status UInt16` — a `set(0)` skip index (see §5) already covers the equality-filter use case.

---

## 9. Materialized Views — Two categories

**Bucket column naming (both categories):** always name the bucketed-time column
`Timestamp` (never `time_bucket` or similar) — matches ClickStack's own MV convention
(see below) and keeps every rollup queryable the same way regardless of source table.

### Metadata rollup MVs (HyperDX autocomplete)
Every Path B table gets two MVs generated from `common/templates/metadata_rollup_mvs.sql.j2`:
- `{table}_kv_rollup_15m` — key/value frequencies in 15-min buckets (powers attribute value autocomplete)
- `{table}_key_rollup_15m` — key-level counts (powers attribute key autocomplete)

These are a project convention for search-bar suggestions, not something mandated by ClickStack
docs — `SummingMergeTree(count)` is fine here.

### Analytical rollup MVs (per log type) — must follow ClickStack's MV registration convention

Verified against the Dec 2025 ClickStack blog
(https://clickhouse.com/blog/whats-new-in-clickstack-december-2025), which documents a **Beta**
feature: register a materialized view against a HyperDX source and it auto-detects + query-
accelerates through it. The convention is exact and must be followed for a rollup to ever be
eligible for registration, even though the rollup works fine as a plain manually-queried table
either way:

```sql
CREATE TABLE logs.<name>
(
    Timestamp     DateTime                             CODEC(Delta(4), ZSTD(1)),
    <dimension>   LowCardinality(String)                CODEC(ZSTD(1)),  -- e.g. ServiceName, status
    count         SimpleAggregateFunction(sum, UInt64)  CODEC(ZSTD(1)),  -- plain row count
    <fn>__<col>   AggregateFunction(<fn>, <type>)                        -- e.g. quantile_0_95__request_time
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, <dimensions...>)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW logs.<name>_mv TO logs.<name>
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    <dimension>,
    count()                    AS count,
    <fn>State(<params>)(<col>) AS <fn>__<col>
FROM logs.<source_table>
GROUP BY Timestamp, <dimensions...>;
```

Rules:
- **Every MV runs as `clickstack_mv_definer`** (`DEFINER = clickstack_mv_definer SQL SECURITY
  DEFINER`, placed between `TO ...` and `AS`). Without it, the view runs with the inserting
  user's rights, so the insert-only `clickstack_ingest` agent user fails with code 497 after the
  base rows were written, and the rollups go out of sync. Both users are created by
  `clickstack-setup` Step 4b.
- Plain row count → column named exactly `count`, type `SimpleAggregateFunction(sum, UInt64)`,
  populated with `count()` (or `countIf(...)` when the MV pre-filters a subset, e.g. an
  errors-only rollup — the column is still just `count` since it's the only count in that row).
- A rollup needing **two distinct counts in one row** (e.g. total + conditional) isn't covered by
  the official convention — use `count` for the primary and a plain, clearly-named
  `SimpleAggregateFunction(sum, UInt64)` column (e.g. `errors`) for the secondary; document that
  the secondary won't be picked up by HyperDX's auto-detection, only `count` will.
- A real aggregate over another column (quantile, avg, max, uniq) → `<fn>__<column>`, e.g.
  `quantile_0_95__request_time`, using the matching `-State` combinator in the MV
  (`quantileState(0.95)(request_time)`) and `-Merge` on read (`quantileMerge(0.95)(...)`).
- Read pattern: do **not** rely on `FINAL` for these tables — re-apply the aggregate at query time
  instead (`sum(count)`, `quantileMerge(0.95)(...)`), grouped by `Timestamp` (or coarser). This is
  the standard `AggregatingMergeTree` read pattern and avoids `FINAL`'s cost.
- Feature is Beta; ClickStack recommends keeping registered view count moderate (<10) per source.
- Registration itself (attaching a view to a source) is a HyperDX UI step — no MCP/REST tool
  exists for it (same gap as data source registration, see spec.md Known Gaps §1/§8).

---

## 10. INSERT Conventions

- **Batch inserts only:** 10K–100K rows per INSERT. Never row-by-row.
- **Async inserts recommended** for ingestion tools: append `async_insert=1&wait_for_async_insert=0` to connection params.
- **No `OPTIMIZE TABLE`** in production code paths.
- **No `ALTER TABLE UPDATE`** in hot paths. Use `ReplacingMergeTree` + new `updated_at` for upserts.
- **`SELECT ... FINAL`** on every `ReplacingMergeTree` read.

---

## 11. Database

All log tables live in the `logs` database. Create it before running any skill:
```sql
CREATE DATABASE IF NOT EXISTS logs;
```

---

## 12. JSON Type Policy

The new `JSON` ClickHouse data type is **GA in version 25.3+** (no experimental flags required). It auto-splits JSON objects into typed sub-columns and is dramatically faster for selective reads on semi-structured data (v25.8: 58× faster reads, 3300× less memory vs. v25.3 for documents with many paths).

**When to use `JSON`:**
- `json-generic` skill — unknown schema at design time; `JSON` type replaces `LogAttributes` entirely.
- Any table ingesting deeply-nested or path-heavy JSON payloads (e.g. nginx+ status API, K8s audit events).

**`max_dynamic_paths` — always set explicitly, never leave at the bare-type default (2026-07-09 correction, source: internal ClickHouse Cloud JSON-type reference doc):**
- **`max_dynamic_paths = 128` is the recommended default for unknown/variable JSON structure** — exactly the `json-generic` scenario. Start here, monitor, adjust.
- **1024 (ClickHouse's own bare-`JSON`-type default) is explicitly called out as "problematic — avoid in Cloud."** Each dynamic path gets its own set of physical files per data part; at Cloud scale (S3-backed storage, wide parts, many dynamic paths) this causes large read-buffer memory overhead during merges and ZooKeeper/Keeper metadata/znode pressure. Do not rely on the bare-type default in any Cloud deployment.
- `0` for genuinely high-cardinality keys (1000s of distinct paths) — pure shared-data storage, no dedicated sub-columns at all.
- Paths beyond the cap are NOT dropped or an error — they fall back to shared-data storage (still queryable, just without a dynamic sub-column's fast path).
- On ClickHouse 25.8+, also set `merge_max_dynamic_subcolumns_in_wide_part`/`merge_max_dynamic_subcolumns_in_compact_part` (same value as `max_dynamic_paths`) as table `SETTINGS` — a merge-time safety net that gradually re-caps path count during normal background merges, without a full rewrite. Omit on pre-25.8 versions (the `CREATE TABLE` will fail on these specific settings otherwise).
- **Monitor actual path/file counts** via `system.parts_columns` — use the `substreams` or `filenames` columns, NOT `subcolumns.names` (which excludes dynamic JSON subcolumns entirely). See `clickstack-json-generic/schema/monitor_dynamic_paths.sql` for ready-to-run queries and the two adjustment options for an already-deployed table (`ALTER ... MODIFY SETTING` — cheap, gradual, via future merges only vs. `ALTER ... MODIFY COLUMN` — expensive, triggers a full mutation rewriting every part, can take hours-to-days on large tables).
- Multiple `JSON` columns each get their own independent `max_dynamic_paths` budget — a table with two JSON columns at 1024 each risks 2048 dynamic paths total. Size each column's cap for its own actual cardinality.
- For paths you know will be frequently queried with a consistent type, use type hints inline: `JSON(max_dynamic_paths=128, user_id UInt64, SKIP debug_info)` — pulls that path out of dynamic-path accounting entirely and gives it a guaranteed real column.

**When to keep `Map(LowCardinality(String), String)`:**
- All structured log skills (nginx, apache, syslog, etc.) — every important field is already a typed column; `LogAttributes` is overflow-only with a small, predictable set of keys. Switching to `JSON` here adds INSERT overhead for no query benefit.

**Caveats:**
- INSERTs are slower with `JSON` (type inference + sub-column splitting). Acceptable for analytics workloads; avoid for extremely high-throughput raw ingestion where you control the schema.
- `null` and missing keys are treated identically — use `DEFAULT 0` / `DEFAULT ''` on typed columns as usual; the JSON column handles its own nulls internally.
- This is NOT unique to JSON — a table with 1000 regular columns has the same wide-part file-count issue. JSON just makes it easy to create that many sub-columns by accident, since nothing forces you to declare them.

---

## 13. OTel Semantic Conventions

**The attribute keys in this table are still current — they're the keys Path C pipelines write
into `LogAttributes`.** The materialized-column *mechanism* below is Path A (shelved, §1); on
Path C you read these keys straight out of the map with an explicit cast instead, e.g.
`toUInt16OrDefault(LogAttributes['http.response.status_code'], toUInt16(0))`. Note the
`toUInt16(0)` default — a bare `0` infers as `UInt8` and ClickHouse rejects the mismatch.

When adding materialized columns to `otel_logs` for HTTP log types:

| OTel attribute key | ClickHouse column name | Type |
|-------------------|----------------------|------|
| `http.response.status_code` | `http_status_code` | `UInt16 MATERIALIZED ...` |
| `http.request.method` | `http_method` | `LowCardinality(String) MATERIALIZED ...` |
| `url.path` | `url_path` | `String MATERIALIZED ...` |
| `client.address` | `client_address` | `String MATERIALIZED ...` |
| `http.response.body.size` | `http_body_size` | `UInt64 MATERIALIZED ...` |
| `user_agent.original` | `user_agent` | `String MATERIALIZED ...` |

Extraction pattern:
```sql
LogAttributes['http.response.status_code'] -- returns String; cast as needed
toUInt16OrDefault(LogAttributes['http.response.status_code'], 0)
```

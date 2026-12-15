-- =============================================================================
-- rollup_mvs.sql — Materialized views for logs.apache_access
-- =============================================================================
-- Run AFTER custom_table.sql (logs.apache_access must exist first).
-- Creates 7 MVs: 2 metadata rollups (HyperDX autocomplete) + 4 analytical + 1 IP hunting rollup.
-- Structurally identical to clickstack-nginx/schema/rollup_mvs.sql — same
-- pattern, apache_access as the source table.
--
-- Analytical rollups follow ClickStack's MV registration convention verified
-- against https://clickhouse.com/blog/whats-new-in-clickstack-december-2025
-- (Beta feature — register a view against a HyperDX source and it auto-detects
-- + query-accelerates through it). See common/COMMON.md §9 for the full rules.
--
-- Execution order matters: create the target table first, then the MV.
-- All target tables use IF NOT EXISTS so this file is safe to re-run.
-- =============================================================================


-- =============================================================================
-- 1. Metadata rollup MVs (HyperDX field/value autocomplete)
-- Instantiated from common/templates/metadata_rollup_mvs.sql.j2 with:
--   database=logs, source_table=apache_access,
--   timestamp_column=Timestamp, attribute_map_cols=[LogAttributes]
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.apache_access_kv_rollup_15m
(
    Timestamp     DateTime                        CODEC(Delta(4), ZSTD(1)),
    attr_key      LowCardinality(String)           CODEC(ZSTD(1)),
    attr_value    String                           CODEC(ZSTD(1)),
    count         UInt64                           CODEC(Delta(8), ZSTD(1))
)
ENGINE = SummingMergeTree(count)
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, attr_key, attr_value)
TTL toDateTime(Timestamp) + INTERVAL 7 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.apache_access_kv_rollup_15m_mv
TO logs.apache_access_kv_rollup_15m
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfFifteenMinutes(Timestamp) AS Timestamp,
    arrayJoin(mapKeys(LogAttributes))  AS attr_key,
    LogAttributes[attr_key]            AS attr_value,
    count()                            AS count
FROM logs.apache_access
GROUP BY Timestamp, attr_key, attr_value;

-- --------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS logs.apache_access_key_rollup_15m
(
    Timestamp     DateTime                        CODEC(Delta(4), ZSTD(1)),
    attr_key      LowCardinality(String)           CODEC(ZSTD(1)),
    count         UInt64                           CODEC(Delta(8), ZSTD(1))
)
ENGINE = SummingMergeTree(count)
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, attr_key)
TTL toDateTime(Timestamp) + INTERVAL 7 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.apache_access_key_rollup_15m_mv
TO logs.apache_access_key_rollup_15m
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfFifteenMinutes(Timestamp) AS Timestamp,
    arrayJoin(mapKeys(LogAttributes))  AS attr_key,
    count()                            AS count
FROM logs.apache_access
GROUP BY Timestamp, attr_key;


-- =============================================================================
-- 2. apache_requests_per_min
-- Feeds: "Requests / min" tile (stacked by status category), "Load" tile
-- (requests/sec — the only panel from the Grafana Prometheus dashboard that
-- has a log-derived equivalent), "Status Code Distribution", "Requests by Host"
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.apache_requests_per_min
(
    Timestamp     DateTime                              CODEC(Delta(4), ZSTD(1)),
    ServiceName   LowCardinality(String)                 CODEC(ZSTD(1)),
    http_host     LowCardinality(String)                 CODEC(ZSTD(1)),
    status        UInt16                                 CODEC(ZSTD(1)),
    count         SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1))
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, ServiceName, http_host, status)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.apache_requests_per_min_mv
TO logs.apache_requests_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    ServiceName,
    http_host,
    status,
    count()                    AS count
FROM logs.apache_access
GROUP BY Timestamp, ServiceName, http_host, status;


-- =============================================================================
-- 3. apache_errors_per_min
-- Feeds: "Error Rate" tile, "Top URLs by Errors" tile
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.apache_errors_per_min
(
    Timestamp     DateTime                              CODEC(Delta(4), ZSTD(1)),
    ServiceName   LowCardinality(String)                 CODEC(ZSTD(1)),
    request_uri   String                                 CODEC(ZSTD(1)),
    status        UInt16                                 CODEC(ZSTD(1)),
    count         SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1))
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, ServiceName, status, request_uri)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.apache_errors_per_min_mv
TO logs.apache_errors_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    ServiceName,
    request_uri,
    status,
    count()                    AS count
FROM logs.apache_access
WHERE status >= 400
GROUP BY Timestamp, ServiceName, request_uri, status;


-- =============================================================================
-- 4. apache_latency_per_min
-- Feeds: "Response time" tile (Grafana dashboard's average-response-time panel
-- has a direct log-derived equivalent here, computed as P50/P95/P99 instead of
-- a simple average). Requires %D in the Apache LogFormat — see custom_table.sql
-- header. True AggregateFunction state columns (quantile needs -State/-Merge).
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.apache_latency_per_min
(
    Timestamp                     DateTime                                CODEC(Delta(4), ZSTD(1)),
    ServiceName                   LowCardinality(String)                   CODEC(ZSTD(1)),
    http_host                     LowCardinality(String)                   CODEC(ZSTD(1)),
    quantile_0_50__request_time_us AggregateFunction(quantile(0.50), UInt32),
    quantile_0_95__request_time_us AggregateFunction(quantile(0.95), UInt32),
    quantile_0_99__request_time_us AggregateFunction(quantile(0.99), UInt32)
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, ServiceName, http_host)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.apache_latency_per_min_mv
TO logs.apache_latency_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp)                          AS Timestamp,
    ServiceName,
    http_host,
    quantileState(0.50)(request_time_us)                AS quantile_0_50__request_time_us,
    quantileState(0.95)(request_time_us)                AS quantile_0_95__request_time_us,
    quantileState(0.99)(request_time_us)                AS quantile_0_99__request_time_us
FROM logs.apache_access
WHERE request_time_us > 0   -- exclude rows where %D was not configured
GROUP BY Timestamp, ServiceName, http_host;

-- Read example (P95 latency in ms, last 1h — quantileMerge, no FINAL):
-- SELECT
--     Timestamp,
--     round(quantileMerge(0.95)(quantile_0_95__request_time_us) / 1000, 1) AS p95_ms
-- FROM logs.apache_latency_per_min
-- WHERE Timestamp >= now() - INTERVAL 1 HOUR
-- GROUP BY Timestamp ORDER BY Timestamp;


-- =============================================================================
-- 5. apache_top_urls_per_hour
-- Feeds: "Top URLs by Errors" tile, "Top URLs" table tile.
-- Two distinct counts in one row (total + 5xx-only) — not covered by the
-- official single-`count` convention (see common/COMMON.md §9); `count` is the
-- primary/auto-detectable metric, `errors` is a plain secondary metric.
--
-- BUG FIX (2026-07-08): originally bucketed by toStartOfHour, ported straight
-- from nginx's equivalent MV — same bug found live there. Stamping each row
-- at the START of its hour means any dashboard time-range picker narrower
-- than "time since the top of the current hour" (Last 15m, Last 1h, etc.)
-- excludes the bucket entirely even though the underlying events are seconds
-- old. Rebucketed to toStartOfMinute, matching every other per-minute rollup
-- in this schema. Table name kept as-is — dashboard SQL already just SUMs
-- across whatever buckets fall in $__timeFilter, unaffected by the change.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.apache_top_urls_per_hour
(
    Timestamp      DateTime                              CODEC(Delta(4), ZSTD(1)),
    request_uri    String                                 CODEC(ZSTD(1)),
    request_method LowCardinality(String)                 CODEC(ZSTD(1)),
    count          SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1)),
    errors         SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1))
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, request_uri, request_method)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.apache_top_urls_per_hour_mv
TO logs.apache_top_urls_per_hour
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp)      AS Timestamp,
    request_uri,
    request_method,
    count()                         AS count,
    countIf(status >= 500)          AS errors
FROM logs.apache_access
GROUP BY Timestamp, request_uri, request_method;


-- =============================================================================
-- IP hunting rollup: apache_access_ip_hourly (RunReveal's design)
-- One row per (client_ip, hour, ServiceName). Sorted by client_ip, so "every hour
-- this IP / CIDR was seen" is a primary-key range read, not a scan of the log table:
--   WITH IPv4CIDRToRange(toIPv4('203.0.113.0'), 24) AS r
--   SELECT Timestamp, sum(count) FROM logs.apache_access_ip_hourly
--   WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2) GROUP BY Timestamp ORDER BY Timestamp;
-- Then read the raw rows for only those hours (see README "IP hunting").
-- Keeps 90 days, longer than the 30-day log TTL, so the "when was it seen" answer
-- outlives the raw rows. Change the TTL to your hunting window.
-- Follows the MV registration convention (Timestamp bucket, count as
-- SimpleAggregateFunction(sum, UInt64), AggregatingMergeTree). Rows with no
-- parseable IP (client_ip = ::) are skipped.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.apache_access_ip_hourly
(
    client_ip    IPv6,
    Timestamp    DateTime,
    ServiceName  LowCardinality(String),
    count        SimpleAggregateFunction(sum, UInt64)
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(Timestamp)
ORDER BY (client_ip, Timestamp, ServiceName)
TTL Timestamp + INTERVAL 90 DAY
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.apache_access_ip_hourly_mv
TO logs.apache_access_ip_hourly
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    client_ip,
    toStartOfHour(Timestamp) AS Timestamp,
    ServiceName,
    count()                  AS count
FROM logs.apache_access
WHERE client_ip != toIPv6('::')
GROUP BY client_ip, Timestamp, ServiceName;


-- =============================================================================
-- Verification query — run after applying this file:
-- =============================================================================
-- SELECT name, engine
-- FROM system.tables
-- WHERE database = 'logs' AND name LIKE 'apache_%'
-- ORDER BY name;
--
-- Expected rows:
--   apache_access                  MergeTree
--   apache_access_ip_hourly         AggregatingMergeTree
--   apache_access_ip_hourly_mv      Materialized View
--   apache_access_key_rollup_15m   SummingMergeTree
--   apache_access_key_rollup_15m_mv Materialized View
--   apache_access_kv_rollup_15m    SummingMergeTree
--   apache_access_kv_rollup_15m_mv  Materialized View
--   apache_errors_per_min          AggregatingMergeTree
--   apache_errors_per_min_mv       Materialized View
--   apache_latency_per_min         AggregatingMergeTree
--   apache_latency_per_min_mv      Materialized View
--   apache_requests_per_min        AggregatingMergeTree
--   apache_requests_per_min_mv     Materialized View
--   apache_top_urls_per_hour       AggregatingMergeTree
--   apache_top_urls_per_hour_mv    Materialized View

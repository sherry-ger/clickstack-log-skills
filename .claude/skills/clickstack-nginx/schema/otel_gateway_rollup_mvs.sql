-- =============================================================================
-- otel_gateway_rollup_mvs.sql — Materialized views for logs.nginx_otel_logs
-- (Path C: OTel Collector gateway)
-- =============================================================================
-- Run AFTER otel_gateway_table.sql (logs.nginx_otel_logs must exist first).
-- Ports 3 of rollup_mvs.sql's 4 analytical rollups (Path B) to read via
-- LogAttributes['...'] map access instead of typed columns — Path C has no
-- typed columns, a permanent tradeoff (see spec.md §2 / otel_gateway_table.sql).
--
-- NOT ported: nginx_latency_per_min. Path B's own request_time column is
-- itself only populated when nginx's LogFormat includes $request_time (not
-- present in the default "combined" format this project's sample data uses —
-- same caveat custom_table.sql already documents for Path B). The OTel
-- gateway's filelog regex (otel-gateway.yaml) does not capture any
-- request-time-equivalent field either, so there is nothing to aggregate here
-- yet. Add a latency rollup once the gateway's regex/LogFormat actually
-- captures it — do not fabricate one now.
--
-- Same MV registration convention as rollup_mvs.sql (see common/COMMON.md §9):
-- bucket column named Timestamp, plain counts named `count`
-- (SimpleAggregateFunction(sum, UInt64)), AggregatingMergeTree, reads re-apply
-- the aggregate instead of relying on FINAL.
--
-- Execution order matters: create the target table first, then the MV.
-- All target tables use IF NOT EXISTS so this file is safe to re-run.
-- MVs only populate on NEW inserts to logs.nginx_otel_logs after creation —
-- they do not retroactively backfill rows already present (no POPULATE used,
-- matching this project's established practice of verifying MVs against
-- fresh test data rather than trusting backfill).
-- =============================================================================


-- =============================================================================
-- 1. nginx_otel_requests_per_min
-- Path C equivalent of nginx_requests_per_min. Feeds the same tile shapes
-- ("Requests / min" stacked by status, "Status Code Distribution").
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.nginx_otel_requests_per_min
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.nginx_otel_requests_per_min_mv
TO logs.nginx_otel_requests_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp)                                        AS Timestamp,
    ServiceName,
    LogAttributes['http.host']                                       AS http_host,
    toUInt16OrDefault(LogAttributes['http.response.status_code'], toUInt16(0)) AS status,
    count()                                                           AS count
FROM logs.nginx_otel_logs
GROUP BY Timestamp, ServiceName, http_host, status;

-- Read example (status-category breakdown, last 1h — re-apply sum(), no FINAL):
-- SELECT Timestamp,
--        sumIf(count, status < 300)                      AS s2xx,
--        sumIf(count, status >= 300 AND status < 400)     AS s3xx,
--        sumIf(count, status >= 400 AND status < 500)     AS s4xx,
--        sumIf(count, status >= 500)                      AS s5xx
-- FROM logs.nginx_otel_requests_per_min
-- WHERE Timestamp >= now() - INTERVAL 1 HOUR
-- GROUP BY Timestamp ORDER BY Timestamp;


-- =============================================================================
-- 2. nginx_otel_errors_per_min
-- Path C equivalent of nginx_errors_per_min. Feeds "Error Rate" /
-- "Top URLs by Errors" tile shapes.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.nginx_otel_errors_per_min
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.nginx_otel_errors_per_min_mv
TO logs.nginx_otel_errors_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp)                                        AS Timestamp,
    ServiceName,
    LogAttributes['url.path']                                        AS request_uri,
    toUInt16OrDefault(LogAttributes['http.response.status_code'], toUInt16(0)) AS status,
    count()                                                           AS count
FROM logs.nginx_otel_logs
WHERE toUInt16OrDefault(LogAttributes['http.response.status_code'], toUInt16(0)) >= 400
GROUP BY Timestamp, ServiceName, request_uri, status;


-- =============================================================================
-- 3. nginx_otel_top_urls_per_min
-- Path C equivalent of nginx_top_urls_per_hour. Named `_per_min` directly
-- (not `_per_hour`) — Path B's own file documents a 2026-07-08 bug where the
-- `_per_hour` name outlived an earlier toStartOfHour->toStartOfMinute
-- rebucket fix; naming it correctly from the start here avoids repeating
-- that mismatch. Two distinct counts in one row (total + 5xx-only) — same
-- documented exception as Path B's version (common/COMMON.md §9).
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.nginx_otel_top_urls_per_min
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.nginx_otel_top_urls_per_min_mv
TO logs.nginx_otel_top_urls_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp)                                                   AS Timestamp,
    LogAttributes['url.path']                                                   AS request_uri,
    LogAttributes['http.request.method']                                        AS request_method,
    count()                                                                      AS count,
    countIf(toUInt16OrDefault(LogAttributes['http.response.status_code'], toUInt16(0)) >= 500) AS errors
FROM logs.nginx_otel_logs
GROUP BY Timestamp, request_uri, request_method;

-- Read example (top 20 URLs by 5xx errors, last 24h — re-apply sum(), no FINAL):
-- SELECT request_uri, request_method, sum(count) AS total, sum(errors) AS err
-- FROM logs.nginx_otel_top_urls_per_min
-- WHERE Timestamp >= now() - INTERVAL 24 HOUR
-- GROUP BY request_uri, request_method
-- ORDER BY err DESC LIMIT 20;


-- =============================================================================
-- Verification query — run after applying this file:
-- =============================================================================
-- SELECT name, engine
-- FROM system.tables
-- WHERE database = 'logs' AND name LIKE 'nginx_otel%'
-- ORDER BY name;
--
-- Expected rows:
--   nginx_otel_logs                     MergeTree
--   nginx_otel_errors_per_min           AggregatingMergeTree
--   nginx_otel_errors_per_min_mv        Materialized View
--   nginx_otel_requests_per_min         AggregatingMergeTree
--   nginx_otel_requests_per_min_mv      Materialized View
--   nginx_otel_top_urls_per_min         AggregatingMergeTree
--   nginx_otel_top_urls_per_min_mv      Materialized View

-- =============================================================================
-- rollup_mvs.sql — Materialized views for logs.json_generic
-- =============================================================================
-- Run AFTER common/schema/otel_logs_base.sql and schema/custom_table.sql.
-- Replace json_generic with your table name (SKILL.md Step 2).
-- Creates 3 MVs: the 2 metadata rollups HyperDX uses for autocomplete, and
-- events_per_min. Fewer analytical rollups than nginx/apache/syslog, because
-- theirs GROUP BY domain columns (status, request_uri, ...) that don't exist
-- generically. Once you know your fields, add rollups on your hinted columns
-- with the same per-minute AggregatingMergeTree pattern (common/COMMON.md §9).
-- A client_ip column also gets schema/ip_hourly.sql.
--
-- Every MV has DEFINER = clickstack_mv_definer SQL SECURITY DEFINER. Without
-- it, inserts by the insert-only clickstack_ingest user fail with code 497
-- while the base-table write still lands (partial write; retries duplicate).
--
-- Execution order matters: create the target table first, then the MV.
-- All objects use IF NOT EXISTS, so this file is safe to re-run.
-- =============================================================================


-- =============================================================================
-- 1. Metadata rollups (HyperDX field/value autocomplete). Register the kv
-- rollup on the source as metadataMaterializedViews (SKILL.md Step 5). The
-- agents flatten JSON to dot keys, so attr_key is e.g. 'user.id'.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.json_generic_kv_rollup_15m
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.json_generic_kv_rollup_15m_mv
TO logs.json_generic_kv_rollup_15m
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfFifteenMinutes(Timestamp) AS Timestamp,
    arrayJoin(mapKeys(LogAttributes))  AS attr_key,
    LogAttributes[attr_key]            AS attr_value,
    count()                            AS count
FROM logs.json_generic
GROUP BY Timestamp, attr_key, attr_value;

-- --------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS logs.json_generic_key_rollup_15m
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.json_generic_key_rollup_15m_mv
TO logs.json_generic_key_rollup_15m
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfFifteenMinutes(Timestamp) AS Timestamp,
    arrayJoin(mapKeys(LogAttributes))  AS attr_key,
    count()                            AS count
FROM logs.json_generic
GROUP BY Timestamp, attr_key;

-- --------------------------------------------------------------------------
-- Schema discovery: which keys appear, ranked (the "Top Attribute Keys" tile):
-- SELECT attr_key, sum(count) AS occurrences FROM logs.json_generic_key_rollup_15m
-- WHERE Timestamp >= now() - INTERVAL 24 HOUR GROUP BY attr_key ORDER BY occurrences DESC LIMIT 50;


-- =============================================================================
-- 2. json_generic_events_per_min
-- Feeds: "Total Events", "Events / min", "Error Rate %", "Events by Severity".
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.json_generic_events_per_min
(
    Timestamp     DateTime                              CODEC(Delta(4), ZSTD(1)),
    ServiceName   LowCardinality(String)                 CODEC(ZSTD(1)),
    SeverityText  LowCardinality(String)                 CODEC(ZSTD(1)),
    count         SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1))
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, ServiceName, SeverityText)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.json_generic_events_per_min_mv
TO logs.json_generic_events_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    ServiceName,
    SeverityText,
    count()                    AS count
FROM logs.json_generic
GROUP BY Timestamp, ServiceName, SeverityText;


-- =============================================================================
-- Verification query — run after applying this file:
-- =============================================================================
-- SELECT name, engine FROM system.tables
-- WHERE database = 'logs' AND match(name, '^json_generic(_kv_rollup_15m|_key_rollup_15m|_events_per_min)?(_mv)?$')
-- ORDER BY name;
--
-- Expected 7 rows: json_generic (MergeTree), json_generic_events_per_min
-- (AggregatingMergeTree) + _mv, json_generic_key_rollup_15m and
-- json_generic_kv_rollup_15m (SummingMergeTree) + _mv each.

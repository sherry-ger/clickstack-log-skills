-- =============================================================================
-- rollup_mvs.sql — Materialized views for logs.json_generic
-- =============================================================================
-- Run AFTER custom_table.sql (logs.json_generic must exist first).
-- Creates 2 MVs — deliberately fewer than nginx/apache/syslog's 6, because
-- those skills' extra 4 analytical rollups (requests/min, errors/min,
-- latency/min, top-urls/hour) all GROUP BY domain-specific columns
-- (status, request_uri, ...) that don't exist generically here. Once you know
-- your actual field names (via the paths-seen rollup below, or by just
-- looking at your source JSON), add your own analytical rollups following the
-- same per-minute/AggregatingMergeTree pattern documented in
-- common/COMMON.md §9 — this file intentionally does not guess at your schema.
--
-- Execution order matters: create the target table first, then the MV.
-- All target tables use IF NOT EXISTS so this file is safe to re-run.
-- =============================================================================


-- =============================================================================
-- 1. json_generic_events_per_min
-- Feeds: "Total Events", "Events / min", "Events by Severity" tiles — the only
-- KPIs that can be computed without knowing your specific field names.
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
-- 2. json_generic_paths_seen_15m
-- JSON-type equivalent of the Map-based kv_rollup_15m/key_rollup_15m pair used
-- by nginx/apache/syslog (common/templates/metadata_rollup_mvs.sql.j2) — those
-- rely on mapKeys(), which has no direct equivalent on a JSON column. This
-- rollup serves the same underlying purpose (schema discovery: "what fields
-- actually exist in my data?") using JSONAllPaths() instead of mapKeys().
-- Feeds: "Top Attribute Paths" tile — use this to find real field names
-- before writing custom dashboard tiles against LogAttributes.<path>.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.json_generic_paths_seen_15m
(
    Timestamp     DateTime                        CODEC(Delta(4), ZSTD(1)),
    attr_path     LowCardinality(String)           CODEC(ZSTD(1)),
    count         UInt64                           CODEC(Delta(8), ZSTD(1))
)
ENGINE = SummingMergeTree(count)
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, attr_path)
TTL toDateTime(Timestamp) + INTERVAL 7 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.json_generic_paths_seen_15m_mv
TO logs.json_generic_paths_seen_15m
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfFifteenMinutes(Timestamp)  AS Timestamp,
    arrayJoin(JSONAllPaths(LogAttributes)) AS attr_path,
    count()                              AS count
FROM logs.json_generic
GROUP BY Timestamp, attr_path;

-- Read example (which paths exist, last 24h, ranked by frequency):
-- SELECT attr_path, sum(count) AS occurrences
-- FROM logs.json_generic_paths_seen_15m
-- WHERE Timestamp >= now() - INTERVAL 24 HOUR
-- GROUP BY attr_path ORDER BY occurrences DESC LIMIT 50;


-- =============================================================================
-- Verification query — run after applying this file:
-- =============================================================================
-- SELECT name, engine
-- FROM system.tables
-- WHERE database = 'logs' AND name LIKE 'json_generic%'
-- ORDER BY name;
--
-- Expected rows:
--   json_generic                       MergeTree
--   json_generic_events_per_min        AggregatingMergeTree
--   json_generic_events_per_min_mv     Materialized View
--   json_generic_paths_seen_15m        SummingMergeTree
--   json_generic_paths_seen_15m_mv     Materialized View

-- =============================================================================
-- ioc_index.sql: logs.ioc_index, entity → source → hour (count, first/last seen).
--
-- One small row per (entity_type, entity, source table, hour), fed by one MV per log
-- table (generated from entity_map.json by render_entity_sql.py). An IOC hunt
-- ("where has 203.0.113.200 been in the last 90 days?") reads a few granules here
-- instead of scanning every log table; the raw drill-down then reads only the hours
-- the index returns (idx_timestamp prunes the raw tables to them).
--
-- Sort key starts with (entity_type, entity): an exact-entity lookup is a primary-key
-- range read. entity is a string: IPs are stored as text, IPv4 without the ::ffff:
-- prefix, so hunts use the address as people write it. CIDR hunts over IPs belong
-- to the per-table {table}_ip_hourly rollups (IPv6-typed, range-scannable).
--
-- Timestamp is the hour bucket (the rollup convention every cleanup/rebuild path in
-- this repo relies on). first_seen / last_seen are the exact raw Timestamps.
-- `source` is the base table name; tools/loggen/cleanup.py rebuilds one source's
-- rows at a time by it.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.ioc_index
(
    entity_type  LowCardinality(String),
    entity       String,
    source       LowCardinality(String),
    Timestamp    DateTime,
    count        SimpleAggregateFunction(sum, UInt64),
    first_seen   SimpleAggregateFunction(min, DateTime64(9)),
    last_seen    SimpleAggregateFunction(max, DateTime64(9))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(Timestamp)
ORDER BY (entity_type, entity, Timestamp, source)
TTL Timestamp + INTERVAL 90 DAY
SETTINGS ttl_only_drop_parts = 1;

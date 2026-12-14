-- =============================================================================
-- otel_gateway_rollup_mvs.sql — Path C analytical rollups over
-- logs.syslog_otel_logs
-- =============================================================================
-- Run AFTER otel_gateway_table.sql (logs.syslog_otel_logs must exist first).
-- Creates 4 analytical MVs. Path B's rollup_mvs.sql creates 6: the 2 metadata
-- rollups (syslog_kv_rollup_15m / syslog_key_rollup_15m, which feed HyperDX's
-- key/value autocomplete) are deliberately NOT ported — every syslog field on
-- this path already lives in LogAttributes, which is covered by the
-- idx_log_attr_key / idx_log_attr_value text indexes on the base table. Same
-- call made for clickstack-nginx's Path C rollups.
--
-- WHY severity_code COMES FROM THE MAP AND NOT SeverityNumber:
-- The base table has a real typed SeverityNumber column, and for most purposes
-- it's the better source (see otel_gateway_table.sql's header). It is NOT
-- sufficient here. common/COMMON.md §4 maps two raw syslog codes onto one
-- SeverityNumber (0 EMERG and 1 ALERT both -> 21; 2 CRIT and 3 ERR both -> 17),
-- so SeverityNumber cannot reconstruct the raw 0-7 scale. Two dashboard tiles
-- need that scale:
--   "Critical/Emergency Count"  severity_code <= 2   (splits CRIT from ERR)
--   "Severity Distribution"     GROUP BY severity_code
-- So these rollups key on the raw code from LogAttributes. For the simpler
-- "is this an error" predicate, severity_code <= 3 and SeverityNumber >= 17 are
-- exactly equivalent — either works.
--
-- CAST DEFAULTS: toUInt8OrDefault(..., toUInt8(6)), never a bare 6. A literal
-- infers its own type and ClickHouse rejects a mismatch against the cast type
-- ("Default value type should be same as cast type") — a live bug found in
-- clickstack-nginx's Path C rollups, 2026-07-15.
--
-- The default is 6 (INFO), NOT 0. Both pipelines in otel-gateway.yaml always
-- set severity_code, so the default should never be reached — but 0 is EMERG on
-- the real syslog scale, so a 0 default would turn any future parsing gap into
-- a flood of phantom emergencies across every severity KPI. This is the same
-- trap custom_table.sql's header warns about and that Path B's SSH heuristic
-- was fixed for during D2 validation.
--
-- Execution order matters: target table first, then the MV.
-- All objects use IF NOT EXISTS so this file is safe to re-run.
-- =============================================================================

-- =============================================================================
-- 1. syslog_otel_events_per_min
-- Feeds: Total Events, Events / min, Error Rate %, Critical/Emergency Count,
--        Events / min by Severity, Severity Distribution.
-- Path B equivalent: logs.syslog_events_per_min
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_otel_events_per_min
(
    Timestamp     DateTime                              CODEC(Delta(4), ZSTD(1)),
    ServiceName   LowCardinality(String)                 CODEC(ZSTD(1)),
    severity_code UInt8                                  CODEC(ZSTD(1)),
    count         SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1))
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, ServiceName, severity_code)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_otel_events_per_min_mv
TO logs.syslog_otel_events_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    ServiceName,
    toUInt8OrDefault(LogAttributes['severity_code'], toUInt8(6)) AS severity_code,
    count()                    AS count
FROM logs.syslog_otel_logs
GROUP BY Timestamp, ServiceName, severity_code;


-- =============================================================================
-- 2. syslog_otel_by_host_per_min
-- Feeds: Top Hosts, Top Apps.
-- Path B equivalent: logs.syslog_by_host_per_min
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_otel_by_host_per_min
(
    Timestamp     DateTime                              CODEC(Delta(4), ZSTD(1)),
    hostname      LowCardinality(String)                 CODEC(ZSTD(1)),
    appname       LowCardinality(String)                 CODEC(ZSTD(1)),
    severity_code UInt8                                  CODEC(ZSTD(1)),
    count         SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1))
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, hostname, appname, severity_code)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_otel_by_host_per_min_mv
TO logs.syslog_otel_by_host_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp)              AS Timestamp,
    LogAttributes['hostname']               AS hostname,
    LogAttributes['appname']                AS appname,
    toUInt8OrDefault(LogAttributes['severity_code'], toUInt8(6)) AS severity_code,
    count()                                 AS count
FROM logs.syslog_otel_logs
GROUP BY Timestamp, hostname, appname, severity_code;


-- =============================================================================
-- 3. syslog_otel_errors_per_min
-- Feeds: error-focused tiles; the SSH Auth variant reuses this by filtering
-- appname = 'sshd' at query time — no dedicated SSH schema object, same
-- decision as Path B (prompt_plan.md D2).
-- severity_code <= 3 covers EMERG(0)/ALERT(1)/CRIT(2)/ERR(3).
-- Path B equivalent: logs.syslog_errors_per_min
--
-- The WHERE repeats the full cast expression rather than referencing the
-- SELECT alias — an MV's WHERE is evaluated against the source row, so relying
-- on a SELECT-list alias there is fragile.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_otel_errors_per_min
(
    Timestamp     DateTime                              CODEC(Delta(4), ZSTD(1)),
    ServiceName   LowCardinality(String)                 CODEC(ZSTD(1)),
    hostname      LowCardinality(String)                 CODEC(ZSTD(1)),
    appname       LowCardinality(String)                 CODEC(ZSTD(1)),
    severity_code UInt8                                  CODEC(ZSTD(1)),
    count         SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1))
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, ServiceName, hostname, appname, severity_code)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_otel_errors_per_min_mv
TO logs.syslog_otel_errors_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp)              AS Timestamp,
    ServiceName,
    LogAttributes['hostname']               AS hostname,
    LogAttributes['appname']                AS appname,
    toUInt8OrDefault(LogAttributes['severity_code'], toUInt8(6)) AS severity_code,
    count()                                 AS count
FROM logs.syslog_otel_logs
WHERE toUInt8OrDefault(LogAttributes['severity_code'], toUInt8(6)) <= 3
GROUP BY Timestamp, ServiceName, hostname, appname, severity_code;


-- =============================================================================
-- 4. syslog_otel_top_senders_per_min
-- Feeds: Top Hosts / Top Apps total+error columns.
-- Path B equivalent: logs.syslog_top_senders_per_hour
--
-- NAMED _per_min, unlike Path B's _per_hour. Path B's table is ALSO
-- minute-bucketed — its name is a known misnomer kept there for continuity
-- with tile naming, and its own comment explains why hour-bucketing was
-- abandoned (an hour bucket stamps every row at the top of the hour, so a
-- "Last 15m" dashboard window excludes all fresh data — a live bug found in
-- nginx/apache on 2026-07-08). Naming it honestly here rather than inheriting
-- the misnomer; same call as clickstack-nginx's Path C rollups.
--
-- Two counts in one row (total + error-only), so `count` is the primary
-- auto-detectable metric and `errors` a plain secondary — see
-- common/COMMON.md §9.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_otel_top_senders_per_min
(
    Timestamp     DateTime                              CODEC(Delta(4), ZSTD(1)),
    hostname      LowCardinality(String)                 CODEC(ZSTD(1)),
    appname       LowCardinality(String)                 CODEC(ZSTD(1)),
    count         SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1)),
    errors        SimpleAggregateFunction(sum, UInt64)   CODEC(ZSTD(1))
)
ENGINE = AggregatingMergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, hostname, appname)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_otel_top_senders_per_min_mv
TO logs.syslog_otel_top_senders_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp)  AS Timestamp,
    LogAttributes['hostname']   AS hostname,
    LogAttributes['appname']    AS appname,
    count()                     AS count,
    countIf(toUInt8OrDefault(LogAttributes['severity_code'], toUInt8(6)) <= 3) AS errors
FROM logs.syslog_otel_logs
GROUP BY Timestamp, hostname, appname;


-- =============================================================================
-- Verification query — run after applying this file:
-- =============================================================================
-- SELECT name, engine
-- FROM system.tables
-- WHERE database = 'logs' AND name LIKE 'syslog_otel%'
-- ORDER BY name;
--
-- Expected rows:
--   syslog_otel_by_host_per_min         AggregatingMergeTree
--   syslog_otel_by_host_per_min_mv      Materialized View
--   syslog_otel_errors_per_min          AggregatingMergeTree
--   syslog_otel_errors_per_min_mv       Materialized View
--   syslog_otel_events_per_min          AggregatingMergeTree
--   syslog_otel_events_per_min_mv       Materialized View
--   syslog_otel_logs                    MergeTree
--   syslog_otel_top_senders_per_min     AggregatingMergeTree
--   syslog_otel_top_senders_per_min_mv  Materialized View
--
-- Reads: re-apply sum(), no FINAL (AggregatingMergeTree with
-- SimpleAggregateFunction(sum) — see common/COMMON.md §9).
-- =============================================================================

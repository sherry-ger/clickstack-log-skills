-- =============================================================================
-- rollup_mvs.sql — Materialized views for logs.syslog
-- =============================================================================
-- Run AFTER custom_table.sql (logs.syslog must exist first).
-- Creates 7 MVs: 2 metadata rollups (HyperDX autocomplete) + 4 analytical + 1 IP hunting rollup.
-- Same pattern as clickstack-nginx / clickstack-apache rollup_mvs.sql.
--
-- Analytical rollups follow ClickStack's MV registration convention verified
-- against https://clickhouse.com/blog/whats-new-in-clickstack-december-2025
-- (Beta feature — register a view against a HyperDX source and it auto-detects
-- + query-accelerates through it). See common/COMMON.md §9 for the full rules.
--
-- No SSH-Auth-specific MV — per prompt_plan.md D2, the SSH Auth dashboard
-- sub-variant is computed via query-time regexpExtract on the raw table /
-- these same rollups, not a dedicated schema object.
--
-- Execution order matters: create the target table first, then the MV.
-- All target tables use IF NOT EXISTS so this file is safe to re-run.
-- =============================================================================


-- =============================================================================
-- 1. Metadata rollup MVs (HyperDX field/value autocomplete)
-- Instantiated from common/templates/metadata_rollup_mvs.sql.j2 with:
--   database=logs, source_table=syslog,
--   timestamp_column=Timestamp, attribute_map_cols=[LogAttributes]
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_kv_rollup_15m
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_kv_rollup_15m_mv
TO logs.syslog_kv_rollup_15m
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfFifteenMinutes(Timestamp) AS Timestamp,
    arrayJoin(mapKeys(LogAttributes))  AS attr_key,
    LogAttributes[attr_key]            AS attr_value,
    count()                            AS count
FROM logs.syslog
GROUP BY Timestamp, attr_key, attr_value;

-- --------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS logs.syslog_key_rollup_15m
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_key_rollup_15m_mv
TO logs.syslog_key_rollup_15m
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfFifteenMinutes(Timestamp) AS Timestamp,
    arrayJoin(mapKeys(LogAttributes))  AS attr_key,
    count()                            AS count
FROM logs.syslog
GROUP BY Timestamp, attr_key;


-- =============================================================================
-- 2. syslog_events_per_min
-- Feeds: the reference dashboard's main "syslog count" panel — a stacked
-- count-per-minute chart broken down by severity (Info/Notice/Warning/Error/
-- Critical/Alert/Emergency), plus the max/avg/total side table.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_events_per_min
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_events_per_min_mv
TO logs.syslog_events_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    ServiceName,
    severity_code,
    count()                    AS count
FROM logs.syslog
GROUP BY Timestamp, ServiceName, severity_code;

-- Read example (severity-stacked count, matching the reference dashboard —
-- re-apply sum(), no FINAL):
-- SELECT Timestamp,
--        sumIf(count, severity_code IN (0,1)) AS emergency_alert,
--        sumIf(count, severity_code IN (2,3)) AS critical_error,
--        sumIf(count, severity_code = 4)      AS warning,
--        sumIf(count, severity_code IN (5,6)) AS notice_info,
--        sumIf(count, severity_code = 7)      AS debug
-- FROM logs.syslog_events_per_min
-- WHERE Timestamp >= now() - INTERVAL 1 HOUR
-- GROUP BY Timestamp ORDER BY Timestamp;


-- =============================================================================
-- 3. syslog_by_host_per_min
-- Feeds: per-host/per-app breakdown tiles ("Top Hosts", "Top Apps"), and the
-- Appname / Hostname dropdown filters from the reference dashboard.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_by_host_per_min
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_by_host_per_min_mv
TO logs.syslog_by_host_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    hostname,
    appname,
    severity_code,
    count()                    AS count
FROM logs.syslog
GROUP BY Timestamp, hostname, appname, severity_code;


-- =============================================================================
-- 4. syslog_errors_per_min
-- Feeds: "Error Rate" / "Critical Events" tiles and the brute-force alert
-- (SSH Auth sub-variant reuses this MV, filtering appname = 'sshd' at query
-- time — no dedicated SSH schema object).
-- severity_code <= 3 covers EMERG(0)/ALERT(1)/CRIT(2)/ERR(3).
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_errors_per_min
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_errors_per_min_mv
TO logs.syslog_errors_per_min
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    ServiceName,
    hostname,
    appname,
    severity_code,
    count()                    AS count
FROM logs.syslog
WHERE severity_code <= 3
GROUP BY Timestamp, ServiceName, hostname, appname, severity_code;

-- SSH Auth brute-force alert query example (>50 failed logins in 5 min,
-- per prompt_plan.md D2 — evaluated against the raw table since "failed
-- login" is a message-content match, not a severity_code match):
-- SELECT hostname, count() AS failed_logins
-- FROM logs.syslog
-- WHERE appname = 'sshd' AND message LIKE '%Failed password%'
--   AND Timestamp >= now() - INTERVAL 5 MINUTE
-- GROUP BY hostname
-- HAVING failed_logins > 50;


-- =============================================================================
-- 5. syslog_top_senders_per_hour
-- Feeds: "Top Hosts" / "Top Apps" table tiles.
-- Two distinct counts in one row (total + error-only) — not covered by the
-- official single-`count` convention (see common/COMMON.md §9); `count` is
-- the primary/auto-detectable metric, `errors` is a plain secondary metric.
--
-- Bucketed by toStartOfMinute, NOT toStartOfHour despite the table name (kept
-- for continuity with the dashboard/tile naming) — a live bug found in
-- clickstack-nginx/apache's identical "_per_hour" MVs on 2026-07-08: bucketing
-- by hour stamps each row at the START of the hour, so any dashboard picker
-- window narrower than "time since the top of the current hour" (Last 15m,
-- Last 1h) excludes fresh data entirely. Fixed proactively here before first
-- deployment — see nginx/apache's rollup_mvs.sql for the live-discovery story.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_top_senders_per_hour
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_top_senders_per_hour_mv
TO logs.syslog_top_senders_per_hour
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS Timestamp,
    hostname,
    appname,
    count()                  AS count,
    countIf(severity_code <= 3) AS errors
FROM logs.syslog
GROUP BY Timestamp, hostname, appname;


-- =============================================================================
-- IP hunting rollup: syslog_ip_hourly (RunReveal's design) — SSH source IPs
-- One row per (client_ip, hour, ServiceName). Sorted by client_ip, so "every hour
-- this IP / CIDR was seen" is a primary-key range read, not a scan of the log table:
--   WITH IPv4CIDRToRange(toIPv4('203.0.113.0'), 24) AS r
--   SELECT Timestamp, sum(count) FROM logs.syslog_ip_hourly
--   WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2) GROUP BY Timestamp ORDER BY Timestamp;
-- Then read the raw rows for only those hours (see README "IP hunting").
-- Keeps 90 days, longer than the 30-day log TTL, so the "when was it seen" answer
-- outlives the raw rows. Change the TTL to your hunting window.
-- Follows the MV registration convention (Timestamp bucket, count as
-- SimpleAggregateFunction(sum, UInt64), AggregatingMergeTree). Rows with no
-- parseable IP (client_ip = ::) are skipped.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.syslog_ip_hourly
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

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.syslog_ip_hourly_mv
TO logs.syslog_ip_hourly
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    client_ip,
    toStartOfHour(Timestamp) AS Timestamp,
    ServiceName,
    count()                  AS count
FROM logs.syslog
WHERE client_ip != toIPv6('::')
GROUP BY client_ip, Timestamp, ServiceName;


-- =============================================================================
-- Verification query — run after applying this file:
-- =============================================================================
-- SELECT name, engine
-- FROM system.tables
-- WHERE database = 'logs' AND name LIKE 'syslog%'
-- ORDER BY name;
--
-- Expected rows:
--   syslog                          MergeTree
--   syslog_by_host_per_min          AggregatingMergeTree
--   syslog_by_host_per_min_mv       Materialized View
--   syslog_errors_per_min           AggregatingMergeTree
--   syslog_errors_per_min_mv        Materialized View
--   syslog_events_per_min           AggregatingMergeTree
--   syslog_events_per_min_mv        Materialized View
--   syslog_ip_hourly                AggregatingMergeTree
--   syslog_ip_hourly_mv             Materialized View
--   syslog_key_rollup_15m           SummingMergeTree
--   syslog_key_rollup_15m_mv        Materialized View
--   syslog_kv_rollup_15m            SummingMergeTree
--   syslog_kv_rollup_15m_mv         Materialized View
--   syslog_top_senders_per_hour     AggregatingMergeTree
--   syslog_top_senders_per_hour_mv  Materialized View

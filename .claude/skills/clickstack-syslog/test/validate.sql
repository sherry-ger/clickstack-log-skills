-- =============================================================================
-- validate.sql — Standalone validation queries for the Syslog Overview dashboard
-- =============================================================================
-- Run each query via mcp-clickhouse run_query to verify data independently of
-- the dashboard. Queries mirror the exact SQL in mcp/dashboard.json.
-- Prerequisites: logs.syslog and all rollup MVs must exist (schema/).
-- Insert test data first for non-zero results (see test/validate_ssh.sql for
-- the SSH Auth section's separate test data path).
-- =============================================================================


-- -----------------------------------------------------------------------------
-- SECTION 1: KPIs
-- -----------------------------------------------------------------------------

-- Tile 1: Total Events
SELECT sum(count) AS total_events
FROM logs.syslog_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 2: Events / min
SELECT round(sum(count) / 60.0, 1) AS events_per_min
FROM logs.syslog_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 3: Error Rate % (severity_code <= 3)
SELECT
    sum(count)                            AS total,
    sumIf(count, severity_code <= 3)      AS errors,
    round(errors / total * 100, 2)        AS error_rate_pct
FROM logs.syslog_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 4: Critical/Emergency Count (severity_code <= 2)
SELECT sumIf(count, severity_code <= 2) AS critical_emergency_count
FROM logs.syslog_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 5: Unique Hosts
SELECT uniq(hostname) AS unique_hosts
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 6: Unique Apps
SELECT uniq(appname) AS unique_apps
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR;


-- -----------------------------------------------------------------------------
-- SECTION 2: Volume / Severity
-- -----------------------------------------------------------------------------

-- Tile 7: Events / min by Severity (stacked bar)
SELECT
    Timestamp,
    sumIf(count, severity_code IN (0,1)) AS emergency_alert,
    sumIf(count, severity_code IN (2,3)) AS critical_error,
    sumIf(count, severity_code = 4)      AS warning,
    sumIf(count, severity_code IN (5,6)) AS notice_info,
    sumIf(count, severity_code = 7)      AS debug
FROM logs.syslog_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY Timestamp
ORDER BY Timestamp;

-- Tile 8: Severity Distribution (table)
SELECT severity_code, sum(count) AS events
FROM logs.syslog_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY severity_code
ORDER BY severity_code;

-- Tile 9: Top Hosts
SELECT
    hostname,
    sum(count)                        AS total,
    sumIf(count, severity_code <= 3)  AS errors
FROM logs.syslog_by_host_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY hostname
ORDER BY total DESC
LIMIT 20;

-- Tile 10: Top Apps
SELECT
    appname,
    sum(count)                        AS total,
    sumIf(count, severity_code <= 3)  AS errors
FROM logs.syslog_by_host_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY appname
ORDER BY total DESC
LIMIT 20;

-- Tile 11: Recent Critical/Error Logs
SELECT Timestamp, hostname, appname, severity_code, message
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND severity_code <= 3
ORDER BY Timestamp DESC
LIMIT 100;


-- -----------------------------------------------------------------------------
-- Alert validation query
-- -----------------------------------------------------------------------------

-- Alert 1: Error Rate > 5%
SELECT
    round(sumIf(count, severity_code <= 3) / sum(count) * 100, 2) AS error_rate_pct,
    if(error_rate_pct > 5, 'ALERT', 'ok')                         AS alert_state
FROM logs.syslog_events_per_min
WHERE Timestamp >= now() - INTERVAL 5 MINUTE;


-- -----------------------------------------------------------------------------
-- MV health check — run after test data insert to confirm all MVs populated
-- -----------------------------------------------------------------------------
SELECT 'syslog_events_per_min'       AS name, count() AS rows FROM logs.syslog_events_per_min
UNION ALL
SELECT 'syslog_by_host_per_min'      AS name, count() AS rows FROM logs.syslog_by_host_per_min
UNION ALL
SELECT 'syslog_errors_per_min'       AS name, count() AS rows FROM logs.syslog_errors_per_min
UNION ALL
SELECT 'syslog_top_senders_per_hour' AS name, count() AS rows FROM logs.syslog_top_senders_per_hour
UNION ALL
SELECT 'syslog_kv_rollup_15m'        AS name, count() AS rows FROM logs.syslog_kv_rollup_15m
UNION ALL
SELECT 'syslog_key_rollup_15m'       AS name, count() AS rows FROM logs.syslog_key_rollup_15m
ORDER BY name;

-- =============================================================================
-- validate.sql — Standalone validation queries for the Nginx Overview dashboard
-- =============================================================================
-- Run each query via mcp-clickhouse run_query to verify data independently
-- of the dashboard. Queries mirror the exact SQL in mcp/dashboard.json (current
-- as of the 2026-07-08 MV registration convention migration — see prompt_plan.md
-- Task C1 addendum #2: rollup tables use Timestamp/count/AggregatingMergeTree,
-- not the original time_bucket/requests/SummingMergeTree; reads re-apply the
-- aggregate (sum/quantileMerge) instead of FINAL).
-- Prerequisites: logs.nginx_access and all rollup MVs must exist (schema/).
-- Insert test data first (Task C3) for non-zero results.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- SECTION 1: KPIs
-- -----------------------------------------------------------------------------

-- Tile 1: Total Requests
SELECT sum(count) AS total_requests
FROM logs.nginx_requests_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 2: Avg Requests / min (over the queried window)
SELECT round(sum(count) / 60.0, 1) AS avg_requests_per_min
FROM logs.nginx_requests_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 3: Error Rate % (5xx, last 1h)
SELECT
    sum(count)                                       AS total,
    sumIf(count, status >= 500)                      AS errors_5xx,
    round(errors_5xx / total * 100, 2)               AS error_rate_pct
FROM logs.nginx_requests_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 4: P95 Latency (last 1h)
-- NOTE: returns null for nginx combined format (no request_time field).
-- Requires extended log format with $request_time.
SELECT round(quantileMerge(0.95)(quantile_0_95__request_time) * 1000, 1) AS p95_latency_ms
FROM logs.nginx_latency_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 5: Unique Visitors (1h)
SELECT uniq(remote_addr) AS unique_visitors
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 6: Total Bytes Sent (1h)
SELECT
    sum(body_bytes_sent)              AS bytes_raw,
    formatReadableSize(bytes_raw)     AS bytes_human
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 7: Bot Traffic %
SELECT
    count()                                                                 AS total,
    countIf(match(http_user_agent, '(?i)bot|crawler|spider|scan|scrape'))  AS bot_requests,
    round(bot_requests / total * 100, 1)                                   AS bot_pct
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR;


-- -----------------------------------------------------------------------------
-- SECTION 2: Request Volume
-- -----------------------------------------------------------------------------

-- Tile 8: Requests / min by status category (stacked bar)
SELECT
    Timestamp,
    sumIf(count, status < 300)                        AS s2xx,
    sumIf(count, status >= 300 AND status < 400)      AS s3xx,
    sumIf(count, status >= 400 AND status < 500)      AS s4xx,
    sumIf(count, status >= 500)                       AS s5xx
FROM logs.nginx_requests_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY Timestamp
ORDER BY Timestamp;

-- Tile 9: Status code distribution (table)
SELECT
    status,
    sum(count) AS requests
FROM logs.nginx_requests_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY status
ORDER BY status;

-- Tile 10: Bytes Sent over time
SELECT
    toStartOfMinute(Timestamp) AS ts,
    sum(body_bytes_sent)       AS bytes_sent
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY ts
ORDER BY ts;


-- -----------------------------------------------------------------------------
-- SECTION 3: Errors
-- -----------------------------------------------------------------------------

-- Tile 11: 5xx Errors / min
SELECT
    Timestamp,
    sum(count) AS errors_5xx
FROM logs.nginx_errors_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND status >= 500
GROUP BY Timestamp
ORDER BY Timestamp;

-- Tile 12: 4xx Errors / min
SELECT
    Timestamp,
    sum(count) AS errors_4xx
FROM logs.nginx_errors_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND status >= 400
  AND status < 500
GROUP BY Timestamp
ORDER BY Timestamp;


-- -----------------------------------------------------------------------------
-- SECTION 4: Top Lists
-- -----------------------------------------------------------------------------

-- Tile 13: Top 20 Requested URLs
SELECT
    request_uri,
    request_method,
    sum(count)      AS total,
    sum(errors)     AS errors_5xx
FROM logs.nginx_top_urls_per_hour
WHERE Timestamp >= now() - INTERVAL 24 HOUR
GROUP BY request_uri, request_method
ORDER BY total DESC
LIMIT 20;

-- Tile 14: Top 20 URLs by 5xx Errors
SELECT
    request_uri,
    request_method,
    sum(errors)     AS errors_5xx,
    sum(count)      AS total
FROM logs.nginx_top_urls_per_hour
WHERE Timestamp >= now() - INTERVAL 24 HOUR
GROUP BY request_uri, request_method
ORDER BY errors_5xx DESC
LIMIT 20;

-- Tile 15: Top 20 Client IPs
SELECT
    toString(remote_addr)   AS ip,
    count()                 AS requests,
    countIf(status >= 400)  AS errors,
    countIf(status >= 500)  AS errors_5xx
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY ip
ORDER BY requests DESC
LIMIT 20;

-- Tile 16: Top 10 User Agents
SELECT
    http_user_agent,
    count()                AS requests,
    countIf(status >= 500) AS errors_5xx
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY http_user_agent
ORDER BY requests DESC
LIMIT 10;

-- Tile 17: Top 10 Referers (exclude direct traffic)
SELECT
    http_referer,
    count() AS requests
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND http_referer != ''
GROUP BY http_referer
ORDER BY requests DESC
LIMIT 10;

-- Tile 18: Requests by Host
SELECT
    http_host,
    sum(count)                             AS total,
    sumIf(count, status >= 500)            AS errors_5xx,
    round(errors_5xx / total * 100, 2)     AS error_rate_pct
FROM logs.nginx_requests_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY http_host
ORDER BY total DESC;

-- Tile 19: Top Countries
-- Requires GeoIP enrichment enabled in vector.yaml (geoip_enrich transform).
-- country_name column will be empty ('') if GeoIP was not configured at ingest time.
-- For historical backfill via ClickHouse dictionary see common/enrichment/geoip.sql.
SELECT
    country_name,
    count()                AS requests,
    countIf(status >= 500) AS errors_5xx
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND country_name != ''
GROUP BY country_name
ORDER BY requests DESC
LIMIT 20;


-- -----------------------------------------------------------------------------
-- SECTION 5: Log Explorer
-- -----------------------------------------------------------------------------

-- Tile 20: Recent Error Logs
SELECT
    Timestamp,
    toString(remote_addr)   AS ip,
    request_method,
    request_uri,
    status,
    Body
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND SeverityText = 'ERROR'
ORDER BY Timestamp DESC
LIMIT 100;


-- -----------------------------------------------------------------------------
-- Alert validation queries
-- -----------------------------------------------------------------------------

-- Alert 1: Error Rate > 5% (should fire during C3 test data insert)
SELECT
    round(sumIf(count, status >= 500) / sum(count) * 100, 2) AS error_rate_pct,
    if(error_rate_pct > 5, 'ALERT', 'ok') AS alert_state
FROM logs.nginx_requests_per_min
WHERE Timestamp >= now() - INTERVAL 5 MINUTE;

-- Alert 2: P95 Latency > 2000ms
SELECT
    round(quantileMerge(0.95)(quantile_0_95__request_time) * 1000, 1) AS p95_ms,
    if(p95_ms > 2000, 'ALERT', 'ok')                AS alert_state
FROM logs.nginx_latency_per_min
WHERE Timestamp >= now() - INTERVAL 5 MINUTE;


-- -----------------------------------------------------------------------------
-- MV health check — run after C3 data insert to confirm all MVs populated
-- (no FINAL needed: SummingMergeTree/AggregatingMergeTree row counts are
-- unaffected by unmerged parts — count() counts physical rows either way)
--
-- BUG FIX (2026-07-08): originally wrapped in an outer `GROUP BY name` over a
-- UNION ALL subquery aliasing count() as `cnt` — the outer count() counted
-- rows PER GROUP in the outer query (always 1, since each branch contributes
-- exactly one row), not the real per-table row counts. Flattened to a plain
-- UNION ALL with no outer wrapping, matching clickstack-apache's (correct)
-- equivalent query.
-- -----------------------------------------------------------------------------
SELECT 'nginx_requests_per_min'      AS name, count() AS rows FROM logs.nginx_requests_per_min
UNION ALL
SELECT 'nginx_errors_per_min'        AS name, count() AS rows FROM logs.nginx_errors_per_min
UNION ALL
SELECT 'nginx_latency_per_min'       AS name, count() AS rows FROM logs.nginx_latency_per_min
UNION ALL
SELECT 'nginx_top_urls_per_hour'     AS name, count() AS rows FROM logs.nginx_top_urls_per_hour
UNION ALL
SELECT 'nginx_access_kv_rollup_15m'  AS name, count() AS rows FROM logs.nginx_access_kv_rollup_15m
UNION ALL
SELECT 'nginx_access_key_rollup_15m' AS name, count() AS rows FROM logs.nginx_access_key_rollup_15m
ORDER BY name;

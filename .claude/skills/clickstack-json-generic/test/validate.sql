-- =============================================================================
-- validate.sql — Standalone validation queries for the JSON Generic Overview
-- dashboard, worked against sample_logs/nginx_json_logs.txt's actual fields
-- (time/remote_ip/remote_user/request/response/bytes/referrer/agent).
-- =============================================================================
-- Run each query via mcp-clickhouse run_query to verify data independently of
-- the dashboard. Prerequisites: logs.json_generic and both rollup MVs must
-- exist (schema/). Insert test data first for non-zero results.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- SECTION 1: KPIs (generic — work regardless of your actual field names)
-- -----------------------------------------------------------------------------

-- Tile 1: Total Events
SELECT sum(count) AS total_events
FROM logs.json_generic_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 2: Events / min
SELECT round(sum(count) / 60.0, 1) AS events_per_min
FROM logs.json_generic_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 3: Unique Service Names
SELECT uniq(ServiceName) AS unique_services
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 4: Unique Attribute Paths
SELECT uniq(attr_path) AS unique_paths
FROM logs.json_generic_paths_seen_15m
WHERE Timestamp >= now() - INTERVAL 1 HOUR;

-- Tile 5: Events by Severity
SELECT
    Timestamp,
    sumIf(count, SeverityText = 'FATAL') AS fatal,
    sumIf(count, SeverityText = 'ERROR') AS error,
    sumIf(count, SeverityText = 'WARN')  AS warn,
    sumIf(count, SeverityText = 'INFO')  AS info,
    sumIf(count, SeverityText = 'DEBUG') AS debug
FROM logs.json_generic_events_per_min
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY Timestamp
ORDER BY Timestamp;

-- Tile 6: Top Attribute Paths (schema discovery)
SELECT attr_path, sum(count) AS occurrences
FROM logs.json_generic_paths_seen_15m
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY attr_path
ORDER BY occurrences DESC
LIMIT 50;

-- Tile 7: Recent Logs
SELECT Timestamp, ServiceName, SeverityText, Body
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
ORDER BY Timestamp DESC
LIMIT 100;


-- -----------------------------------------------------------------------------
-- SECTION 2: Worked examples querying LogAttributes.<path> directly —
-- specific to sample_logs/nginx_json_logs.txt's actual fields. This is what
-- you'd write AFTER using Section 1's "Top Attribute Paths" to discover your
-- own real field names; these exact queries won't apply to a different
-- source's JSON shape.
-- -----------------------------------------------------------------------------

-- Status code distribution (dot notation on the JSON type — no map lookup
-- syntax needed, unlike nginx/apache's typed-column or Map-based approach).
SELECT LogAttributes.response AS status, count() AS requests
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY status
ORDER BY status;

-- Top client IPs.
SELECT LogAttributes.remote_ip AS ip, count() AS requests
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY ip
ORDER BY requests DESC
LIMIT 20;

-- Bytes sent over time.
SELECT toStartOfMinute(Timestamp) AS ts, sum(LogAttributes.bytes) AS bytes_sent
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY ts
ORDER BY ts;

-- Full-text search over the raw line via idx_lower_body — JSONAllValues()
-- (a value-search equivalent to nginx/apache/syslog's Map-based
-- idx_log_attr_items) does not exist yet on this ClickHouse version
-- (confirmed live 2026-07-09 — see custom_table.sql's idx_attrs_paths
-- comment). Body search still covers "does this line contain X anywhere".
SELECT count() FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND lower(Body) LIKE '%apt-http%';

-- Targeted search on a KNOWN path, once discovered via "Top Attribute Paths" —
-- this is the practical alternative to a value-wide index: add a real
-- bloom_filter/text index on the specific sub-column once you know it matters.
SELECT count() FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND LogAttributes.agent LIKE '%APT-HTTP%';


-- -----------------------------------------------------------------------------
-- Alert validation query (only meaningful if severity was actually mapped —
-- see mcp/alerts.json's _dependency note)
-- -----------------------------------------------------------------------------

SELECT
    round(sumIf(count, SeverityText IN ('ERROR', 'FATAL')) / sum(count) * 100, 2) AS error_rate_pct,
    if(error_rate_pct > 5, 'ALERT', 'ok')                                        AS alert_state
FROM logs.json_generic_events_per_min
WHERE Timestamp >= now() - INTERVAL 5 MINUTE;


-- -----------------------------------------------------------------------------
-- MV health check — run after test data insert to confirm all MVs populated
-- -----------------------------------------------------------------------------
SELECT 'json_generic_events_per_min' AS name, count() AS rows FROM logs.json_generic_events_per_min
UNION ALL
SELECT 'json_generic_paths_seen_15m' AS name, count() AS rows FROM logs.json_generic_paths_seen_15m
ORDER BY name;

-- =============================================================================
-- validate.sql — Standalone validation queries for the JSON Generic Overview
-- dashboard, worked against sample_logs/nginx_json_logs.txt's actual fields
-- (time/remote_ip/remote_user/request/response/bytes/referrer/agent).
-- =============================================================================
-- Run each query via mcp-clickhouse run_query to verify data independently of
-- the dashboard. Prerequisites: logs.json_generic and its rollup MVs must
-- exist (schema/). Insert test data first for non-zero results.
-- LogAttributes is a Map of flattened dot keys with String values.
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

-- Tile 4: Unique Attribute Keys
SELECT uniq(attr_key) AS unique_keys
FROM logs.json_generic_key_rollup_15m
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

-- Tile 6: Top Attribute Keys (schema discovery)
SELECT attr_key, sum(count) AS occurrences
FROM logs.json_generic_key_rollup_15m
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY attr_key
ORDER BY occurrences DESC
LIMIT 50;

-- Tile 7: Recent Logs
SELECT Timestamp, ServiceName, SeverityText, Body
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
ORDER BY Timestamp DESC
LIMIT 100;


-- -----------------------------------------------------------------------------
-- SECTION 2: Worked examples on sample_logs/nginx_json_logs.txt's fields. This
-- is what you'd write AFTER "Top Attribute Keys" shows your real keys; these
-- exact queries won't apply to a different JSON shape.
-- Two ways to read a field:
--   * a hinted typed column (schema/custom_table.sql), fast and numeric;
--   * LogAttributes['key'], always available, but a String.
-- -----------------------------------------------------------------------------

-- Status code distribution. With a `status` hint: GROUP BY status.
SELECT toUInt16OrZero(LogAttributes['response']) AS status, count() AS requests
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY status
ORDER BY status;

-- Top client IPs.
SELECT LogAttributes['remote_ip'] AS ip, count() AS requests
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY ip
ORDER BY requests DESC
LIMIT 20;

-- Bytes sent over time (numeric aggregation needs a cast on a Map value).
SELECT toStartOfMinute(Timestamp) AS ts, sum(toUInt64OrZero(LogAttributes['bytes'])) AS bytes_sent
FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY ts
ORDER BY ts;

-- Full-text search over the raw line (Body text index).
SELECT count() FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND hasToken(lower(Body), 'debian');

-- Search one key's value. idx_log_attr_key (base schema) skips granules
-- without the key; an exact match (= 'value') can also use idx_log_attr_items.
SELECT count() FROM logs.json_generic
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND LogAttributes['agent'] LIKE '%APT-HTTP%';

-- Nested JSON is flattened: {"user":{"id":7}} is LogAttributes['user.id'] = '7'.
-- Arrays are JSON text: JSONExtractArrayRaw(LogAttributes['tags']).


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
SELECT 'json_generic_kv_rollup_15m' AS name, count() AS rows FROM logs.json_generic_kv_rollup_15m
UNION ALL
SELECT 'json_generic_key_rollup_15m' AS name, count() AS rows FROM logs.json_generic_key_rollup_15m
ORDER BY name;

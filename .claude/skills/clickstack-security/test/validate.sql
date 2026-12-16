-- =============================================================================
-- validate.sql: post-install checks for clickstack-security (run as an admin user;
-- system.view_refreshes needs a grant the ingest/loggen users don't have).
-- Planted-attack checks (true/false positives, hunt and timeline vs ground truth)
-- live in tools/loggen/verify.py --security.
-- =============================================================================

-- 1. Objects exist: 3 tables, 1 view, one ioc MV per mapped table, 2 rules.
SELECT name, engine FROM system.tables
WHERE database = 'logs'
  AND (name IN ('detections', 'ioc_index', 'sensitive_endpoints', 'entity_events')
       OR name LIKE '%\_ioc\_mv' OR name LIKE 'rule\_%')
ORDER BY name;

-- 2. Rules refresh cleanly: exception empty, last refresh succeeded, next one scheduled.
--    (26.8's status column reads Scheduled/Running; success = last_success_time
--    equals last_refresh_time and exception is empty.)
SELECT view, status, last_refresh_time, last_success_time, next_refresh_time, exception,
       last_success_time = last_refresh_time AND exception = '' AS ok
FROM system.view_refreshes WHERE database = 'logs' ORDER BY view;

-- 3. Idempotency: note count() and count() FINAL, force a refresh, compare.
--    Expect both unchanged and the refresh's written_rows = 0 (no new evidence).
SELECT count() AS raw, (SELECT count() FROM logs.detections FINAL) AS final FROM logs.detections;
SYSTEM REFRESH VIEW logs.rule_credential_stuffing;
SYSTEM REFRESH VIEW logs.rule_sensitive_action_after_new_ip_login;
SYSTEM WAIT VIEW logs.rule_credential_stuffing;
SYSTEM WAIT VIEW logs.rule_sensitive_action_after_new_ip_login;
SELECT view, written_rows FROM system.view_refreshes WHERE database = 'logs' AND view LIKE 'rule\_%';
SELECT count() AS raw, (SELECT count() FROM logs.detections FINAL) AS final FROM logs.detections;

-- 4. IOC lookups use the primary key: expect a PrimaryKey condition on entity_type and
--    entity with "binary search". Granule pruning is visible once a part holds more than
--    one granule (> 8192 index rows).
EXPLAIN indexes = 1
SELECT source, sum(count), min(first_seen), max(last_seen)
FROM logs.ioc_index WHERE entity_type = 'ip' AND entity = '203.0.113.200' GROUP BY source;

-- 5. The index agrees with the raw table (pick any table and entity that has data).
SELECT
    (SELECT sum(count) FROM logs.ioc_index WHERE entity_type = 'ip' AND entity = '203.0.113.200'
       AND source = 'auth_events') AS indexed,
    (SELECT count() FROM logs.auth_events WHERE client_ip = toIPv6('203.0.113.200')) AS raw;

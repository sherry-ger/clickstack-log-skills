-- =============================================================================
-- ioc_hunt.sql: where has an indicator been seen? Summary first, then raw rows.
--
-- Parameters (ClickHouse query parameters: clickhouse-client --param_entity=...,
-- or the params argument of mcp-clickhouse run_query):
--   entity_type  ip | user | username            (the types in logs.ioc_index)
--   entity       e.g. 203.0.113.200, usr_53614, reese.iyer0@harborlane.example
--   start, end   DateTime range, e.g. '2026-12-01 00:00:00' .. '2026-12-16 00:00:00'
--
-- 1. Summary: one row per source table: events, first/last seen (exact raw
--    timestamps) and active hours. Reads logs.ioc_index only (primary-key range on
--    entity_type, entity), so a 90-day hunt costs about the same as a 1-hour one.
-- 2. Drill-down: the raw rows from logs.entity_events, restricted to the hours the
--    index returned. The time bounds come from scalar subqueries, so each base
--    table prunes by idx_timestamp to those hours before matching the entity.
-- =============================================================================

-- 1. Summary
SELECT
    source,
    sum(count)                 AS events,
    min(first_seen)            AS first_seen,
    max(last_seen)             AS last_seen,
    uniqExact(Timestamp)       AS active_hours
FROM logs.ioc_index
WHERE entity_type = {entity_type:String}
  AND entity = {entity:String}
  AND Timestamp >= toStartOfHour({start:DateTime}) AND Timestamp < {end:DateTime}
GROUP BY source
ORDER BY first_seen;

-- 2. Drill-down (first 1000 rows; narrow start/end with the summary to page)
WITH
    (SELECT min(first_seen) FROM logs.ioc_index
     WHERE entity_type = {entity_type:String} AND entity = {entity:String}
       AND Timestamp >= toStartOfHour({start:DateTime}) AND Timestamp < {end:DateTime}) AS t0,
    (SELECT max(last_seen) FROM logs.ioc_index
     WHERE entity_type = {entity_type:String} AND entity = {entity:String}
       AND Timestamp >= toStartOfHour({start:DateTime}) AND Timestamp < {end:DateTime}) AS t1
SELECT Timestamp, source, service, summary,
       if(ip = toIPv6('::'), '', replaceRegexpOne(toString(ip), '^::ffff:', '')) AS ip_text, user, username, tenant, session,
       request_id, trace_id
FROM logs.entity_events
WHERE Timestamp >= t0 AND Timestamp <= t1
  AND multiIf({entity_type:String} = 'ip',       ip = toIPv6OrDefault({entity:String}) AND ip != toIPv6('::'),
              {entity_type:String} = 'user',     user = {entity:String},
              {entity_type:String} = 'username', username = {entity:String},
              0)
ORDER BY Timestamp, source
LIMIT 1000;

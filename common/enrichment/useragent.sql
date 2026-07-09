-- =============================================================================
-- useragent.sql — User-agent parsing for ClickHouse
-- =============================================================================
-- Purpose:
--   Extract browser family, OS, and device type from raw User-Agent strings
--   stored in the http_user_agent column (Path B tables) or Body (search).
--
-- ClickHouse has no built-in UA parsing function. Two approaches:
--
-- OPTION A (recommended): Parse in the ingestion tool, store structured cols.
--   Vector: no built-in UA parser, but regex VRL works for common patterns.
--   Fluent Bit: regex parser or Lua filter.
--   Add materialized columns to the schema (see below).
--   Pros: zero parse cost at query time. Cons: regex maintenance.
--
-- OPTION B: Store raw UA string and parse at query time with regexpExtract.
--   No schema change required. Slower for high-cardinality aggregations.
--   Good for ad-hoc exploration; not recommended for dashboard tiles.
-- =============================================================================


-- =============================================================================
-- OPTION A — Materialized columns (add to Path B table schema)
-- =============================================================================
-- Add these to CREATE TABLE or via ALTER TABLE ADD COLUMN:

-- ALTER TABLE logs.nginx_access
--     ADD COLUMN ua_browser LowCardinality(String) CODEC(ZSTD(1))
--         MATERIALIZED multiIf(
--             http_user_agent LIKE '%Chrome/%' AND http_user_agent NOT LIKE '%Edg/%'
--                 AND http_user_agent NOT LIKE '%OPR/%', 'Chrome',
--             http_user_agent LIKE '%Firefox/%', 'Firefox',
--             http_user_agent LIKE '%Safari/%' AND http_user_agent NOT LIKE '%Chrome/%', 'Safari',
--             http_user_agent LIKE '%Edg/%', 'Edge',
--             http_user_agent LIKE '%OPR/%', 'Opera',
--             http_user_agent LIKE '%curl/%', 'curl',
--             http_user_agent LIKE '%Python%', 'Python',
--             http_user_agent LIKE '%Java/%', 'Java',
--             http_user_agent LIKE '%Go-http-client%', 'Go',
--             http_user_agent LIKE '%bot%' OR http_user_agent LIKE '%crawler%'
--                 OR http_user_agent LIKE '%spider%', 'Bot',
--             'Other'
--         ),
--     ADD COLUMN ua_os LowCardinality(String) CODEC(ZSTD(1))
--         MATERIALIZED multiIf(
--             http_user_agent LIKE '%Windows NT%', 'Windows',
--             http_user_agent LIKE '%Mac OS X%' AND http_user_agent NOT LIKE '%iPhone%'
--                 AND http_user_agent NOT LIKE '%iPad%', 'macOS',
--             http_user_agent LIKE '%Linux%' AND http_user_agent NOT LIKE '%Android%', 'Linux',
--             http_user_agent LIKE '%Android%', 'Android',
--             http_user_agent LIKE '%iPhone%' OR http_user_agent LIKE '%iPad%', 'iOS',
--             'Other'
--         ),
--     ADD COLUMN ua_is_bot UInt8
--         MATERIALIZED (http_user_agent LIKE '%bot%' OR http_user_agent LIKE '%crawler%'
--                        OR http_user_agent LIKE '%spider%'
--                        OR http_user_agent LIKE '%Googlebot%'
--                        OR http_user_agent LIKE '%Baiduspider%') ? 1 : 0;


-- =============================================================================
-- OPTION B — Query-time regexpExtract (no schema change)
-- =============================================================================

-- Browser family from raw UA string:
SELECT
    multiIf(
        match(http_user_agent, 'Edg/')                            , 'Edge',
        match(http_user_agent, 'OPR/')                            , 'Opera',
        match(http_user_agent, 'Chrome/')                          , 'Chrome',
        match(http_user_agent, 'Firefox/')                         , 'Firefox',
        match(http_user_agent, 'Safari/') AND NOT match(http_user_agent, 'Chrome/'), 'Safari',
        match(http_user_agent, 'curl/')                            , 'curl',
        match(http_user_agent, 'Python')                           , 'Python',
        match(http_user_agent, 'Go-http-client')                   , 'Go',
        match(http_user_agent, '(?i)bot|crawler|spider')           , 'Bot',
        'Other'
    ) AS browser,
    count() AS requests
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY browser
ORDER BY requests DESC;

-- OS family from raw UA string:
SELECT
    multiIf(
        match(http_user_agent, 'Windows NT')                      , 'Windows',
        match(http_user_agent, 'Android')                          , 'Android',
        match(http_user_agent, 'iPhone|iPad')                      , 'iOS',
        match(http_user_agent, 'Mac OS X')                         , 'macOS',
        match(http_user_agent, 'Linux')                            , 'Linux',
        'Other'
    ) AS os,
    count() AS requests
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY os
ORDER BY requests DESC;

-- Chrome version extraction example:
SELECT
    regexpExtract(http_user_agent, 'Chrome/(\\d+)', 1) AS chrome_major,
    count() AS requests
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 24 HOUR
  AND match(http_user_agent, 'Chrome/')
GROUP BY chrome_major
ORDER BY toUInt32OrDefault(chrome_major, 0) DESC
LIMIT 10;

-- Top bot user-agents (useful for filtering noise from dashboards):
SELECT
    http_user_agent,
    count() AS requests
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 24 HOUR
  AND match(http_user_agent, '(?i)bot|crawler|spider|scan|scrape')
GROUP BY http_user_agent
ORDER BY requests DESC
LIMIT 20;


-- =============================================================================
-- Vector VRL — regex-based UA enrichment at ingest time (add to transform)
-- =============================================================================
-- Add to the VRL remap transform in vector.yaml after parsing:
--
-- .ua_browser = if match(.http_user_agent, r'Edg/')              { "Edge" }
--   else if match(.http_user_agent, r'OPR/')                     { "Opera" }
--   else if match(.http_user_agent, r'Chrome/')                  { "Chrome" }
--   else if match(.http_user_agent, r'Firefox/')                 { "Firefox" }
--   else if match(.http_user_agent, r'Safari/') &&
--           !match(.http_user_agent, r'Chrome/')                 { "Safari" }
--   else if match(.http_user_agent, r'curl/')                    { "curl" }
--   else if match(.http_user_agent, r'(?i)bot|crawler|spider')   { "Bot" }
--   else                                                          { "Other" }
--
-- .ua_os = if match(.http_user_agent, r'Windows NT')             { "Windows" }
--   else if match(.http_user_agent, r'Android')                  { "Android" }
--   else if match(.http_user_agent, r'iPhone|iPad')              { "iOS" }
--   else if match(.http_user_agent, r'Mac OS X')                 { "macOS" }
--   else if match(.http_user_agent, r'Linux')                    { "Linux" }
--   else                                                          { "Other" }
--
-- Add ua_browser LowCardinality(String) and ua_os LowCardinality(String)
-- columns to the table schema if using this approach.

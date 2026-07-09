-- =============================================================================
-- geoip.sql — Query-time GeoIP enrichment via ClickHouse dictionary
-- =============================================================================
-- WHEN TO USE THIS FILE:
--   Use this approach to enrich IP addresses in HISTORICAL data that was
--   ingested before GeoIP enrichment was configured, or when you cannot
--   modify the ingestion pipeline.
--
-- PREFERRED APPROACH FOR NEW DEPLOYMENTS:
--   Use Vector's built-in `geoip` transform (see ingestion/vector.yaml).
--   It runs at ingest time, works with any MaxMind .mmdb file (GeoLite2 free
--   or GeoIP2 commercial — same format), and stores country/city/lat/lon as
--   typed columns in the log table. Zero query-time cost; no dictionary
--   maintenance required in ClickHouse.
--
-- THIS FILE (query-time dictionary approach):
--   Uses a ClickHouse IP_TRIE dictionary backed by MaxMind GeoLite2 CSV files.
--   dictGet() is called per-query to enrich IPs on the fly. Useful for
--   backfilling geo data on rows already in the table.
--
-- Prerequisites:
--   1. Download GeoLite2 City CSVs from https://dev.maxmind.com/geoip/geolite2-free-geolocation-data
--      (free account required). Files needed:
--        GeoLite2-City-Blocks-IPv4.csv
--        GeoLite2-City-Locations-en.csv
--   2. Host both CSVs at a URL accessible from your ClickHouse Cloud service
--      (e.g. S3, GCS, or a public URL).
--   3. Run this file once to create the staging tables and dictionary.
--
-- Usage after setup:
--   SELECT
--       remote_addr,
--       dictGet('logs.geoip_city', 'country_name', tuple(IPv4StringToNum(toString(remote_addr)))) AS country,
--       dictGet('logs.geoip_city', 'city_name',    tuple(IPv4StringToNum(toString(remote_addr)))) AS city
--   FROM logs.nginx_access
--   WHERE Timestamp >= now() - INTERVAL 1 HOUR
--   LIMIT 100;
-- =============================================================================


-- -----------------------------------------------------------------------------
-- Step 1: Stage the GeoLite2 City Blocks (IPv4) into a ClickHouse table.
-- Replace the URL with your own hosted path or S3 URL.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS logs.geoip_blocks_ipv4
(
    network             String,          -- CIDR, e.g. "1.0.0.0/24"
    geoname_id          UInt32,
    registered_country_geoname_id UInt32,
    represented_country_geoname_id UInt32,
    is_anonymous_proxy  UInt8,
    is_satellite_provider UInt8,
    network_start_int   UInt32 MATERIALIZED IPv4StringToNum(splitByChar('/', network)[1]),
    prefix_len          UInt8  MATERIALIZED toUInt8(splitByChar('/', network)[2])
)
ENGINE = MergeTree
ORDER BY network_start_int;

-- Stage the GeoLite2 City Locations (English) into a lookup table.
CREATE TABLE IF NOT EXISTS logs.geoip_locations
(
    geoname_id          UInt32,
    locale_code         LowCardinality(String),
    continent_code      LowCardinality(String),
    continent_name      LowCardinality(String),
    country_iso_code    LowCardinality(String),
    country_name        LowCardinality(String),
    subdivision_1_iso   LowCardinality(String),
    subdivision_1_name  String,
    subdivision_2_iso   LowCardinality(String),
    subdivision_2_name  String,
    city_name           String,
    metro_code          String,
    time_zone           LowCardinality(String),
    is_in_european_union UInt8
)
ENGINE = MergeTree
ORDER BY geoname_id;

-- Load from your hosted CSV files:
-- INSERT INTO logs.geoip_blocks_ipv4
--     SELECT * FROM url('https://your-host/GeoLite2-City-Blocks-IPv4.csv', CSVWithNames);
-- INSERT INTO logs.geoip_locations
--     SELECT * FROM url('https://your-host/GeoLite2-City-Locations-en.csv', CSVWithNames);


-- -----------------------------------------------------------------------------
-- Step 2: Create the dictionary for fast O(1) IP lookups.
-- Uses IPTrie layout — optimised for CIDR/prefix matching.
-- -----------------------------------------------------------------------------
CREATE DICTIONARY IF NOT EXISTS logs.geoip_city
(
    network_start_int   UInt32,
    prefix_len          UInt8,
    country_name        String DEFAULT '',
    city_name           String DEFAULT '',
    latitude            Float32 DEFAULT 0,
    longitude           Float32 DEFAULT 0
)
PRIMARY KEY network_start_int, prefix_len
SOURCE(CLICKHOUSE(
    DB 'logs'
    TABLE 'geoip_blocks_ipv4'
    -- Join locations inline via a SELECT query if your CH Cloud allows it;
    -- otherwise pre-join and store in geoip_blocks_ipv4.
))
LAYOUT(IP_TRIE())
LIFETIME(MIN 3600 MAX 86400);  -- reload daily


-- -----------------------------------------------------------------------------
-- Step 3: Example enrichment queries
-- -----------------------------------------------------------------------------

-- Top countries by nginx error count (last 24h):
SELECT
    dictGet('logs.geoip_city', 'country_name',
        tuple(IPv4StringToNum(toString(remote_addr)))) AS country,
    countIf(status >= 500)    AS errors,
    count()                    AS total,
    round(errors / total, 4)   AS error_rate
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 24 HOUR
GROUP BY country
ORDER BY errors DESC
LIMIT 20;

-- Map tile data — lat/lon for unique IPs (last 1h):
SELECT
    toString(remote_addr)                                                   AS ip,
    dictGet('logs.geoip_city', 'latitude',  tuple(IPv4StringToNum(toString(remote_addr)))) AS lat,
    dictGet('logs.geoip_city', 'longitude', tuple(IPv4StringToNum(toString(remote_addr)))) AS lon,
    count() AS requests
FROM logs.nginx_access
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY ip, lat, lon
HAVING lat != 0   -- filter unresolved IPs
ORDER BY requests DESC
LIMIT 1000;

-- Failed SSH logins by country (syslog table):
SELECT
    dictGet('logs.geoip_city', 'country_name',
        tuple(IPv4StringToNum(extractAllGroupsHorizontal(Body, 'from\\s+(\\d+\\.\\d+\\.\\d+\\.\\d+)')[1][1]))) AS country,
    count() AS failed_logins
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND Body LIKE '%Invalid user%'
GROUP BY country
ORDER BY failed_logins DESC
LIMIT 20;

-- =============================================================================
-- custom_table.sql: logs.nginx_access on the canonical ClickStack otel_logs schema
--
-- Run in this order:
--   1. common/schema/otel_logs_base.sql with __TABLE__ -> nginx_access
--   2. this file (typed hot-field columns + indexes)
--   3. schema/rollup_mvs.sql
--
-- One table for every agent: Vector, Fluent Bit, Fluentd and the OTel Collector
-- gateway all write logs.nginx_access (live parity-tested 2026-12-15: identical
-- rows from all four). Every parsed field
-- lives in LogAttributes under an OTel semantic-convention key; the columns below
-- are MATERIALIZED from those keys, so agents never send them (ClickHouse ignores
-- them if they do, and computes them on insert).
--
-- IP hunting (RunReveal's design): no projection, and no index on client_ip. The
-- remote_addr bloom filter below only serves exact-IP Lucene searches in HyperDX. A
-- bloom filter can't serve CIDR ranges, and a projection disables distributed index
-- analysis and bypasses the table's skip indexes. Instead, step 1 queries the
-- <table>_ip_hourly rollup (rollup_mvs.sql), which is sorted by client_ip, so equality
-- and CIDR are a key-range read. Step 2 reads this table only for the hours step 1
-- returned. See README "IP hunting".
--
-- Why typed columns at all: HyperDX filters on LogAttributes['k'] compare strings
-- (`>= '500'`), which breaks numeric ranges, and every map read decompresses the
-- whole map. A typed column is a real column: numeric filters, cheap reads, and
-- the rollup MVs and dashboard SQL use it directly. The names are the ones the
-- dashboards, alerts and MVs already use.
--
-- LogAttributes keys (all agents must emit exactly these; values are strings):
--   client.address                 $remote_addr
--   user.name                      $remote_user ("" when "-")
--   http.request.method            method from $request
--   url.path                       path (with query string) from $request
--   http.version                   protocol from $request, e.g. HTTP/1.1
--   http.response.status_code      $status
--   http.response.body.size        $body_bytes_sent
--   http.request.header.referer    $http_referer ("" when "-")
--   user_agent.original            $http_user_agent
--   server.address                 NGINX_SERVICE_HOST (optional)
-- The OTel gateway also adds log.file.name (its file_log receiver); harmless.
-- Only present if your log_format includes them (combined does not):
--   http.server.request.duration   $request_time, seconds
--   nginx.upstream.response_time   $upstream_response_time, seconds
-- Only present if an agent enriches with GeoIP:
--   geo.country.iso_code, geo.country.name, geo.locality.name,
--   geo.location.lat, geo.location.lon
-- =============================================================================

ALTER TABLE logs.nginx_access
    ADD COLUMN IF NOT EXISTS remote_addr            String                 MATERIALIZED LogAttributes['client.address']                                                CODEC(ZSTD(3)),
    -- client_ip: the same address as an IP type, for CIDR hunting and IP rollups.
    -- IPv6 holds both families (IPv4 is stored as ::ffff:a.b.c.d). toIPv6OrDefault
    -- turns an empty or garbage value into :: instead of failing the query, which
    -- isIPAddressInRange(remote_addr, ...) on the String column does. Never put an
    -- ngrambf/tokenbf/text index on it: on 26.8 those silently drop IPv6 matches.
    ADD COLUMN IF NOT EXISTS client_ip IPv6 MATERIALIZED toIPv6OrDefault(LogAttributes['client.address']) CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS remote_user            LowCardinality(String) MATERIALIZED LogAttributes['user.name']                                                     CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS request_method         LowCardinality(String) MATERIALIZED LogAttributes['http.request.method']                                           CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS request_uri            String                 MATERIALIZED LogAttributes['url.path']                                                      CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS http_version           LowCardinality(String) MATERIALIZED LogAttributes['http.version']                                                  CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS status                 UInt16                 MATERIALIZED toUInt16OrDefault(LogAttributes['http.response.status_code'], toUInt16(0))     CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS body_bytes_sent        UInt64                 MATERIALIZED toUInt64OrDefault(LogAttributes['http.response.body.size'], toUInt64(0))       CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS http_referer           String                 MATERIALIZED LogAttributes['http.request.header.referer']                                   CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS http_user_agent        String                 MATERIALIZED LogAttributes['user_agent.original']                                           CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS http_host              LowCardinality(String) MATERIALIZED LogAttributes['server.address']                                                CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS request_time           Float32                MATERIALIZED toFloat32OrDefault(LogAttributes['http.server.request.duration'], toFloat32(0)) CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS upstream_response_time Float32                MATERIALIZED toFloat32OrDefault(LogAttributes['nginx.upstream.response_time'], toFloat32(0)) CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS country_code           LowCardinality(String) MATERIALIZED LogAttributes['geo.country.iso_code']                                          CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS country_name           LowCardinality(String) MATERIALIZED LogAttributes['geo.country.name']                                              CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS city_name              String                 MATERIALIZED LogAttributes['geo.locality.name']                                             CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS latitude               Float32                MATERIALIZED toFloat32OrDefault(LogAttributes['geo.location.lat'], toFloat32(0))            CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS longitude              Float32                MATERIALIZED toFloat32OrDefault(LogAttributes['geo.location.lon'], toFloat32(0))            CODEC(ZSTD(3));

-- Skip indexes on the hot columns (same set the pre-K2 typed table had).
-- bloom_filter(0.01): explicit 1% false-positive rate; the unstated default has
-- differed across ClickHouse versions.
ALTER TABLE logs.nginx_access
    ADD INDEX IF NOT EXISTS idx_request_uri  request_uri  TYPE text(tokenizer = 'splitByNonAlpha'),
    ADD INDEX IF NOT EXISTS idx_remote_addr  remote_addr  TYPE bloom_filter(0.01) GRANULARITY 1,
    ADD INDEX IF NOT EXISTS idx_status       status       TYPE set(64) GRANULARITY 1,
    ADD INDEX IF NOT EXISTS idx_request_time request_time TYPE minmax GRANULARITY 1,
    ADD INDEX IF NOT EXISTS idx_country_code country_code TYPE set(256) GRANULARITY 1;

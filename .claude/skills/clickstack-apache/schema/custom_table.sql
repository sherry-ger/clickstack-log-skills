-- =============================================================================
-- custom_table.sql: logs.apache_access on the canonical ClickStack otel_logs schema
--
-- Run in this order:
--   1. common/schema/otel_logs_base.sql with __TABLE__ -> apache_access
--   2. this file (typed hot-field columns + indexes)
--   3. schema/rollup_mvs.sql
--
-- One table for every agent: Vector, Fluent Bit and Fluentd all write
-- logs.apache_access. Every parsed field lives in LogAttributes under an OTel
-- semantic-convention key. The columns below are MATERIALIZED from those keys,
-- so agents never send them: ClickHouse ignores the value if an agent does, and
-- computes the column on insert. Same model as clickstack-nginx.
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
-- whole map. A typed column is a real column, with numeric filters and cheap
-- reads. The rollup MVs and dashboard SQL use the typed columns directly. Column
-- names are the ones the dashboard, alerts and MVs already use.
--
-- LogAttributes keys (all agents must emit exactly these; values are strings):
--   client.address                 %h
--   user.name                      %u ("" when "-")
--   http.request.method            method from %r
--   url.path                       path (with query string) from %r
--   http.version                   protocol from %r, e.g. HTTP/1.1
--   http.response.status_code      %>s
--   http.response.body.size        %b ("0" when "-")
--   http.request.header.referer    %{Referer}i ("" when "-")
--   user_agent.original            %{User-agent}i
--   server.address                 APACHE_SERVICE_HOST (optional; or %v with vhost_combined)
-- Only present if your LogFormat includes it (combined does not):
--   http.server.request.duration   %D converted to SECONDS (semconv unit); the
--                                  request_time_us column converts back to µs
-- Only present if an agent enriches with GeoIP:
--   geo.country.iso_code, geo.country.name, geo.locality.name,
--   geo.location.lat, geo.location.lon
--
-- Latency: add %D (microseconds) to the Apache LogFormat:
--   LogFormat "%h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-agent}i\" %D" combined_timing
-- Virtual host: use vhost_combined (%v prefix) and emit it as server.address.
--
-- Access logs only: mod_status/apache_exporter metrics (workers, scoreboard,
-- CPU load) cannot be derived from log lines.
-- =============================================================================

ALTER TABLE logs.apache_access
    ADD COLUMN IF NOT EXISTS remote_addr     String                 MATERIALIZED LogAttributes['client.address']                                                          CODEC(ZSTD(3)),
    -- client_ip: the same address as an IP type, for CIDR hunting and IP rollups.
    -- IPv6 holds both families (IPv4 is stored as ::ffff:a.b.c.d). toIPv6OrDefault
    -- turns an empty or garbage value into :: instead of failing the query, which
    -- isIPAddressInRange(remote_addr, ...) on the String column does. Never put an
    -- ngrambf/tokenbf/text index on it: on 26.8 those silently drop IPv6 matches.
    ADD COLUMN IF NOT EXISTS client_ip IPv6 MATERIALIZED toIPv6OrDefault(LogAttributes['client.address']) CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS remote_user     LowCardinality(String) MATERIALIZED LogAttributes['user.name']                                                               CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS request_method  LowCardinality(String) MATERIALIZED LogAttributes['http.request.method']                                                     CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS request_uri     String                 MATERIALIZED LogAttributes['url.path']                                                                CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS http_version    LowCardinality(String) MATERIALIZED LogAttributes['http.version']                                                            CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS status          UInt16                 MATERIALIZED toUInt16OrDefault(LogAttributes['http.response.status_code'], toUInt16(0))               CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS body_bytes_sent UInt64                 MATERIALIZED toUInt64OrDefault(LogAttributes['http.response.body.size'], toUInt64(0))                 CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS http_referer    String                 MATERIALIZED LogAttributes['http.request.header.referer']                                             CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS http_user_agent String                 MATERIALIZED LogAttributes['user_agent.original']                                                     CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS http_host       LowCardinality(String) MATERIALIZED LogAttributes['server.address']                                                          CODEC(ZSTD(3)),
    -- Seconds (semconv) -> microseconds, the unit the dashboard/MVs were built on.
    ADD COLUMN IF NOT EXISTS request_time_us UInt32                 MATERIALIZED toUInt32(round(toFloat64OrZero(LogAttributes['http.server.request.duration']) * 1000000)) CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS country_code    LowCardinality(String) MATERIALIZED LogAttributes['geo.country.iso_code']                                                    CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS country_name    LowCardinality(String) MATERIALIZED LogAttributes['geo.country.name']                                                        CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS city_name       String                 MATERIALIZED LogAttributes['geo.locality.name']                                                       CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS latitude        Float32                MATERIALIZED toFloat32OrDefault(LogAttributes['geo.location.lat'], toFloat32(0))                      CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS longitude       Float32                MATERIALIZED toFloat32OrDefault(LogAttributes['geo.location.lon'], toFloat32(0))                      CODEC(ZSTD(3));

-- Skip indexes on the hot columns (same set the pre-K3 typed table had).
-- bloom_filter(0.01): explicit 1% false-positive rate; the unstated default has
-- differed across ClickHouse versions.
ALTER TABLE logs.apache_access
    ADD INDEX IF NOT EXISTS idx_request_uri     request_uri     TYPE text(tokenizer = 'splitByNonAlpha'),
    ADD INDEX IF NOT EXISTS idx_remote_addr     remote_addr     TYPE bloom_filter(0.01) GRANULARITY 1,
    ADD INDEX IF NOT EXISTS idx_status          status          TYPE set(64) GRANULARITY 1,
    ADD INDEX IF NOT EXISTS idx_request_time_us request_time_us TYPE minmax GRANULARITY 1,
    ADD INDEX IF NOT EXISTS idx_country_code    country_code    TYPE set(256) GRANULARITY 1;

-- Severity mapping (same as nginx; see common/COMMON.md §4), applied by the agents:
--   status >= 500 → ERROR / 17;  status >= 400 → WARN / 13;  else INFO / 9

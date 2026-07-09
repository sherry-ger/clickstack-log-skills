-- =============================================================================
-- custom_table.sql — logs.apache_access (Path B: direct-to-ClickHouse)
-- =============================================================================
-- Creates the primary Apache HTTP Server access log table for ClickStack.
-- Ported from the clickstack-nginx pattern (see clickstack-nginx/schema/custom_table.sql).
-- Path B: Vector / Fluent Bit / Fluentd write directly to this table.
--
-- Reference note: the Grafana dashboard the user sourced (20465_rev1.json,
-- "Apache HTTP server") is a mod_status/apache_exporter Prometheus dashboard —
-- it measures live process state (apache_workers, apache_scoreboard,
-- apache_cpuload, apache_up), not access-log fields. None of those panels can
-- be derived from log lines. This schema instead follows the access-log
-- pattern established for nginx; only the "Load" (requests/sec, bytes sent)
-- and "Response time" concepts from that dashboard translate here, and only
-- if request_time_us is populated (see below). Flag this gap in the dashboard
-- design review — a full port of that Grafana dashboard is not possible from
-- access logs alone.
--
-- Default Apache "combined" LogFormat has NO request-time field (unlike
-- nginx's $request_time, which is in nginx's default combined format).
-- To get latency, add %D (microseconds) to the Apache LogFormat directive:
--   LogFormat "%h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-agent}i\" %D" combined_timing
-- request_time_us defaults to 0 when %D is not configured (matches the
-- P95 Latency null/0 caveat already documented for nginx).
--
-- Default Apache combined format also has no vhost field. To populate
-- http_host, use the "vhost_combined" LogFormat (prepends %v):
--   LogFormat "%v %h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-agent}i\"" vhost_combined
--
-- TraceId/SpanId/TraceFlags included (empty defaults) for optional trace
-- correlation, matching the nginx table — no cost when unused.
--
-- To change retention: modify the INTERVAL value in the TTL line. Default: 30 days.
-- =============================================================================

CREATE DATABASE IF NOT EXISTS logs;

CREATE TABLE IF NOT EXISTS logs.apache_access
(
    -- -------------------------------------------------------------------------
    -- Core ClickStack columns (aligned with otel_logs schema)
    -- -------------------------------------------------------------------------
    Timestamp               DateTime64(9)                   CODEC(Delta(8), ZSTD(1)),
    TraceId                 String          DEFAULT ''      CODEC(ZSTD(1)),
    SpanId                  String          DEFAULT ''      CODEC(ZSTD(1)),
    TraceFlags              UInt8           DEFAULT 0,
    SeverityText            LowCardinality(String)          CODEC(ZSTD(1)),
    SeverityNumber          UInt8           DEFAULT 0,
    ServiceName             LowCardinality(String)          CODEC(ZSTD(1)),
    Body                    String                          CODEC(ZSTD(1)),
    LogAttributes           Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    -- Zero-storage ALIAS for key=value full-text search, matching otel_logs.
    LogAttributeItems       Array(String) ALIAS arrayMap((arr) -> concat(arr.1, '=', arr.2), LogAttributes::Array(Tuple(String, String))),

    -- -------------------------------------------------------------------------
    -- Apache access log parsed fields (combined / vhost_combined format)
    -- -------------------------------------------------------------------------
    remote_addr             IPv4            DEFAULT 0       CODEC(ZSTD(1)),
    remote_user             LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    request_method          LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    request_uri             String          DEFAULT ''      CODEC(ZSTD(1)),
    http_version            LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    status                  UInt16          DEFAULT 0       CODEC(ZSTD(1)),
    body_bytes_sent         UInt64          DEFAULT 0       CODEC(Delta(8), ZSTD(1)),
    http_referer            String          DEFAULT ''      CODEC(ZSTD(1)),
    http_user_agent         String          DEFAULT ''      CODEC(ZSTD(1)),
    -- request_time_us: microseconds ($D directive). 0 if LogFormat lacks %D.
    request_time_us         UInt32          DEFAULT 0       CODEC(ZSTD(1)),
    -- http_host: virtual host ($v directive). '' unless vhost_combined format is used.
    http_host               LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),

    -- -------------------------------------------------------------------------
    -- GeoIP enrichment columns (optional — populated by Vector geoip transform)
    -- -------------------------------------------------------------------------
    -- See common/enrichment/geoip.sql for query-time enrichment of historical data.
    country_code            LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    country_name            LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    city_name               String          DEFAULT ''      CODEC(ZSTD(1)),
    latitude                Float32         DEFAULT 0       CODEC(ZSTD(1)),
    longitude               Float32         DEFAULT 0       CODEC(ZSTD(1)),

    -- -------------------------------------------------------------------------
    -- Indexes
    -- -------------------------------------------------------------------------
    -- No GRANULARITY on text() indexes: see clickstack-nginx/schema/custom_table.sql
    -- for the full rationale (confirmed live, 2026-07-09).
    INDEX idx_lower_body        lower(Body)       TYPE text(tokenizer = 'splitByNonAlpha'),
    -- Attribute key/value search — matches otel_logs' idx_log_attr_key / idx_log_attr_items.
    INDEX idx_log_attr_key      mapKeys(LogAttributes) TYPE text(tokenizer = 'array'),
    INDEX idx_log_attr_items    LogAttributeItems TYPE text(tokenizer = 'array'),
    -- Trace correlation lookup, matches otel_logs' idx_trace_id (no-op cost when TraceId is empty).
    INDEX idx_trace_id          TraceId           TYPE text(tokenizer = 'array'),
    INDEX idx_request_uri       request_uri       TYPE text(tokenizer = 'splitByNonAlpha'),
    INDEX idx_remote_addr       remote_addr       TYPE bloom_filter(0.01) GRANULARITY 1,
    -- Bounded set size, not set(0)/unlimited — see clickstack-nginx's file for the rationale.
    INDEX idx_status            status            TYPE set(64) GRANULARITY 1,
    INDEX idx_request_time_us   request_time_us   TYPE minmax GRANULARITY 1,
    INDEX idx_country_code      country_code      TYPE set(256) GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
-- ORDER BY chosen for the most common HyperDX query pattern:
--   time range → service → status code → individual event lookup
--
-- Trailing component correction (2026-07-09): negate(toUnixTimestamp64Nano(Timestamp)),
-- not plain Timestamp — see clickstack-nginx's file for the full rationale.
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, status, negate(toUnixTimestamp64Nano(Timestamp)))
-- TTL: drop entire partitions after 30 days (ttl_only_drop_parts avoids rewrites).
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
-- enable_block_number_column/enable_block_offset_column persist _block_number/_block_offset
-- virtual columns across merges — required for HyperDX's stable live-tail cursor. Matches
-- the official otel_logs schema (https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas).
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1;


-- =============================================================================
-- Sample source format (sample_logs/apache_logs.txt — Common Log Format, combined):
-- 83.149.9.216 - - [17/May/2015:10:05:03 +0000] "GET /path/to/file.png HTTP/1.1"
--   200 203023 "http://referer.example.com/" "Mozilla/5.0 (...) Chrome/32.0.1700.77"
-- No %D (request_time_us) or %v (http_host) present in this sample — both will be 0/''.
-- =============================================================================

-- =============================================================================
-- Severity mapping (same as nginx — see common/COMMON.md §4):
--   status >= 500 → SeverityText='ERROR', SeverityNumber=17
--   status >= 400 → SeverityText='WARN',  SeverityNumber=13
--   else          → SeverityText='INFO',  SeverityNumber=9
-- =============================================================================

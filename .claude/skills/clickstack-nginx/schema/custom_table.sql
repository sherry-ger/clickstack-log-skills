-- =============================================================================
-- custom_table.sql — logs.nginx_access (Path B: direct-to-ClickHouse)
-- =============================================================================
-- Creates the primary nginx access log table for ClickStack.
-- Path B: Vector / Fluent Bit / Fluentd write directly to this table.
-- All important fields are typed columns; LogAttributes is overflow-only.
--
-- TraceId/SpanId/TraceFlags are included (empty string defaults) so HyperDX
-- can correlate traces if the user later injects trace context via nginx vars
-- or a sidecar. They carry no cost when unused.
--
-- To change retention: modify the INTERVAL value in the TTL line.
-- Default: 30 days.
-- =============================================================================

CREATE DATABASE IF NOT EXISTS logs;

CREATE TABLE IF NOT EXISTS logs.nginx_access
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
    -- Nginx access log parsed fields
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
    -- request_time: seconds with millisecond precision ($request_time nginx var).
    -- Present in combined format. Set to 0 if not available in your log format.
    request_time            Float32         DEFAULT 0       CODEC(ZSTD(1)),
    -- upstream_response_time: only populated when nginx proxies upstream.
    -- Set to 0 in Vector transform if absent (non-proxy nginx installs).
    upstream_response_time  Float32         DEFAULT 0       CODEC(ZSTD(1)),
    http_host               LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),

    -- -------------------------------------------------------------------------
    -- GeoIP enrichment columns (optional — populated by Vector geoip transform)
    -- -------------------------------------------------------------------------
    -- Defaults to empty/0 when GeoIP is not configured; safe to leave unused.
    -- Works with GeoLite2 (free) or GeoIP2 commercial — same .mmdb format.
    -- See ingestion/vector.yaml (commented geoip_enrich transform) for setup.
    -- For query-time enrichment of historical data see common/enrichment/geoip.sql.
    country_code            LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    country_name            LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    city_name               String          DEFAULT ''      CODEC(ZSTD(1)),
    latitude                Float32         DEFAULT 0       CODEC(ZSTD(1)),
    longitude               Float32         DEFAULT 0       CODEC(ZSTD(1)),

    -- -------------------------------------------------------------------------
    -- Indexes
    -- -------------------------------------------------------------------------
    -- Full-text on raw log line — required by all ClickStack skills.
    -- No GRANULARITY on text() indexes: confirmed live (2026-07-09) that ClickHouse
    -- ignores it for this index type (maps terms to row IDs, not granules — an
    -- explicit value is stored as a sentinel meaning "not applicable", verified via
    -- system.data_skipping_indices). Omitted here instead of a misleading GRANULARITY 1.
    INDEX idx_lower_body        lower(Body)       TYPE text(tokenizer = 'splitByNonAlpha'),
    -- Attribute key/value search — matches otel_logs' idx_log_attr_key / idx_log_attr_items.
    INDEX idx_log_attr_key      mapKeys(LogAttributes) TYPE text(tokenizer = 'array'),
    INDEX idx_log_attr_items    LogAttributeItems TYPE text(tokenizer = 'array'),
    -- Trace correlation lookup, matches otel_logs' idx_trace_id (no-op cost when TraceId is empty).
    INDEX idx_trace_id          TraceId           TYPE text(tokenizer = 'array'),
    -- Text search on request path (e.g. find all hits to /api/v1/%).
    INDEX idx_request_uri       request_uri       TYPE text(tokenizer = 'splitByNonAlpha'),
    -- Point lookup by client IP — bloom filter avoids full scans for single IP queries.
    INDEX idx_remote_addr       remote_addr       TYPE bloom_filter(0.01) GRANULARITY 1,
    -- Equality filter on status code (WHERE status = 500). Bounded set size (not
    -- set(0)/unlimited) per ClickHouse's own guidance: choose N to match the real
    -- max distinct values per block. HTTP status codes realistically number well
    -- under 100 in practice; 64 gives headroom without going unbounded.
    INDEX idx_status            status            TYPE set(64) GRANULARITY 1,
    -- Range scan on latency (WHERE request_time > 1.0).
    INDEX idx_request_time      request_time      TYPE minmax GRANULARITY 1,
    -- Equality filter on country (WHERE country_code = 'CN'). ISO 3166-1 has 249
    -- assigned codes; 256 is a clean bound with headroom, still well under the
    -- "few hundred distinct values" threshold where bloom_filter would be preferred.
    INDEX idx_country_code      country_code      TYPE set(256) GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
-- ORDER BY chosen for the most common HyperDX query pattern:
--   time range → service → status code → individual event lookup
--
-- Trailing component correction (2026-07-09): negate(toUnixTimestamp64Nano(Timestamp)),
-- not plain Timestamp. Ascending sort on a negated value is mathematically identical
-- to descending sort on the original — this physically stores rows most-recent-first
-- within any single (bucket, ServiceName, status) group, without needing ClickHouse's
-- `Timestamp DESC` syntax (which requires enabling allow_experimental_reverse_key,
-- confirmed live as disabled by default and flagged experimental by ClickHouse itself).
-- toUnixTimestamp64Nano costs nothing extra vs. Milli/plain-seconds variants (all
-- return Int64, same 8 bytes) and never discards precision — matches this column's
-- own DateTime64(9) declaration. Does not help general "last N minutes across
-- everything" queries (Timestamp isn't a sort-key prefix either way); only benefits
-- queries pinned to one exact group wanting recency within it. See prompt_plan.md D5
-- for the full investigation, including the ALTER TABLE-side restrictions this exact
-- migration hit on already-existing tables (had to drop+recreate rather than ALTER).
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, status, negate(toUnixTimestamp64Nano(Timestamp)))
-- TTL: drop entire partitions after 30 days (ttl_only_drop_parts avoids rewrites).
-- To change: edit the INTERVAL value (e.g. INTERVAL 90 DAY).
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
-- enable_block_number_column/enable_block_offset_column persist _block_number/_block_offset
-- virtual columns across merges — required for HyperDX's stable live-tail cursor. Matches
-- the official otel_logs schema (https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas).
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1;


-- =============================================================================
-- Dead letter handling: see ingestion/vector.yaml
-- =============================================================================
-- Parse failures are routed to a local file sink (not a ClickHouse table) to
-- avoid write back-pressure on the main sink during failure bursts.
-- File: /var/log/vector/nginx_dead_letter_YYYY-MM-DD.log (JSON, one line per event)
-- Metric: clickstack_nginx_parse_errors_total (Prometheus, :8686/metrics)
-- To re-ingest dead letters after fixing the parser, use a separate Vector
-- pipeline that reads the file and maps .body → .message before re-parsing.

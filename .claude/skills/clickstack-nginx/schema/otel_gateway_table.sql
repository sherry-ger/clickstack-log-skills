-- =============================================================================
-- otel_gateway_table.sql — logs.nginx_otel_logs (Path C: OTel Collector gateway)
-- =============================================================================
-- Path C: a single OTel Collector, one pipeline per log type, each pipeline's
-- own `clickhouse` exporter writing into that log type's own dedicated table.
-- Never the shared `otel_logs` (that's Path A — researched, shelved, see
-- spec.md §2 / otel-native-migration-feasibility.md).
--
-- COLUMN LIST IS NOT NEGOTIABLE. Confirmed 2026-07-15 against
-- opentelemetry-collector-contrib/exporter/clickhouseexporter's own
-- logs_insert.sql: the exporter's INSERT statement hardcodes these column
-- names in this order. `create_schema: false` on the exporter side lets this
-- project own indexes/TTL/partitioning/ORDER BY/ENGINE (below), but the
-- column NAMES and TYPES must match exactly or the exporter's startup
-- `DESC TABLE` compatibility check fails. Do not add, remove, or rename any
-- of the 15 columns. Parsed nginx fields live in LogAttributes (no typed
-- columns) — the accepted Path C tradeoff, not something to fix here.
-- =============================================================================

CREATE DATABASE IF NOT EXISTS logs;

CREATE TABLE IF NOT EXISTS logs.nginx_otel_logs
(
    Timestamp               DateTime64(9)                        CODEC(Delta(8), ZSTD(1)),
    TraceId                 String                                CODEC(ZSTD(1)),
    SpanId                  String                                CODEC(ZSTD(1)),
    TraceFlags              UInt8,
    SeverityText            LowCardinality(String)                CODEC(ZSTD(1)),
    SeverityNumber          UInt8,
    ServiceName             LowCardinality(String)                CODEC(ZSTD(1)),
    Body                    String                                CODEC(ZSTD(1)),
    ResourceSchemaUrl       LowCardinality(String)                CODEC(ZSTD(1)),
    ResourceAttributes      Map(LowCardinality(String), String)   CODEC(ZSTD(1)),
    ScopeSchemaUrl          LowCardinality(String)                CODEC(ZSTD(1)),
    ScopeName               String                                CODEC(ZSTD(1)),
    ScopeVersion            LowCardinality(String)                CODEC(ZSTD(1)),
    ScopeAttributes         Map(LowCardinality(String), String)   CODEC(ZSTD(1)),
    LogAttributes           Map(LowCardinality(String), String)   CODEC(ZSTD(1)),

    -- -------------------------------------------------------------------------
    -- Indexes — this project's D5 conventions (custom_table.sql), not the
    -- exporter's own default DDL: no GRANULARITY on text() indexes (confirmed
    -- live 2026-07-09, it's a no-op — see custom_table.sql for the full
    -- rationale), explicit bloom_filter(0.01) where used.
    -- -------------------------------------------------------------------------
    INDEX idx_lower_body        lower(Body)            TYPE text(tokenizer = 'splitByNonAlpha'),
    INDEX idx_trace_id          TraceId                TYPE text(tokenizer = 'array'),
    INDEX idx_res_attr_key      mapKeys(ResourceAttributes)   TYPE text(tokenizer = 'array'),
    INDEX idx_res_attr_value    mapValues(ResourceAttributes) TYPE text(tokenizer = 'array'),
    INDEX idx_scope_attr_key    mapKeys(ScopeAttributes)      TYPE text(tokenizer = 'array'),
    INDEX idx_scope_attr_value  mapValues(ScopeAttributes)    TYPE text(tokenizer = 'array'),
    INDEX idx_log_attr_key      mapKeys(LogAttributes)        TYPE text(tokenizer = 'array'),
    INDEX idx_log_attr_value    mapValues(LogAttributes)      TYPE text(tokenizer = 'array')
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
-- Negated-timestamp trailing component: see custom_table.sql for the full
-- rationale (ascending sort on negate() == descending on the original,
-- without allow_experimental_reverse_key).
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, negate(toUnixTimestamp64Nano(Timestamp)))
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1;

-- =============================================================================
-- otel_traces.sql: the canonical span table (logs.otel_traces).
--
-- Mirrors the otel_traces schema documented at
-- https://clickhouse.com/docs/clickstack/ingesting-data/schemas (checked 2026-12-15):
-- same columns, codecs, MATERIALIZED/ALIAS columns, text indexes, sort key and
-- settings, plus ONE deliberate addition: idx_timestamp (same reason as in
-- otel_logs_base.sql — Timestamp is not a sort-key prefix here either, so raw-SQL
-- time filters from tiles/alerts would otherwise read whole day partitions).
-- Not the older auto-created exporter schema (bloom-filter indexes, ZSTD(1)).
--
-- Written by the OTel Collector clickhouse exporter with create_schema: false and
-- traces_table_name: otel_traces (common/ingestion/otel-traces-gateway.yaml).
-- SampleRate: HyperDX weights counts by it; samplers set SpanAttributes['SampleRate'].
-- =============================================================================

CREATE DATABASE IF NOT EXISTS logs;

CREATE TABLE IF NOT EXISTS logs.otel_traces
(
    Timestamp            DateTime64(9)                          CODEC(Delta(8), ZSTD(3)),
    TraceId              String                                 CODEC(ZSTD(3)),
    SpanId               String                                 CODEC(ZSTD(3)),
    ParentSpanId         String                                 CODEC(ZSTD(3)),
    TraceState           String                                 CODEC(ZSTD(3)),
    SpanName             LowCardinality(String)                 CODEC(ZSTD(3)),
    SpanKind             LowCardinality(String)                 CODEC(ZSTD(3)),
    ServiceName          LowCardinality(String)                 CODEC(ZSTD(3)),
    ResourceAttributes   Map(LowCardinality(String), String)    CODEC(ZSTD(3)),
    ScopeName            String                                 CODEC(ZSTD(3)),
    ScopeVersion         String                                 CODEC(ZSTD(3)),
    SpanAttributes       Map(LowCardinality(String), String)    CODEC(ZSTD(3)),
    Duration             UInt64                                 CODEC(ZSTD(3)),
    StatusCode           LowCardinality(String)                 CODEC(ZSTD(3)),
    StatusMessage        String                                 CODEC(ZSTD(3)),
    `Events.Timestamp`   Array(DateTime64(9))                   CODEC(ZSTD(3)),
    `Events.Name`        Array(LowCardinality(String))          CODEC(ZSTD(3)),
    `Events.Attributes`  Array(Map(LowCardinality(String), String)) CODEC(ZSTD(3)),
    `Links.TraceId`      Array(String)                          CODEC(ZSTD(3)),
    `Links.SpanId`       Array(String)                          CODEC(ZSTD(3)),
    `Links.TraceState`   Array(String)                          CODEC(ZSTD(3)),
    `Links.Attributes`   Array(Map(LowCardinality(String), String)) CODEC(ZSTD(3)),

    `__hdx_materialized_rum.sessionId` String MATERIALIZED ResourceAttributes['rum.sessionId'] CODEC(ZSTD(3)),
    SampleRate           UInt64 MATERIALIZED greatest(toUInt64OrZero(SpanAttributes['SampleRate']), 1) CODEC(T64, ZSTD(3)),

    ResourceAttributeItems Array(String) ALIAS arrayMap(x -> concat(x.1, '=', x.2), CAST(ResourceAttributes, 'Array(Tuple(String, String))')),
    SpanAttributeItems     Array(String) ALIAS arrayMap(x -> concat(x.1, '=', x.2), CAST(SpanAttributes, 'Array(Tuple(String, String))')),

    INDEX idx_trace_id         TraceId                            TYPE text(tokenizer = 'array'),
    INDEX idx_rum_session_id   `__hdx_materialized_rum.sessionId` TYPE text(tokenizer = 'array'),
    INDEX idx_res_attr_key     mapKeys(ResourceAttributes)        TYPE text(tokenizer = 'array'),
    INDEX idx_res_attr_items   ResourceAttributeItems             TYPE text(tokenizer = 'array'),
    INDEX idx_span_attr_key    mapKeys(SpanAttributes)            TYPE text(tokenizer = 'array'),
    INDEX idx_span_attr_items  SpanAttributeItems                 TYPE text(tokenizer = 'array'),
    INDEX idx_duration         Duration                           TYPE minmax GRANULARITY 1,
    INDEX idx_lower_span_name  SpanName                           TYPE text(tokenizer = 'splitByNonAlpha', preprocessor = lower(SpanName)),
    -- Not in the ClickStack doc; see header.
    INDEX idx_timestamp        Timestamp                          TYPE minmax GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (ServiceName, SpanName, toDateTime(Timestamp))
TTL toDate(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

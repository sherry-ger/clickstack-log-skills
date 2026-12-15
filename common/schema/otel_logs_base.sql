-- =============================================================================
-- otel_logs_base.sql: the canonical log table for EVERY clickstack-* skill.
--
-- Mirrors ClickStack's documented otel_logs schema
-- (https://clickhouse.com/docs/clickstack/ingesting-data/schemas, checked 2026-12-15):
-- same columns, codecs, alias columns, indexes, sort key and settings, plus ONE
-- deliberate addition: idx_timestamp (see below). Only the table name and the TTL
-- are parameters. Replace __TABLE__ with the table name
-- (e.g. nginx_access, app_logs) before running.
--
-- Why one schema for every log type: Path B agents (Vector, Fluent Bit, Fluentd)
-- and Path C (OTel Collector gateway) all write the same table, so HyperDX's
-- native attribute features (facets, autocomplete, row panel) work everywhere.
-- Parsed fields live in LogAttributes under OTel semantic-convention keys
-- (common/COMMON.md §13). Each skill then adds typed MATERIALIZED columns for its
-- hot fields in its own schema file; that's ClickStack's own pattern for fields
-- that get filtered or aggregated a lot.
--
-- Do NOT insert into MATERIALIZED or ALIAS columns from an agent; ClickHouse
-- computes them.
-- =============================================================================

CREATE DATABASE IF NOT EXISTS logs;

CREATE TABLE IF NOT EXISTS logs.__TABLE__
(
    Timestamp           DateTime64(9)                           CODEC(Delta(8), ZSTD(3)),
    TraceId             String                                  CODEC(ZSTD(3)),
    SpanId              String                                  CODEC(ZSTD(3)),
    TraceFlags          UInt8,
    SeverityText        LowCardinality(String)                  CODEC(ZSTD(3)),
    SeverityNumber      UInt8,
    ServiceName         LowCardinality(String)                  CODEC(ZSTD(3)),
    Body                String                                  CODEC(ZSTD(3)),
    ResourceSchemaUrl   LowCardinality(String)                  CODEC(ZSTD(3)),
    ResourceAttributes  Map(LowCardinality(String), String)     CODEC(ZSTD(3)),
    ScopeSchemaUrl      LowCardinality(String)                  CODEC(ZSTD(3)),
    ScopeName           String                                  CODEC(ZSTD(3)),
    ScopeVersion        LowCardinality(String)                  CODEC(ZSTD(3)),
    ScopeAttributes     Map(LowCardinality(String), String)     CODEC(ZSTD(3)),
    LogAttributes       Map(LowCardinality(String), String)     CODEC(ZSTD(3)),
    EventName           String                                  CODEC(ZSTD(3)),

    -- ClickStack's stock materialized columns (resource identity + session).
    `__hdx_materialized_k8s.cluster.name`             LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.cluster.name']             CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.container.name`           LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.container.name']           CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.deployment.name`          LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.deployment.name']          CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.namespace.name`           LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.namespace.name']           CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.node.name`                LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.node.name']                CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.pod.name`                 LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.pod.name']                 CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.pod.uid`                  LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.pod.uid']                  CODEC(ZSTD(3)),
    `__hdx_materialized_deployment.environment.name`  LowCardinality(String) MATERIALIZED ResourceAttributes['deployment.environment.name']  CODEC(ZSTD(3)),
    `__hdx_materialized_session.id`                   String                 MATERIALIZED LogAttributes['session.id']                        CODEC(ZSTD(3)),

    -- key=value views of each map, for the *_items text indexes (no storage).
    ResourceAttributeItems  Array(String) ALIAS arrayMap(x -> concat(x.1, '=', x.2), CAST(ResourceAttributes, 'Array(Tuple(String, String))')),
    ScopeAttributeItems     Array(String) ALIAS arrayMap(x -> concat(x.1, '=', x.2), CAST(ScopeAttributes, 'Array(Tuple(String, String))')),
    LogAttributeItems       Array(String) ALIAS arrayMap(x -> concat(x.1, '=', x.2), CAST(LogAttributes, 'Array(Tuple(String, String))')),

    INDEX idx_trace_id          TraceId                             TYPE text(tokenizer = 'array'),
    INDEX idx_session_id        `__hdx_materialized_session.id`     TYPE text(tokenizer = 'array'),
    INDEX idx_res_attr_key      mapKeys(ResourceAttributes)         TYPE text(tokenizer = 'array'),
    INDEX idx_res_attr_items    ResourceAttributeItems              TYPE text(tokenizer = 'array'),
    INDEX idx_scope_attr_key    mapKeys(ScopeAttributes)            TYPE text(tokenizer = 'array'),
    INDEX idx_scope_attr_items  ScopeAttributeItems                 TYPE text(tokenizer = 'array'),
    INDEX idx_log_attr_key      mapKeys(LogAttributes)              TYPE text(tokenizer = 'array'),
    INDEX idx_log_attr_items    LogAttributeItems                   TYPE text(tokenizer = 'array'),
    INDEX idx_lower_body        lower(Body)                         TYPE text(tokenizer = 'splitByNonAlpha'),
    -- Not in the ClickStack doc. On ClickHouse 26.8 a filter on raw Timestamp does
    -- NOT prune through the toStartOfFiveMinutes(Timestamp) sort key; only a
    -- toStartOfFiveMinutes(Timestamp) filter does. HyperDX adds that filter to its own
    -- queries, but raw-SQL dashboard tiles, alerts and detection SQL don't, so they
    -- would read whole day partitions. Measured on 20M rows: a 1-hour raw Timestamp
    -- filter went from 2442/2442 to 4/2442 granules with this index. Same fix
    -- RunReveal shipped for Harvey (~78x fewer rows read).
    INDEX idx_timestamp         Timestamp                           TYPE minmax GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1,
         enable_block_number_column = 1, enable_block_offset_column = 1;

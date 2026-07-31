-- =============================================================================
-- otel_gateway_table.sql — logs.syslog_otel_logs (Path C: OTel Collector gateway)
-- =============================================================================
-- Path C: a single OTel Collector, one pipeline per log type, each pipeline's
-- own `clickhouse` exporter writing into that log type's own dedicated table.
-- Never the shared `otel_logs` (that's Path A — researched, shelved, see
-- spec.md §2 / otel-native-migration-feasibility.md).
--
-- This table serves BOTH syslog ingestion shapes, exactly as Path B's
-- logs.syslog does:
--   1. Wire-protocol syslog (RFC 3164 / RFC 5424) via the `syslog` receiver
--      on a TCP listener — ServiceName = 'syslog'.
--   2. SSH auth file tailing (/var/log/auth.log, /var/log/secure) via the
--      `filelog` receiver — ServiceName = 'ssh-auth'. These lines have NO
--      <PRI> prefix, so the `syslog` receiver rejects them outright; hence a
--      separate pipeline, not a separate table.
-- Both pipelines share one `clickhouse` exporter. See ingestion/otel-gateway.yaml.
--
-- COLUMN LIST IS NOT NEGOTIABLE. Confirmed 2026-07-15 against
-- opentelemetry-collector-contrib/exporter/clickhouseexporter's own
-- logs_insert.sql: the exporter's INSERT statement hardcodes these column
-- names in this order. `create_schema: false` on the exporter side lets this
-- project own indexes/TTL/partitioning/ORDER BY/ENGINE (below), but the
-- column NAMES and TYPES must match exactly or the exporter's startup
-- `DESC TABLE` compatibility check fails. Do not add, remove, or rename any
-- of the 15 columns.
--
-- WHAT PATH B HAS THAT THIS CANNOT: logs.syslog carries facility, facility_code,
-- priority, severity_code, hostname, appname, procid, msgid, structured_data,
-- and message as dedicated typed columns. Here they all live in LogAttributes
-- as strings. That's the accepted Path C tradeoff (spec.md §2), not something
-- to fix here. Anyone needing typed-column performance should use Path B.
--
-- SEVERITY — read this before writing queries against this table:
-- Prefer the core SeverityNumber/SeverityText columns over
-- LogAttributes['severity_code']. Per common/COMMON.md §4 the two are
-- equivalent for the common "is this an error" question:
--     Path B   severity_code <= 3     (EMERG/ALERT/CRIT/ERR)
--     Path C   SeverityNumber >= 17   (FATAL=21, ERROR=17)
-- SeverityNumber is a real typed column needing no map lookup or cast, and it
-- does not depend on the `syslog` receiver's severity_code emission, which is
-- version-dependent (see ingestion/otel-collector.yaml's own caveat, and H2's
-- live findings recorded in ingestion/otel-gateway.yaml). Use
-- LogAttributes['severity_code'] only where the finer raw 0-7 split actually
-- matters — e.g. separating EMERG/ALERT from CRIT/ERR.
-- =============================================================================

CREATE DATABASE IF NOT EXISTS logs;

CREATE TABLE IF NOT EXISTS logs.syslog_otel_logs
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
    --
    -- No equivalent of Path B's idx_message / idx_hostname / idx_appname /
    -- idx_severity_code here: those index typed columns that don't exist on
    -- this table. Their queries are served instead by idx_log_attr_key /
    -- idx_log_attr_value below (every syslog field is a LogAttributes entry)
    -- and by idx_lower_body for free-text search over the raw line.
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
-- ORDER BY: deliberately the same shape as logs.nginx_otel_logs, NOT Path B's.
--
-- logs.syslog orders by
--   (toStartOfFiveMinutes(Timestamp), ServiceName, hostname, appname, negate(...))
-- because hostname/appname are typed columns there and are the reference
-- dashboard's two dropdown filters. On Path C they're LogAttributes entries,
-- and a Map lookup is not a usable sort key, so the per-host/per-app physical
-- clustering Path B gets is simply unavailable here. Accepted loss — filtering
-- by hostname/appname still works via idx_log_attr_value, just without the
-- ORDER BY locality. ServiceName remains second, which does cluster the two
-- pipelines ('syslog' vs 'ssh-auth') apart — the most common coarse filter.
--
-- Negated-timestamp trailing component: see custom_table.sql for the full
-- rationale (ascending sort on negate() == descending on the original,
-- without allow_experimental_reverse_key).
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, negate(toUnixTimestamp64Nano(Timestamp)))
-- TTL: security-relevant syslog (SSH auth) may warrant longer retention than
-- 30 days — adjust INTERVAL per your compliance requirements. Matches Path B's
-- default and its same caveat.
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1;

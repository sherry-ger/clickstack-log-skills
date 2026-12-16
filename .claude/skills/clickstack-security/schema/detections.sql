-- =============================================================================
-- detections.sql: logs.detections, one row per detection-rule hit (spec.md J.3).
--
-- Written only by the refreshable MVs in rules/*.sql. Carries the otel_logs core
-- columns (Timestamp, ServiceName, SeverityText, Body, LogAttributes, TraceId, ...),
-- so HyperDX registers it as an ordinary log source: search, facets, the row panel,
-- the trace pivot (TraceId) and inline alerts all work on it.
--
-- Column meanings:
--   Timestamp     when the rule first found the hit (detection time, NOT event time).
--                 An alert on "count > 0 in the last 5 min" therefore fires once per
--                 new detection, whenever the evidence happened.
--   window_start  start of the evidence: the 10-min window (credential_stuffing) or
--   window_end    the new-IP login (sensitive_action_after_new_ip_login); end = the
--                 last evidence event seen.
--   entity_type / entity / tenant   who: ip | user | username, and its tenant if known.
--   event_count   the rule's headline count (failed logins, export actions, ...).
--   sources       tables the evidence came from.
--   evidence      JSON with the rule's numbers and pivots (request_id, session, ...).
--
-- Dedup: ReplacingMergeTree keyed by (rule_id, entity, window_start). Each rule also
-- skips keys already present (anti-join), so a re-run inserts nothing and Timestamp
-- keeps the first-detection time. RMT is the safety net for a race between two
-- refreshes. Partitioned by window_start (not Timestamp) so two copies of one key
-- always land in the same partition, where RMT can merge them.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.detections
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

    rule_id             LowCardinality(String),
    entity_type         LowCardinality(String),
    entity              String,
    tenant              LowCardinality(String),
    window_start        DateTime64(3),
    window_end          DateTime64(3),
    event_count         UInt64,
    sources             Array(LowCardinality(String)),
    evidence            String                                  CODEC(ZSTD(3)),

    INDEX idx_timestamp Timestamp TYPE minmax GRANULARITY 1
)
ENGINE = ReplacingMergeTree
PARTITION BY toYYYYMM(window_start)
ORDER BY (rule_id, entity, window_start)
TTL toDateTime(window_start) + INTERVAL 180 DAY
SETTINGS ttl_only_drop_parts = 1;

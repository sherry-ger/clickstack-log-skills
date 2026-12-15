-- =============================================================================
-- json_type_variant.sql — OPTIONAL VARIANT: LogAttributes as a native JSON column
-- =============================================================================
-- The DEFAULT for this skill is the canonical ClickStack table
-- (common/schema/otel_logs_base.sql + schema/custom_table.sql): LogAttributes
-- is Map(LowCardinality(String), String) and the agents flatten nested JSON to
-- dot keys. Use THIS file instead only when you need what the JSON type adds:
--   * typed sub-columns inferred per path (numbers stay numbers without a
--     MATERIALIZED column), and LogAttributes.a.b dot access in SQL;
--   * arrays of objects queryable as Array(JSON).
-- What you give up (why it isn't the default):
--   * HyperDX Event Attributes / Lucene LogAttributes.<key> search and the kv
--     autocomplete rollup expect a Map; register the source WITHOUT
--     eventAttributesExpression and metadataMaterializedViews.
--   * Not the canonical schema: different ORDER BY tail, no idx_timestamp, no
--     ResourceAttributes/Scope* columns.
--   * Dynamic-path budget to monitor (schema/monitor_dynamic_paths.sql).
-- Agents: set LogAttributes to the parsed object, NOT the flattened one
-- (vector.yaml step 7 says how). Rollups: schema/rollup_mvs.sql's
-- events_per_min block works here too; the kv/key rollups do NOT (they use
-- mapKeys); use the paths_seen rollup at the bottom of this file instead.
-- Live-validated in D3/J1 (json_generic, app_logs, auth_events, 2026-07/12).
--
-- Research basis (2026-07-09, see prompt_plan.md D3 for sources): most
-- application-level JSON logging (Pino, Winston, Bunyan, Go slog/zap/zerolog)
-- is flat-to-shallow-nested NDJSON, one object per line. Elastic Common Schema
-- (ECS) — common in enterprise pipelines — nests 1-3 levels for namespacing
-- (host.name, error.{type,message}). Container platforms (Docker/K8s) wrap
-- the app's log line in an envelope ({log, stream, time}) and, if the app
-- itself emits JSON, that inner value is a JSON STRING requiring a second
-- parse pass — a real gotcha, handled at the ingestion-config level (see
-- ingestion/vector.yaml), not the schema. Deep/array-heavy payloads (stats
-- snapshots, not per-event logs) are treated as a stress-test edge case, not
-- the design target — see test/sample_stress_nginxplus.log.
--
-- CORRELATION CONSISTENCY (explicit project decision, 2026-07-09): every
-- "core" column below — Timestamp, TraceId, SpanId, TraceFlags, SeverityText,
-- SeverityNumber, ServiceName, Body — matches nginx/apache/syslog's tables
-- EXACTLY (same names, types, defaults, codecs), so cross-log-type
-- correlation (join on TraceId, filter by ServiceName, time-align on
-- Timestamp, full-text via Body) works the same way regardless of which
-- skill's table you're querying. LogAttributes also keeps its name from the
-- Map-based skills — same role (attribute overflow), only the TYPE changes to
-- fit unknown-schema data. Do not rename it to "Attributes" or similar even
-- though the type differs; the name is what stays consistent for anyone
-- scanning schemas across skills.
--
-- Field mapping is decided PER DEPLOYMENT by whoever runs this skill (see
-- SKILL.md's detection wizard) — Timestamp/SeverityText/ServiceName/TraceId/
-- SpanId are extracted from whatever the user's actual JSON field names are
-- (e.g. "time"/"timestamp"/"@timestamp", "level"/"severity", "service"/"app").
-- The full parsed object is ALSO stored in LogAttributes (including the
-- fields already extracted) — accepting minor duplication rather than
-- complicating ingestion with per-field deletion. Reference example in this
-- file's comments uses sample_logs/nginx_json_logs.txt's shape
-- (time/remote_ip/remote_user/request/response/bytes/referrer/agent).
--
-- To change retention: modify the INTERVAL value in the TTL line. Default: 30 days.
-- =============================================================================

CREATE DATABASE IF NOT EXISTS logs;

CREATE TABLE IF NOT EXISTS logs.json_generic
(
    -- -------------------------------------------------------------------------
    -- Core ClickStack columns (aligned with otel_logs schema AND identical
    -- across every clickstack-* skill's table — see file header)
    -- -------------------------------------------------------------------------
    Timestamp               DateTime64(9)                   CODEC(Delta(8), ZSTD(1)),
    TraceId                 String          DEFAULT ''      CODEC(ZSTD(1)),
    SpanId                  String          DEFAULT ''      CODEC(ZSTD(1)),
    TraceFlags              UInt8           DEFAULT 0,
    -- Defaults to INFO/9 (not empty) when no severity-like field is detected —
    -- matches this project's "always populated" severity convention rather
    -- than leaving it blank for undetected cases.
    SeverityText            LowCardinality(String) DEFAULT 'INFO' CODEC(ZSTD(1)),
    SeverityNumber          UInt8           DEFAULT 9,
    ServiceName             LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    Body                    String                          CODEC(ZSTD(1)),

    -- -------------------------------------------------------------------------
    -- Generic attribute overflow — the entire parsed JSON object.
    -- JSON type (not Map) because the field set is unknown at design time;
    -- ClickHouse auto-splits each observed path into its own typed "dynamic"
    -- sub-column, each with its own physical files in every data part.
    --
    -- max_dynamic_paths=128, NOT the bare-JSON-type default of 1024. Per an
    -- internal ClickHouse Cloud JSON-type reference (2026-07-09): 1024 is
    -- explicitly "the current default (problematic) — avoid in Cloud." Wide
    -- parts with many dynamic paths create many small files per path; at Cloud
    -- scale (S3-backed storage, ZooKeeper/Keeper metadata tracking) this can
    -- cause large read-buffer memory overhead during merges and Keeper
    -- znode/latency pressure. 128 is that reference's recommended default for
    -- exactly this skill's scenario ("unknown/variable JSON structure — start
    -- with 128, monitor and adjust"). Paths beyond the cap are NOT dropped or
    -- an error — they fall back to a shared-data structure (queryable, just
    -- without a dedicated sub-column's fast path). See
    -- schema/monitor_dynamic_paths.sql to check actual path/file counts per
    -- part and common/COMMON.md §12 for the full policy and how to adjust
    -- this on an already-deployed table.
    --
    -- Query sub-fields with dot notation: LogAttributes.remote_ip,
    -- LogAttributes.upstreams.trac-backend.peers (arrays of objects also work,
    -- returned as Array(JSON) — see test/validate.sql for examples).
    -- -------------------------------------------------------------------------
    --
    -- CUSTOMIZE (SKILL.md Step 3): type hints for detected ID fields go inside
    -- the parentheses, e.g.
    --   JSON(max_dynamic_paths = 128, request_id String, tenant_id LowCardinality(String),
    --        user_id String, client_ip String, trace_id String)
    -- A hinted path is a real typed sub-column outside the 128 dynamic-path budget,
    -- so joins and IOC lookups on it don't depend on dynamic-path placement.
    -- -------------------------------------------------------------------------
    LogAttributes           JSON(max_dynamic_paths = 128)   CODEC(ZSTD(1)),

    -- -------------------------------------------------------------------------
    -- Indexes
    -- -------------------------------------------------------------------------
    -- No GRANULARITY on text() indexes: see clickstack-nginx/schema/custom_table.sql
    -- for the full rationale (confirmed live, 2026-07-09).
    INDEX idx_lower_body        lower(Body)       TYPE text(tokenizer = 'splitByNonAlpha'),
    -- Trace correlation lookup, matches otel_logs' idx_trace_id (no-op cost when TraceId is empty).
    INDEX idx_trace_id          TraceId           TYPE text(tokenizer = 'array'),
    -- Partial JSON-type equivalent of the Map-based idx_log_attr_key/
    -- idx_log_attr_items pair used by nginx/apache/syslog. JSONAllPaths skips
    -- granules that don't contain a queried path.
    --
    -- LIVE FINDING (2026-07-09, ClickHouse Cloud 26.2.1): the docs describe a
    -- companion JSONAllValues() function/index for full-text search across
    -- every attribute value regardless of path — this does NOT exist yet on
    -- this version (confirmed via `SELECT name FROM system.functions WHERE
    -- name ILIKE '%JSONAll%'` — only JSONAllPaths/JSONAllPathsWithTypes are
    -- registered). CREATE TABLE fails with UNKNOWN_FUNCTION if you include it.
    -- Until it ships, full-text search over arbitrary attribute VALUES has no
    -- dedicated index — idx_lower_body still covers "does this raw line
    -- contain X anywhere" (the common case), and once you know a specific
    -- hot path (via the paths-seen rollup), add a targeted index on that
    -- exact sub-column, e.g.
    -- INDEX idx_attr_response LogAttributes.response TYPE bloom_filter
    -- GRANULARITY 1 — same "extend once you know your schema" pattern as
    -- this skill's dashboard/rollups. Re-check periodically; this is a
    -- version gap, not a permanent limitation.
    -- Explicit 1% false-positive rate — do not rely on bloom_filter's unstated
    -- default, which is documented inconsistently as 0.025 or 0.01 across
    -- ClickHouse versions. See clickstack-nginx's file for the rationale.
    INDEX idx_attrs_paths       JSONAllPaths(LogAttributes)  TYPE bloom_filter(0.01) GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
-- ORDER BY matches nginx/apache/syslog's pattern minus the domain-specific
-- third key (status/severity_code/etc.) — there isn't one here since the
-- schema is generic.
--
-- Trailing component correction (2026-07-09): negate(toUnixTimestamp64Nano(Timestamp)),
-- not plain Timestamp — see clickstack-nginx's file for the full rationale.
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, negate(toUnixTimestamp64Nano(Timestamp)))
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
-- merge_max_dynamic_subcolumns_in_wide_part/..._compact_part (ClickHouse
-- 25.8+): a gradual, no-rewrite safety net that re-caps dynamic-path count
-- toward 128 during normal background merges, on top of the column-level
-- max_dynamic_paths=128 cap above. If your ClickHouse version is older than
-- 25.8, CREATE TABLE will fail on these two settings specifically — remove
-- them and rely on the column-level cap alone (still correct, just without
-- the extra merge-time consolidation).
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1,
    merge_max_dynamic_subcolumns_in_wide_part = 128, merge_max_dynamic_subcolumns_in_compact_part = 128;


-- =============================================================================
-- Reference field mapping — sample_logs/nginx_json_logs.txt shape:
--   {"time": "17/May/2015:08:05:32 +0000", "remote_ip": "93.180.71.3",
--    "remote_user": "-", "request": "GET /downloads/product_1 HTTP/1.1",
--    "response": 304, "bytes": 0, "referrer": "-", "agent": "Debian APT-HTTP/1.3 ..."}
-- Detected mapping (see SKILL.md's wizard for how this gets decided):
--   Timestamp   <- time (parsed with format %d/%b/%Y:%H:%M:%S %z)
--   SeverityText <- not present; defaults to INFO/9 for all rows
--   ServiceName <- not present in the sample; ask the user for a static value
--                  (e.g. "app") same as nginx/apache's *_SERVICE_NAME pattern
--   Body        <- the raw JSON line, unmodified
--   LogAttributes <- the full parsed object (including time/response/etc.,
--                     accepting the documented duplication)
-- =============================================================================


-- =============================================================================
-- Schema-discovery rollup for this variant: which JSON paths appear, per 15 min
-- (feeds a "Top Attribute Paths" tile). Replace json_generic with your table.
-- =============================================================================
CREATE TABLE IF NOT EXISTS logs.json_generic_paths_seen_15m
(
    Timestamp     DateTime                        CODEC(Delta(4), ZSTD(1)),
    attr_path     LowCardinality(String)           CODEC(ZSTD(1)),
    count         UInt64                           CODEC(Delta(8), ZSTD(1))
)
ENGINE = SummingMergeTree(count)
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, attr_path)
TTL toDateTime(Timestamp) + INTERVAL 7 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.json_generic_paths_seen_15m_mv
TO logs.json_generic_paths_seen_15m
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    toStartOfFifteenMinutes(Timestamp)  AS Timestamp,
    arrayJoin(JSONAllPaths(LogAttributes)) AS attr_path,
    count()                              AS count
FROM logs.json_generic
GROUP BY Timestamp, attr_path;

-- =============================================================================
-- custom_table.sql — logs.syslog (Path B: direct-to-ClickHouse)
-- =============================================================================
-- Creates the primary syslog table for ClickStack. Covers both:
--   1. Wire-protocol syslog (RFC 3164 / RFC 5424) forwarded via rsyslog/syslog-ng
--      over UDP/TCP — includes <PRI> (facility+severity), HOSTNAME, TAG/APP-NAME,
--      PROCID, MSGID, structured data.
--   2. Direct file tailing of /var/log/auth.log or /var/log/secure (the SSH Auth
--      sub-variant) — these files do NOT include a <PRI> prefix (the local kernel
--      log daemon writes them without it), so facility/priority default to ''/0
--      when tailed directly. severity_code should NOT be left at its column
--      default of 0 for these rows — 0 is EMERG on the real severity scale, and
--      a hardcoded 0 would misclassify every such event as an emergency in the
--      dashboard's severity_code-based KPIs. Instead, derive severity_code FROM
--      whatever SeverityText heuristic the ingestion pipeline applies (e.g.
--      WARN → 4, INFO → 6) — see ingestion/vector-ssh-auth.yaml for the pattern
--      (a live-caught bug during this skill's own test-data validation, fixed
--      before any real deployment).
--
-- Modeled on sample_logs/SSH.log (BSD-style auth.log, no <PRI>):
--   Dec 10 06:55:46 LabSZ sshd[24200]: Invalid user webmaster from 173.234.31.186
-- Fields from this line: hostname=LabSZ, appname=sshd, procid=24200,
--   message="Invalid user webmaster from 173.234.31.186"
--
-- Grafana reference (screenshot, "Syslog Dashboard"): filters on Appname /
-- Hostname / Severity + free-text Query, a severity-stacked count chart, and
-- a table of Time / appname / hostname / severity_code / message. This schema
-- carries all five as first-class columns.
--
-- SSH Auth sub-variant note (per prompt_plan.md D2): NO schema changes for SSH —
-- attacker IP, target username, and auth result are extracted at QUERY time via
-- regexpExtract on `message`/`Body`, not stored as dedicated columns. This keeps
-- one schema serving both generic syslog and the SSH Auth dashboard variant.
--
-- To change retention: modify the INTERVAL value in the TTL line. Default: 30 days.
-- =============================================================================

CREATE DATABASE IF NOT EXISTS logs;

CREATE TABLE IF NOT EXISTS logs.syslog
(
    -- -------------------------------------------------------------------------
    -- Core ClickStack columns (aligned with otel_logs schema)
    -- -------------------------------------------------------------------------
    Timestamp               DateTime64(9)                   CODEC(Delta(8), ZSTD(1)),
    SeverityText            LowCardinality(String)          CODEC(ZSTD(1)),
    SeverityNumber          UInt8           DEFAULT 0,
    ServiceName             LowCardinality(String)          CODEC(ZSTD(1)),
    Body                    String                          CODEC(ZSTD(1)),
    LogAttributes           Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    -- Zero-storage ALIAS for key=value full-text search, matching otel_logs.
    LogAttributeItems       Array(String) ALIAS arrayMap((arr) -> concat(arr.1, '=', arr.2), LogAttributes::Array(Tuple(String, String))),

    -- -------------------------------------------------------------------------
    -- Syslog RFC 3164 / RFC 5424 parsed fields
    -- -------------------------------------------------------------------------
    -- facility_code / priority: only present when <PRI> exists (wire-protocol
    -- syslog). 0 for direct file tails (auth.log has no <PRI>).
    facility                LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    facility_code           UInt8           DEFAULT 0       CODEC(ZSTD(1)),
    priority                UInt8           DEFAULT 0       CODEC(ZSTD(1)),
    -- severity_code: raw syslog 0-7 level. Drives SeverityText/SeverityNumber
    -- via the mapping in common/COMMON.md §4. 0 (EMERG) is the numeric default,
    -- so treat severity_code=0 + priority=0 together as "unknown", not "emergency".
    severity_code           UInt8           DEFAULT 0       CODEC(ZSTD(1)),
    hostname                LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    appname                 LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    procid                  LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    msgid                   LowCardinality(String) DEFAULT '' CODEC(ZSTD(1)),
    -- structured_data: raw RFC 5424 SD-ELEMENT text. Almost always '' for
    -- RFC 3164 sources (rsyslog default, most Linux distros, SSH auth.log).
    structured_data         String          DEFAULT ''      CODEC(ZSTD(1)),
    -- message: free-text content after the syslog header (distinct from Body,
    -- which is the full raw line including header). Matches the Grafana
    -- reference dashboard's "message" column.
    message                 String          DEFAULT ''      CODEC(ZSTD(1)),

    -- -------------------------------------------------------------------------
    -- Indexes
    -- -------------------------------------------------------------------------
    -- No GRANULARITY on text() indexes: see clickstack-nginx/schema/custom_table.sql
    -- for the full rationale (confirmed live, 2026-07-09).
    INDEX idx_lower_body        lower(Body)       TYPE text(tokenizer = 'splitByNonAlpha'),
    -- Attribute key/value search — matches otel_logs' idx_log_attr_key / idx_log_attr_items.
    INDEX idx_log_attr_key      mapKeys(LogAttributes) TYPE text(tokenizer = 'array'),
    INDEX idx_log_attr_items    LogAttributeItems TYPE text(tokenizer = 'array'),
    -- Free-text search on the parsed message — powers the Grafana reference's
    -- "Query" filter (message =~ / message // regex search).
    INDEX idx_message           message           TYPE text(tokenizer = 'splitByNonAlpha'),
    -- Bounded set size, not set(0)/unlimited — see clickstack-nginx's file for
    -- the rationale. hostname/appname cardinality is unbounded/unknown across
    -- an arbitrary fleet, so 200 is a reasonable adjustable default; past a
    -- few hundred distinct values, switch to bloom_filter per ClickHouse's own guidance.
    INDEX idx_hostname          hostname          TYPE set(200) GRANULARITY 1,
    INDEX idx_appname           appname           TYPE set(200) GRANULARITY 1,
    -- severity_code is the real syslog 0-7 scale — exact bound, no headroom needed.
    INDEX idx_severity_code     severity_code     TYPE set(8) GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
-- ORDER BY chosen for the most common HyperDX query pattern (matches the
-- reference dashboard's two dropdown filters): time range → service →
-- hostname → appname → individual event lookup
--
-- Trailing component correction (2026-07-09): negate(toUnixTimestamp64Nano(Timestamp)),
-- not plain Timestamp — see clickstack-nginx's file for the full rationale.
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, hostname, appname, negate(toUnixTimestamp64Nano(Timestamp)))
-- TTL: drop entire partitions after 30 days (ttl_only_drop_parts avoids rewrites).
-- Security-relevant syslog (SSH auth) may warrant longer retention than 30 days —
-- adjust INTERVAL per your compliance requirements.
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
-- enable_block_number_column/enable_block_offset_column persist _block_number/_block_offset
-- virtual columns across merges — required for HyperDX's stable live-tail cursor. Matches
-- the official otel_logs schema (https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas).
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1;


-- =============================================================================
-- Severity mapping (see common/COMMON.md §4):
--   severity_code 0 EMERG, 1 ALERT → SeverityText='FATAL', SeverityNumber=21
--   severity_code 2 CRIT, 3 ERR    → SeverityText='ERROR', SeverityNumber=17
--   severity_code 4 WARNING        → SeverityText='WARN',  SeverityNumber=13
--   severity_code 5 NOTICE, 6 INFO → SeverityText='INFO',  SeverityNumber=9
--   severity_code 7 DEBUG          → SeverityText='DEBUG', SeverityNumber=5
--
-- For direct file tails without <PRI> (e.g. auth.log), the ingestion pipeline
-- must derive SeverityText heuristically from message content, e.g.:
--   message contains "Failed password" / "authentication failure" → WARN
--   message contains "Accepted password" / "session opened"        → INFO
--   message contains "POSSIBLE BREAK-IN ATTEMPT" / "Invalid user"  → WARN
-- See ingestion configs for the exact VRL/parser rules.
-- =============================================================================

-- =============================================================================
-- SSH Auth sub-variant — query-time extraction examples (no schema changes):
-- =============================================================================
-- Attacker IP from "Invalid user X from <ip>" or "Failed password ... from <ip>":
--   regexpExtract(message, 'from (\\d+\\.\\d+\\.\\d+\\.\\d+)', 1) AS attacker_ip
-- Target username from "Invalid user X from" / "Failed password for X from":
--   regexpExtract(message, '(?:for invalid user|[Ii]nvalid user|for) (\\S+) from', 1) AS target_user
-- Auth result:
--   multiIf(message LIKE '%Failed password%', 'failure',
--           message LIKE '%Accepted password%', 'success',
--           'other') AS auth_result
-- =============================================================================

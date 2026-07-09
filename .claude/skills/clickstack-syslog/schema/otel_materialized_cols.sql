-- =============================================================================
-- otel_materialized_cols.sql — Path A: materialized columns on otel_logs
-- =============================================================================
-- For users on Path A (OTel Collector → otel_logs table).
-- These ALTER statements add typed materialized columns that extract syslog
-- fields from LogAttributes.
--
-- Unlike nginx/apache (HTTP — a domain with a real, stable OTel semantic
-- convention to converge on), syslog has no equivalent stable convention (the
-- OTel Collector's syslogreceiver is inconsistent even across its own docs —
-- see prompt_plan.md D2 progress notes). So there is no external convention to
-- match here. What still applies from spec.md §6 is the PRINCIPLE, not a
-- specific shared vocabulary: use plain, unprefixed key names (hostname,
-- appname, facility, ...) rather than a skill-specific prefix like
-- syslog_hostname, so that any future syslog-family skill (journald, auditd)
-- can reuse the same LogAttributes keys instead of inventing its own. These
-- names match logs.syslog's own column names 1:1 (custom_table.sql) — decided
-- together for Path A/B consistency.
--
-- Run once against your ClickHouse Cloud instance after the OTel Collector has
-- started writing syslog to otel_logs. MATERIALIZED columns only populate NEW
-- inserts by default — the MATERIALIZE COLUMN step below backfills existing
-- rows (confirmed required pattern per
-- https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas).
--
-- Benefit: avoids map lookups in WHERE clauses and GROUP BY on dashboards.
-- HyperDX will use these columns automatically when they match its schema.
-- =============================================================================

-- Syslog facility name (e.g. "auth", "daemon", "kern").
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS facility LowCardinality(String)
        MATERIALIZED LogAttributes['facility'];
ALTER TABLE otel_logs MATERIALIZE COLUMN facility;

-- Syslog facility code (0-23, RFC 5424 Table 2).
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS facility_code UInt8
        MATERIALIZED toUInt8OrDefault(LogAttributes['facility_code'], 0);
ALTER TABLE otel_logs MATERIALIZE COLUMN facility_code;

-- Raw PRI value (facility * 8 + severity).
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS priority UInt8
        MATERIALIZED toUInt8OrDefault(LogAttributes['priority'], 0);
ALTER TABLE otel_logs MATERIALIZE COLUMN priority;

-- Raw syslog severity level (0-7). Drives SeverityText/SeverityNumber via the
-- mapping in common/COMMON.md §4 and custom_table.sql.
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS severity_code UInt8
        MATERIALIZED toUInt8OrDefault(LogAttributes['severity_code'], 0);
ALTER TABLE otel_logs MATERIALIZE COLUMN severity_code;

-- Sending host (RFC 3164/5424 HOSTNAME field).
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS hostname LowCardinality(String)
        MATERIALIZED LogAttributes['hostname'];
ALTER TABLE otel_logs MATERIALIZE COLUMN hostname;

-- Sending application/process name (RFC 3164 TAG / RFC 5424 APP-NAME).
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS appname LowCardinality(String)
        MATERIALIZED LogAttributes['appname'];
ALTER TABLE otel_logs MATERIALIZE COLUMN appname;

-- Process ID (RFC 3164/5424 PROCID). Kept as String — not always numeric.
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS procid LowCardinality(String)
        MATERIALIZED LogAttributes['procid'];
ALTER TABLE otel_logs MATERIALIZE COLUMN procid;

-- Message ID (RFC 5424 MSGID). Almost always empty for RFC 3164 sources.
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS msgid LowCardinality(String)
        MATERIALIZED LogAttributes['msgid'];
ALTER TABLE otel_logs MATERIALIZE COLUMN msgid;

-- Parsed message content (distinct from Body, the full raw line).
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS message String
        MATERIALIZED LogAttributes['message'];
ALTER TABLE otel_logs MATERIALIZE COLUMN message;

-- =============================================================================
-- Validation query — run after ALTER to confirm columns were added:
-- =============================================================================
-- SELECT name, type, default_expression
-- FROM system.columns
-- WHERE database = 'default'
--   AND table = 'otel_logs'
--   AND name IN ('facility', 'facility_code', 'priority', 'severity_code',
--                'hostname', 'appname', 'procid', 'msgid', 'message')
-- ORDER BY name;

-- =============================================================================
-- otel_materialized_cols.sql — Path A: materialized columns on otel_logs
-- =============================================================================
-- For users on Path A (OTel Collector → otel_logs table).
-- These ALTER statements add typed materialized columns that extract HTTP
-- fields from LogAttributes using OTel semantic convention keys.
--
-- Column names are the GENERIC names from common/COMMON.md §13 (http_status_code,
-- http_method, ...), NOT nginx-prefixed. This is deliberate: nginx and apache (and
-- any future HTTP-based log type on Path A) populate the same OTel semantic
-- convention keys, so one set of materialized columns serves all of them on the
-- shared otel_logs table — that's the whole point of a common schema. Do not
-- reintroduce a per-skill prefix here; see otel-native-migration-feasibility.md
-- for why that was a real bug the first time around.
--
-- Run once against your ClickHouse Cloud instance after the OTel Collector has
-- started writing HTTP access logs (nginx and/or apache) to otel_logs.
-- MATERIALIZED columns only populate NEW inserts by default — the MATERIALIZE
-- COLUMN step below backfills existing rows (confirmed required pattern per
-- https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas).
--
-- Benefit: avoids map lookups in WHERE clauses and GROUP BY on dashboards.
-- HyperDX will use these columns automatically when they match its schema.
--
-- OTel semantic convention reference:
--   https://opentelemetry.io/docs/specs/semconv/http/http-spans/
-- =============================================================================

-- HTTP response status code.
-- OTel key: http.response.status_code (string in LogAttributes).
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS http_status_code UInt16
        MATERIALIZED toUInt16OrDefault(LogAttributes['http.response.status_code'], 0);
ALTER TABLE otel_logs MATERIALIZE COLUMN http_status_code;

-- HTTP request method (GET, POST, etc.).
-- OTel key: http.request.method
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS http_method LowCardinality(String)
        MATERIALIZED LogAttributes['http.request.method'];
ALTER TABLE otel_logs MATERIALIZE COLUMN http_method;

-- URL path (without query string).
-- OTel key: url.path
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS url_path String
        MATERIALIZED LogAttributes['url.path'];
ALTER TABLE otel_logs MATERIALIZE COLUMN url_path;

-- Client IP address (string — otel_logs doesn't use IPv4 type for map values).
-- OTel key: client.address
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS client_address String
        MATERIALIZED LogAttributes['client.address'];
ALTER TABLE otel_logs MATERIALIZE COLUMN client_address;

-- Response body size in bytes.
-- OTel key: http.response.body.size
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS http_body_size UInt64
        MATERIALIZED toUInt64OrDefault(LogAttributes['http.response.body.size'], 0);
ALTER TABLE otel_logs MATERIALIZE COLUMN http_body_size;

-- Original user-agent string.
-- OTel key: user_agent.original
ALTER TABLE otel_logs
    ADD COLUMN IF NOT EXISTS user_agent String
        MATERIALIZED LogAttributes['user_agent.original'];
ALTER TABLE otel_logs MATERIALIZE COLUMN user_agent;

-- =============================================================================
-- Validation query — run after ALTER to confirm columns were added:
-- =============================================================================
-- SELECT name, type, default_expression
-- FROM system.columns
-- WHERE database = 'default'
--   AND table = 'otel_logs'
--   AND name IN ('http_status_code', 'http_method', 'url_path', 'client_address',
--                'http_body_size', 'user_agent')
-- ORDER BY name;

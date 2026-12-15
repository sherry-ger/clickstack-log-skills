-- =============================================================================
-- examples/app_logs.table.sql: wizard output (SKILL.md Step 3) for logs.app_logs
-- (API-gateway + job-worker NDJSON, see app_logs.sample.ndjson).
--
-- Apply in order:
--   1. common/schema/otel_logs_base.sql with __TABLE__ -> app_logs
--   2. this file
--   3. schema/rollup_mvs.sql and schema/ip_hourly.sql with json_generic -> app_logs
-- trace_id/span_id aren't hinted: app_logs.vector.yaml maps them to TraceId/SpanId.
-- =============================================================================

ALTER TABLE logs.app_logs
    ADD COLUMN IF NOT EXISTS request_id  String                 MATERIALIZED LogAttributes['request_id']                    CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS tenant_id   LowCardinality(String) MATERIALIZED LogAttributes['tenant_id']                     CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS user_id     String                 MATERIALIZED LogAttributes['user_id']                       CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS job_id      String                 MATERIALIZED LogAttributes['job_id']                        CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS client_ip   IPv6                   MATERIALIZED toIPv6OrDefault(LogAttributes['client_ip'])     CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS status      UInt16                 MATERIALIZED toUInt16OrZero(LogAttributes['status'])         CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS duration_ms Float64                MATERIALIZED toFloat64OrZero(LogAttributes['duration_ms'])   CODEC(ZSTD(3));

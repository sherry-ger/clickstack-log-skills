-- =============================================================================
-- examples/auth_events.table.sql: wizard output (SKILL.md Step 3) for
-- logs.auth_events (SSO / identity-provider events, see auth_events.sample.ndjson).
--
-- Apply in order:
--   1. common/schema/otel_logs_base.sql with __TABLE__ -> auth_events
--   2. this file
--   3. schema/rollup_mvs.sql and schema/ip_hourly.sql with json_generic -> auth_events
-- username is hinted because failed logins for unknown accounts have no user_id.
-- =============================================================================

ALTER TABLE logs.auth_events
    ADD COLUMN IF NOT EXISTS tenant_id  LowCardinality(String) MATERIALIZED LogAttributes['tenant_id']                CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS user_id    String                 MATERIALIZED LogAttributes['user_id']                  CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS username   String                 MATERIALIZED LogAttributes['username']                 CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS session_id String                 MATERIALIZED LogAttributes['session_id']               CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS client_ip  IPv6                   MATERIALIZED toIPv6OrDefault(LogAttributes['client_ip'])  CODEC(ZSTD(3));

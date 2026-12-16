-- =============================================================================
-- entity_timeline.sql: every event for one entity, across all log tables, in order.
--
-- Parameters (as ioc_hunt.sql):
--   entity_type  ip | user | username | tenant | session | request_id | trace_id
--   entity       the value
--   start, end   DateTime range. Keep it to the incident (hours, not weeks): unlike
--                ioc_hunt, this reads the raw tables (pruned to the range by
--                idx_timestamp) and matches the entity row by row.
--
-- For a compromised user the account-takeover kill chain reads top to bottom:
--   auth_events  login failure (bad_password) …   credential stuffing hit the account
--   auth_events  login success … from a new IP    takeover
--   app_logs     GET /v1/employees/{id}/bank_accounts …   pii / bank reads
--   app_logs     POST /v1/payroll/reports/export 201      export request
--   app_logs     job payroll_report_export queued/started/succeeded (same trace_id)
-- trace_id opens the request in HyperDX (otel_traces source); request_id /
-- session pivot to the next timeline (entity_type = session).
-- =============================================================================

SELECT
    Timestamp,
    source,
    service,
    summary,
    if(ip = toIPv6('::'), '', replaceRegexpOne(toString(ip), '^::ffff:', '')) AS ip_text,
    user, username, tenant, session, request_id, trace_id
FROM logs.entity_events
WHERE Timestamp >= {start:DateTime} AND Timestamp < {end:DateTime}
  AND multiIf({entity_type:String} = 'ip',         ip = toIPv6OrDefault({entity:String}) AND ip != toIPv6('::'),
              {entity_type:String} = 'user',       user = {entity:String},
              {entity_type:String} = 'username',   username = {entity:String},
              {entity_type:String} = 'tenant',     tenant = {entity:String},
              {entity_type:String} = 'session',    session = {entity:String},
              {entity_type:String} = 'request_id', request_id = {entity:String},
              {entity_type:String} = 'trace_id',   trace_id = {entity:String},
              0)
ORDER BY Timestamp, source
LIMIT 5000;

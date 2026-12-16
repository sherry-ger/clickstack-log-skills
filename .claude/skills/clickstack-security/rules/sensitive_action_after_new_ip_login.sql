-- =============================================================================
-- Rule: sensitive_action_after_new_ip_login           → logs.detections (ERROR)
-- =============================================================================
-- Logic: a successful login (logs.auth_events) from an IP the user has NOT logged in
-- from during the prior `baseline` (24 h), by a user who DID log in during that
-- baseline (so the IP is new, not merely the first one we've seen), followed within
-- `follow_window` (60 min) by an action in a trigger category (`export`) by the same
-- user and tenant, tied to that login: same client IP or same session id.
-- One detection per (user, login); entity_type 'user', TraceId = the first
-- triggering request's trace (HyperDX opens it from the detection row).
--
-- Action categories come from logs.sensitive_endpoints (schema/sensitive_endpoints.sql),
-- matched on the app's (method, endpoint-template). pii/bank requests in the same
-- 60 min are counted into the evidence; only trigger categories make it fire.
--
-- Why the login↔action tie (IP or session): without it, any user who logs in once
-- from a new network (office NAT, travel) and also exports from their usual laptop
-- within the hour would fire. Tying the export to the new-IP login's IP or session
-- is what makes it the same actor.
-- Why the baseline requirement: a user's first-ever login has no history, so every
-- IP is "new"; cold-start users are not flagged (a gap: a brand-new account taken
-- over immediately; cover it with a tenant-level rule if that matters to you).
--
-- Execution: refreshable MV, every 5 min, over logins in the last `lookback` (24 h);
-- skips (entity, window_start) keys already in logs.detections, so re-runs append
-- nothing and Timestamp is the first-detection time. A login is reported as soon as
-- its first trigger action exists (not after the 60 min elapse).
--
-- Tuning:
--   baseline       24 h in a demo; 14–30 days in production (one row per login read
--                  from auth_events, cheap).
--   follow_window  60 min. Longer catches slow exfil, admits more coincidences.
--   trigger_categories  ['export'] by default; add 'bank' to fire on bank-detail reads.
--   lookback       as credential_stuffing: 24 h for replays, ~1 h + follow_window in
--                  steady production.
-- =============================================================================

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.rule_sensitive_action_after_new_ip_login
REFRESH EVERY 5 MINUTE APPEND TO logs.detections
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
WITH
    toIntervalHour(24)    AS lookback,
    toIntervalHour(24)    AS baseline,
    toIntervalMinute(60)  AS follow_window,
    ['export']            AS trigger_categories,
    logins AS (
        SELECT Timestamp AS ts, user_id, tenant_id, client_ip, session_id
        FROM logs.auth_events
        WHERE Timestamp >= now() - lookback AND LogAttributes['outcome'] = 'success' AND user_id != ''
    ),
    history AS (
        SELECT Timestamp AS ts, user_id, client_ip
        FROM logs.auth_events
        WHERE Timestamp >= now() - lookback - baseline AND LogAttributes['outcome'] = 'success' AND user_id != ''
    ),
    new_ip AS (
        SELECT l.ts AS ts, l.user_id AS user_id, l.tenant_id AS tenant_id, l.client_ip AS ip, l.session_id AS sid,
               countIf(h.ts < l.ts AND h.ts >= l.ts - baseline)                          AS prior_logins,
               countIf(h.ts < l.ts AND h.ts >= l.ts - baseline AND h.client_ip = l.client_ip) AS prior_same_ip,
               uniqExactIf(h.client_ip, h.ts < l.ts AND h.ts >= l.ts - baseline)         AS prior_ips
        FROM logins AS l
        INNER JOIN history AS h ON h.user_id = l.user_id
        GROUP BY l.ts, l.user_id, l.tenant_id, l.client_ip, l.session_id
        HAVING prior_logins >= 1 AND prior_same_ip = 0
    ),
    actions AS (
        SELECT a.ts AS ts, a.user_id AS user_id, a.tenant_id AS tenant_id, a.ip AS ip, a.sid AS sid,
               a.request_id AS request_id, a.trace_id AS trace_id, s.category AS category
        FROM (
            SELECT Timestamp AS ts, user_id, tenant_id, client_ip AS ip, LogAttributes['session_id'] AS sid,
                   request_id, TraceId AS trace_id, LogAttributes['method'] AS method, LogAttributes['endpoint'] AS endpoint
            FROM logs.app_logs
            WHERE Timestamp >= now() - lookback AND user_id != '' AND request_id != '' AND job_id = ''
        ) AS a
        INNER JOIN (
            SELECT method, endpoint, category FROM logs.sensitive_endpoints FINAL WHERE category != ''
        ) AS s ON a.method = s.method AND a.endpoint = s.endpoint
    ),
    hits AS (
        SELECT n.ts AS login_ts, n.user_id AS user_id, n.tenant_id AS tenant_id, n.ip AS ip, n.sid AS sid,
               n.prior_logins AS prior_logins, n.prior_ips AS prior_ips,
               countIf(has(trigger_categories, x.category))                  AS triggers,
               countIf(x.category = 'pii')                                   AS pii,
               countIf(x.category = 'bank')                                  AS bank,
               argMinIf(x.request_id, x.ts, has(trigger_categories, x.category)) AS first_request_id,
               argMinIf(x.trace_id, x.ts, has(trigger_categories, x.category))   AS first_trace_id,
               max(x.ts)                                                     AS last_ts
        FROM new_ip AS n
        INNER JOIN actions AS x ON x.user_id = n.user_id AND x.tenant_id = n.tenant_id
        WHERE x.ts >= n.ts AND x.ts < n.ts + follow_window
          AND (x.ip = n.ip OR (n.sid != '' AND x.sid = n.sid))
        GROUP BY n.ts, n.user_id, n.tenant_id, n.ip, n.sid, n.prior_logins, n.prior_ips
        HAVING triggers >= 1
    ),
    candidates AS (
        SELECT *, user_id AS entity, toDateTime64(login_ts, 3) AS window_start,
               replaceRegexpOne(toString(ip), '^::ffff:', '') AS ip_text
        FROM hits
    )
SELECT
    now64(9)                                AS Timestamp,
    first_trace_id                          AS TraceId,
    'ERROR'                                 AS SeverityText,
    17                                      AS SeverityNumber,
    'security-detections'                   AS ServiceName,
    concat('sensitive_action_after_new_ip_login: ', entity, ' (', tenant_id, ') logged in from new IP ',
           ip_text, ', then ', toString(triggers), ' export action(s) within 60 min (',
           toString(pii), ' pii, ', toString(bank), ' bank reads); first ', first_request_id) AS Body,
    map('rule_id', 'sensitive_action_after_new_ip_login', 'entity_type', 'user', 'entity', entity,
        'tenant_id', toString(tenant_id), 'login_ip', ip_text, 'session_id', sid,
        'request_id', first_request_id, 'exports', toString(triggers),
        'pii', toString(pii), 'bank', toString(bank)) AS LogAttributes,
    'sensitive_action_after_new_ip_login'   AS rule_id,
    'user'                                  AS entity_type,
    entity,
    tenant_id                               AS tenant,
    window_start,
    toDateTime64(last_ts, 3)                AS window_end,
    triggers                                AS event_count,
    ['app_logs', 'auth_events']             AS sources,
    concat('{"login_ip":"', ip_text, '","session_id":"', sid, '","prior_logins":', toString(prior_logins),
           ',"prior_ips":', toString(prior_ips), ',"exports":', toString(triggers), ',"pii":', toString(pii),
           ',"bank":', toString(bank), ',"first_request_id":"', first_request_id,
           '","trace_id":"', first_trace_id, '"}') AS evidence
FROM candidates
WHERE (entity, window_start) NOT IN (
    SELECT entity, window_start FROM logs.detections WHERE rule_id = 'sensitive_action_after_new_ip_login');

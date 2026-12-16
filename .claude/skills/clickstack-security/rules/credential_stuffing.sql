-- =============================================================================
-- Rule: credential_stuffing                          → logs.detections (WARN)
-- =============================================================================
-- Logic: per source IP and 10-minute tumbling window, over authentication events
-- (logs.auth_events IdP logins + logs.syslog SSH password attempts):
--     failed logins        ≥ min_failures    (20)
--     distinct usernames   ≥ min_usernames   (10)   among the failures
--     failure ratio        ≥ min_fail_ratio  (0.9)  failures / (failures + successes)
-- One detection per (IP, window); entity_type 'ip'.
--
-- Why these three terms: a volume threshold alone flags an office NAT (many real
-- users, some typos: high volume, mostly successes) and nothing at all for a crawler
-- (no logins). Many usernames + almost all failing is the stuffing/spraying shape,
-- and the same shape is an SSH brute force, so syslog feeds the same rule.
--
-- Edge corroboration: 401s on login paths in logs.nginx_access / logs.apache_access
-- from the same IP and window are reported (evidence.edge_401, sources) but are not
-- a threshold: edge lines carry no username, so they can't separate a NAT from an
-- attacker. Login paths are a parameter.
--
-- Execution: refreshable MV, every 5 min, over the last `lookback` (24 h). It skips
-- (entity, window_start) keys already in logs.detections, so a refresh only ever
-- appends NEW hits: re-runs are idempotent and Timestamp stays the first-detection
-- time. Open windows are evaluated too (a burst is reported within one refresh, not
-- after its window closes); the first refresh that crosses the thresholds wins and
-- later, fuller counts for the same window are not re-reported.
--
-- Tuning:
--   min_failures / min_usernames / min_fail_ratio  raise to cut noise; a ratio below
--     ~0.8 starts to admit NATs with bad-password bursts.
--   lookback  24 h covers replayed test data and long ingestion delays. In steady
--     production 1 h is enough (refresh interval + worst ingestion lag) and reads
--     24× less; overlap is always safe because of the anti-join.
--   window    10 min is fixed in toStartOfTenMinutes; for toStartOfInterval(ts,
--     INTERVAL N MINUTE) keep N ≤ lookback.
--   login_paths  your login routes.
-- Tables: drop the syslog / apache_access branches if those tables don't exist.
-- =============================================================================

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.rule_credential_stuffing
REFRESH EVERY 5 MINUTE APPEND TO logs.detections
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
WITH
    20                                AS min_failures,
    10                                AS min_usernames,
    0.9                               AS min_fail_ratio,
    toIntervalHour(24)                AS lookback,
    ['/sso/login', '/login', '/user/login', '/wp-login.php'] AS login_paths,
    attempts AS (
        SELECT Timestamp AS ts, client_ip AS ip, username AS uname,
               LogAttributes['outcome'] = 'failure' AS failed, 'auth_events' AS src
        FROM logs.auth_events
        WHERE Timestamp >= now() - lookback AND client_ip != toIPv6('::')
          AND LogAttributes['outcome'] IN ('success', 'failure')
        UNION ALL
        SELECT Timestamp, client_ip, ssh_user, ssh_auth_result = 'failure', 'syslog'
        FROM logs.syslog
        WHERE Timestamp >= now() - lookback AND client_ip != toIPv6('::')
          AND ssh_auth_result IN ('success', 'failure')
    ),
    edge AS (
        SELECT toStartOfTenMinutes(Timestamp) AS w, client_ip AS ip, 'nginx_access' AS src
        FROM logs.nginx_access
        WHERE Timestamp >= now() - lookback AND status = 401 AND path(request_uri) IN login_paths
        UNION ALL
        SELECT toStartOfTenMinutes(Timestamp), client_ip, 'apache_access'
        FROM logs.apache_access
        WHERE Timestamp >= now() - lookback AND status = 401 AND path(request_uri) IN login_paths
    ),
    hits AS (
        SELECT toStartOfTenMinutes(ts) AS w, ip,
               countIf(failed)                AS failures,
               countIf(NOT failed)            AS successes,
               uniqExactIf(uname, failed)     AS usernames,
               failures / (failures + successes) AS fail_ratio,
               max(ts)                        AS last_ts,
               groupUniqArray(src)            AS auth_sources
        FROM attempts
        GROUP BY w, ip
        HAVING failures >= min_failures AND usernames >= min_usernames AND fail_ratio >= min_fail_ratio
    ),
    edge_hits AS (
        SELECT w, ip, count() AS edge_401, groupUniqArray(src) AS edge_sources
        FROM edge GROUP BY w, ip
    ),
    candidates AS (
        SELECT
            replaceRegexpOne(toString(h.ip), '^::ffff:', '') AS entity,
            toDateTime64(h.w, 3)                             AS window_start,
            toDateTime64(h.last_ts, 3)                       AS window_end,
            h.failures, h.successes, h.usernames, round(h.fail_ratio, 3) AS ratio,
            e.edge_401,
            arraySort(arrayDistinct(arrayConcat(h.auth_sources, e.edge_sources))) AS srcs
        FROM hits AS h
        LEFT JOIN edge_hits AS e ON e.w = h.w AND e.ip = h.ip
    )
SELECT
    now64(9)                                AS Timestamp,
    'WARN'                                  AS SeverityText,
    13                                      AS SeverityNumber,
    'security-detections'                   AS ServiceName,
    concat('credential_stuffing: ', entity, ' - ', toString(failures), ' failed logins for ',
           toString(usernames), ' usernames in 10 min (failure ratio ', toString(ratio), ')',
           if(edge_401 > 0, concat(', ', toString(edge_401), ' edge 401s'), '')) AS Body,
    map('rule_id', 'credential_stuffing', 'entity_type', 'ip', 'entity', entity,
        'failures', toString(failures), 'usernames', toString(usernames),
        'fail_ratio', toString(ratio), 'edge_401', toString(edge_401)) AS LogAttributes,
    'credential_stuffing'                   AS rule_id,
    'ip'                                    AS entity_type,
    entity,
    ''                                      AS tenant,
    window_start,
    window_end,
    failures                                AS event_count,
    srcs                                    AS sources,
    toJSONString(map('failures', failures, 'successes', successes, 'usernames', usernames,
                     'edge_401', edge_401)) AS evidence
FROM candidates
WHERE (entity, window_start) NOT IN (
    SELECT entity, window_start FROM logs.detections WHERE rule_id = 'credential_stuffing');

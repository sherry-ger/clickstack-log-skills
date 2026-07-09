-- =============================================================================
-- validate_ssh.sql — Standalone validation queries for the SSH Auth dashboard section
-- =============================================================================
-- Run each query via mcp-clickhouse run_query to verify data independently of
-- the dashboard. Queries mirror the SSH Auth tiles in mcp/dashboard.json.
-- Prerequisites: logs.syslog must exist and contain sshd events (appname='sshd').
-- Load sample_logs/SSH.log via vector-ssh-auth.yaml for real test data — it's
-- genuine SSH brute-force log data (BSD syslog format), not synthetic.
-- =============================================================================


-- Tile 12: Failed Logins / min
SELECT
    toStartOfMinute(Timestamp) AS ts,
    count() AS failed_logins
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND appname = 'sshd'
  AND message LIKE '%Failed password%'
GROUP BY ts
ORDER BY ts;

-- Tile 13: Auth Success vs Failure
SELECT
    toStartOfMinute(Timestamp) AS ts,
    countIf(message LIKE '%Accepted password%') AS success,
    countIf(message LIKE '%Failed password%')   AS failure
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND appname = 'sshd'
GROUP BY ts
ORDER BY ts;

-- Tile 14: Top Attacking IPs
SELECT attacker_ip, count() AS attempts
FROM (
    SELECT regexpExtract(message, 'from (\d+\.\d+\.\d+\.\d+)', 1) AS attacker_ip
    FROM logs.syslog
    WHERE Timestamp >= now() - INTERVAL 1 HOUR
      AND appname = 'sshd'
      AND message LIKE '%Failed password%'
)
WHERE attacker_ip != ''
GROUP BY attacker_ip
ORDER BY attempts DESC
LIMIT 20;

-- Tile 15: Top Attempted Usernames ("New/Unknown Users" in prompt_plan.md)
SELECT target_user, count() AS attempts
FROM (
    SELECT regexpExtract(message, '(?:for invalid user|[Ii]nvalid user|for) (\S+) from', 1) AS target_user
    FROM logs.syslog
    WHERE Timestamp >= now() - INTERVAL 1 HOUR
      AND appname = 'sshd'
      AND message LIKE '%Failed password%'
)
WHERE target_user != ''
GROUP BY target_user
ORDER BY attempts DESC
LIMIT 20;

-- Tile 16: Auth by User
SELECT
    target_user,
    countIf(auth_result = 'failure') AS failures,
    countIf(auth_result = 'success') AS successes
FROM (
    SELECT
        multiIf(
            message LIKE '%Failed password%',
                regexpExtract(message, '(?:for invalid user|[Ii]nvalid user|for) (\S+) from', 1),
            message LIKE '%Accepted password%',
                regexpExtract(message, 'for (\S+) from', 1),
            ''
        ) AS target_user,
        multiIf(
            message LIKE '%Failed password%', 'failure',
            message LIKE '%Accepted password%', 'success',
            'other'
        ) AS auth_result
    FROM logs.syslog
    WHERE Timestamp >= now() - INTERVAL 1 HOUR
      AND appname = 'sshd'
)
WHERE target_user != ''
GROUP BY target_user
ORDER BY failures DESC
LIMIT 20;

-- Alert 2 validation: SSH Brute-Force Spike (> 50 failed logins in 5 min)
SELECT
    count() AS failed_logins_5min,
    if(failed_logins_5min > 50, 'ALERT', 'ok') AS alert_state
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 5 MINUTE
  AND appname = 'sshd'
  AND message LIKE '%Failed password%';

-- Per-host brute-force breakdown (documented alert limitation — see
-- mcp/alerts.json: the actual alert is aggregate-only, not per-host)
SELECT
    hostname,
    count() AS failed_logins
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 5 MINUTE
  AND appname = 'sshd'
  AND message LIKE '%Failed password%'
GROUP BY hostname
HAVING failed_logins > 50;

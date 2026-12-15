-- =============================================================================
-- validate_ssh.sql — Standalone validation queries for the SSH Auth dashboard section
-- =============================================================================
-- Run each query via mcp-clickhouse run_query to verify data independently of
-- the dashboard. Queries mirror the SSH Auth tiles in mcp/dashboard.json, which
-- read the typed MATERIALIZED columns ssh_auth_result / ssh_user / client_ip
-- (schema/custom_table.sql) rather than re-parsing `message`.
-- Prerequisites: logs.syslog must exist and contain sshd events (appname='sshd').
-- Load the repo's sample_logs/SSH.log via vector-ssh-auth.yaml for real test
-- data — it's genuine SSH brute-force log data (BSD syslog format), not synthetic.
-- =============================================================================

-- Tile 12: Failed Logins / min
SELECT
    toStartOfMinute(Timestamp) AS ts,
    count() AS failed_logins
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND appname = 'sshd'
  AND ssh_auth_result = 'failure'
GROUP BY ts
ORDER BY ts;

-- Tile 13: Auth Success vs Failure
SELECT
    toStartOfMinute(Timestamp) AS ts,
    countIf(ssh_auth_result = 'success') AS success,
    countIf(ssh_auth_result = 'failure') AS failure
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND appname = 'sshd'
GROUP BY ts
ORDER BY ts;

-- Tile 14: Top Attacking IPs (IPv4 and IPv6; ::ffff: stripped for display)
SELECT
    replaceRegexpOne(toString(client_ip), '^::ffff:', '') AS attacker_ip,
    count() AS attempts
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND appname = 'sshd'
  AND ssh_auth_result = 'failure'
  AND client_ip != toIPv6('::')
GROUP BY attacker_ip
ORDER BY attempts DESC
LIMIT 20;

-- Tile 15: Top Attempted Usernames
SELECT
    ssh_user AS target_user,
    count() AS attempts
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND appname = 'sshd'
  AND ssh_auth_result = 'failure'
  AND ssh_user != ''
GROUP BY target_user
ORDER BY attempts DESC
LIMIT 20;

-- Tile 16: Auth by User
SELECT
    ssh_user AS target_user,
    countIf(ssh_auth_result = 'failure') AS failures,
    countIf(ssh_auth_result = 'success') AS successes
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 1 HOUR
  AND appname = 'sshd'
  AND ssh_auth_result IN ('failure', 'success')
  AND ssh_user != ''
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
  AND ssh_auth_result = 'failure';

-- Per-host brute-force breakdown (documented alert limitation — see
-- mcp/alerts.json: the actual alert is aggregate-only, not per-host)
SELECT
    hostname,
    count() AS failed_logins
FROM logs.syslog
WHERE Timestamp >= now() - INTERVAL 5 MINUTE
  AND appname = 'sshd'
  AND ssh_auth_result = 'failure'
GROUP BY hostname
HAVING failed_logins > 50;

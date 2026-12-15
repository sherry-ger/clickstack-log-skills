-- =============================================================================
-- custom_table.sql: logs.syslog on the canonical ClickStack otel_logs schema
--
-- Run in this order:
--   1. common/schema/otel_logs_base.sql with __TABLE__ -> syslog
--   2. this file (typed hot-field columns + indexes)
--   3. schema/rollup_mvs.sql
--
-- One table for wire-protocol syslog (RFC 3164/5424) AND the SSH auth.log
-- sub-variant, from every agent: Vector (vector.yaml, vector-ssh-auth.yaml),
-- Fluent Bit, Fluentd and the OTel Collector (otel-gateway.yaml). Every parsed
-- field lives in LogAttributes; the columns below are MATERIALIZED from it, so
-- agents never send them. Same model as clickstack-nginx.
--
-- LogAttributes keys (all agents emit exactly these; values are strings).
-- OTel semantic conventions define nothing for syslog header fields, so these
-- are the names the OTel Collector syslog receiver already emits:
--   hostname         HOSTNAME from the header (auth.log: the host field)
--   appname          APP-NAME / tag, e.g. sshd, CRON
--   procid           PROCID / [pid] ("" when absent or "-")
--   msgid            MSGID, RFC 5424 only ("" otherwise)
--   facility         facility name, e.g. auth ("" for auth.log tails: no <PRI>)
--   facility_code    0-23 ("0" when no <PRI>)
--   priority         PRI value 0-191 ("0" when no <PRI>)
--   severity_code    syslog 0-7. auth.log has no <PRI>, so it's derived from
--                    the message: 4 for failed/invalid logins, else 6
--   structured_data  RFC 5424 SD ("" otherwise). Vector writes it as JSON,
--                    Fluent Bit raw; both fit the String column
--   message          free text after the header
-- The OTel Collector also adds `version` (syslog receiver) and `log.file.name`
-- (auth.log tail). Both are harmless.
--
-- SSH columns are derived HERE, in ClickHouse, from `message`. All agents get
-- them for free and the dashboard and detections use one definition.
-- client_ip + syslog_ip_hourly (rollup_mvs.sql) are the IP-hunting design (see
-- clickstack-nginx/schema/custom_table.sql). There is no projection and no
-- index on client_ip.
--
-- ORDER BY is the canonical (toStartOfFiveMinutes(Timestamp), ServiceName,
-- Timestamp); the pre-K4 table also sorted by hostname, appname. Set indexes
-- on those two columns cover host/app filters instead.
-- =============================================================================

ALTER TABLE logs.syslog
    ADD COLUMN IF NOT EXISTS hostname        LowCardinality(String) MATERIALIZED LogAttributes['hostname']                                        CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS appname         LowCardinality(String) MATERIALIZED LogAttributes['appname']                                         CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS procid          LowCardinality(String) MATERIALIZED LogAttributes['procid']                                          CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS msgid           LowCardinality(String) MATERIALIZED LogAttributes['msgid']                                           CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS facility        LowCardinality(String) MATERIALIZED LogAttributes['facility']                                        CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS facility_code   UInt8                  MATERIALIZED toUInt8OrDefault(LogAttributes['facility_code'], toUInt8(0))     CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS priority        UInt8                  MATERIALIZED toUInt8OrDefault(LogAttributes['priority'], toUInt8(0))          CODEC(ZSTD(3)),
    -- 6 (info) when missing: 0 would read as EMERG and inflate the error-rate tiles.
    ADD COLUMN IF NOT EXISTS severity_code   UInt8                  MATERIALIZED toUInt8OrDefault(LogAttributes['severity_code'], toUInt8(6))     CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS structured_data String                 MATERIALIZED LogAttributes['structured_data']                                 CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS message         String                 MATERIALIZED LogAttributes['message']                                         CODEC(ZSTD(3)),
    -- SSH (sshd lines only; '' / :: otherwise). Patterns match OpenSSH's
    -- "Failed password for [invalid user] X from IP port N",
    -- "Accepted password|publickey for X from IP port N", "Invalid user X from IP port N".
    -- ' *' because scanners send usernames with a leading space ("invalid user  0101").
    -- rsyslog/journald collapse repeats into "message repeated N times: [ Failed ...]";
    -- the optional prefix keeps those classified (as one row, not N attempts).
    ADD COLUMN IF NOT EXISTS ssh_auth_result LowCardinality(String) MATERIALIZED
        if(LogAttributes['appname'] != 'sshd', '',
           multiIf(match(LogAttributes['message'], '^(message repeated [0-9]+ times: \\[ )?Failed '),   'failure',
                   match(LogAttributes['message'], '^(message repeated [0-9]+ times: \\[ )?Accepted '), 'success',
                   LogAttributes['message'] LIKE 'Invalid user %', 'invalid_user',
                   ''))                                                                                                                   CODEC(ZSTD(3)),
    ADD COLUMN IF NOT EXISTS ssh_user        String                 MATERIALIZED
        if(LogAttributes['appname'] != 'sshd', '',
           regexpExtract(LogAttributes['message'], '(?:for invalid user |for |[Ii]nvalid user ) *(\\S+) from ', 1))                    CODEC(ZSTD(3)),
    -- Peer IP of any sshd line with "<ip> port <n>": covers "from X port", preauth
    -- "Connection closed by X port" and "Disconnected from ... user U X port", all
    -- of which matter when hunting an IP. "Server listening on 0.0.0.0" is mapped
    -- to '' so it doesn't count as an IP. IPv6; :: when absent. See the
    -- IP-hunting note above.
    ADD COLUMN IF NOT EXISTS client_ip       IPv6                   MATERIALIZED
        toIPv6OrDefault(if(LogAttributes['appname'] != 'sshd', '',
            replaceRegexpOne(regexpExtract(LogAttributes['message'], ' ([0-9A-Fa-f:.]*[.:][0-9A-Fa-f:.]*) port [0-9]+', 1),
                             '^0\\.0\\.0\\.0$', '')))                                                                       CODEC(ZSTD(3));

-- Skip indexes (same set as the pre-K4 table). hostname/appname cardinality is
-- fleet-dependent: set(200) is an adjustable default; past a few hundred distinct
-- values, switch to bloom_filter. idx_message serves free-text search on the
-- message without the header.
ALTER TABLE logs.syslog
    ADD INDEX IF NOT EXISTS idx_message       message       TYPE text(tokenizer = 'splitByNonAlpha'),
    ADD INDEX IF NOT EXISTS idx_hostname      hostname      TYPE set(200) GRANULARITY 1,
    ADD INDEX IF NOT EXISTS idx_appname       appname       TYPE set(200) GRANULARITY 1,
    ADD INDEX IF NOT EXISTS idx_severity_code severity_code TYPE set(8) GRANULARITY 1;

-- Severity mapping (common/COMMON.md §4), applied by the agents:
--   severity_code 0-1 → FATAL/21, 2-3 → ERROR/17, 4 → WARN/13, 5-6 → INFO/9, 7 → DEBUG/5

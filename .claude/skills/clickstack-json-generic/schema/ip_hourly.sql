-- =============================================================================
-- ip_hourly.sql — IP-hunting rollup for logs.<table> (OPTIONAL)
-- =============================================================================
-- Run only if custom_table.sql added a client_ip column (the wizard's client
-- IP hint); the MV fails without it. Replace json_generic with your table.
--
-- RunReveal's design, same as clickstack-nginx/apache/syslog: one row per
-- (client_ip, hour, ServiceName), sorted by client_ip, so "when was this IP
-- or CIDR range seen?" is a key-range read here. Then read the raw rows for
-- only those hours; the base schema's idx_timestamp prunes to them:
--   WITH IPv4CIDRToRange(toIPv4('203.0.113.0'), 24) AS r
--   SELECT Timestamp, sum(count) FROM logs.json_generic_ip_hourly
--   WHERE client_ip BETWEEN toIPv6(r.1) AND toIPv6(r.2) GROUP BY Timestamp ORDER BY Timestamp;
-- No projection and no skip index on client_ip (see clickstack-nginx's
-- custom_table.sql for why). Kept 90 days, longer than the 30-day logs.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.json_generic_ip_hourly
(
    client_ip    IPv6,
    Timestamp    DateTime,
    ServiceName  LowCardinality(String),
    count        SimpleAggregateFunction(sum, UInt64)
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(Timestamp)
ORDER BY (client_ip, Timestamp, ServiceName)
TTL Timestamp + INTERVAL 90 DAY
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS logs.json_generic_ip_hourly_mv
TO logs.json_generic_ip_hourly
DEFINER = clickstack_mv_definer SQL SECURITY DEFINER
AS
SELECT
    client_ip,
    toStartOfHour(Timestamp) AS Timestamp,
    ServiceName,
    count()                  AS count
FROM logs.json_generic
WHERE client_ip != toIPv6('::')
GROUP BY client_ip, Timestamp, ServiceName;

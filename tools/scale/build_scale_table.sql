-- J10 scale table: the logs.app_logs schema (json-generic app_logs example, SHOW CREATE TABLE
-- 2026-12-16) plus request_id indexes, filled server-side by tools/scale/build.py.
-- __TABLE__ is replaced by build.py and must start with app_logs_scale (the clickstack_scale
-- user can only touch those tables).
--
-- Differences from logs.app_logs, and why:
--   * idx_request_id_bf: app_logs has no request_id index and its ORDER BY is time-first, so a
--     point lookup by request_id is a full scan. Stage 1 (1M rows, 2026-12-16) measured both
--     candidates on the same data: bloom_filter(0.001) and text(array) each read 0.446% of rows
--     in 5-8 ms, but the bloom filter is 1.8 MB vs 13.3 MB. Bloom filter kept.
--   * No MVs are attached: the IOC index and rollups stay out of the scale test.
--   * Same TTL (30 days). build.py refuses timestamps older than 25 days, so TTL never drops
--     a partition mid-test.
--   * min_bytes_for_wide_part = 0: small parts are otherwise Compact (all columns in one file),
--     and system.columns then reports 0 bytes per column, so the per-column compression report
--     would be empty. Wide-only changes the layout of small parts, not compression.
-- ENGINE = MergeTree becomes SharedMergeTree on ClickHouse Cloud.

CREATE TABLE IF NOT EXISTS logs.__TABLE__
(
    `Timestamp` DateTime64(9) CODEC(Delta(8), ZSTD(3)),
    `TraceId` String CODEC(ZSTD(3)),
    `SpanId` String CODEC(ZSTD(3)),
    `TraceFlags` UInt8,
    `SeverityText` LowCardinality(String) CODEC(ZSTD(3)),
    `SeverityNumber` UInt8,
    `ServiceName` LowCardinality(String) CODEC(ZSTD(3)),
    `Body` String CODEC(ZSTD(3)),
    `ResourceSchemaUrl` LowCardinality(String) CODEC(ZSTD(3)),
    `ResourceAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    `ScopeSchemaUrl` LowCardinality(String) CODEC(ZSTD(3)),
    `ScopeName` String CODEC(ZSTD(3)),
    `ScopeVersion` LowCardinality(String) CODEC(ZSTD(3)),
    `ScopeAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    `LogAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    `EventName` String CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.cluster.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.cluster.name'] CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.container.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.container.name'] CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.deployment.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.deployment.name'] CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.namespace.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.namespace.name'] CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.node.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.node.name'] CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.pod.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.pod.name'] CODEC(ZSTD(3)),
    `__hdx_materialized_k8s.pod.uid` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.pod.uid'] CODEC(ZSTD(3)),
    `__hdx_materialized_deployment.environment.name` LowCardinality(String) MATERIALIZED ResourceAttributes['deployment.environment.name'] CODEC(ZSTD(3)),
    `__hdx_materialized_session.id` String MATERIALIZED LogAttributes['session.id'] CODEC(ZSTD(3)),
    `ResourceAttributeItems` Array(String) ALIAS arrayMap(x -> concat(x.1, '=', x.2), CAST(ResourceAttributes, 'Array(Tuple(String, String))')),
    `ScopeAttributeItems` Array(String) ALIAS arrayMap(x -> concat(x.1, '=', x.2), CAST(ScopeAttributes, 'Array(Tuple(String, String))')),
    `LogAttributeItems` Array(String) ALIAS arrayMap(x -> concat(x.1, '=', x.2), CAST(LogAttributes, 'Array(Tuple(String, String))')),
    `request_id` String MATERIALIZED LogAttributes['request_id'] CODEC(ZSTD(3)),
    `tenant_id` LowCardinality(String) MATERIALIZED LogAttributes['tenant_id'] CODEC(ZSTD(3)),
    `user_id` String MATERIALIZED LogAttributes['user_id'] CODEC(ZSTD(3)),
    `job_id` String MATERIALIZED LogAttributes['job_id'] CODEC(ZSTD(3)),
    `client_ip` IPv6 MATERIALIZED toIPv6OrDefault(LogAttributes['client_ip']) CODEC(ZSTD(3)),
    `status` UInt16 MATERIALIZED toUInt16OrZero(LogAttributes['status']) CODEC(ZSTD(3)),
    `duration_ms` Float64 MATERIALIZED toFloat64OrZero(LogAttributes['duration_ms']) CODEC(ZSTD(3)),
    INDEX idx_trace_id TraceId TYPE text(tokenizer = 'array') GRANULARITY 100000000,
    INDEX idx_session_id `__hdx_materialized_session.id` TYPE text(tokenizer = 'array') GRANULARITY 100000000,
    INDEX idx_res_attr_key mapKeys(ResourceAttributes) TYPE text(tokenizer = 'array') GRANULARITY 100000000,
    INDEX idx_res_attr_items ResourceAttributeItems TYPE text(tokenizer = 'array') GRANULARITY 100000000,
    INDEX idx_scope_attr_key mapKeys(ScopeAttributes) TYPE text(tokenizer = 'array') GRANULARITY 100000000,
    INDEX idx_scope_attr_items ScopeAttributeItems TYPE text(tokenizer = 'array') GRANULARITY 100000000,
    INDEX idx_log_attr_key mapKeys(LogAttributes) TYPE text(tokenizer = 'array') GRANULARITY 100000000,
    INDEX idx_log_attr_items LogAttributeItems TYPE text(tokenizer = 'array') GRANULARITY 100000000,
    INDEX idx_lower_body lower(Body) TYPE text(tokenizer = 'splitByNonAlpha') GRANULARITY 100000000,
    INDEX idx_timestamp Timestamp TYPE minmax GRANULARITY 1,
    INDEX idx_request_id_bf request_id TYPE bloom_filter(0.001) GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)
TTL toDateTime(Timestamp) + toIntervalDay(30)
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1,
         min_bytes_for_wide_part = 0, min_rows_for_wide_part = 0;

-- @insert
-- One batch: rows numbers [start, start + rows) spread over [t0_ns, t0_ns + rows * step_ns).
-- Everything is a hash of the row number, so a re-run of a batch writes identical rows
-- (build.py turns insert dedup off, so a redone batch is not silently dropped as a duplicate).
-- Shapes copy tools/loggen (api.ndjson / jobs.ndjson) as the app_logs Vector config writes them:
-- Body = the JSON line, LogAttributes = every key as a string, ResourceAttributes empty.
INSERT INTO logs.__TABLE__ (Timestamp, TraceId, SpanId, TraceFlags, SeverityText, SeverityNumber,
                            ServiceName, Body, LogAttributes)
SELECT
    ts, trace_id, span_id, 0, sev, sev_num, service,
    if(is_job,
       format('{{"timestamp":"{}","level":"{}","service":"job-worker","version":"2026.12.1","env":"prod","trace_id":"{}","span_id":"{}","job_id":"{}","job_type":"{}","queue":"{}","request_id":"{}","tenant_id":"{}","user_id":"{}","state":"{}","wait_ms":{},"run_ms":{},"message":"{}"}}',
              ts_iso, lower(sev), trace_id, span_id, job_id, job_type, queue, request_id, tenant_id, user_id, state, toString(wait_ms), toString(run_ms), message),
       format('{{"timestamp":"{}","level":"{}","service":"api-gateway","version":"2026.12.1","env":"prod","trace_id":"{}","span_id":"{}","request_id":"{}","tenant_id":"{}","user_id":"{}","session_id":"{}","client_ip":"{}","method":"{}","endpoint":"{}","path":"{}","status":{},"duration_ms":{},"message":"{}"}}',
              ts_iso, lower(sev), trace_id, span_id, request_id, tenant_id, user_id, session_id, client_ip, method, endpoint, path, toString(status), toString(duration_ms), message)),
    if(is_job,
       map('timestamp', ts_iso, 'level', lower(sev), 'service', 'job-worker', 'version', '2026.12.1', 'env', 'prod',
           'trace_id', trace_id, 'span_id', span_id, 'job_id', job_id, 'job_type', job_type, 'queue', queue,
           'request_id', request_id, 'tenant_id', tenant_id, 'user_id', user_id, 'state', state,
           'wait_ms', toString(wait_ms), 'run_ms', toString(run_ms), 'message', message),
       map('timestamp', ts_iso, 'level', lower(sev), 'service', 'api-gateway', 'version', '2026.12.1', 'env', 'prod',
           'trace_id', trace_id, 'span_id', span_id, 'request_id', request_id, 'tenant_id', tenant_id,
           'user_id', user_id, 'session_id', session_id, 'client_ip', client_ip, 'method', method,
           'endpoint', endpoint, 'path', path, 'status', toString(status), 'duration_ms', toString(duration_ms),
           'message', message))
FROM
(
    SELECT
        *,
        multiIf(is_job AND state = 'failed', 'ERROR', NOT is_job AND status >= 500, 'ERROR',
                NOT is_job AND status >= 400, 'WARN', 'INFO') AS sev,
        multiIf(sev = 'ERROR', 17, sev = 'WARN', 13, 9) AS sev_num,
        if(is_job, 'job-worker', 'api-gateway') AS service,
        if(is_job, concat('job ', job_type, ' ', state), concat(method, ' ', endpoint, ' ', toString(status))) AS message
    FROM
    (
        SELECT
            number AS n,
            fromUnixTimestamp64Nano(toInt64({t0_ns:Int64} + (number - {start:UInt64}) * {step_ns:Int64}
                                            + cityHash64(number, 'jit') % {step_ns:Int64})) AS ts,
            concat(replaceOne(toString(toDateTime64(ts, 3)), ' ', 'T'), 'Z') AS ts_iso,
            cityHash64(number, 'svc') % 100 < 15 AS is_job,
            -- Tenants: log-uniform over 1..1999 (Zipf, s ~ 1): a few tenants dominate.
            concat('tnt_', leftPad(toString(toUInt32(exp((cityHash64(number, 'tnt') % 1000000) / 1e6 * log(2000)))), 4, '0')) AS tenant_id,
            -- Users: index = users * u^2, so low indexes are hot but the top user stays ~0.1%
            -- at 1M users, and every user still appears at 100M rows.
            toUInt32({users:UInt32} * pow((cityHash64(number, 'usr') % 1000000) / 1e6, 2)) AS user_idx,
            concat('usr_', toString(user_idx)) AS user_id,
            concat('ses_', lower(leftPad(hex(cityHash64(user_idx, intDiv(toUnixTimestamp(ts), 28800))), 16, '0'))) AS session_id,
            -- Each user has up to 3 IPs in 10.0.0.0/8 (private range, never a real host).
            IPv4NumToString(toUInt32(167772160 + cityHash64(user_idx, cityHash64(number, 'ipk') % 3) % 16777216)) AS client_ip,
            concat('req_', lower(leftPad(hex(cityHash64(number, 'req')), 16, '0'))) AS request_id,
            concat(lower(leftPad(hex(cityHash64(number, 't1')), 16, '0')), lower(leftPad(hex(cityHash64(number, 't2')), 16, '0'))) AS trace_id,
            lower(leftPad(hex(cityHash64(number, 'sp')), 16, '0')) AS span_id,
            -- Endpoints and latencies: tools/loggen/examples/baseline.yaml weights, medians, p99s.
            arrayFirstIndex(c -> c > (cityHash64(number, 'ep') % 9430) / 100,
                            arrayCumSum([15, 20, 25, 3, 2, 8, 1, 10, 3, 6, 1, 0.3])) AS ep,
            ['GET', 'GET', 'GET', 'PATCH', 'GET', 'GET', 'POST', 'GET', 'POST', 'GET', 'POST', 'POST'][ep] AS method,
            ['/v1/me', '/v1/employees', '/v1/employees/{id}', '/v1/employees/{id}', '/v1/employees/{id}/bank_accounts',
             '/v1/payroll/runs', '/v1/payroll/runs', '/v1/time_off', '/v1/time_off', '/v1/benefits',
             '/v1/reports/export', '/v1/payroll/reports/export'][ep] AS endpoint,
            replaceOne(endpoint, '{id}', toString(cityHash64(number, 'id') % 100000)) AS path,
            cityHash64(number, 'st') % 10000 AS st,
            multiIf(st < 50, [500, 502, 503][cityHash64(number, 's5') % 3 + 1],
                    st < 350, [400, 401, 403, 404, 409, 422][cityHash64(number, 's4') % 6 + 1],
                    method = 'POST', 201, 200) AS status,
            -- Log-normal latency: sigma from the endpoint's p99/median (z99 = 2.326), Box-Muller z.
            [15, 45, 35, 80, 60, 110, 250, 40, 70, 55, 150, 180][ep] AS med,
            [80, 300, 250, 600, 400, 900, 2000, 250, 500, 400, 1200, 1500][ep] AS p99,
            round(med * exp(log(p99 / med) / 2.326
                  * sqrt(-2 * log((cityHash64(number, 'd1') % 1000000 + 1) / 1000001))
                  * cos(2 * pi() * (cityHash64(number, 'd2') % 1000000) / 1e6)), 1) AS duration_ms,
            -- Jobs: the four loggen job types, weighted by how often their endpoints fire.
            arrayFirstIndex(c -> c > cityHash64(number, 'jt') % 100, [70, 80, 95, 100]) AS jt,
            ['email_notification', 'payroll_run', 'report_export', 'payroll_report_export'][jt] AS job_type,
            ['notifications', 'payroll', 'exports', 'exports'][jt] AS queue,
            concat('job_', lower(leftPad(hex(cityHash64(number, 'job')), 16, '0'))) AS job_id,
            multiIf(cityHash64(number, 'js') % 100 < 1, 'failed', ['queued', 'started', 'succeeded'][cityHash64(number, 'js') % 3 + 1]) AS state,
            if(state = 'queued', 0, toUInt32(cityHash64(number, 'w') % 3000)) AS wait_ms,
            if(state IN ('succeeded', 'failed'), toUInt32(cityHash64(number, 'r') % 60000), 0) AS run_ms
        FROM numbers({start:UInt64}, {rows:UInt64})
    )
)

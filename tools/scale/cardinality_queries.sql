-- J10 high-cardinality queries on logs.__TABLE__. tools/scale/measure.py runs each one with a
-- log_comment tag and reads query_duration_ms / read_rows / memory_usage from system.query_log.
-- {end:DateTime64(9)} is max(Timestamp); {rid:String} is a request_id picked from the table.

-- name: uniq_request_id
SELECT uniqExact(request_id) FROM logs.__TABLE__;

-- name: uniq_user_id
SELECT uniqExact(user_id) FROM logs.__TABLE__;

-- name: uniq_tenant_id
SELECT uniqExact(tenant_id) FROM logs.__TABLE__;

-- name: p95_tenant_endpoint
-- p95 latency by tenant × endpoint for the busiest pairs (request logs only).
SELECT tenant_id, LogAttributes['endpoint'] AS endpoint, count() AS requests,
       quantile(0.95)(duration_ms) AS p95_ms
FROM logs.__TABLE__
WHERE ServiceName = 'api-gateway'
GROUP BY tenant_id, endpoint
ORDER BY requests DESC
LIMIT 20;

-- name: top_users_24h
-- The ORDER BY starts with time, so the 24h filter prunes granules by primary key.
SELECT user_id, count() AS events
FROM logs.__TABLE__
WHERE Timestamp > {end:DateTime64(9)} - INTERVAL 24 HOUR AND Timestamp <= {end:DateTime64(9)}
GROUP BY user_id
ORDER BY events DESC
LIMIT 10;

-- name: point_lookup_request_id
-- Not in the ORDER BY: only the request_id skip index can keep this off a full scan.
SELECT Timestamp, ServiceName, Body
FROM logs.__TABLE__
WHERE request_id = {rid:String};

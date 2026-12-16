-- =============================================================================
-- sensitive_endpoints.sql: endpoint template → category (pii | bank | export).
--
-- User-editable reference data. Rules join it on (method, endpoint), where endpoint
-- is the route TEMPLATE the app logs (LogAttributes['endpoint'], e.g.
-- /v1/employees/{id}), not the concrete path. sensitive_action_after_new_ip_login
-- fires on category 'export' and reports pii/bank counts as context.
--
-- Edit by inserting a row with a newer updated_at; read with FINAL. To stop treating
-- an endpoint as sensitive, insert it again with category ''.
-- The seed rows match the loggen endpoint catalog (tools/loggen/examples/baseline.yaml);
-- replace them with your own API's routes.
-- =============================================================================

CREATE TABLE IF NOT EXISTS logs.sensitive_endpoints
(
    method      LowCardinality(String),
    endpoint    String,
    category    LowCardinality(String),
    note        String DEFAULT '',
    updated_at  DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(updated_at)
ORDER BY (method, endpoint);

INSERT INTO logs.sensitive_endpoints (method, endpoint, category, note) VALUES
    ('GET',  '/v1/employees/{id}',               'pii',    'one employee record'),
    ('GET',  '/v1/employees',                    'pii',    'employee directory'),
    ('GET',  '/v1/employees/{id}/bank_accounts', 'bank',   'direct-deposit accounts'),
    ('POST', '/v1/reports/export',               'export', 'bulk report export'),
    ('POST', '/v1/payroll/reports/export',       'export', 'bulk payroll export');

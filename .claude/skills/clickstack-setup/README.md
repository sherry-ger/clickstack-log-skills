# clickstack-setup

Meta-skill for connecting and validating the ClickStack log skills environment.
Run this before any other `clickstack-*` skill.

Invoke with: `set up clickstack`, `connect clickstack`, `clickstack setup`, or similar.

---

## What this skill does

1. Checks whether `mcp-clickhouse` is connected — installs `uv` and runs
   `claude mcp add` if not.
2. Checks whether the ClickStack MCP is connected — provides the `claude mcp add`
   command if not.
3. Validates both connections: ClickHouse version, write access, available data
   sources, existing dashboards.
4. Creates the `logs` database.
5. Optionally probes `clickstack_save_dashboard` / `clickstack_save_alert` to
   document live parameter schemas (Task B2 from `prompt_plan.md`).
6. Reports environment status and lists available skills.

---

## Prerequisites

- **Claude Code** (CLI or IDE extension)
- **ClickHouse Cloud** service (HTTPS, port 8443)
- **ClickStack Cloud** — managed HyperDX integrated into ClickHouse Cloud
  (optional; log skills degrade gracefully without it)

---

## Connecting mcp-clickhouse

### Install uv
```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
source ~/.zshrc   # or ~/.bashrc / ~/.profile
uvx --version     # confirm
```

### Add the MCP server
```bash
claude mcp add mcp-clickhouse \
  -e CLICKHOUSE_HOST=<your-service>.clickhouse.cloud \
  -e CLICKHOUSE_PORT=8443 \
  -e CLICKHOUSE_USER=default \
  -e CLICKHOUSE_PASSWORD=<password> \
  -e CLICKHOUSE_SECURE=true \
  -e CLICKHOUSE_VERIFY=true \
  -e CLICKHOUSE_ALLOW_WRITE_ACCESS=true \
  -e CLICKHOUSE_CONNECT_TIMEOUT=30 \
  -e CLICKHOUSE_SEND_RECEIVE_TIMEOUT=120 \
  -- uvx mcp-clickhouse
```

`CLICKHOUSE_ALLOW_WRITE_ACCESS=true` is required for schema creation (CREATE
TABLE, CREATE VIEW). Without it, all DDL commands will be blocked.

Restart Claude Code after adding, then verify:
```bash
# In Claude: ask Claude to call list_databases
# or check directly:
claude mcp list
```

### Where to find connection details
- ClickHouse Cloud console → Services → your service → **Connection details**
- Host format: `<id>.us-east-1.aws.clickhouse.cloud` (region varies)
- Port: always **8443** (HTTPS) for ClickHouse Cloud

---

## Connecting the managed ClickStack MCP

### Get your Service ID
ClickHouse Cloud console → your service → **Connect → Connect with MCP**
(or **Team Settings → API & Agents**) → copy the Service ID from the
pre-configured connection string.

### Add the MCP server
```bash
claude mcp add clickstack \
  --transport http \
  https://mcp.clickhouse.cloud/clickstack \
  --header "x-service-id: <YOUR-SERVICE-ID>"
```

Then in Claude Code run `/mcp` and select **clickstack-cloud** to complete
the OAuth 2.0 flow.

Verify by asking Claude to call `clickstack_list_sources`.

**Reference:** https://clickhouse.com/blog/announcing-managed-clickstack-mcp-server

---

## Registering a data source — no working API today; likely a bug, not by design

**Registering a new data source has no MCP tool** (confirmed by checking the full
`clickstack_*` catalog). It's supposed to have a REST API too, but that API currently
doesn't work for this project's managed ClickStack service. Full investigation in
`setup/data_source_registration.md` — summarized here so it isn't re-litigated:

There are **two different products** with similarly-named API docs, easy to confuse:
- **Self-hosted HyperDX** (open source, you run your own instance) has its own full CRUD
  API — `GET`/`POST`/`PUT`/`DELETE` on sources. This is real and it works (for self-hosted).
- **Managed ClickStack** (what this project connects to, via `mcp.clickhouse.cloud/clickstack`)
  is part of the general ClickHouse Cloud OpenAPI spec instead. Downloaded and parsed that
  spec directly (`https://api.clickhouse.cloud/v1`, ground truth, not a docs-page summary):
  `.../clickstack/sources` supports **`GET` only** today. No `POST`.

**This looks like a bug or rollout gap specific to the managed offering, not an intentional
limitation** — self-hosted HyperDX proves the underlying capability exists in the product;
managed ClickStack's own docs page (`https://clickhouse.com/docs/clickstack/api-reference`)
even documents a `createSource` operation, it just doesn't work when called. Revisit this
periodically rather than assuming it'll never work.

**Webhooks are a different story — that one really does look like an unbuilt feature, not a
managed-only bug.** Even the self-hosted HyperDX spec (which has full source CRUD) only has
`GET /api/v2/webhooks` — no create/update/delete endpoint exists anywhere in the product,
self-hosted or managed.

**Impact — this is a real gap for these skills, not a minor rough edge.** The whole point of
a `clickstack-*` skill is "point at your logs and it works" — without automated source
registration, every skill run ends with a manual, easy-to-forget UI step before Search
actually shows anything, which undercuts that promise. Don't undersell this when reporting
skill status to the user. Current mitigation, until the API is fixed:

1. ClickHouse Cloud console → your service → the ClickStack/HyperDX tab
2. **Team Settings → Sources** (or **Data Sources**) → **Add Source**
3. Choose the database/table, then set key columns (Timestamp, Body, SeverityText, ServiceName)
4. Save

This applies to every `clickstack-*` log skill — see each skill's `SKILL.md` Step 4.

---

## Validation queries

Run these in your ClickHouse Cloud SQL editor or via mcp-clickhouse to confirm
the environment is ready:

```sql
-- Version check (should be 25.3+ for full feature support)
SELECT version();

-- Write access check
CREATE DATABASE IF NOT EXISTS _mcp_write_test;
DROP DATABASE _mcp_write_test;

-- Logs database
CREATE DATABASE IF NOT EXISTS logs;
SHOW DATABASES LIKE 'logs';

-- After running a log skill: confirm tables exist
SELECT name, engine
FROM system.tables
WHERE database = 'logs'
ORDER BY name;
```

---

## Available ClickStack MCP tools

Once connected, the following `clickstack_*` tools are available:

| Category | Tools |
|----------|-------|
| Sources | `clickstack_list_sources`, `clickstack_describe_source` |
| Query | `clickstack_timeseries`, `clickstack_table`, `clickstack_search`, `clickstack_sql`, `clickstack_event_patterns`, `clickstack_event_deltas` |
| Dashboards | `clickstack_get_dashboard`, `clickstack_save_dashboard`, `clickstack_delete_dashboard`, `clickstack_query_tile` |
| Alerts | `clickstack_save_alert`, `clickstack_get_alert`, `clickstack_get_webhook` |
| Saved searches | `clickstack_save_saved_search`, `clickstack_get_saved_search` |
| Traces | `clickstack_trace_waterfall`, `clickstack_trace_top_time_consuming_operations` |

---

## HyperDX tool schema discovery (Task B2)

The parameter JSON for `clickstack_save_dashboard` and `clickstack_save_alert`
is not published in HyperDX's MCP documentation. The `mcp/dashboard.json` and
`mcp/alerts.json` files in each log skill are **drafts** that must be validated
against the live MCP before executing.

Run the schema discovery step (Step 5 in the skill) to:
1. Create a throwaway test dashboard — iterating parameters until the call succeeds
2. Test each tile type (timeseries, table, number, search)
3. Test alert creation and webhook wiring
4. Save findings to `setup/mcp_tool_schemas.md`

This is a one-time step — all subsequent log skills read `mcp_tool_schemas.md`
to use the correct parameter shapes.

---

## Environment status file

After running this skill, `setup/environment_status.md` is created with:
- ClickHouse version and user
- MCP connection status
- Available data sources
- Existing dashboards
- Timestamp

Re-run `/clickstack-setup` any time to refresh this file.

---

## Available log skills

| Skill | Status | Invoke with |
|-------|--------|-------------|
| `clickstack-nginx` | ✅ complete | "set up nginx logs" |
| `clickstack-apache` | ✅ complete | "ingest apache logs" |
| `clickstack-syslog` | ✅ complete | "set up syslog" (includes SSH Auth sub-variant) |
| `clickstack-json-generic` | ✅ complete | "ingest json logs" |

---

## Troubleshooting

**`uvx: command not found` after installing uv**
Restart your shell: `source ~/.zshrc` or open a new terminal.

**`CLICKHOUSE_ALLOW_WRITE_ACCESS` not taking effect**
Remove and re-add the MCP: `claude mcp remove mcp-clickhouse` then re-run
the `claude mcp add` command with the flag set.

**ClickStack MCP returns 401 Unauthorized**
Re-run `/mcp` in Claude Code and complete the OAuth flow again. OAuth tokens
can expire — re-authentication resolves this.

**ClickStack MCP returns 404 or connection refused**
Confirm your Service ID is correct (Cloud console → Connect → Connect with MCP).
If the endpoint is unreachable, check that ClickStack is enabled for your service.

**`list_databases` times out**
Increase `CLICKHOUSE_CONNECT_TIMEOUT` and `CLICKHOUSE_SEND_RECEIVE_TIMEOUT` in
the mcp-clickhouse env vars. ClickHouse Cloud cold-start can take 10–20s.

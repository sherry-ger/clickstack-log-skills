---
name: clickstack-setup
description: >
  Set up and validate the ClickStack log skills environment. Connects
  mcp-clickhouse and the ClickStack MCP server, validates write access, creates
  the logs database, and reports environment status. Run this before any other
  clickstack-* skill.
  Trigger phrases: "set up clickstack", "connect clickstack",
  "configure clickstack mcp", "clickstack setup", "prepare clickstack",
  "connect mcp servers", "clickstack environment", "setup clickstack skills"
---

# clickstack-setup

Meta-skill: connect and validate both MCP servers before running any log skill.

---

## Step 1 — Check mcp-clickhouse

Call `list_databases`. If it succeeds, skip to Step 1c. If it fails or the tool
is not available, follow Steps 1a and 1b.

### 1a. Install uv (required to run mcp-clickhouse)

Tell the user to run:
```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
# then restart their shell or source the profile
source ~/.zshrc   # or ~/.bashrc
```

Verify with:
```bash
uvx --version
```

**Troubleshooting: `/mcp` shows "Failed to reconnect to mcp-clickhouse: ENOENT" even
after installing uv.** This means Claude Code's own process still has a stale PATH
from before `uv` was installed — sourcing the profile in a terminal doesn't fix it
because Claude Code was already running. Two fixes:
- Fully quit and relaunch Claude Code (not just `/mcp` reconnect) so it inherits
  the updated PATH, or
- Edit the MCP config (`~/.claude.json`, under this project's `mcpServers` block,
  or via `claude mcp add` below) and replace `"command": "uvx"` with the absolute
  path, e.g. `"command": "/Users/<you>/.local/bin/uvx"` (find it with
  `which uvx` in a fresh terminal). This is more robust long-term since it doesn't
  depend on Claude Code's inherited PATH at all.

### 1b. Add mcp-clickhouse to Claude Code

Ask the user for their ClickHouse Cloud connection details:
- Host (e.g. `abc123.us-east-1.aws.clickhouse.cloud`)
- Username (usually `default`)
- Password

Then tell them to run:
```bash
claude mcp add mcp-clickhouse \
  -e CLICKHOUSE_HOST=<host> \
  -e CLICKHOUSE_PORT=8443 \
  -e CLICKHOUSE_USER=<user> \
  -e CLICKHOUSE_PASSWORD=<password> \
  -e CLICKHOUSE_SECURE=true \
  -e CLICKHOUSE_VERIFY=true \
  -e CLICKHOUSE_ALLOW_WRITE_ACCESS=true \
  -e CLICKHOUSE_CONNECT_TIMEOUT=30 \
  -e CLICKHOUSE_SEND_RECEIVE_TIMEOUT=120 \
  -- uvx mcp-clickhouse
```
The command (`uvx mcp-clickhouse`) is positional after `--`, not a `--command` flag.

Then restart Claude Code (or run `/mcp` to reload MCP servers) and retry
`list_databases` to confirm it works.

### 1c. Confirm ClickHouse version and write access

```sql
SELECT version()
```

Record the ClickHouse version. Confirm it is 25.3+ (only required for json-generic's
optional JSON-type variant; every skill's default table is plain `otel_logs`-shaped).

Confirm write access:
```sql
CREATE DATABASE IF NOT EXISTS _mcp_write_test;
DROP DATABASE _mcp_write_test;
```

If `CREATE` fails with a permissions error, the user must set
`CLICKHOUSE_ALLOW_WRITE_ACCESS=true` in the mcp add command and restart.

---

## Step 2 — Check ClickStack MCP

Call `clickstack_list_sources`. If it succeeds, skip to Step 3. If it fails or
the tool is not available, follow Steps 2a and 2b.

### 2a. Get your Service ID

Tell the user:
> In ClickHouse Cloud console: go to **Connect → Connect with MCP** on your
> service, or **Team Settings → API & Agents**.
> Copy the Service ID from the pre-configured connection string shown there.

Ask the user for their Service ID.

### 2b. Add the managed ClickStack MCP to Claude Code

Tell the user to run:
```bash
claude mcp add clickstack \
  --transport http \
  https://mcp.clickhouse.cloud/clickstack \
  --header "x-service-id: <YOUR-SERVICE-ID>"
```

Then in Claude Code run `/mcp` and select **clickstack-cloud** to complete the
OAuth 2.0 flow. Once OAuth completes, retry `clickstack_list_sources` to confirm.

**Reference:** https://clickhouse.com/blog/announcing-managed-clickstack-mcp-server

---

## Step 3 — Validate both connections

### mcp-clickhouse
```sql
SELECT version(), currentUser(), currentDatabase()
```
Show the results to the user and confirm:
- ✅ Version ≥ 25.3 (recommended; needed only for the optional JSON-type variant)
- ✅ User shown matches what was configured
- ✅ Write test (Step 1c) passed

### ClickStack MCP
Call `clickstack_list_sources` and show all available data sources.
Call `clickstack_get_dashboard` and list all existing dashboards.

Save a summary to `setup/environment_status.md`:
- ClickHouse version
- ClickHouse user
- Available data sources (from `clickstack_list_sources`)
- Existing dashboards (from `clickstack_get_dashboard`)
- Timestamp of validation

---

## Step 4 — Create the logs database

```sql
CREATE DATABASE IF NOT EXISTS logs;
```

Verify:
```sql
SHOW DATABASES LIKE 'logs'
```

If `logs` already exists, note it to the user and continue.

---

## Step 4b — Create the ingest user and the view definer

Log agents must **never** run as `default`. A log host is the easiest machine in
the estate to compromise, and its credentials would then hold full admin rights.
This step creates two users:

| User | Rights | Used by |
|---|---|---|
| `clickstack_ingest` (role of the same name) | `INSERT ON logs.*` only | Vector / Fluent Bit / Fluentd / OTel Collector |
| `clickstack_mv_definer` | `SELECT, INSERT ON logs.*`, `HOST NONE` (cannot log in) | Every rollup materialized view, via `DEFINER = clickstack_mv_definer SQL SECURITY DEFINER` |

Why the definer exists: without `SQL SECURITY DEFINER`, a view runs with the
*inserting* user's rights. An insert-only agent would then fail with code 497
(`ACCESS_DENIED`, "necessary to have the grant SELECT ... while pushing to
view") after the base rows were already written, leaving the rollups and the
base table out of sync. Verified live 2026-12-14.

**Never generate or type the password in this conversation.** Run the helper
script, which generates the password, applies the SQL, and writes the ingest
credentials straight into `.env` (mode 600) without printing them:

```bash
CLICKHOUSE_HOST=<host> CLICKHOUSE_ADMIN_USER=default CLICKHOUSE_ADMIN_PASSWORD=<admin password> \
  python3 common/scripts/create_ingest_user.py --env-file .env
```

Ask the user to run it themselves with `! <command>`, so the admin password goes
from their shell to the script and never through you. Re-running the script
rotates the ingest password. The definer is created with `IF NOT EXISTS` and is
never replaced, because dropping it breaks every view.

Verify (through `mcp-clickhouse`):
```sql
-- Effective rights: expect INSERT (plus ClickHouse's implicit SHOW on logs.*),
-- and no SELECT, CREATE, ALTER or DROP on logs.*
SHOW GRANTS FOR clickstack_ingest WITH IMPLICIT FINAL;
SHOW GRANTS FOR clickstack_mv_definer;  -- expect: GRANT SELECT, INSERT ON logs.* TO clickstack_mv_definer
```

`mcp-clickhouse` itself keeps an admin user, because it runs DDL. That
credential lives only in Claude Code's MCP config and must never be given to a
log agent.

---

## Step 5 — Probe HyperDX tool schemas (optional but recommended)

If ClickStack MCP is connected and `setup/mcp_tool_schemas.md` does not already
exist, offer to run a quick schema discovery:

> "I can probe the ClickStack MCP tools to document the exact parameter schemas
> for `clickstack_save_dashboard` and `clickstack_save_alert`. This takes about
> 2 minutes and creates `setup/mcp_tool_schemas.md`, which improves the accuracy
> of all dashboard-creation steps. Want me to do that now?"

If yes, proceed with Task B2 from `prompt_plan.md`:
1. Create a throwaway "MCP Schema Test" dashboard — iterate parameter shapes
   until it works, document what works.
2. Add a threshold alert to one tile — document the alert parameter shape.
3. Test `clickstack_timeseries`, `clickstack_table`, `clickstack_search`,
   `clickstack_sql` — document params and sample responses.
4. Delete the test dashboard with `clickstack_delete_dashboard`.
5. Save all findings to `setup/mcp_tool_schemas.md`.

If no, skip — the log skills will use draft schemas from their `mcp/` directories
and prompt Claude to correct them against the live MCP at execution time.

---

## Step 6 — Report environment status

Report to the user:

```
✅ mcp-clickhouse connected
   ClickHouse version: <version>
   User: <user>
   Write access: confirmed
   Database 'logs': created
   Ingest user: clickstack_ingest (INSERT on logs.* only), credentials in .env
   View definer: clickstack_mv_definer (no login)

✅ / ⚠️  ClickStack MCP connected / not connected
   Data sources: <list or "none">
   Existing dashboards: <list or "none">

Ready to run log skills:
  /clickstack-nginx   — Nginx access log ingestion
  /clickstack-apache  — Apache access log ingestion (coming soon)
  /clickstack-syslog  — Syslog + SSH auth ingestion (coming soon)
```

If ClickStack MCP is not connected, add:
```
⚠️  Dashboard and alert creation will be skipped in log skills.
    Skill files (mcp/dashboard.json, mcp/alerts.json) will be output
    for manual creation in the HyperDX UI.
    Re-run /clickstack-setup after connecting the ClickStack MCP to enable
    full automation.
```

---

## Fallback — ClickHouse Cloud details not available

If the user does not know their ClickHouse Cloud host or password:
- Host: ClickHouse Cloud console → Services → your service → Connection details → Host
- Password: ClickHouse Cloud console → Services → your service → Connection details →
  Reset password (if forgotten)
- Port is always 8443 for HTTPS (ClickHouse Cloud standard)

If the user does not know their ClickStack URL:
- ClickHouse Cloud console → Services → your service → ClickStack tab →
  look for "Endpoint" or "URL"

# ClickStack Log Skills — Specification

## Project Overview

Build a library of **real Claude Code skills** (each a directory under `.claude/skills/` with a `SKILL.md` carrying YAML frontmatter) that automate end-to-end log ingestion into ClickStack Cloud. Each skill covers a specific log type (Nginx, Apache, syslog, PostgreSQL, etc.) and produces: table schemas, materialized views, ingestion tool configs, HyperDX dashboards, and alerts — all executable via MCP.

## Target Environment

- **ClickHouse Cloud** — managed ClickHouse instance (HTTPS on port 8443, requires TLS)
- **ClickStack Cloud** — managed ClickStack/HyperDX (OTLP endpoint provided, HyperDX UI integrated into ClickHouse Cloud console)
- **MCP Servers:**
  - `mcp-clickhouse` (https://github.com/clickhouse/mcp-clickhouse) — DDL and query execution against ClickHouse Cloud
  - ClickStack MCP (managed: `https://mcp.clickhouse.cloud/clickstack`, OAuth 2.0 — see MCP Server Details) — dashboard, alert, and query management
- **Execution context:** Claude Code with both MCP servers connected

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                      Claude Code + Skills                   │
│                                                             │
│  ┌───────────-───┐   ┌─────────────────────┐                │
│  │ mcp-clickhouse│   │ ClickStack MCP      │                │
│  │               │   │ (clickstack_*)      │                │
│  │ • run_query   │   │ • clickstack_       │                │
│  │ • list_dbs    │   │   timeseries        │                │
│  │ • list_tables │   │ • clickstack_       │                │
│  └──────┬────-───┘   │   save_dashboard    │                │
│         │            │ • clickstack_       │                │
│         │            │   save_alert        │                │
│         │            │ • clickstack_       │                │
│         │            │   list_sources      │                │
│         │            │ • clickstack_sql    │                │
│         │            │ • clickstack_       │                │
│         │            │   query_tile        │                │
│         │            └────────┬────────────┘                │
└─────────┼─────────────────────┼─────────────────────────────┘
          │                     │
          ▼                     ▼
┌──────────────────┐  ┌──────────────────┐
│ ClickHouse Cloud │  │ ClickStack Cloud │
│ (HTTPS :8443)    │  │ (HyperDX UI)     │
│                  │  │                  │
│ • logs.*  tables │  │ • Dashboards     │
│ • MVs            │  │ • Alerts         │
│ • Indexes        │  │ • Data Sources   │
└────────▲─────────┘  └──────────────────┘
         │
         │  Direct insert (HTTPS :8443)
         │
┌────────┴──────────────────────────────────┐
│          Ingestion Layer                  │
│                                           │
│  ┌────────┐ ┌───────────┐ ┌─────────┐ ┌──────────────┐ │
│  │ Vector │ │ Fluent Bit│ │ Fluentd │ │ OTel gateway │ │
│  └────────┘ └───────────┘ └─────────┘ └──────────────┘ │
│     all write logs.<type> (canonical otel_logs shape)  │
│                    (user-deployed)                     │
└────────────────────────────────────────────────────────┘
```

## MCP Server Details

### mcp-clickhouse

**Repository:** https://github.com/clickhouse/mcp-clickhouse
**Install:** `pip install mcp-clickhouse` or `uv run --with mcp-clickhouse mcp-clickhouse`

**Tools:**
| Tool | Purpose in this project |
|------|------------------------|
| `run_query(query)` | Execute DDL (CREATE TABLE, CREATE MV, ALTER TABLE) and validation queries |
| `list_databases` | Check if target database exists |
| `list_tables(database, like?, page_size?, include_detailed_columns?)` | Check if tables/MVs already exist, inspect schemas |

**Required env vars for ClickHouse Cloud:**
```
CLICKHOUSE_HOST=<your-service>.clickhouse.cloud
CLICKHOUSE_PORT=8443
CLICKHOUSE_USER=<admin user, e.g. default>   # MCP needs DDL; log agents use clickstack_ingest instead
CLICKHOUSE_PASSWORD=<password>
CLICKHOUSE_SECURE=true
CLICKHOUSE_VERIFY=true
CLICKHOUSE_ALLOW_WRITE_ACCESS=true
CLICKHOUSE_CONNECT_TIMEOUT=30
CLICKHOUSE_SEND_RECEIVE_TIMEOUT=120
```

### ClickStack MCP

**Endpoint:** `https://mcp.clickhouse.cloud/clickstack`

**Transport:** HTTP

**Auth:** OAuth 2.0 (completed via `/mcp` in Claude Code), identified by a
`x-service-id` header pointing at the ClickHouse Cloud service — no Personal
API Key needed for the MCP connection itself.

**Reference:** https://clickhouse.com/blog/announcing-managed-clickstack-mcp-server


**Sources & schema:**
| Tool | Purpose in this project |
|------|------------------------|
| `clickstack_list_sources` | Lightweight catalog of data sources/connections — detect whether a custom table is visible |
| `clickstack_describe_source` | Full column schema, attribute keys, sampled low-cardinality values for one source |

**Query & visualization:**
| Tool | Purpose in this project |
|------|------------------------|
| `clickstack_timeseries` | Plot metrics over time as line or stacked-bar (requests/min, latency, status over time) |
| `clickstack_table` | Aggregated metrics as table, single number, or pie (error rate, top URLs, top IPs) |
| `clickstack_search` | Browse individual log/event/trace rows (full-text search validation) |
| `clickstack_sql` | Execute raw ClickHouse SQL against any source (validation queries) |
| `clickstack_event_patterns` | Discover common log message patterns via Drain (anomaly/triage tiles) |
| `clickstack_event_deltas` | Compare two row groups, rank properties by distribution shift |

**Dashboards:**
| Tool | Purpose in this project |
|------|------------------------|
| `clickstack_get_dashboard` | List dashboards or get full detail for one |
| `clickstack_save_dashboard` | Create/update a dashboard with tiles |
| `clickstack_delete_dashboard` | Delete a dashboard and its attached alerts |
| `clickstack_query_tile` | Execute a single tile's query to validate results |

**Alerts (first-class) & saved searches:**
| Tool | Purpose in this project |
|------|------------------------|
| `clickstack_save_alert` | Create/update an alert (threshold on a tile or saved search) |
| `clickstack_get_alert` | List alerts or get detail + evaluation history |
| `clickstack_get_webhook` | List webhook destinations to wire alert notifications |
| `clickstack_save_saved_search` | Create/update a reusable query (backs search-driven alerts) |
| `clickstack_get_saved_search` | List or get a saved search |

**Connection via Claude Code:** see `.claude/skills/clickstack-setup/SKILL.md` Step 2b for
the current, correct managed-MCP command (OAuth + `x-service-id`)

### ClickStack REST API — two different specs, don't confuse them

**Investigated 2026-07-08** — this project uses **managed ClickStack** (via the `clickstack` 
MCP at `mcp.clickhouse.cloud/clickstack`)

- **The real API for managed ClickStack** is part of the general ClickHouse Cloud OpenAPI spec,
  downloaded and parsed directly (ground truth, not a page summary) from
  `https://api.clickhouse.cloud/v1` (auth: standard ClickHouse Cloud personal API key, HTTP
  Basic — Key ID as username, Key Secret as password; role Org Admin or Service Admin). Its
  actual paths, confirmed by parsing the real JSON spec:

| Path (under `/v1/organizations/{orgId}/services/{svcId}/clickstack/`) | Methods |
|---|---|
| `sources` | **GET only** |
| `webhooks` | **GET only** |
| `dashboards`, `dashboards/{id}` | GET, POST, PUT, DELETE |
| `alerts`, `alerts/{id}` | GET, POST, PUT, DELETE |

**Sources: likely a bug/rollout gap, not by design.** Managed ClickStack's own docs page 
documents a `createSource` operation — it just doesn't work when called. Revisit periodically; 
don't assume this is permanent.

**Webhooks: an unbuilt feature** 

**Resolved 2026-12-15:** the ClickStack MCP's `clickstack_save_source` creates and updates
sources, so every skill registers its table itself. The REST `sources` endpoint was not
needed and was not re-tested.


## Schema Design Principles

### 1. Always store the original log line, always full-text searchable

**Non-negotiable for every skill:** every schema has a `Body` column (`String CODEC(ZSTD(3))`)
containing the original log line. It is never dropped, never truncated, and never replaced by a
parsed field. One documented exception: for wire syslog, Vector, Fluent Bit and Fluentd write
`host app[pid]: message` (the line without `<PRI>` and timestamp), while the OTel `syslog`
receiver keeps the raw line; the parsed fields are identical either way. This column
always gets a full-text search index matching the ClickStack `otel_logs` convention:
```sql
INDEX idx_lower_body lower(Body) TYPE text(tokenizer = 'splitByNonAlpha')
```
This is a hard requirement, not a default that individual skills can opt out of.

### 2. One table per log type, every agent writes it (Phase K, 2026-12-15)

Each log type has exactly one table, `logs.<type>`, on ClickStack's canonical `otel_logs`
schema (`common/schema/otel_logs_base.sql`). Vector, Fluent Bit, Fluentd and (for nginx and
syslog) an OTel Collector gateway all write that table. Parsed fields go into `LogAttributes`
under OTel semantic-convention keys; hot fields become typed `MATERIALIZED` columns derived
from those keys. One dashboard, one alert set and one HyperDX source per log type, whatever
agent the user runs. Full conventions: `common/COMMON.md`.

**Why:** the OTel `clickhouse` exporter's `INSERT` uses a fixed column list (the 15
`otel_logs` columns; confirmed 2026-07-15 against `exporter/clickhouseexporter`), so it can
only write an `otel_logs`-shaped table. Before Phase K the project kept two shapes per log
type — a hand-typed table for Vector/Fluent Bit/Fluentd ("Path B") and a separate
`<type>_otel_logs` table for the gateway ("Path C") — which doubled the tables, dashboards and
alerts and split the data by agent. Putting everything on the canonical shape removes the
split, and MATERIALIZED columns give back the typed-column query speed (HyperDX compiles
`LogAttributes.k:x` to a string comparison, so numeric filters need them). HyperDX facets,
attribute autocomplete and the row panel work natively on this shape.

**Rejected: the shared `otel_logs` table** via ClickStack's managed OTLP endpoint ("Path A").
Researched 2026-07-08, shelved 2026-07-15: it works, but every log type lands in one table,
which the project owner has seen become hard to manage. Not offered.

### 3. Schema conventions (ClickStack `otel_logs`, verbatim)

Columns, codecs, alias columns, text indexes, `ORDER BY (toStartOfFiveMinutes(Timestamp),
ServiceName, Timestamp)`, `PARTITION BY toDate(Timestamp)`, 30-day TTL and settings
(`ttl_only_drop_parts`, `enable_block_number_column`, `enable_block_offset_column`) are
copied from https://clickhouse.com/docs/clickstack/ingesting-data/schemas (checked
2026-12-15). The only per-table parameters are the name and the TTL. Additions:
- `idx_timestamp` minmax index (§5).
- Per-skill typed columns, added with `ALTER TABLE ... ADD COLUMN ... MATERIALIZED` in
  `schema/custom_table.sql` (always `*OrZero`/`*OrDefault` casts). Agents never write them.

### 4. Materialized views

Every MV is created with `DEFINER = clickstack_mv_definer SQL SECURITY DEFINER`; without it
the insert-only agent user's inserts fail half-way (base rows written, MV push rejected).
`common/scripts/lint_mv_definer.py` checks the repo.

- **Metadata rollups** (every table): `{table}_kv_rollup_15m`, `{table}_key_rollup_15m` —
  HyperDX attribute autocomplete; each source points `metadataMaterializedViews` at the kv
  rollup.
- **IP-hunting rollup** (every table with a client IP): `{table}_ip_hourly`, RunReveal's
  design — `AggregatingMergeTree` ordered by `(client_ip, Timestamp, ServiceName)`, hourly
  counts, 90-day TTL. No projection and no skip index on `client_ip`.
- **Analytical rollups** (per log type): error rate, request rate, latency percentiles,
  top-N. They follow ClickStack's MV registration convention (Beta, Dec 2025): bucket column
  `Timestamp`, row count `count SimpleAggregateFunction(sum, UInt64)`, other aggregates
  `<fn>__<column>`, `AggregatingMergeTree`, re-aggregate on read instead of `FINAL`. Details in
  `common/COMMON.md` §9.

### 5. Indexes

- From `otel_logs` (base schema): text indexes on `TraceId`, session id, the keys and
  key=value items of all three attribute maps, and `lower(Body)` (`splitByNonAlpha`).
- **`idx_timestamp Timestamp TYPE minmax GRANULARITY 1`** (base schema, not in ClickStack's
  DDL): a raw `Timestamp` filter doesn't prune through the `toStartOfFiveMinutes` sort key
  on ClickHouse 26.8. HyperDX adds the bucket filter itself; raw-SQL tiles, alerts and
  detections don't. Measured on 20M rows: 4/2442 vs 2442/2442 granules for a 1-hour filter.
- Per skill, on typed columns: `text(...)` on free text, `bloom_filter(0.01) GRANULARITY 1` on
  high-cardinality lookups, bounded `set(N) GRANULARITY 1` on low-cardinality equality,
  `minmax GRANULARITY 1` on numeric ranges.
- No `GRANULARITY` on `text(...)` indexes (they index rows, not granules; confirmed live).
  Always an explicit `bloom_filter(0.01)`; never `set(0)`.

### 6. Common names across log types

Every attribute key and typed column is named as if another skill will need the same
concept, because several already do:
- `LogAttributes` keys use the OTel semantic-convention name where one exists
  (`http.response.status_code`, `client.address`, `url.path`); see `common/COMMON.md` §13.
- Typed columns use the shared plain name (`status`, `client_ip`, `request_uri`), never a
  skill prefix (`nginx_status`).

## Ingestion Tool Matrix

| Tool | ClickHouse Cloud delivery | Parsing | Strength |
|------|--------------------------|---------|----------|
| **Vector** | Native ClickHouse sink (HTTPS, `json_each_row`). Disk buffering. | VRL: `parse_nginx_log`, `parse_apache_log`, `parse_syslog`, regex, grok | Primary recommended. Best parsing + native sink. |
| **Fluent Bit** | HTTP output plugin (`JSONEachRow` in URI). No native CH sink. | Built-in parsers (regex, json), Lua filters | Lightweight. Best for K8s DaemonSets. |
| **Fluentd** | HTTP output (`JSONEachRow`) | Ruby plugins, regex, built-in parsers | Legacy environments. Largest plugin ecosystem. |
| **OTel Collector** | `clickhouse` exporter, `create_schema: false`, `logs_table_name: <type>` | `filelog`/`syslog` receivers, regex + OTTL | Standardizing on OTel. Gateway configs for nginx and syslog. |

All four write the same `logs.<type>` table (Schema Design Principles §2).

**ClickHouse Cloud-specific config:**
- Endpoint: `https://<service>.clickhouse.cloud:8443`
- TLS required (`tls on` for Fluent Bit, `endpoint: "https://..."` for Vector)
- Auth: basic auth with ClickHouse Cloud credentials
- Async inserts recommended: `async_insert=1` in connection params

## Skill Structure

Skills are **real Claude Code skills** under `.claude/skills/`, each a directory with a `SKILL.md` carrying YAML frontmatter (`name`, `description` with trigger phrases). Per-skill resources keep the `schema/ingestion/mcp/test` subfolders inside the skill directory. `common/` is a **shared, non-skill** resource directory at the project root that every skill references by project-relative path.

```
clickstack_log_skills/
├── spec.md                          # This file
├── prompt_plan.md                   # Task breakdown with prompts
├── README.md                        # Top-level project guide
├── CHANGELOG.md
├── sample_logs/                     # Real sample data for testing (nginx, apache, ssh, json)
│
├── common/                          # Shared resources — NOT a skill
│   ├── COMMON.md                    # Schema conventions reference
│   ├── schema/otel_logs_base.sql    # The canonical table every skill creates
│   ├── scripts/                     # ingest user, Vector secrets, MV DEFINER lint
│   ├── templates/
│   │   ├── metadata_rollup_mvs.sql.j2
│   │   ├── base_vector_sink.yaml.j2
│   │   └── base_fluentbit_output.conf.j2
│   └── enrichment/
│       ├── geoip.sql
│       └── useragent.sql
│
└── .claude/skills/
    ├── clickstack-setup/            # Meta-skill: connect both MCPs + validate
    │   ├── SKILL.md                 # frontmatter + triggers
    │   └── README.md
    │
    ├── clickstack-nginx/            # Reference implementation (built first)
    │   ├── SKILL.md
    │   ├── README.md
    │   ├── schema/
    │   │   ├── custom_table.sql     # ALTER: typed MATERIALIZED columns + skip indexes
    │   │   └── rollup_mvs.sql       # metadata, analytical and ip_hourly rollups
    │   ├── ingestion/
    │   │   ├── vector.yaml
    │   │   ├── fluent-bit.conf
    │   │   ├── parsers.conf
    │   │   ├── severity.lua
    │   │   ├── fluentd.conf
    │   │   └── otel-gateway.yaml    # nginx and syslog only
    │   ├── mcp/
    │   │   ├── dashboard.json
    │   │   └── alerts.json
    │   └── test/
    │       ├── sample_access.log
    │       └── validate.sql
    │
    ├── clickstack-apache/           # Same structure (later phase)
    ├── clickstack-syslog/
    └── clickstack-json-generic/
```

> **Distribution note:** project-local `.claude/skills/` makes these invocable immediately in this repo. To ship them as a reusable plugin later, the skill dirs become the plugin's `skills/` and `common/` is vendored into the plugin root.

## Log Types — Prioritized

### Phase 1: HTTP Access Logs (reference implementations)
1. Nginx access + error
2. Apache access + error

### Phase 2: Infrastructure Logs
3. Syslog (RFC 3164 + RFC 5424) — **includes SSH auth sub-variant** (see below)
4. journald / systemd
5. Docker / containerd
6. Kubernetes events + audit logs

### Phase 3: Database Logs
7. PostgreSQL
8. MySQL slow query + error
9. Redis
10. MongoDB

### Phase 4: Load Balancer / Proxy / CDN
11. HAProxy
12. Envoy
13. AWS ALB/ELB/CloudFront

### Phase 5: Catch-All
14. Generic structured JSON
15. Generic regex (user provides sample + pattern)

### Phase 6: Security (out of scope for initial release — see Known Gaps)
16. auditd (planned)

---

## SSH Auth Logs — Sub-variant of the Syslog Skill

SSH auth log lines are standard syslog messages emitted by `sshd`. They land in the `logs.syslog` table without schema changes. The `clickstack-syslog` skill adds an **SSH Auth** dashboard section alongside the general syslog tiles, activated when the user says they want SSH visibility or have `auth.log` / `secure` files.

**Source:** `sample_logs/SSH.log` (BSD syslog format from `sshd`)

**SSH-specific dashboard tiles** (in addition to general syslog tiles):
| Tile | Type | Query intent |
|------|------|-------------|
| Failed Logins / min | timeseries | count where `Body` matches `Invalid user` or `Failed password`, by minute |
| Top Attacking IPs | table | top 20 `client_ip` by failed-login count |
| Auth Success vs Failure | timeseries | stacked: `Accepted` vs `Failed password` + `Invalid user` patterns |
| New / Unknown Users | table | distinct usernames from `Invalid user` lines |
| Auth by User | table | successful logins grouped by username, last 24h |

**Alert added to syslog skill:**
- Brute-force spike: failed SSH auth count > 50 in any 5-minute window (via `clickstack_save_alert`)

**Parsing approach:** the agent parses the syslog line into `LogAttributes` (`hostname`, `appname`, `message`, ...). SSH fields are typed MATERIALIZED columns derived from `LogAttributes['message']` (`clickstack-syslog/schema/custom_table.sql`): `ssh_auth_result` (`failure`/`success`/`invalid_user`, including rsyslog's `message repeated N times: [ ... ]` form), `ssh_user`, and `client_ip IPv6` (feeds `syslog_ip_hourly`). Tiles, alerts and detections read those columns; no per-query regexes.

**Test data:** `sample_logs/SSH.log` — real SSH brute-force attempt data, BSD syslog format.

## Known Gaps and Constraints

1. **Data source registration: resolved 2026-12-15.** `clickstack_save_source` (ClickStack MCP) creates and updates sources; each skill registers its own table. History: the REST `POST /api/v2/sources` returned 404 and the Cloud OpenAPI spec had `GET` only (2026-07).

2. **Managed ClickStack MCP:** Now available. Endpoint: `https://mcp.clickhouse.cloud/clickstack`. Auth: OAuth 2.0 with `x-service-id` header. Connect via `claude mcp add clickstack --transport http https://mcp.clickhouse.cloud/clickstack --header "x-service-id: <ID>"` then complete OAuth via `/mcp` in Claude Code. See https://clickhouse.com/blog/announcing-managed-clickstack-mcp-server. Skills still degrade gracefully if not connected.

3. **`clickstack_save_dashboard` / `clickstack_save_alert` schemas:** The exact parameter JSON (tile chart type, query format, alert threshold/trigger shape) is **not** published in MCP.md and must be discovered by calling the tools against a live instance. This is Task B2. Until then, `mcp/dashboard.json` and `mcp/alerts.json` are **drafts** authored against the documented tool surface and flagged for live validation.

4. **Alerts are first-class (corrected):** Earlier drafts assumed alerts could only be attached to dashboard tiles. The live MCP exposes standalone `clickstack_save_alert` / `clickstack_get_alert` plus `clickstack_get_webhook` for notification routing. Skills create alerts via `clickstack_save_alert` — referencing a tile or saved search — independently of dashboard creation.

5. **Ingestion tool deployment is manual:** The skill generates configs but cannot deploy Vector/Fluent Bit/Fluentd. The user places configs and starts the tool themselves.

6. **MCP connection is a prerequisite:** run `clickstack-setup` first; it connects both MCP servers and validates write access.

7. **`auditd` — out of scope for initial release:** `auditd` emits kernel-level structured `key=value` records (`syscall`, `auid`, `comm`, `exe`) that require a dedicated parser (e.g., `go-audit`, `laurel`) before ingestion. Its primary value is event correlation across record types (login → file access → privilege escalation), which is SIEM territory rather than general observability. Planned as Phase 6 / Task E1 when the security use case is explicitly targeted. SSH auth monitoring (Phase 2, via syslog) covers the most common operational security need without entering SIEM scope.

8. **No webhook-creation API (product gap, not a skill limitation):** Confirmed on both surfaces — the MCP exposes `clickstack_get_webhook` (list only) and the REST API (https://clickhouse.com/docs/clickstack/api-reference) exposes only `GET /api/v2/webhooks`. Neither has a create/update/delete endpoint for webhook destinations, even though `POST /api/v2/alerts` exists for alerts themselves. A webhook destination must be created manually in the HyperDX UI (Team Settings → Webhooks) before any alert can be created via `clickstack_save_alert` or the REST API, since `channel.webhookId` is required. Skills should detect an empty `clickstack_get_webhook` result and prompt the user to create one in the UI rather than failing silently. Worth filing as a gap against https://github.com/hyperdxio/hyperdx.

---

## Phase J — General logging and security capabilities (demo-driven, not demo-specific)

**Problem:** the skills ingest and chart single log sources. They can't yet:
- generate realistic multi-source data with planted incidents;
- ingest traces or pivot from a log or slow request to its trace;
- hunt one indicator across sources or run detection rules;
- show cost and cardinality at scale.

A security + observability demo needs all four; its first consumer is a 60-min technical demo.
**Everything is built as reusable capability. `demo/` holds only a scenario config, a
runbook and prompts.**

**Decisions (2026-12-15):**
- **JSON sources:** one table per source (json-generic gets a table-name parameter).
- **Detections:** one SQL per rule → refreshable MV → `logs.detections`; the HyperDX alert
  fires on new rows.
- **Traces:** go to `logs.otel_traces` via the otelcol gateway pattern.
- **Scope trimmed.**
  - Security: **1 attack story, 2 detections**.
  - Observability: service overview + slowest requests → trace + agentic 5xx debugging.
  - Scale/cost/cardinality on a **~1B-row** server-side dataset.
- **Built but not demoed:** the access-vs-baseline rule + I7 anomaly-alert variant, and
  the I9 Entity Investigator app. They're reusable capability, kept out of the 60-min script.
- **Backlog:** I5 (version docs).
- **Folded:** I8 (pattern discovery) folds into the agentic task; I10 applies only to new
  alerts (inline).

### J.1 Table list

| Table | Holds | Produced by | Notes |
|---|---|---|---|
| `logs.nginx_access` | HTTP edge/access logs | nginx skill (existing) | Edge traffic uses `ServiceName='edge'` |
| `logs.app_logs` | API-gateway + async-job-worker NDJSON | json-generic, `table=app_logs` | `ServiceName` splits api vs worker; `trace_id`/`span_id` → `TraceId`/`SpanId` |
| `logs.auth_events` | SSO / IdP auth NDJSON | json-generic, `table=auth_events` | Login success/failure, src IP, user, tenant |
| `logs.otel_traces` | OTel spans | new traces path (otelcol gateway) | Standard ClickStack `otel_traces` schema |
| `logs.ioc_index` | Entity → source → hour (count, first/last seen) | MVs from each log table | IOC hunts over long ranges read the index, not raw logs |
| `logs.detections` | Detection hits | security skill (refreshable MVs) | Carries §2 core columns, so it's a searchable log source |
| `logs.sensitive_endpoints` | Endpoint pattern → category (pii, bank, export) | security skill (seed rows, user-editable) | Drives the baseline rule and the export rule's action patterns |
| `logs.app_logs_scale` | ~1B rows with `app_logs` shape and distributions | server-side `INSERT … SELECT FROM numbers()` | Scale/cost/cardinality evidence only; dropped after use |

`logs.syslog` is unchanged (it has the base `TraceId`/`SpanId` columns, always empty: syslog
never carries trace context). JSON tables use the canonical schema (Schema Design Principles §2):
flattened JSON in `LogAttributes`, and the wizard's hints for ID/IP/numeric fields (`request_id`,
`tenant_id`, `user_id`, `client_ip`, `status`, `duration_ms`) become typed MATERIALIZED columns.

### J.2 Generator event model (`tools/loggen/`)

**Config (YAML):** `seed`, `end` (default now), `duration` (default 24h), base rate, diurnal
curve, `tenants` (fictional), users per tenant (roles, home IPs), endpoint catalog (method, path
template, latency profile), job types, scenario list. Output is deterministic for a given seed
and window.

**Entities:** tenant → user → session → request (`request_id`, `trace_id`, root `span_id`) →
optional job (`job_id`, same `trace_id`).

**Streams:**

| Stream | Per event | Format → table |
|---|---|---|
| edge | Every API request + static/bot noise | nginx combined → `nginx_access` |
| auth | Daily logins per user (mostly success, occasional failure) | NDJSON → `auth_events` |
| api | request_id, trace_id, span_id, tenant_id, user_id, endpoint, status, duration_ms | NDJSON → `app_logs` |
| jobs | job_id, job_type, queue, trace_id, state, wait_ms, run_ms | NDJSON → `app_logs` |
| traces | Sampled requests (all slow and error requests are kept): api root → db child → enqueue → worker | OTLP JSON → `otel_traces` |

**Scenarios (start offset relative to `end`):**
- `deploy_spike`: one service's 5xx rate goes to N% on some endpoints for M minutes after a
  version bump.
- `slow_endpoint`: p95/p99 elevated on one endpoint (a slow DB child span) for a set duration.
- `account_takeover_exfil`, the one attack story, in order:
  1. A credential-stuffing burst from one attacker IP (many usernames, ~all failures, edge 401s).
  2. One success for an admin at one tenant, from that IP (new for the user).
  3. A pii/bank request burst.
  4. A bulk `payroll_report_export` job sharing the request's trace_id.
  **Decoys:** a high-volume crawler (all 200s, no auth) and a corporate NAT (moderate failures,
  high success ratio).

**Ground truth:** every run writes `ground_truth.json` (attacker IP, compromised user/tenant,
decoys, phase timestamps, spike/slow windows, expected detections). `verify.py` asserts against
it, which makes loggen the live-ingest regression harness too.

**Loading:** files are replayed through the skills' own Vector configs, and through otelcol for
traces.

### J.3 Security (`clickstack-security` skill)

- **`logs.detections`:** `ReplacingMergeTree` keyed by `(rule_id, entity, window_start)`.
  Columns: the §2 core columns, `rule_id`, `entity_type`, `entity`, `tenant`, `window_start`,
  `event_count`, `sources`, `evidence` (JSON).
- **Rule execution:** each rule is `REFRESH EVERY 5 MINUTE APPEND TO logs.detections` over a
  lookback window.
- **Alerts:** one inline HyperDX alert per rule on the `detections` source.

| Rule | Logic |
|---|---|
| `credential_stuffing` | Per source IP, 10-min window: failed auths ≥ 20 AND distinct usernames ≥ 10 AND fail ratio ≥ 0.9, over `auth_events` + edge 401s on login paths. The distinct-user and fail-ratio terms reject both decoys; the same shape covers SSH brute force. |
| `sensitive_action_after_new_ip_login` | Successful login from an IP not seen for that user in the prior N days (24h in a demo), followed within 60 min by an export-category action by the same user and tenant. A sequence join across `auth_events` and `app_logs`. Action patterns are a rule parameter. |

| `sensitive_access_anomaly` *(built, not demoed)* | Per (tenant, user): requests to `sensitive_endpoints` categories in the last 15 min ≥ max(3 × the user's p99 per 15 min over prior history, floor 50); cold-start users fall back to the tenant/role baseline. No-SQL variant: a HyperDX anomaly alert (I7) on the same metric. |

A plain MV only sees the inserted block, so windowed and sequence rules need refreshable MVs.

**IOC hunt and timeline:**
- A per-table entity mapping generates `logs.entity_events`, a UNION ALL view with
  `(Timestamp, source, ip, user, tenant, request_id, trace_id, Body)`.
- `ioc_hunt.sql`: `ioc_index` summary (per-source first/last seen and counts, any range), then
  a raw drill-down.
- `entity_timeline.sql`: the ordered kill chain for any entity.
- **Entity Investigator app** *(built, not demoed; folds I9)*: a ClickStack App that wraps
  hunt → timeline → detections → trace pivot for any entity.

### J.4 Observability

- **Service Overview dashboard** (json-generic template, offered when the wizard detects
  status/duration/endpoint fields):
  - req/s, error rate, p50/p95/p99 by endpoint, top tenants;
  - a **slowest requests** table whose trace_id opens the trace;
  - job tiles (queue wait p95, failures) when job fields exist.
- **Error-rate alert:** inline, validated against `deploy_spike`.
- **Log ↔ trace pivot:** the `app_logs` source's `traceSourceId` = the `otel_traces` source,
  and the traces source's `logSourceId` = `app_logs`.
- **Agentic debugging:** "why did 5xx spike?" answered cold via the MCPs (pattern discovery,
  deltas, trace drill-down), checked against ground truth.

### J.5 Scale, cost and cardinality

- **`logs.app_logs_scale`:** ~1B rows generated server-side with `app_logs` shape and
  realistic distributions (Zipfian tenants/endpoints, unique request_id/trace_id per row,
  ~1M users).
- **Compression:** per-table compressed vs uncompressed bytes, ratio, bytes/row, and per-column
  ratios for the high-cardinality ID columns, from `system.parts` / `system.columns`.
- **Cardinality queries,** timed: `uniqExact` over request_id/user_id/tenant_id, p95 by
  tenant × endpoint, top-N users over 24h, and a point lookup by request_id. Shows that
  high-cardinality fields cost nothing extra to keep or query; contrast with per-facet indexing
  pricing.
- **Scale note:** extrapolates a stated uncompressed daily volume (e.g. 200 TB/day) to on-disk
  size at 30/90/365-day retention, and states that synthetic data compresses differently from
  real data.
- The scale table (250M rows after a 150M demo append, TTL raised to 90 days) is kept for
  the demo and dropped after it.

### J.6 Demo consumer (`demo/`)

Rescoped on 2026-12-16 for a Friday 2026-12-18 call. The call is 60 min, of which 30 min is
content, for a logging audience with security people present.
- **Contents:** `DEMO_RUNBOOK.md` (agenda, T-minus pre-demo timeline, reset) and three
  storyline files. No code beyond the combined loggen config.
- **Agenda** (updated 2026-12-17 to add the attack story):

  | Minutes | Segment |
  |---|---|
  | 3 | Context, including a Service Overview tour (the json-generic ingest was run beforehand, as show and tell) |
  | 12 | Incident investigation (J9 path, live on `demo_incident` data) |
  | 8 | Attack story: one detection (credential_stuffing), the IOC hunt, the attack timeline, trace pivot |
  | 5 | Scale and cost (live on the 250M-row `logs.app_logs_scale`, plus SCALE_NOTE sizing) |
  | 2 | Buffer |

- **One dataset:** `demo_incident.yaml` holds the deploy spike (still running during the demo)
  and the account takeover (finished before it). The credential_stuffing alert fires before
  the call; the demo shows its history entry. The second detection
  (`sensitive_action_after_new_ip_login`) stays in the skill but is paused for the demo
  (`SYSTEM STOP VIEW`), so only one rule and one alert are in play.
- **Each step** lists the verbatim prompt, the expected MCP tool path and answer, talking points
  and a fallback.
- **Deferred:** live onboarding and a full 60-min session.

### J.7 Out of scope

- Metrics migration.
- RunReveal integration (the runbook leaves a slot).
- A second attack story.
- A syslog stream in the generator (the SSH skill covers it).
- Byte-level parity with real Datadog/Cloudflare/Okta formats.
- auditd (G1).

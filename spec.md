# ClickStack Log Skills — Specification

## Project Overview

Build a library of **real Claude Code skills** (each a directory under `.claude/skills/` with a `SKILL.md` carrying YAML frontmatter) that automate end-to-end log ingestion into ClickStack Cloud. Each skill covers a specific log type (Nginx, Apache, syslog, PostgreSQL, etc.) and produces: table schemas, materialized views, ingestion tool configs, HyperDX dashboards, and alerts — all executable via MCP.

> **MCP correction (2026-06-22):** The ClickStack MCP server exposes `clickstack_*` tools (not `hyperdx_*` as earlier drafts assumed), and **alerts are first-class** (`clickstack_save_alert`), not dashboard-attached-only. Tool names and the alert model throughout this document reflect the live MCP surface documented at https://github.com/hyperdxio/hyperdx/blob/main/MCP.md.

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
│                      Claude Code + Skills                    │
│                                                              │
│  ┌──────────────┐    ┌─────────────────────┐                │
│  │ mcp-clickhouse│    │ ClickStack MCP      │                │
│  │              │    │ (clickstack_*)      │                │
│  │ • run_query  │    │ • clickstack_       │                │
│  │ • list_dbs   │    │   timeseries        │                │
│  │ • list_tables│    │ • clickstack_       │                │
│  └──────┬───────┘    │   save_dashboard    │                │
│         │            │ • clickstack_       │                │
│         │            │   save_alert        │                │
│         │            │ • clickstack_       │                │
│         │            │   list_sources      │                │
│         │            │ • clickstack_sql    │                │
│         │            │ • clickstack_       │                │
│         │            │   query_tile        │                │
│         │            └────────┬────────────┘                │
└─────────┼─────────────────────┼──────────────────────────────┘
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
│          Ingestion Layer                   │
│                                            │
│  ┌────────┐  ┌───────────┐  ┌──────────┐ │
│  │ Vector │  │ Fluent Bit│  │ Fluentd  │ │
│  └────────┘  └───────────┘  └──────────┘ │
│          (user-deployed)                   │
└────────────────────────────────────────────┘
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
CLICKHOUSE_USER=default
CLICKHOUSE_PASSWORD=<password>
CLICKHOUSE_SECURE=true
CLICKHOUSE_VERIFY=true
CLICKHOUSE_ALLOW_WRITE_ACCESS=true
CLICKHOUSE_CONNECT_TIMEOUT=30
CLICKHOUSE_SEND_RECEIVE_TIMEOUT=120
```

### ClickStack MCP

**Confirmed live setup (Phase B, 2026-07-07):** the **managed** ClickStack MCP —
ClickHouse Cloud's own hosted proxy, not a self-hosted HyperDX instance.

**Endpoint:** `https://mcp.clickhouse.cloud/clickstack`
**Transport:** HTTP
**Auth:** OAuth 2.0 (completed via `/mcp` in Claude Code), identified by a
`x-service-id` header pointing at the ClickHouse Cloud service — no Personal
API Key needed for the MCP connection itself.
**Reference:** https://clickhouse.com/blog/announcing-managed-clickstack-mcp-server

> Superseded: earlier drafts assumed a self-hosted HyperDX MCP at
> `<CLICKSTACK_URL>/api/mcp` with Bearer-token auth (per
> https://github.com/hyperdxio/hyperdx/blob/main/MCP.md). That path may still
> work for self-hosted ClickStack, but this project's live environment uses
> the managed proxy above — see `.claude/skills/clickstack-setup/SKILL.md`
> Step 2b for the exact `claude mcp add` command.
>
> All tools are prefixed `clickstack_`. Parameter JSON shapes are now
> documented from live verification in `setup/mcp_tool_schemas.md` (Task B2).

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
the current, correct managed-MCP command (OAuth + `x-service-id`, not a Bearer token — the
block previously shown here was the superseded self-hosted command noted above and has been
removed to avoid contradicting it).

### ClickStack REST API — two different specs, don't confuse them

**Investigated 2026-07-08** (see `prompt_plan.md` for the full story) — this project uses
**managed ClickStack** (via the `clickstack` MCP at `mcp.clickhouse.cloud/clickstack`),
which is a different deployment from **self-hosted HyperDX**, and the two have different
REST API surfaces documented under similarly-named pages. Do not mix them up:

- **https://clickhouse.com/docs/clickstack/api-reference** documents **self-hosted HyperDX's**
  own open-source API (its "Download OpenAPI spec" link points to
  `raw.githubusercontent.com/hyperdxio/hyperdx/.../openapi.json`, and its base server URL is
  literally a placeholder, "Your HyperDX instance"). This spec shows full CRUD
  (`GET`/`POST`/`PUT`/`DELETE`) on **sources**, but only `GET` on **webhooks** — no create
  endpoint for webhooks exists even here. **This spec does not apply to us** — we don't run
  self-hosted HyperDX — but it's useful as a reference for what the product is capable of.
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

**Sources: likely a bug/rollout gap, not by design.** `POST /api/v2/sources` doesn't work
against managed ClickStack today, but self-hosted HyperDX proves the capability exists in
the product, and managed ClickStack's own docs page documents a `createSource` operation —
it just doesn't work when called. Revisit periodically; don't assume this is permanent.

**Webhooks: a genuine unbuilt feature, not a managed-only bug.** Even the self-hosted spec
(full CRUD on sources) has no create/update/delete endpoint for webhooks at all. This one
isn't "broken for managed" — it looks like it doesn't exist anywhere yet.

**Impact:** without automated source registration, every `clickstack-*` skill run ends with
a manual, easy-to-forget UI step before HyperDX Search actually shows anything — this
undercuts the "point at your logs and it works" goal these skills are meant to deliver.
Treat it as a real gap when reporting skill status, not a minor rough edge.

Dashboards and alerts do have a working REST API here (mirroring what
`clickstack_save_dashboard`/`clickstack_save_alert` already do via MCP) — not needed for
this project since the MCP tools already cover it, but noted for completeness. See
`setup/data_source_registration.md` for the full investigation
trail and `.claude/skills/clickstack-setup/README.md` for the corrected setup guidance.

## Schema Design Principles

### 1. Always store the original log line, always full-text searchable

**Non-negotiable for every skill:** every schema has a `Body` column (`String CODEC(ZSTD(1))`)
containing the raw, unparsed log line, verbatim, before any parsing. It is never dropped, never
truncated, and never replaced by a parsed/normalized field — even log types that also carry a
separate parsed `message` column (e.g. syslog) keep `Body` as the full original line. This column
always gets a full-text search index matching the ClickStack `otel_logs` convention:
```sql
INDEX idx_lower_body lower(Body) TYPE text(tokenizer = 'splitByNonAlpha')
```
This is a hard requirement, not a default that individual skills can opt out of.

### 2. Two ingestion paths per log type

**Path A — OTel-native:** Logs flow through OTel Collector → standard `otel_logs` table. Raw line in `Body`, parsed fields in `LogAttributes` map. Optionally, materialized columns extract high-value fields from maps for faster queries.

**Path B — Custom direct-to-ClickHouse:** Logs flow through Vector/Fluent Bit/Fluentd → dedicated table (e.g., `logs.nginx_access`). Raw line in `Body`, parsed fields as dedicated typed columns. Better query performance and compression, but no automatic OTel trace correlation.

### 3. Schema conventions (aligned with ClickStack `otel_logs`)

| Column | Type | Purpose |
|--------|------|---------|
| `Timestamp` | `DateTime64(9) CODEC(Delta(8), ZSTD(1))` | Event time. Primary sort dimension. |
| `ServiceName` | `LowCardinality(String) CODEC(ZSTD(1))` | Service identifier. Used by HyperDX for grouping. |
| `SeverityText` | `LowCardinality(String) CODEC(ZSTD(1))` | Log level (INFO, WARN, ERROR). Mapped from log-type-specific signals. |
| `Body` | `String CODEC(ZSTD(1))` | Raw original log line. Full-text indexed. |
| `LogAttributes` | `Map(LowCardinality(String), String) CODEC(ZSTD(1))` | Overflow/dynamic attributes (optional in Path B). |
| `<parsed_fields>` | Native types (`UInt16`, `IPv4`, `Float32`, etc.) | Log-type-specific parsed fields as dedicated columns (Path B). |

**Table settings** — verified verbatim against ClickStack's own `otel_logs` `CREATE TABLE`
(https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas, fetched
2026-07-08):
- `ENGINE = MergeTree`
- `PARTITION BY toDate(Timestamp)`
- `ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, <log-type-specific-key>, Timestamp)` —
  the `<log-type-specific-key>` (e.g. `status`, `hostname`) is an intentional, documented extension
  beyond `otel_logs`' own `ORDER BY` (which has no such key, being a generic cross-log-type table);
  see `common/COMMON.md` §3 for the rationale.
- `TTL toDateTime(Timestamp) + INTERVAL 30 DAY` (configurable)
- `SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, enable_block_number_column = 1, enable_block_offset_column = 1`
  — the last two are required for HyperDX's live-tail cursor to paginate stably across merges; every
  Path B table must set them, not just `otel_logs`.

### 4. Materialized views

**Metadata rollups (for HyperDX autocomplete):**
- `{table}_kv_rollup_15m` — key/value frequencies in 15-minute buckets
- `{table}_key_rollup_15m` — aggregated key-level counts

Project convention, not mandated by ClickStack docs — `SummingMergeTree(count)` is fine here.

**Analytical rollups (per log type)** — error rate per minute, request rate by status code per
minute (HTTP logs), latency percentiles per endpoint (HTTP logs), top-N aggregations. These
follow ClickStack's own MV **registration convention** (Beta feature, verified verbatim against
https://clickhouse.com/blog/whats-new-in-clickstack-december-2025: register a materialized view
against a HyperDX source and it auto-detects + query-accelerates through it):
- Bucket column always named `Timestamp` (not `time_bucket`).
- Plain row counts: column named exactly `count`, type `SimpleAggregateFunction(sum, UInt64)`.
- Aggregates over another column: `<fn>__<column>` (e.g. `quantile_0_95__request_time`), type
  `AggregateFunction(<fn>, <type>)`, populated with the `-State` combinator.
- `ENGINE = AggregatingMergeTree`; reads re-apply the aggregate (`sum()`, `quantileMerge()`)
  instead of relying on `FINAL`.
- Full rules and the two-counts-in-one-row exception (e.g. total + errors) in `common/COMMON.md` §9.
- Registration itself is a HyperDX UI step — no MCP/REST tool exists for it (Known Gaps §1/§8).

### 5. Indexes

Verified against ClickStack's own `otel_logs` schema (same source as §3):
- Full-text on `Body`: `TYPE text(tokenizer = 'splitByNonAlpha')` — required on every table.
- `mapKeys(LogAttributes)` and a `LogAttributeItems` (key=value) array, both
  `TYPE text(tokenizer = 'array')` — required on every table; `LogAttributeItems` is a
  zero-storage `ALIAS` column added alongside `LogAttributes`.
- `TraceId`, `TYPE text(tokenizer = 'array')` — on tables that carry a `TraceId` column (optional
  per log type; no cost when empty).
- Bloom filters on high-cardinality point-lookup columns: `TYPE bloom_filter(0.01) GRANULARITY 1`
- Set indexes on low-cardinality columns: `TYPE set(0)`
- MinMax on numeric range columns (duration, latency): `TYPE minmax GRANULARITY 1`

### 6. Common schema across log types — name for sharing, not per-skill isolation

Every new field name — in a Path B typed column, a Path A materialized column, or a
rollup MV metric — must be chosen as if another log-type skill might need the exact
same concept, because several already do (`http_user_agent`, `request_uri`,
`status`, `SeverityText` all repeat across nginx/apache today, and syslog's
`hostname`/`appname` will repeat once a second syslog-shaped source exists). Two
concrete rules, not just a vibe:

- **Never prefix a field with the skill/log-type name** (`nginx_status`,
  `apache_status`) when the field represents a standard concept another log type
  also has. Use the shared name instead (`status`), scoped implicitly by which table
  or `ServiceName` the row belongs to.
- **On Path A specifically, use the OTel semantic convention name verbatim** as the
  materialized column name (`http_status_code`, not `nginx_status`) — see
  `common/COMMON.md` §13. This is what makes materialized columns on the shared
  `otel_logs` table actually shared: one column serves every log type that populates
  that OTel key, instead of each skill quietly re-deriving its own copy. This was
  violated in the first draft of `clickstack-nginx/schema/otel_materialized_cols.sql`
  (used `nginx_status` etc.) and fixed 2026-07-08 — see
  `otel-native-migration-feasibility.md` for the full analysis of Path A adoption.

This doesn't mean Path B tables should be merged or that every skill must ship
Path A support — it means that when two skills *do* independently need the same
concept, they should already agree on what to call it, so a future common-schema
effort (Path A adoption, or anything else) isn't blocked re-litigating names.

## Ingestion Tool Matrix

| Tool | ClickHouse Cloud delivery | Parsing | Strength |
|------|--------------------------|---------|----------|
| **Vector** | Native ClickHouse sink (HTTPS, `json_each_row`). Disk buffering. | VRL: `parse_nginx_log`, `parse_apache_log`, `parse_syslog`, regex, grok | Primary recommended. Best parsing + native sink. |
| **Fluent Bit** | HTTP output plugin (`JSONEachRow` in URI). No native CH sink. | Built-in parsers (regex, json), Lua filters | Lightweight. Best for K8s DaemonSets. |
| **Fluentd** | `fluent-plugin-clickhouse` (community) or HTTP output | Ruby plugins, regex, built-in parsers | Legacy environments. Largest plugin ecosystem. |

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
    │   │   ├── custom_table.sql
    │   │   ├── otel_materialized_cols.sql
    │   │   └── rollup_mvs.sql
    │   ├── ingestion/
    │   │   ├── vector.yaml
    │   │   ├── fluent-bit.conf
    │   │   ├── parsers.conf
    │   │   ├── fluentd.conf
    │   │   └── otel-collector.yaml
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
| Top Attacking IPs | table | top 20 `remote_addr`-equivalent IPs extracted from Body, by failed-login count |
| Auth Success vs Failure | timeseries | stacked: `Accepted` vs `Failed password` + `Invalid user` patterns |
| New / Unknown Users | table | distinct usernames from `Invalid user` lines |
| Auth by User | table | successful logins grouped by username, last 24h |

**Alert added to syslog skill:**
- Brute-force spike: failed SSH auth count > 50 in any 5-minute window (via `clickstack_save_alert`)

**Parsing approach:** Vector `parse_syslog!` extracts the full message into `Body`; SSH-specific fields (attacker IP, username, auth result) are extracted at query time via `extract` / `regexpExtract` in ClickHouse SQL. No extra schema columns needed — `Body` full-text index covers keyword search (`Invalid user`, `Accepted publickey`, etc.).

**Test data:** `sample_logs/SSH.log` — real SSH brute-force attempt data, BSD syslog format.

## Known Gaps and Constraints

1. **Data source registration:** The MCP exposes `clickstack_list_sources` / `clickstack_describe_source` (read-only) but no `clickstack_create_source`. **Status as of 2026-07-08 (see `setup/data_source_registration.md` for the full investigation): the documented `POST /api/v2/sources` endpoint does not work against this managed ClickStack service — every attempt 404s**, and the real ClickHouse Cloud OpenAPI spec (downloaded and parsed directly) currently shows the managed-service equivalent as `GET`-only. This is being treated as a **likely bug or rollout gap, not a confirmed permanent limitation** — `https://clickhouse.com/docs/clickstack/api-reference` is ClickHouse's own official documentation and reads as though it should apply here. **Current workaround: manual registration via the HyperDX UI** (Team Settings → Sources → Add Source). Revisit the REST API path later rather than re-attempting the full investigation from scratch — see the data source registration doc for where to pick it back up. Skills should detect current state via `clickstack_list_sources` and default to manual instructions today.

2. **Managed ClickStack MCP:** Now available. Endpoint: `https://mcp.clickhouse.cloud/clickstack`. Auth: OAuth 2.0 with `x-service-id` header. Connect via `claude mcp add clickstack --transport http https://mcp.clickhouse.cloud/clickstack --header "x-service-id: <ID>"` then complete OAuth via `/mcp` in Claude Code. See https://clickhouse.com/blog/announcing-managed-clickstack-mcp-server. Skills still degrade gracefully if not connected.

3. **`clickstack_save_dashboard` / `clickstack_save_alert` schemas:** The exact parameter JSON (tile chart type, query format, alert threshold/trigger shape) is **not** published in MCP.md and must be discovered by calling the tools against a live instance. This is Task B2. Until then, `mcp/dashboard.json` and `mcp/alerts.json` are **drafts** authored against the documented tool surface and flagged for live validation.

4. **Alerts are first-class (corrected):** Earlier drafts assumed alerts could only be attached to dashboard tiles. The live MCP exposes standalone `clickstack_save_alert` / `clickstack_get_alert` plus `clickstack_get_webhook` for notification routing. Skills create alerts via `clickstack_save_alert` — referencing a tile or saved search — independently of dashboard creation.

5. **Ingestion tool deployment is manual:** The skill generates configs but cannot deploy Vector/Fluent Bit/Fluentd. The user places configs and starts the tool themselves.

6. **MCP not yet connected:** As of this writing neither MCP is connected to the working session and `uv`/`uvx` is not installed. Static authoring (Phase A) proceeds without them; live execution (Phases B–C) requires connecting both servers first.

7. **`auditd` — out of scope for initial release:** `auditd` emits kernel-level structured `key=value` records (`syscall`, `auid`, `comm`, `exe`) that require a dedicated parser (e.g., `go-audit`, `laurel`) before ingestion. Its primary value is event correlation across record types (login → file access → privilege escalation), which is SIEM territory rather than general observability. Planned as Phase 6 / Task E1 when the security use case is explicitly targeted. SSH auth monitoring (Phase 2, via syslog) covers the most common operational security need without entering SIEM scope.

8. **No webhook-creation API (product gap, not a skill limitation):** Confirmed on both surfaces — the MCP exposes `clickstack_get_webhook` (list only) and the REST API (https://clickhouse.com/docs/clickstack/api-reference) exposes only `GET /api/v2/webhooks`. Neither has a create/update/delete endpoint for webhook destinations, even though `POST /api/v2/alerts` exists for alerts themselves. A webhook destination must be created manually in the HyperDX UI (Team Settings → Webhooks) before any alert can be created via `clickstack_save_alert` or the REST API, since `channel.webhookId` is required. Skills should detect an empty `clickstack_get_webhook` result and prompt the user to create one in the UI rather than failing silently. Worth filing as a gap against https://github.com/hyperdxio/hyperdx.

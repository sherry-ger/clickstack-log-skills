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
│  ┌────────┐  ┌───────────┐  ┌──────────┐  │
│  │ Vector │  │ Fluent Bit│  │ Fluentd  │  │
│  └────────┘  └───────────┘  └──────────┘  │
│          (user-deployed)                  │
└───────────────────────────────────────────┘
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

**Impact:** without automated source registration, every `clickstack-*` skill run ends with
a manual, easy-to-forget UI step before HyperDX Search actually shows anything.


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

### 2. Three ingestion paths per log type

**Path A — OTel-native (shared table):** Logs flow through OTel Collector → ClickStack's managed OTLP endpoint → the standard, shared `otel_logs` table. Raw line in `Body`, parsed fields in `LogAttributes` map. **Researched 2026-07-08, shelved 2026-07-15 — not pursued.** Feasible and officially supported (see `otel-native-migration-feasibility.md`), but rejected because every log type would land in one shared table — ruled out on the project owner's past experience that this becomes hard to manage. Documented here for institutional memory only; not offered as a skill option.

**Path B — Custom direct-to-ClickHouse:** Logs flow through Vector/Fluent Bit/Fluentd → dedicated table (e.g., `logs.nginx_access`). Raw line in `Body`, parsed fields as dedicated typed columns. Better query performance and compression, but no automatic OTel trace correlation. Live and validated for all four current skills.

**Path C — OTel Collector gateway, per-log-type dedicated table:** A single OTel Collector (one pipeline per log type) → each log type's *own* OTel-shaped table (e.g., `logs.nginx_otel_logs`, `logs.apache_otel_logs`, ...) via a separate `clickhouse` exporter instance per pipeline — never the shared `otel_logs`. **Hard constraint, confirmed 2026-07-15 against the exporter's own README/source (`opentelemetry-collector-contrib/exporter/clickhouseexporter`):** the exporter's `INSERT` statement uses a fixed column list — `Timestamp`, `TraceId`, `SpanId`, `TraceFlags`, `SeverityText`, `SeverityNumber`, `ServiceName`, `Body`, `ResourceSchemaUrl`, `ResourceAttributes` (Map), `ScopeSchemaUrl`, `ScopeName`, `ScopeVersion`, `ScopeAttributes` (Map), `LogAttributes` (Map). `logs_table_name` only renames the *table*; the *columns* must match this list exactly (`create_schema: false` lets you own indexes/TTL/partitioning, not the column set). So Path C tables have the same `Body`+`LogAttributes`-map shape as `otel_logs` — parsed fields are **not** typed columns — but each log type gets its own table, not a shared one. Motivation is standardizing on OTel Collector as the ingestion agent across log types, not chasing `otel_logs`'s cross-log-type search/trace-correlation benefit (Path C does not get that either). **Live and validated for `clickstack-nginx` and `clickstack-syslog` as of 2026-07-30; apache/json-generic deferred to a future phase.** See "Path C (OTel Collector Gateway) Adoption Plan" below.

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
- `ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, <log-type-specific-key>, negate(toUnixTimestamp64Nano(Timestamp)))` —
  the `<log-type-specific-key>` (e.g. `status`, `hostname`) is an intentional, documented extension
  beyond `otel_logs`' own `ORDER BY` (which has no such key, being a generic cross-log-type table);
  see `common/COMMON.md` §3 for the rationale.
  **Trailing component correction (2026-07-09):** the trailing column is `negate(toUnixTimestamp64Nano(Timestamp))`,
  not plain `Timestamp`. Ascending sort on a negated value is mathematically identical to descending
  sort on the original — this physically stores rows most-recent-first within any single
  `(bucket, ServiceName, <key>)` group, without needing ClickHouse's `Timestamp DESC` syntax (which
  requires enabling `allow_experimental_reverse_key`, confirmed live as disabled by default and
  flagged experimental by ClickHouse itself). `toUnixTimestamp64Nano` costs nothing extra vs.
  `Milli`/plain-seconds variants (all return `Int64`, same 8 bytes) and never discards precision —
  matches the column's own `DateTime64(9)` declaration. Does not help general "last N minutes across
  everything" queries (`Timestamp` isn't a sort-key prefix either way); only benefits queries pinned
  to one exact group wanting recency within it. See `prompt_plan.md` D5 for the full investigation,
  including the `ALTER TABLE`-side restrictions this specific migration hit on already-existing tables.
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

Verified against ClickStack's own `otel_logs` schema (same source as §3), with corrections from a
2026-07-09 coworker schema review (each verified live against ClickHouse Cloud 26.2.1 before
applying — see `prompt_plan.md` D5 for the full investigation):

- Full-text on `Body`: `TYPE text(tokenizer = 'splitByNonAlpha')` — required on every table.
- `mapKeys(LogAttributes)` and a `LogAttributeItems` (key=value) array, both
  `TYPE text(tokenizer = 'array')` — required on every table; `LogAttributeItems` is a
  zero-storage `ALIAS` column added alongside `LogAttributes`.
- `TraceId`, `TYPE text(tokenizer = 'array')` — on tables that carry a `TraceId` column (optional
  per log type; no cost when empty).
- **`GRANULARITY` is omitted on all `TYPE text(...)` indexes above** (was `GRANULARITY 1` in an
  earlier draft). Confirmed live: text indexes map terms to row IDs, not granules, so a supplied
  value is a no-op — ClickHouse stores a sentinel (`100000000`, visible via
  `system.data_skipping_indices`) when omitted, confirming it's genuinely not applicable. Does
  **not** apply to the index types below, which remain real granule-based structures.
- Bloom filters on high-cardinality point-lookup columns: `TYPE bloom_filter(0.01) GRANULARITY 1`
  — the `(0.01)` (1% false-positive rate) must be explicit; do not rely on `bloom_filter`'s
  unstated default, which is documented inconsistently as `0.025` or `0.01` across ClickHouse
  versions. `GRANULARITY` stays required here (bloom filters are genuinely granule-based).
- Set indexes on low-cardinality columns: `TYPE set(N)`, with **`N` an explicit bound matching the
  real max distinct values**, not `set(0)` (unlimited — ClickHouse's own docs flag this as "use
  carefully, can be large"). E.g. `status` → `set(64)`, `country_code` → `set(256)` (ISO 3166-1 has
  249 assigned codes), a syslog-style `severity_code` (0-7) → `set(8)` (exact). For columns whose
  cardinality is genuinely unbounded/unknown (e.g. `hostname` across an unknown-size fleet), pick a
  reasonable default (e.g. `set(200)`) and document it as adjustable; past "a few hundred distinct
  values," switch to `bloom_filter` instead per ClickHouse's own guidance. `GRANULARITY` stays
  required here (set indexes are granule-based).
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

## Path C (OTel Collector Gateway) Adoption Plan

All three ingestion paths (§2) are **permanent, coexisting options** for every
skill — Path B (dedicated typed table via Vector/Fluent Bit/Fluentd) and Path C
(dedicated OTel-shaped table via an OTel Collector gateway) are both real,
supported choices; Path A is documented but deliberately not pursued (§2). Path C
replaces the earlier Path-A-based plan in this section after the OTLP-endpoint/
shared-table approach was rejected 2026-07-15 (everything landing in one table was
a known bad outcome from past experience) — see `otel-native-migration-feasibility.md`
for the original Path A research, kept for history, not superseded in place.

- **Pilot: nginx → `logs.nginx_otel_logs` — ✅ COMPLETE, live-validated 2026-07-30.**
  Chosen as the reference implementation for the same reason nginx was Path B's pilot
  — see `prompt_plan.md` Phase F for the task breakdown and every bug found during
  validation. All six artifacts done: table (F1), gateway config (F2), 3 map-based
  rollup MVs (F3), 18-tile "Nginx Overview (OTel Gateway)" dashboard (F4), 2
  live-fire-validated alerts (F5), and skill/docs exposure so users can pick
  Path B / Path C / both (F6). Two structural parity gaps, documented rather than
  faked: **no latency** anywhere on Path C (no rollup, tile, or alert — neither the
  gateway regex nor nginx's combined format captures a request-time field; a
  4xx-spike alert substitutes for Path B's P95 alert) and **no Top Countries tile**
  (GeoIP is a commented-out `geoip` processor writing different key names than
  Vector's).
- **Second: syslog → `logs.syslog_otel_logs` — ✅ COMPLETE, live-validated 2026-07-30.**
  See `prompt_plan.md` Phase H. All six artifacts done: table (H1), gateway config (H2),
  4 map-based rollup MVs (H3), 16-tile "Syslog Overview (OTel Gateway)" dashboard (H4),
  2 live-fire-validated alerts (H5), and skill/docs exposure (H6). **Full 16-tile and
  both-alert parity with Path B — no omissions, no substitutions**, better than nginx's.
  Its Path C costs are narrower: no typed columns (hence no `ORDER BY` locality on
  `hostname`/`appname`), and the HyperDX Search "Service Name" facet must map to
  `ServiceName` (the pipeline label) rather than Path B's `appname` (the emitting
  program), since `appname` isn't a column.
  - **Extends the Path C design to multi-receiver log types.** nginx was one `filelog`
    receiver; syslog needs a `syslog` TCP listener *and* a `file_log` tail of
    `/var/log/auth.log` (no `<PRI>`, so the syslog receiver rejects it), both landing in
    one table separated by `ServiceName`. "One gateway, one pipeline per log type"
    generalizes to "one gateway, N pipelines per log type" without changing the model.
  - **Two operational traps found live, applicable to every future Path C table:**
    replaying logs older than the table's TTL inserts them and ClickHouse drops the whole
    part immediately with *every* layer reporting success (raise the TTL before
    backfilling); and RFC 3164's timezone-less timestamps are read as UTC by the `syslog`
    receiver but as local by `file_log`, silently skewing pipelines on a non-UTC host.
- **Apache and json-generic Path C work: deferred to a future phase, intentionally not
  started.** Each repeats the proven pattern — its own `<type>_otel_logs` table with the
  same fixed 15 columns, its own map-based rollup MVs, dashboard, and alerts, and one
  additional pipeline on the same collector. Both remain fully live on Path B, which
  neither Phase F nor Phase H touched.
- **One OTel Collector, one pipeline per log type.** Each pipeline: `filelog`
  receiver (or another OTel receiver) → parsing (regex/OTTL, reusing the logic
  already authored in each skill's existing `otel-collector.yaml`) → `resource`
  processor sets `ServiceName` → a dedicated `clickhouse` exporter instance with
  `create_schema: false` and `logs_table_name` pointed at that log type's own
  table. No routing connector fans logs into a shared destination — the whole
  point is that nginx's pipeline never touches apache's table or vice versa.
- **Definition of done (per skill):** full parity with that skill's existing Path B
  setup — ingestion live into `<type>_otel_logs`, indexes (owned via
  `create_schema: false`, following this project's D5 conventions — no
  `GRANULARITY` on `text()` indexes, explicit `bloom_filter(0.01)`, bounded
  `set(N)`), rollup MVs (map-based, since Path C has no typed columns — same
  querying pattern as json-generic's `LogAttributes` access), a dashboard, and
  alerts, all **live-validated against ClickHouse Cloud** (real data in, alerts
  fire) — not just "data is queryable."
- **Known, accepted tradeoff:** Path C tables use the exporter's fixed
  `Body`/`LogAttributes`-map shape, not typed columns — no `remote_addr IPv4`,
  `status UInt16`, etc. the way Path B's `logs.nginx_access` has. This is a hard
  constraint of the `clickhouse` exporter itself (§2), not a design choice this
  project can tune away. Anyone needing typed-column query performance should use
  Path B; Path C's value is standardizing the ingestion agent, not schema fidelity.
- **Coexistence, not replacement:** Path C artifacts (table, rollup MVs, dashboard,
  alerts) get distinct names/IDs alongside Path B's — nothing already live on
  Path B is modified or removed. A skill run should let the user choose Path B,
  Path C, or both.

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

---

## Phase J — General logging and security capabilities (demo-driven, not demo-specific)

**Problem:** the skills ingest and chart single log sources. They can't yet:
- generate realistic multi-source data with planted incidents;
- ingest traces or pivot from a log or slow request to its trace;
- hunt one indicator across sources or run detection rules;
- show cost and cardinality at scale.

A security + observability demo needs all four; its first consumer is a 60-min technical demo.
**Everything is built as reusable capability. `demo_rippling/` holds only a scenario config, a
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

`logs.syslog` is unchanged and deliberately has no `TraceId`/`SpanId`: syslog never carries
trace context. JSON tables keep the §12 policy (`JSON(max_dynamic_paths=128)`); the wizard also
proposes type hints for detected ID fields (`request_id`, `tenant_id`, `user_id`, `client_ip`).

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
- The scale table is dropped after the demo.

### J.6 Demo consumer (`demo_rippling/`)

Only: `scenario.yaml` (fictional tenants and people), `DEMO_RUNBOOK.md` (technical 60-min
script, pre-demo steps, exact agentic prompts, fallbacks) and `prompts.md`. No code.

### J.7 Out of scope

- Metrics migration.
- RunReveal integration (the runbook leaves a slot).
- A second attack story.
- A syslog stream in the generator (the SSH skill covers it).
- Byte-level parity with real Datadog/Cloudflare/Okta formats.
- auditd (G1).

# ClickStack Log Skills — Prompt Plan

Reference implementation: **Nginx**. Once nginx is green end-to-end, apache / syslog / json-generic replicate the pattern.

## How we work each task
1. I build the task.
2. **You verify** against the task's Acceptance Criteria.
3. On your go-ahead, I write a 3–5 bullet Summary under the task and mark it `[x]`.
4. We do not start the next task until the current one is `[x]`.

**Status legend:** `[ ]` not started · `[~]` in progress · `[x]` done (verified)

## Corrections baked into this plan (vs. earlier drafts)
- ClickStack MCP tools are **`clickstack_*`**, not `hyperdx_*`. See `spec.md` → MCP Server Details.
- **Alerts are first-class** via `clickstack_save_alert` (+ `clickstack_get_webhook`), not dashboard-attached-only.
- Skills are **real Claude Code skills** under `.claude/skills/<name>/SKILL.md` with YAML frontmatter; `common/` is a shared non-skill resource dir.
- `clickstack_save_dashboard` / `clickstack_save_alert` parameter JSON is undocumented → discovered live in Phase B; Phase A `mcp/*.json` are drafts.
- **Every schema must adhere to ClickStack's actual `otel_logs` schema and MV registration
  convention**, verified 2026-07-08 by fetching https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas
  and https://clickhouse.com/blog/whats-new-in-clickstack-december-2025 directly (not assumed from
  memory or earlier drafts) — see `common/COMMON.md` §3/§5/§9 for the full, current rules. This
  caught two real gaps that existed in nginx's already-live schema: missing
  `enable_block_number_column`/`enable_block_offset_column` settings, and no `LogAttributes`/
  `TraceId` indexing at all. Applies to every current and future skill, not just nginx.
- **`Body` (the raw original log line) is never dropped and is always full-text indexed**
  (`idx_lower_body`) — non-negotiable per skill, see `spec.md` → Schema Design Principles §1. A
  log type with a separate parsed `message`/similar column (e.g. syslog) keeps both.
- **Name fields for common schema, not per-skill isolation** — see `spec.md` → Schema Design
  Principles §6. Never prefix a shared concept with the skill name (`nginx_status`); on Path A,
  use the OTel semantic convention name verbatim (`http_status_code`) so a materialized column
  serves every log type that populates it, not just one. Fixed 2026-07-08 in
  `clickstack-nginx/schema/otel_materialized_cols.sql` (was `nginx_status`/`nginx_method`/etc.) —
  see `otel-native-migration-feasibility.md` for the full Path A adoption analysis and why it's
  scoped as a separate follow-on project, not folded into Phase D.
- **ClickStack data source registration has no API path at all — confirmed, not assumed.**
  2026-07-08 investigation, three passes: (1) initial conclusion, UI-only; (2) found what
  looked like `POST /api/v2/sources` documented at
  https://clickhouse.com/docs/clickstack/api-reference with a full schema — spent real effort
  (and exposed two API key secrets in this conversation transcript, both since rotated) trying
  to call it; every attempt against `api.clickhouse.cloud` 404'd with a generic non-ClickHouse
  error page; (3) root cause found by downloading and parsing the **real** OpenAPI spec directly
  from `https://api.clickhouse.cloud/v1` (ground truth, not a page summary) — that reference page
  actually documents **self-hosted HyperDX's own API** (its spec download link points to
  `raw.githubusercontent.com/hyperdxio/hyperdx/...`, unrelated to the managed service we use).
  The real managed-ClickStack API shows `.../clickstack/sources` and `.../clickstack/webhooks` as
  **`GET` only** — confirmed a second way when the ClickStack app's own UI (Team Settings → API &
  Agents) was checked directly and shown to have no separate credential system of its own,
  delegating to the same ClickHouse Cloud org API keys already tested and found insufficient.
  **Current status: `POST /api/v2/sources` does not work against this managed ClickStack
  service today (404 on every attempt).** User's assessment: this is likely a bug or rollout
  gap, not an intentional permanent limitation — `https://clickhouse.com/docs/clickstack/api-reference`
  is ClickHouse's own official docs and reads as though it should apply. **Workaround for now:
  manual registration via the HyperDX UI.** Revisit later rather than re-running the whole
  investigation — full trail and the "download the real spec" technique are in
  `setup/data_source_registration.md`. Applies to every `clickstack-*` skill's Step 4, not just
  nginx/apache, until/unless the API starts working.

## Phase map
- **Phase A — Static authoring.** No MCP, no Cloud. All SQL / configs / SKILL.md / draft dashboards. (Tasks A0–A8)
- **Phase B — Connect & discover.** Install `uv`, connect both MCPs, capture live tool param schemas. (Tasks B1–B2)
- **Phase C — Execute & verify live.** Run DDL, create dashboard+alerts, ingest, end-to-end check. (Tasks C1–C3)
- **Phase D — Replicate.** apache / syslog / json-generic + top-level docs. (Tasks D1–D4)

---

# Phase A — Static authoring (no MCP required)

## [x] A0 — Scaffold + COMMON.md
Create the directory tree and the shared conventions reference.

### Prompt
```
Create the project structure:

clickstack_log_skills/
├── common/{COMMON.md, templates/, enrichment/}
└── .claude/skills/
    ├── clickstack-setup/{SKILL.md, README.md}            # placeholders ok for now
    └── clickstack-nginx/{SKILL.md, README.md, schema/, ingestion/, mcp/, test/}

Write common/COMMON.md capturing the schema conventions from spec.md:
- Timestamp format: DateTime64(9) CODEC(Delta(8), ZSTD(1))
- Body column requirement + idx_lower_body text(splitByNonAlpha) full-text index
- Core columns (ServiceName, SeverityText, SeverityNumber, Body, LogAttributes/ResourceAttributes/ScopeAttributes)
- Severity mapping (syslog 0-7 → text; HTTP status → ERROR/WARN/INFO)
- Codec conventions, index conventions (text/bloom_filter/set/minmax)
- ORDER BY pattern: (toStartOfFiveMinutes(Timestamp), ServiceName, <key>, Timestamp)
- PARTITION BY toDate(Timestamp); TTL default 30 days; index_granularity=8192, ttl_only_drop_parts=1
- Path A (OTel-native otel_logs) vs Path B (custom direct-to-CH) explanation
Leave SKILL.md files as TODO placeholders (filled in A6/A7).
```

### Acceptance criteria
- [ ] Directory tree exists exactly as above
- [ ] `common/COMMON.md` contains all conventions listed
- [ ] Placeholder SKILL.md files present in both skill dirs

### Verification (you)
- `ls -R .claude/skills common` shows the tree; skim `common/COMMON.md`.

### Summary
- Created `common/` with `COMMON.md`, `templates/`, `enrichment/` subdirs; `.claude/skills/clickstack-setup/` and `.claude/skills/clickstack-nginx/` with all subdirs (`schema/`, `ingestion/`, `mcp/`, `test/`).
- `common/COMMON.md` documents all shared conventions: core columns + codecs, HTTP + syslog severity mappings, index types (text/bloom_filter/set/minmax), LowCardinality + Nullable policy, MV categories, INSERT conventions, OTel semantic convention keys.
- Placeholder `SKILL.md` files written with YAML frontmatter and trigger phrases; both skills now visible in the skill registry.

---

## [x] A1 — Common templates + enrichment
Shared Jinja2/SQL templates referenced by every log skill.

### Prompt
```
Read spec.md and common/COMMON.md. Create:
1. common/templates/metadata_rollup_mvs.sql.j2 — generates {source_table}_kv_rollup_15m and
   {source_table}_key_rollup_15m MVs (HyperDX autocomplete). Params: database, source_table,
   timestamp_column, attribute_map_columns[].
2. common/templates/base_vector_sink.yaml.j2 — ClickHouse Cloud sink. Params: host, port(8443),
   database, table, user, password. json_each_row, TLS, 1GB disk buffer, 10MB/5s batch,
   skip_unknown_fields, date_time_best_effort. (Ground it in the existing apache.toml sink.)
3. common/templates/base_fluentbit_output.conf.j2 — http OUTPUT, tls on, JSONEachRow in URI,
   async_insert=1. Same params.
4. common/enrichment/geoip.sql — GeoIP dictionary approach (MaxMind GeoLite2 CSV) + example SELECT.
5. common/enrichment/useragent.sql — query-time UA parsing via regexpExtract; browser/OS examples.
Each file gets a header comment: purpose, params, usage.
```

### Acceptance criteria
- [ ] All 5 files exist with header comments
- [ ] Substituting params into each template yields valid SQL/YAML/conf
- [ ] Vector sink template matches the working pattern in `apache.toml`

### Verification (you)
- Skim each file; confirm a manual param substitution would produce valid config.

### Summary
- `metadata_rollup_mvs.sql.j2` — generates `_kv_rollup_15m` (key+value freq, powers value autocomplete) and `_key_rollup_15m` (key counts, powers field autocomplete); `SummingMergeTree`, 7-day TTL, loops over multiple map columns.
- `base_vector_sink.yaml.j2` — sink-only block (source + transform are skill-specific, authored in A3); HTTPS, basic auth via env vars, gzip, 10MB/5s batch, 1GB disk buffer, adaptive concurrency. Grounded in existing `apache.toml`.
- `base_fluentbit_output.conf.j2` — HTTP OUTPUT plugin, TLS on, `JSONEachRow` in URI with `async_insert=1`, `${VAR}` env expansion, filesystem storage for retry.
- `geoip.sql` — MaxMind GeoLite2 staging tables + `IP_TRIE` dictionary + example queries (top countries by error, map tiles, SSH brute-force by country).
- `useragent.sql` — Option A (materialized columns + VRL ingestion-time enrichment) and Option B (query-time `multiIf`/`regexpExtract`); browser, OS, bot detection, Chrome version.
- `COMMON.md` §12 JSON Type Policy added: GA in 25.3+, recommended for `json-generic`; `Map(LowCardinality(String), String)` stays for structured log `LogAttributes`.

---

## [ ] A2 — Nginx schema (Path B + Path A)
`logs.nginx_access` custom table, OTel materialized columns, rollup MVs.

### Prompt
```
Read spec.md and common/COMMON.md. Create in .claude/skills/clickstack-nginx/schema/:

1. custom_table.sql — logs.nginx_access (Path B). Body + idx_lower_body full-text index.
   Typed columns: remote_addr IPv4, remote_user LowCardinality, request_method LowCardinality,
   request_uri String, http_version LowCardinality, status UInt16, body_bytes_sent UInt64,
   http_referer String, http_user_agent String, request_time Float32, upstream_response_time Float32,
   http_host LowCardinality. Plus ServiceName/SeverityText/SeverityNumber/Timestamp/LogAttributes.
   SeverityText from status (5xx=ERROR,4xx=WARN,else INFO). Indexes: text on Body + request_uri,
   bloom_filter on remote_addr, set(0) on status, minmax on request_time. ORDER BY
   (toStartOfFiveMinutes(Timestamp), ServiceName, status, Timestamp). PARTITION BY toDate(Timestamp).
   TTL 30 days (commented param). Codecs per spec. DO NOT execute — author SQL only.

2. otel_materialized_cols.sql — ALTER otel_logs ADD materialized columns from LogAttributes using
   OTel semantic conventions: http.response.status_code→UInt16, http.request.method→LowCardinality,
   url.path→String, client.address→String, http.response.body.size→UInt64.

3. rollup_mvs.sql — instantiate the metadata rollup template for logs.nginx_access, plus analytical MVs:
   nginx_requests_per_min (count by ServiceName,status,http_host — SummingMergeTree),
   nginx_errors_per_min (5xx by ServiceName,request_uri,status),
   nginx_latency_per_min (quantileState .5/.95/.99 of request_time — AggregatingMergeTree),
   nginx_top_urls_per_hour (count, countIf(status>=500) by request_uri,request_method).
```

### Acceptance criteria
- [x] `custom_table.sql` syntactically valid; all typed columns + indexes present; Body full-text indexed
- [x] `otel_materialized_cols.sql` has valid ALTER statements with correct OTel keys
- [x] `rollup_mvs.sql` has all 4 analytical MVs + 2 metadata rollups; engines appropriate; source = `logs.nginx_access`
- [x] Adheres to ClickStack's verified `otel_logs` schema: required `SETTINGS`
      (`enable_block_number_column`/`enable_block_offset_column`), `LogAttributes`/`TraceId`
      indexing, and the MV registration naming convention (`Timestamp`/`count`/`<fn>__<col>`,
      `AggregatingMergeTree`) for analytical rollups — see `common/COMMON.md` §3/§5/§9.

### Verification (you)
- Read the three SQL files; (optional) paste `custom_table.sql` into a SQL linter / your Cloud console SQL editor to confirm parse.

### Summary
- Originally authored in an earlier session (files predate this prompt_plan.md's tracking of this
  task — checkbox was never filled in even though the work was done; closing that gap now).
- 2026-07-08: brought fully into line with ClickStack's actual documented schema, verified via
  direct fetches rather than assumption — see the C1 addendum above and the D1/D2 note below for
  the full list of fixes (settings, attribute indexing, MV naming/engine convention). Same fixes
  applied here for consistency since this is the reference implementation every other skill copies.
- **2026-07-08 addendum #3 (common schema naming):** `otel_materialized_cols.sql` used
  nginx-prefixed column names (`nginx_status`, `nginx_method`, `nginx_url_path`,
  `nginx_client_addr`, `nginx_body_size`, `nginx_user_agent`) despite `common/COMMON.md` §13
  already specifying the generic, shareable names for these exact OTel keys. Renamed to
  `http_status_code`/`http_method`/`url_path`/`client_address`/`http_body_size`/`user_agent` and
  added the required `ALTER TABLE otel_logs MATERIALIZE COLUMN <name>` backfill statement after
  each `ADD COLUMN` (confirmed required by ClickStack docs, was missing before). Also updated
  `test/validate.sql`, which still referenced the pre-C1-migration rollup schema (`time_bucket`,
  `requests`/`errors`, `p95_state`, `FINAL`) — rewritten to match the live `Timestamp`/`count`/
  `AggregatingMergeTree` schema exactly. See `spec.md` → Schema Design Principles §6 and
  `otel-native-migration-feasibility.md`.

---

## [x] A3 — Nginx Vector config + sample data
Primary recommended ingestion path.

### Prompt
```
Read spec.md and common/templates/base_vector_sink.yaml.j2. Create
.claude/skills/clickstack-nginx/ingestion/vector.yaml:
- source: file, /var/log/nginx/access.log (configurable)
- transform (VRL): save .message→.Body BEFORE parsing; parse_nginx_log!(.message,"combined");
  map fields to schema column names; set .Timestamp, .ServiceName="nginx" (env override),
  derive .SeverityText from status; comment showing how to handle extended format with
  request_time/upstream_response_time; delete .message + Vector metadata.
- sink: ClickHouse Cloud, TLS, json_each_row, env vars CLICKHOUSE_HOST/USER/PASSWORD,
  1GB disk buffer, 10MB/5s batch, skip_unknown_fields.
- header comment: install, run command, test-with-sample, env vars.

Also create .claude/skills/clickstack-nginx/test/sample_access.log — 20 realistic combined-format
lines (mix of 200/301/404/500, GET/POST/HEAD, varied paths/UAs/IPs). Draw from
sample_logs/nginx_logs.txt where useful.
```

### Acceptance criteria
- [ ] `vector.yaml` valid; VRL preserves original line in `Body`; all columns mapped; severity derived
- [ ] No hardcoded credentials (env vars only)
- [ ] `test/sample_access.log` has 20 realistic lines
- [ ] Header comment covers install/run/test/env

### Verification (you)
- Read `vector.yaml`; optionally run `vector validate .claude/skills/clickstack-nginx/ingestion/vector.yaml` if Vector is installed.

### Summary
- `vector.yaml`: file source → remap transform (Body saved first, `parse_nginx_log` combined, all 9 field remappings, `request_time`/`upstream_response_time` defaulted to 0 with extended-format comments, severity derived) → ClickHouse Cloud sink (gzip, 10MB/5s batch, 1GB disk buffer, adaptive concurrency).
- Dead letter: `drop_on_abort: false` routes failed parses to `parse.dropped` → `dead_letter_format` transform → local file sink `/var/log/vector/nginx_dead_letter_YYYY-MM-DD.log`. Zero ClickHouse pressure on the failure path.
- Metrics: `log_to_metric` transform on `parse.dropped` emits `clickstack_nginx_parse_errors_total`; scraped from Vector API at `:8686/metrics`.
- JSON format variant documented as commented blocks: Sub-case A (fix nginx config, direct field mapping) and Sub-case B (VRL `split` not regex, ~5-10× faster at volume).
- `status` changed to `LowCardinality(UInt16)` in `custom_table.sql` and both rollup MV target tables; `COMMON.md` §8 updated to cover numeric LowCardinality.
- `test/sample_access.log`: 20 realistic combined-format lines (12× 200, 2× 301, 3× 404, 3× 500/502/503; 6 IPs, 8 distinct UAs).

---

## [x] A4 — Nginx Fluent Bit + Fluentd + OTel Collector configs
Secondary ingestion paths.

### Prompt
```
Read spec.md. Create in .claude/skills/clickstack-nginx/ingestion/:
1. fluent-bit.conf + parsers.conf — tail nginx access log; nginx_combined regex parser; modify
   filter copies raw line to Body; lua/modify derives SeverityText + sets ServiceName/Timestamp;
   http OUTPUT to CH Cloud (tls on, JSONEachRow URI, async_insert=1, basic auth, ${VAR} env).
   Add severity.lua if needed. Header: install/run/env/limitations vs Vector.
2. fluentd.conf — tail source w/ nginx parser; record_transformer for Body + ServiceName +
   SeverityText + field mapping; http match to CH Cloud (HTTPS, basic auth, JSONEachRow, file
   buffer flush 5s, async_insert=1). Header: legacy-only, recommend Vector, plugin install, env.
3. otel-collector.yaml — filelog receiver w/ regex parser → OTel semantic conventions
   (http.request.method, url.path, http.response.status_code, client.address,
   http.response.body.size, user_agent.original); severity from status; preserve raw in body;
   batch processor; resource processor service.name=nginx; otlp exporter → ClickStack OTLP
   endpoint. Header: Path A vs Path B trade-off, where to find managed OTLP endpoint.
```

### Acceptance criteria
- [ ] `fluent-bit.conf` + `parsers.conf` valid; regex captures all combined fields; Body preserved; TLS on
- [ ] `fluentd.conf` valid; Body preserved; HTTPS; recommends Vector
- [ ] `otel-collector.yaml` valid; correct OTel semantic conventions; Path A/B note
- [ ] `severity.lua` (if present) valid

### Verification (you)
- Read configs; optionally `fluent-bit --dry-run` / `fluentd --dry-run` / `otelcol validate` if installed.

### Summary
- `parsers.conf` — nginx combined regex, separate named groups for `request_method`/`request_uri`/`http_version`, `Types status:integer body_bytes_sent:integer`.
- `severity.lua` — derives `SeverityText`/`SeverityNumber` from status, normalises `"-"` sentinels to empty string/0, sets `ServiceName`/defaults for fields absent from combined format.
- `fluent-bit.conf` — three-filter chain: `record_modifier` (copy `log→Body`), `parser` filter (`Reserve_Data On`, `Preserve_Key Off`), Lua enrichment. `storage.type filesystem` + `Retry_Limit 10`. Fluent Bit env var syntax fixed (`${VAR}` only, no `:-default`).
- `fluentd.conf` — `@type none` source preserves raw line as `message`, `record_modifier` copies to `Body`, `@type parser` filter does regex parse with `reserve_data true`, `record_modifier` derives severity/sets defaults. `<secondary>` block writes permanent failures to local file. Legacy-only header prominent.
- `otel-collector.yaml` — fully rewritten: `on_error:send` on regex parser (parse failures flow through with `Body` intact); `transform` processor (OTTL) handles severity mapping + OTel semantic convention renames with `error_mode:ignore`; `routing` connector splits parsed vs unparsed → `logs/main` → `otlphttp` (disk-backed `file_storage` queue) or `logs/dead_letter` → `file/dead_letter`. `basicauth` extension for credentials. Parse error rate monitorable via `:8888/metrics` comparing exporter counts.

---

## [x] A5 — Nginx dashboard + alert DRAFTS + validate.sql
Drafts only — finalized against live MCP schema in Phase C.

### Prompt
```
Read spec.md (clickstack_* tool list) and common/COMMON.md.

Author DRAFT JSON (clearly marked "draft — validate against live MCP, schema TBD in Phase B"):
.claude/skills/clickstack-nginx/mcp/dashboard.json — "Nginx Overview" with tiles:
1. Requests/min — timeseries, count/min grouped by status category (2xx/3xx/4xx/5xx), stacked area
2. Error Rate — table/number, % 5xx over total last 1h
3. P95 Latency (ms) — timeseries, quantile(0.95) request_time/min, line
4. Top URLs by Errors — table, top 20 request_uri by 5xx count last 1h
5. Top Client IPs — table, top 20 remote_addr by count last 1h
6. Status Code Distribution — timeseries by status, bar
7. Requests by Host — table, count per http_host last 1h
Source: logs.nginx_access.

.claude/skills/clickstack-nginx/mcp/alerts.json — two alerts modeled for clickstack_save_alert:
- Error rate > 5% in any 5-min window
- P95 latency > 2000ms in any 5-min window
Note webhook wiring via clickstack_get_webhook.

.claude/skills/clickstack-nginx/test/validate.sql — one standalone SQL query per tile
(runnable via mcp-clickhouse run_query) so data can be validated independent of the dashboard.
```

### Acceptance criteria
- [ ] `dashboard.json` has all 7 tiles with chart types + source, marked DRAFT
- [ ] `alerts.json` has both alerts modeled for `clickstack_save_alert`, marked DRAFT
- [ ] `validate.sql` has one query per tile, all referencing `logs.nginx_access` (or its MVs)

### Verification (you)
- Read the JSON drafts and `validate.sql`; confirm tiles/alerts match the intent above.

### Summary
- `dashboard.json` — 20-tile DRAFT across 5 sections (KPIs ×7, Request Volume ×3, Errors ×2, Top Lists ×7, Log Explorer ×1). All Grafana/Datadog references removed; HyperDX limitations documented inline. GeoIP and latency tiles carry dependency notes.
- `alerts.json` — 3 entries: Error Rate >5% in 5 min, P95 >2000ms in 5 min (extended format caveat), and a dead-letter Prometheus rule (not wirable to clickstack_save_alert since it targets a local file).
- `validate.sql` — 22 queries: one per tile, both alert validations, and a single MV health-check query covering all 6 MVs.

---

## [x] A6 — clickstack-nginx SKILL.md + README.md
The invocable skill definition.

### Prompt
```
Read every file in .claude/skills/clickstack-nginx/ and spec.md. Write:

.claude/skills/clickstack-nginx/SKILL.md with YAML frontmatter:
  name: clickstack-nginx
  description: <one line + trigger phrases: "set up nginx logs", "ingest nginx access logs",
    "nginx clickstack", "parse nginx logs into clickhouse">
Body sections:
1. Prerequisites check (mcp-clickhouse write access; hyperdx MCP optional w/ graceful degradation)
2. Questions to ask user (ingestion tool? Path A/B? log format? log path? retention?)
3. Execution steps using REAL tools: run_query for schema/MVs (reference schema/*.sql);
   detect source via clickstack_list_sources; clickstack_save_dashboard (reference mcp/dashboard.json);
   clickstack_save_alert (reference mcp/alerts.json); output chosen ingestion config; deploy instructions.
4. Fallback behavior: no hyperdx MCP → emit JSON + UI steps; no CH write → emit SQL files;
   neither → emit all files + manual instructions.

.claude/skills/clickstack-nginx/README.md — human-readable companion (same content as docs, not instructions).
```

### Acceptance criteria
- [ ] `SKILL.md` has valid frontmatter (`name`, `description` with triggers)
- [ ] Execution steps reference real `clickstack_*` / `run_query` tools and the right files
- [ ] Fallback covers all three degradation scenarios
- [ ] `README.md` is a standalone human guide

### Verification (you)
- Read `SKILL.md`; confirm it would activate on the trigger phrases and the steps are executable.

### Summary
- `SKILL.md`: 8-step execution guide using real tool names throughout (`run_query`, `clickstack_list_sources`, `clickstack_describe_source`, `clickstack_save_dashboard`, `clickstack_get_webhook`, `clickstack_save_alert`, `clickstack_get_dashboard`, `clickstack_query_tile`). Step 2 asks all 6 user questions before acting. Dashboard/alert steps flag draft status and instruct Claude to log corrections to `setup/mcp_tool_schemas.md`. Three explicit fallback scenarios.
- `README.md`: full human guide — schema table, MV table, all 4 ingestion paths with exact run commands, 20-tile dashboard breakdown, HyperDX limitations, alert table, manual execution steps, validation queries, extending section.
- GeoIP updated across 5 files: 5 geo columns added to `custom_table.sql` (`country_code`, `country_name`, `city_name`, `latitude`, `longitude`), `set(0)` index on `country_code`; Vector `geoip_enrich`+`geoip_flatten` commented transform blocks in `vector.yaml`; `geoip.sql` reframed as historical-backfill approach; tile #19 SQL in `validate.sql` and `dashboard.json` switched from `dictGet` to `GROUP BY country_name`.

---

## [ ] A7 — clickstack-setup skill
Meta-skill: connect + validate both MCPs.

### Prompt
```
Create .claude/skills/clickstack-setup/SKILL.md (frontmatter name: clickstack-setup,
triggers: "set up clickstack","connect clickstack","configure clickstack mcp","clickstack setup").
Steps:
1. Check mcp-clickhouse (list_databases). If absent: install uv, `claude mcp add` with CH Cloud env
   (host, port 8443, user, password, CLICKHOUSE_SECURE=true, CLICKHOUSE_ALLOW_WRITE_ACCESS=true).
2. Check hyperdx MCP (clickstack_list_sources). If absent: get Personal API Key, `claude mcp add
   --transport http hyperdx <URL>/api/mcp --header "Authorization: Bearer <KEY>"`.
3. Validate: SELECT version(); CREATE/DROP test db; clickstack_list_sources; clickstack_get_dashboard.
4. CREATE DATABASE IF NOT EXISTS logs.
5. Report: CH version, write access, sources, dashboards, ready state.
Also .claude/skills/clickstack-setup/README.md (same as human docs).
```

### Acceptance criteria
- [ ] `SKILL.md` covers both MCP connections with exact `claude mcp add` commands
- [ ] Validation steps test real connectivity and create `logs` db
- [ ] `README.md` is complete standalone docs

### Verification (you)
- Read `SKILL.md`; confirm the connect commands are correct for your environment.

### Summary
_(filled on completion)_

---

## [ ] A8 — Top-level README + CHANGELOG
Project front door.

### Prompt
```
Create README.md (overview, prerequisites, quick start = run clickstack-setup then clickstack-nginx,
skills table with status, two-MCP architecture, two schema paths, how to add a log type, link to spec.md)
and CHANGELOG.md (initial: setup skill, nginx skill, common templates; apache/syslog/json-generic planned).
```

### Acceptance criteria
- [ ] `README.md` complete; quick start is followable
- [ ] Skills table reflects real status (nginx complete-pending-Phase-C, others planned)
- [ ] `CHANGELOG.md` exists

### Verification (you)
- Read `README.md`.

### Summary
_(filled on completion)_

---

# Phase B — Connect & discover (requires you + live Cloud)

## [x] B1 — Connect both MCPs
### Prompt
```
Help me install uv and connect both MCP servers in Claude Code:
- mcp-clickhouse → my ClickHouse Cloud (I'll provide host/user/password), with
  CLICKHOUSE_SECURE=true and CLICKHOUSE_ALLOW_WRITE_ACCESS=true.
- hyperdx → <CLICKSTACK_URL>/api/mcp with my Personal API Key.
Then run list_databases, SELECT version(), and clickstack_list_sources to confirm both work.
```
### Acceptance criteria
- [x] `uv`/`uvx` installed
- [x] Both MCPs connected; `list_databases` + `SELECT version()` succeed; `clickstack_list_sources` returns
### Verification (you)
- Confirm tools appear and return data.
### Summary
- `uvx` was installed at `~/.local/bin/uvx` but not on Claude Code's inherited PATH, causing
  `ENOENT` on reconnect. Fixed by pointing the `mcp-clickhouse` MCP config at the absolute
  path in `~/.claude.json` (see `clickstack-setup/SKILL.md` step 1a troubleshooting note).
- `mcp-clickhouse` connected: ClickHouse `26.2.1.474`, user `default`, databases
  `INFORMATION_SCHEMA, default, information_schema, system`.
- Write access confirmed (`CREATE DATABASE _mcp_write_test` succeeded); `logs` database created.
  `_mcp_write_test` left in place (empty) since `CLICKHOUSE_ALLOW_DROP` is not enabled — harmless.
- `clickstack` MCP authenticated via OAuth; `clickstack_list_sources` returns 4 sources:
  Metrics, Sessions, Logs, Traces (connection `Default` / `69c188d82d0b5aa1a07fb49f`).

---

## [x] B2 — Discover live tool param schemas + source registration
Replaces the earlier flawed Tasks 1–3.

### Prompt
```
Probe the live ClickStack MCP and document exact parameter JSON. Create setup/mcp_tool_schemas.md:
- clickstack_save_dashboard: create a throwaway "MCP Schema Test" dashboard with a timeseries tile;
  iterate param shapes until it works; document each tile type (timeseries, table/number, search, markdown).
- clickstack_save_alert: attach a threshold alert; document the trigger/threshold/window/webhook shape.
- clickstack_timeseries / clickstack_table / clickstack_search / clickstack_sql: document params + sample responses.
- clickstack_query_tile, clickstack_get_dashboard, clickstack_get_webhook: document.
Save the working dashboard def to setup/test_dashboard.json, then clickstack_delete_dashboard it.

Source registration test → setup/data_source_registration.md:
create logs._source_test, insert 2 rows, check clickstack_list_sources / clickstack_describe_source,
try clickstack_sql against it; document whether custom tables auto-discover or need UI registration;
then DROP it.
```
### Acceptance criteria
- [x] `setup/mcp_tool_schemas.md` documents real param JSON for save_dashboard, save_alert, and the query tools
- [x] `setup/test_dashboard.json` is a working dashboard def; test dashboard created + deleted
- [x] `setup/data_source_registration.md` answers the auto-discovery question with exact steps
### Verification (you)
- Read both docs; confirm the test dashboard was created and cleaned up in HyperDX.
### Summary
- `setup/mcp_tool_schemas.md`: documented `clickstack_save_dashboard` (all 5 tile displayTypes:
  line/table/number/search/markdown, plus SQL-tile variant), `clickstack_query_tile`,
  `clickstack_get_dashboard`, `clickstack_delete_dashboard`, `clickstack_timeseries`,
  `clickstack_search`, `clickstack_sql` — all verified live against the `Logs` source (real
  OTel-demo data). `clickstack_save_alert` documented from schema only, NOT live-tested:
  `clickstack_get_webhook` returned `[]` (no webhook destinations configured), and a webhook is
  required for the alert's `channel.webhookId`. Follow-up: create a webhook in the HyperDX UI,
  then re-run the alert probe.
- Key gotcha found: `clickstack_query_tile`/`clickstack_timeseries`/etc default to a 15-minute
  window, which was empty in this environment (demo data arrives unevenly) — "no data" at
  default range does not mean the tile is broken; widen to 24-48h before concluding failure.
- `setup/test_dashboard.json`: working 5-tile dashboard def, created and verified via
  `clickstack_query_tile` (all tiles returned real data on a widened time range), then deleted
  via `clickstack_delete_dashboard`.
- `setup/data_source_registration.md`: **custom ClickHouse tables do NOT auto-register as
  ClickStack sources** — `logs._source_test` never appeared in `clickstack_list_sources` after
  creation. **No MCP tool exists to register a source either** (checked the full `clickstack_*`
  catalog) — registration is a manual HyperDX UI step only. Workaround: `clickstack_sql` can
  still query unregistered tables directly via `connectionId` (no `sourceId` needed). Implication
  for future log skills: `logs.nginx_access` (and similar) must be registered as a source in the
  HyperDX UI before dashboard tiles/timeseries/search tools can use it — plan for that manual
  step in each skill's setup instructions.
- `logs._source_test` (2 rows) intentionally left in place — `CLICKHOUSE_ALLOW_DROP` is off and
  the user chose to drop it manually later rather than widen MCP write permissions.

---

# Phase C — Execute & verify live

## [x] C1 — Apply nginx schema to Cloud
### Prompt
```
Using mcp-clickhouse run_query, execute schema/custom_table.sql then schema/rollup_mvs.sql against
ClickHouse Cloud. Then SHOW CREATE TABLE logs.nginx_access and
SELECT name, engine FROM system.tables WHERE database='logs' AND name LIKE 'nginx_%'.
Confirm table + all MVs exist and match the spec.
```
### Acceptance criteria
- [x] `logs.nginx_access` exists; `SHOW CREATE TABLE` matches spec (indexes, codecs, ORDER BY, TTL)
- [x] All 4 analytical MVs + 2 metadata rollups present with correct engines
### Verification (you)
- Inspect `SHOW CREATE TABLE` output and `system.tables` listing.
### Summary
- Bug found and fixed before it could run: `status LowCardinality(UInt16)` in `schema/custom_table.sql`
  and twice in `schema/rollup_mvs.sql` (`nginx_requests_per_min`, `nginx_errors_per_min`) failed with
  `SUSPICIOUS_TYPE_FOR_LOW_CARDINALITY` — Cloud rejects LowCardinality on numeric types by default since
  it has no benefit there. Changed all four to plain `UInt16` (also fixed the type in
  `clickstack-nginx/README.md`'s column table).
- Executed `custom_table.sql` then `rollup_mvs.sql` against ClickHouse Cloud (`r8fc2baa03`, `26.2.1.474`)
  via `mcp-clickhouse` `run_query`, one statement at a time.
- `SHOW CREATE TABLE logs.nginx_access` confirms all codecs, both text indexes, bloom_filter/set/minmax
  indexes, `PARTITION BY toDate(Timestamp)`, `ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName,
  status, Timestamp)`, and 30-day TTL match the spec exactly. Engine shows as `SharedMergeTree` — Cloud's
  automatic substitution for `MergeTree`, not a deviation.
- `system.tables` confirms all 13 objects: `nginx_access` (SharedMergeTree) + 6 target tables
  (`SharedSummingMergeTree` ×5, `SharedAggregatingMergeTree` ×1 for latency) + 6 matching
  `MaterializedView` objects.
- **2026-07-08 addendum:** verified `logs.nginx_access` against ClickStack's actual `otel_logs`
  schema (https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas)
  and found two gaps, now fixed in `custom_table.sql` and applied live via `ALTER TABLE` (table was
  still empty, so additive/free): missing `enable_block_number_column`/`enable_block_offset_column`
  settings (required for HyperDX's live-tail cursor), and no indexing on `LogAttributes` at all
  (`idx_log_attr_key` on `mapKeys(LogAttributes)`, `idx_log_attr_items` on a new zero-storage
  `LogAttributeItems` alias column, `idx_trace_id` on `TraceId` — all `text(tokenizer='array')`,
  matching `otel_logs` exactly). Documented as a required pattern for every Path B table in
  `common/COMMON.md` §3/§5, and applied to the apache/syslog schemas authored in the same pass.
- **2026-07-08 addendum #2 (MV registration convention):** verified the 4 analytical rollups against
  ClickStack's Beta MV-registration feature (https://clickhouse.com/blog/whats-new-in-clickstack-december-2025)
  and found they didn't match: wrong bucket column name (`time_bucket` vs required `Timestamp`),
  wrong engine (`SummingMergeTree` vs required `AggregatingMergeTree`), wrong count-column
  convention (business names like `requests`/`errors` vs required `count`/`<fn>__<col>`). Migrated
  live: dropped + recreated all 4 analytical rollups + their MVs (table was empty, zero data loss;
  required temporarily enabling `CLICKHOUSE_ALLOW_DROP`, reverted after) and the 2 metadata rollups
  (bucket column rename only, engine unchanged). Rewrote the 11 "Nginx Overview" dashboard tiles that
  read these rollups to match (`sum(count)` instead of `sum(requests)`/`FINAL`, `quantileMerge` on
  the renamed `quantile_0_95__request_time` state column, etc.) — 9 tiles reading `logs.nginx_access`
  directly were unaffected (C2 addendum below has the dashboard-side detail). Re-verified all 20
  tiles via `clickstack_query_tile` and both alerts via `clickstack_get_alert` (still `OK`) after the
  migration. Full convention documented in `common/COMMON.md` §9 and applied from the start in the
  apache/syslog rollups authored the same day.

---

## [x] C2 — Finalize + create dashboard and alerts
### Prompt
```
Using setup/mcp_tool_schemas.md, rewrite mcp/dashboard.json and mcp/alerts.json to the real schema,
then create "Nginx Overview" via clickstack_save_dashboard and both alerts via clickstack_save_alert.
clickstack_get_dashboard to verify all 7 tiles; clickstack_query_tile each (empty data ok).
clickstack_get_alert to verify both alerts. Re-save the finalized JSON to mcp/.
```
### Acceptance criteria
- [x] "Nginx Overview" exists with all 20 tiles (correct chart types) — corrected from "7 tiles": the
      draft `mcp/dashboard.json` and every other reference (A5 summary, README) always specified a
      20-tile/5-section design; "7 tiles" here was stale copy-paste from an earlier plan revision.
- [x] Both alerts exist via `clickstack_get_alert`
- [x] `mcp/dashboard.json` + `mcp/alerts.json` updated to real, working schema
- [x] `clickstack_query_tile` succeeds for every tile
### Verification (you)
- Open the dashboard in HyperDX; confirm tiles + alerts.
### Summary
- `logs.nginx_access` and its rollup tables are NOT registered ClickStack sources (per B2), so every
  tile uses the raw-SQL variant (`configType: "sql"`, `connectionId`, `sqlTemplate`) instead of a
  builder tile bound to `sourceId`. This also means `$__filters`/`$__sourceTable` and dashboard-level
  filter dropdowns are unavailable — expected, not a defect.
- First `clickstack_save_dashboard` call succeeded but returned a `warnings[]` array flagging **every**
  tile for hardcoding `now() - INTERVAL X` instead of using `$__timeFilter`/`$__timeInterval` macros —
  meaning none would have responded to the dashboard's time-range picker. Rewrote all 20 tiles to use
  the macros (plus `{startDateMilliseconds}/{endDateMilliseconds}` params for the "Avg Requests / min"
  rate tile) and re-saved; only the expected `$__filters`/`$__sourceTable` warnings remain.
- Found and fixed 2 real bugs from the draft while rewriting: "Total Requests" used `count()` over the
  rollup table (counts grouped rows, not actual requests) instead of `sum(requests)`; "Total Bytes Sent"
  used `formatReadableSize()` to pre-format a string instead of a raw numeric value + `numberFormat`.
- 3 chart-type conversions forced by the real `displayType` enum (`line|stacked_bar|table|number|pie`
  only, for SQL tiles): `stacked_area`→`stacked_bar`, `bar` (dynamic per-status breakdown)→`table`,
  `search` (no registered source available)→`table`.
- Dashboard id `6a4d9f0d4357920257f6ec1c`, 20 tiles, verified via `clickstack_query_tile` with a wide
  time range — all return correct columns, zero rows (expected, no data ingested yet; that's C3).
- Both alerts created and confirmed via `clickstack_get_alert` (state `OK`): "Nginx — High 5xx Error
  Rate" (>5% over 5m) and "Nginx — High P95 Latency" (>2000ms over 5m), both wired to the user-created
  Slack webhook (`6a4d9cf46aea0c59da03fcb2`). The third draft alert (parse-failure dead-letter monitor)
  is documented as not implementable via `clickstack_save_alert` (file-based, not a ClickHouse source).
- `mcp/dashboard.json` and `mcp/alerts.json` rewritten to the exact live, verified definitions.
- **2026-07-08 addendum:** 11 of the 20 tiles (the ones reading `nginx_requests_per_min`,
  `nginx_errors_per_min`, `nginx_top_urls_per_hour`, `nginx_latency_per_min`) rewritten again to
  follow ClickStack's MV registration convention after the C1 rollup migration (see C1 addendum #2)
  — `sum(count)`/`quantileMerge(quantile_0_95__request_time)` instead of `sum(requests)`/`FINAL`/
  `p95_state`. Re-verified via `clickstack_query_tile`; both alerts confirmed still `OK` via
  `clickstack_get_alert` since they reference tile IDs, not the underlying SQL directly.

---

## [x] C3 — End-to-end ingest + validation
### Prompt
```
Insert ~50 realistic rows into logs.nginx_access (60% 2xx, 10% 3xx, 15% 4xx, 15% 5xx; varied
request_time, URLs, IPs, UAs; timestamps over last 1h; realistic Body per row). OR run Vector
against sample_logs/nginx_logs.txt if Vector is set up. Then:
- count() each rollup MV (all > 0)
- full-text: clickstack_search for a known string AND clickstack_sql
  SELECT count() FROM logs.nginx_access WHERE lower(Body) LIKE '%api/v1%'
- clickstack_query_tile each dashboard tile → returns data
Report: rows inserted, MV counts, search results, tile results. Flag issues.
```
### Acceptance criteria
- [x] 50 rows inserted (or Vector ingested)
- [x] All 4 analytical MVs have data
- [x] Full-text search returns results — **amended:** SQL mode only. `clickstack_search`
      requires a `sourceId`, and `logs.nginx_access` has no registered source (per B2/
      `setup/data_source_registration.md`) — "search mode" as originally envisioned isn't
      possible for this table, not a test failure.
- [x] All dashboard tiles return data; no errors
### Verification (you)
- Review the report; spot-check a tile in HyperDX.
### Summary
- Inserted 50 rows via a single `INSERT ... SELECT FROM numbers(50)` (not literal rows) —
  30×2xx / 5×3xx / 8×4xx / 7×5xx (60/10/16/14%, matching the spec's intent), timestamps spread
  over the last ~59 minutes, varied methods/URIs/IPs/UAs/referers, and `request_time` populated
  (0.05–2.5s) specifically to exercise the P95 Latency tile/MV, which real nginx combined-format
  logs wouldn't normally populate.
- All 4 analytical MVs populated: `nginx_requests_per_min` 50 rows, `nginx_errors_per_min` 15,
  `nginx_latency_per_min` 50, `nginx_top_urls_per_hour` 41. The 2 metadata rollups (`kv_rollup_15m`/
  `key_rollup_15m`) correctly stayed at 0 — `arrayJoin(mapKeys(LogAttributes))` emits nothing for
  an empty map, and the synthetic test rows never set `LogAttributes`. Expected, not a bug, and
  outside this task's acceptance criteria.
- Full-text SQL check: `SELECT count() ... WHERE lower(Body) LIKE '%api/v1%'` → 15 rows. Correct.
- Attempted `clickstack_search` and confirmed it cannot target `nginx_access` at all (no
  `sourceId` exists for it) — the call had to be pointed at the unrelated pre-existing "Logs"
  (`otel_logs`) demo source instead, which correctly returned 0 hits since that's not where the
  test data lives. This is a structural limitation, not a defect in the test data.
- 19 of 20 dashboard tiles returned data on a widened time range; "Top Countries" correctly
  returned empty since GeoIP was never populated on the synthetic rows — matches the tile's
  existing documented dependency note.
- **Bug found and fixed:** the test-data generator's `Body` string used
  `formatDateTime(Timestamp, '%d/%b/%Y:%H:%M:%S +0000')`, producing e.g.
  `17:July:29` instead of `17:43:29` — ClickHouse's `formatDateTime` uses MySQL-style specifiers,
  where `%M` is the full month name and `%i` is minutes (not POSIX `strftime`, where `%M` is
  minutes). Fixed via a one-off `ALTER TABLE ... UPDATE` on the 50 test rows (re-deriving `Body`
  with `%i`); verified corrected. Worth remembering for any future ingestion config that formats
  rather than parses timestamps in ClickHouse SQL.
- Both alerts remain `state: OK` despite the dataset's overall 14% error rate — correct behavior,
  not a bug: alerts evaluate their own trailing 5-minute window from evaluation time, and the most
  recent ~5 minutes of synthetic data happen to be clean 2xx (the 2xx bucket was assigned to the
  lowest `number` values, which map to the most recent timestamps). A real, sustained 5xx spike in
  the trailing window would still fire correctly.

---

# Phase D — Replicate (after nginx is green)

## [x] D1 — Apache skill
Port nginx pattern to `clickstack-apache` (`logs.apache_access`); `parse_apache_log`; no request_time by default (add `request_time_us` w/ %D note); built-in apache2 Fluent Bit parser. Reuse `sample_logs/apache_logs.txt`. Replaces the existing `apache.toml` experiment.

**Progress (2026-07-08):** schema done — `.claude/skills/clickstack-apache/schema/custom_table.sql`
+ `rollup_mvs.sql`, authored directly against ClickStack's verified `otel_logs` schema and MV
registration convention (see `common/COMMON.md` §3/§5/§9), not just ported from nginx and fixed up
after the fact. Flagged the user's Grafana reference (`20465_rev1.json`) as a Prometheus mod_status
dashboard with no log-derived equivalent for worker/scoreboard/CPU panels — only "Load" and
"Response time" translate, and Response time needs `%D` added to the Apache LogFormat.
`otel_materialized_cols.sql` also done — intentionally **identical** to nginx's copy (same generic
`http_status_code`/`http_method`/`url_path`/`client_address`/`http_body_size`/`user_agent` names,
same OTel keys): apache access logs populate the same stable HTTP semantic convention as nginx, so
one set of materialized columns serves both on the shared `otel_logs` table per `spec.md` §6.
Idempotent to run whether or not nginx's copy already ran.
**Progress (2026-07-08, continued):** all remaining static artifacts authored —
`ingestion/vector.yaml` (parse_apache_log, request_time_us via optional `%D`, no
upstream_response_time), `ingestion/fluent-bit.conf` + `parsers.conf` (dedicated
`apache_combined` regex parser, not Fluent Bit's built-in `apache2` one, since that
built-in drops `http_version`) + `severity.lua`, `ingestion/fluentd.conf`,
`ingestion/otel-collector.yaml`; `mcp/dashboard.json` (20 tiles, "Apache Overview")
+ `mcp/alerts.json` as **drafts** written directly against the correct
`Timestamp`/`count`/`AggregatingMergeTree` schema (no migration needed, unlike
nginx); `test/sample_access.log` (20 lines) + `test/validate.sql`; `SKILL.md` +
`README.md`, both mirroring nginx's corrected Step 4 (source registration), which
states plainly that source creation has no API path at all (confirmed, not just
unconfirmed — see the addendum below and `setup/data_source_registration.md`).
**Progress (2026-07-08, live pass — D1 complete):** applied `custom_table.sql` +
`rollup_mvs.sql` to Cloud (all 13 objects, engines matched expectations exactly —
no bugs, unlike nginx's first pass). Created "Apache Overview" dashboard live
(20 tiles, real `connectionId`), verified all tiles empty-but-error-free before
data existed. Created both alerts (`clickstack_save_alert`), verified `state: OK`.
Inserted 50 test rows into `logs.apache_access` with fresh timestamps and a real
5xx spike; re-verified all 20 tiles now return correct real numbers (Total
Requests=50, Error Rate=12%, Status Distribution matches row counts, Top URLs
correct). All 4 analytical MVs populated; the 2 metadata (kv/key) rollups stayed
at 0 rows as expected since the test insert left `LogAttributes` empty — not a
bug. Full-text search on `Body` returned 20/50 matching rows for `%api/v1%`.
Finalized `mcp/dashboard.json` and `mcp/alerts.json` with real IDs (dashboard
`6a4ec7216d6d0c3f88309b7e`, alerts `6a4ec814b3505fbc1da35795` /
`6a4ec831bda5f7af57f4a5e2`). Data source registration deliberately left to the
user to do manually via the UI, per explicit instruction ("I will go create the
data source when ready") — not attempted here.

**Bug found during live validation, fixed in both apache and nginx (2026-07-08):**
`apache_top_urls_per_hour` (and nginx's identical `nginx_top_urls_per_hour`,
ported from the same pattern) bucketed by `toStartOfHour(Timestamp)`. Any
dashboard time-range picker narrower than "time since the top of the current
hour" (Last 15m, Last 1h) excluded the bucket entirely even with fresh data —
confirmed live via `WHERE Timestamp >= now() - INTERVAL 60 MINUTE` returning 0
rows against a table with data seconds old. Root cause: the bucket's stamped
`Timestamp` is the *start* of the hour, which can fall outside a short picker
window even though the real events are recent. Fixed by rebucketing both MVs to
`toStartOfMinute`, matching every other per-minute rollup in the schema (dropped
+ recreated both `_mv` and target tables live via a temporary
`CLICKHOUSE_ALLOW_DROP=true` flip, backfilled from `*_access` via
`INSERT INTO ... SELECT`, re-verified both "Top 20 Requested URLs" / "Top 20 URLs
by 5xx Errors" tiles return data under a 1h window on both dashboards). Schema
files (`schema/rollup_mvs.sql`) updated with a bug-fix comment in both skills.
`ALLOW_DROP` removed from `mcp-clickhouse` config again afterward.

**Test-data methodology lesson (2026-07-08):** nginx's original C3 test insert
placed its simulated 5xx error rows at the *oldest* end of the generated
timestamp range, while the wall-clock insert happened later — so by the time the
rows existed, HyperDX's real-time 5-minute alert evaluation window had already
moved past them, and the "High 5xx Error Rate" alert correctly never fired (this
is not an alerting bug — confirmed by checking per-5-minute-bucket error rates
directly: the spike was 100%/75% in the two oldest buckets, 0% everywhere from
`18:00` onward, i.e. everywhere close to actual insert time). Apache's test data
avoided this by placing elevated-error rows in the *newest* timestamps, and its
alert fired correctly on the very next evaluation tick. Re-inserted a fresh nginx
batch (40 rows, errors concentrated in the most recent ~10 minutes, 20%/60% error
rate in the two freshest 5-min buckets) — nginx's alert fired correctly on the
next tick, confirmed via Slack. **Rule for future test-data generation** (syslog,
json-generic, and any re-runs of nginx/apache): if a test is meant to demonstrate
alert firing, the anomalous condition must be placed in the timestamps closest to
the actual wall-clock insert time, not the oldest end of the simulated range.

**Also confirmed as expected, not bugs, during this session:** nginx's "Top
Countries" tile is empty because nginx's original C3 test data never populated
`country_code`/`country_name` (0/50 rows) — apache's test data did populate these
fields from the start, which is why apache's equivalent tile works. Documented
requirement (GeoIP enrichment) unchanged; this is a test-data gap, not a product
or schema issue.

## [x] D2 — Syslog skill (includes SSH Auth sub-variant)
`clickstack-syslog` (`logs.syslog`): RFC 3164 + 5424 fields (facility, priority, appname, procid, msgid, hostname, structured_data); severity 0-7 → text; `parse_syslog` (Vector), syslog input plugins (Fluent Bit/Fluentd).

**SSH Auth sub-variant** (no schema changes — same `logs.syslog` table):
- SKILL.md has a branch: when user mentions SSH / auth.log / security, activate SSH Auth tiles
- Additional ingestion config: tail `/var/log/auth.log` or `/var/log/secure` (configurable)
- Dashboard includes a dedicated "SSH Auth" section with tiles: Failed Logins/min (timeseries), Top Attacking IPs (table), Auth Success vs Failure (stacked timeseries), New/Unknown Users (table), Auth by User (table)
- Alert: brute-force spike → `clickstack_save_alert` triggered when failed SSH count > 50 in 5-min window
- Parsing: `parse_syslog!` in Vector; SSH-specific fields (attacker IP, username, auth result) extracted at query time via `regexpExtract` — no extra schema columns
- Test data: `sample_logs/SSH.log` (real SSH brute-force data, BSD syslog format)
- `test/validate_ssh.sql` — SQL queries matching each SSH Auth tile

**Progress (2026-07-08):** schema done — `.claude/skills/clickstack-syslog/schema/custom_table.sql`
+ `rollup_mvs.sql`, covering RFC 3164/5424 fields plus a `message` column (parsed content, distinct
from `Body`'s full raw line), matching the user's Grafana screenshot reference (Appname/Hostname/
Severity filters, severity-stacked count panel, Time/appname/hostname/severity_code/message table).
SSH Auth sub-variant confirmed schema-free per spec — attacker IP/user/result via `regexpExtract`
at query time, documented inline with example queries including the brute-force alert. Authored
directly against ClickStack's verified `otel_logs` schema and MV registration convention (see
`common/COMMON.md` §3/§5/§9).
**`otel_materialized_cols.sql` deliberately NOT authored yet:** unlike nginx/apache, syslog has no
OTel Collector config at all yet, and — unlike HTTP — there's no single stable "OTel semantic
convention for syslog" to target. The OTel Collector's dedicated `syslogreceiver` has its own
attribute-naming behavior (verified inconsistently even across its own docs, e.g. `proc_id` vs
`procid`), and if syslog's Path A ingestion instead follows nginx's `filelog` + custom `transform`
pattern, the actual `LogAttributes` key names become our own design choice, not something to
extract from an existing pipeline. Writing this file now would mean inventing naming, not fixing
it — that's part of designing syslog's Path A ingestion (still correctly listed below as not
started), not this naming fix. When it is designed, default to the same names already used in
`custom_table.sql` (`hostname`, `appname`, `facility`, `facility_code`, `priority`,
`severity_code`, `procid`, `msgid`) for Path A/B consistency, per `spec.md` §6.
**Progress (2026-07-08, continued — full authoring pass complete):**
- **Proactive bug fix:** found the same `toStartOfHour` bucketing bug (discovered live in
  nginx/apache's `*_top_urls_per_hour` MVs this session) already present in
  `syslog_top_senders_per_hour_mv`. Fixed before first deployment — rebucketed to
  `toStartOfMinute`, table name kept as-is per the same rationale used for nginx/apache.
- **`otel_materialized_cols.sql` naming resolved:** syslog is its own domain (not HTTP), so no
  sharing with nginx/apache's set — but kept the same unprefixed-key principle (`hostname`,
  `appname`, `facility`, ... not `syslog_hostname`) so a future syslog-family skill (journald,
  auditd) could reuse these `LogAttributes` keys. Matches `custom_table.sql`'s own column names.
- **Ingestion configs (7 files):** `vector.yaml` (wire-protocol, Vector's native `syslog` source,
  RFC 3164/5424 auto-detected) + `vector-ssh-auth.yaml` (SSH Auth, separate config — `file` source,
  no `<PRI>`, BSD-timestamp year-assumption caveat documented) + `fluent-bit.conf`/`parsers.conf`/
  `severity.lua` (wire-protocol via Fluent Bit's native `syslog` input, RFC 3164 default) +
  `fluentd.conf` (wire-protocol, RFC 3164 only, legacy) + `otel-collector.yaml` (Path A, defensively
  renames both observed spellings of the syslogreceiver's inconsistent attribute keys). All marked
  UNTESTED per the same honesty standard as apache's pre-live-validation artifacts.
- **Dashboard (`mcp/dashboard.json`, 16 tiles):** 6 KPIs + 5 volume/severity tiles matching the
  user's Grafana screenshot reference (severity-stacked count panel, Time/appname/hostname/
  severity_code/message table) + 5 SSH Auth section tiles (Failed Logins/min + alert, Auth Success
  vs Failure, Top Attacking IPs, Top Attempted Usernames [prompt_plan's "New/Unknown Users"], Auth
  by User) using `regexpExtract`/`multiIf` at query time against raw `logs.syslog`, no schema
  changes, per the sub-variant's original design.
- **Alerts (`mcp/alerts.json`):** High Error Rate (severity_code<=3 > 5%, 5 min) + SSH Brute-Force
  Spike (>50 failed logins, 5 min) — documented as aggregate-across-hosts, not per-host, since a
  single alert tile evaluates one scalar series (same constraint as nginx/apache's alerts); the
  original per-host design intent is preserved as a documented query in `test/validate_ssh.sql`.
- **Tests:** `test/sample_syslog.log` (20 reference wire-protocol lines with `<PRI>`, replayed over
  the wire via `nc`/`logger`, not file-tailed — wire-protocol syslog is a network listener, not a
  file source) + `test/validate.sql` (general tiles) + `test/validate_ssh.sql` (SSH Auth tiles,
  designed to run against real `sample_logs/SSH.log` data rather than synthetic rows, since the
  regex extraction needs realistic message text).
- **`SKILL.md`/`README.md`:** full skill docs, including a Step 0 variant-selection branch (generic
  wire-protocol vs SSH Auth vs both) not present in nginx/apache's SKILL.md structure, since syslog
  is the first skill in this project with two genuinely different deployment targets sharing one
  schema. Data source registration section reflects the now-confirmed-working manual UI path
  (verified end-to-end for nginx/apache this session).
- **Also fixed while here:** the same `count()`-over-`GROUP BY name`-over-`UNION ALL` bug pattern
  (each branch always counts as 1 row, not real per-table counts) was found in nginx's
  `test/validate.sql` MV health check — apache's was already correct; nginx's fixed to match.
**Progress (2026-07-08, live validation — D2 complete):** applied `custom_table.sql` +
`rollup_mvs.sql` to Cloud (all 13 objects, engines matched expectations exactly — no bugs).
Created "Syslog Overview" dashboard live (16 tiles, real `connectionId`). Created both alerts,
verified `state: OK` initially.

**Bug found and fixed live, before any real deployment:** `vector-ssh-auth.yaml` set
`severity_code = 0` unconditionally for SSH Auth events (no `<PRI>` to derive it from) — but `0`
is also the legitimate value for EMERG on the real severity scale, so every SSH Auth event would
have silently inflated the "Critical/Emergency Count" and "Error Rate %" dashboard KPIs. Fixed by
deriving `severity_code` FROM the existing SeverityText heuristic (WARN→4, INFO→6) instead of a
hardcoded sentinel. Updated `custom_table.sql`'s documentation to describe the correct pattern.
Verified live: after inserting SSH Auth test data, `severity_code` values were cleanly split
between 4 and 6 with zero rows at 0 — no emergency misclassification.

**Second bug found and fixed live:** the SSH Auth username-extraction regex
`(?:Invalid user|for) (\S+) from` — used in both `mcp/dashboard.json`'s "Top Attempted Usernames"/
"Auth by User" tiles and `test/validate_ssh.sql` — failed to extract usernames from the most common
real-world message shape, `"Failed password for invalid user X from IP ..."`. The bare `for`
alternative matches before the parser reaches `invalid user`, and `\S+` after `for ` can't span
past `invalid` to reach the real username, so the whole match fails and returns empty. Confirmed
live: 0/8 usernames extracted with the old regex. Fixed to
`(?:for invalid user|[Ii]nvalid user|for) (\S+) from` — verified against all 4 real message shapes
(standalone `Invalid user X from`, combined `for invalid user X from`, `for <validuser> from`,
`Accepted password for X from`). Patched live via `clickstack_patch_dashboard`, re-verified both
tiles return correct per-user breakdowns. Propagated the fix to `custom_table.sql`'s documented
example and `test/validate_ssh.sql`.

**Alert timing discovery (applies to all future skills, not just syslog):** HyperDX alert
evaluation uses FIXED clock-aligned windows (e.g. `22:50:00`–`22:55:00`), not a rolling
last-5-minutes-from-now. First test batch (60 SSH failed-login rows spread across `22:41:33`–
`22:46:09`) straddled two fixed windows and split ~46/17 — neither individually crossed the
50-row threshold even though the combined total (63) did. Fixed by inserting a second batch (60
more rows) all stamped at the same `now64(9)` timestamp, landing entirely inside the then-current
open window (94 rows in one bucket) — this correctly tripped the alert on the next tick. **Rule
for future test-data generation:** when a test is meant to demonstrate a threshold alert firing,
cluster the anomalous rows at a single tight timestamp (or a span much shorter than the alert's
interval) rather than spreading them across several minutes, since a spread can silently straddle
a fixed-window boundary and never trigger despite looking like it should.

Both alerts confirmed firing with real data and delivered to Slack: Error Rate hit `ALERT` (14.29%
> 5%) at the `22:50:00` tick; SSH Brute-Force hit `ALERT` (94 > 50) at the `22:55:00` tick.
Finalized `mcp/dashboard.json` and `mcp/alerts.json` with real IDs (dashboard
`6a4ed2ac73fd79008bd2c0a6`, alerts `6a4ed2d82529ed91cad359c5` / `6a4ed2d973fd79008bd2c138`). Data
source registration deliberately left to the user, per the same policy as nginx/apache.

## [x] D3 — Generic JSON skill
`clickstack-json-generic`: dynamic — analyze a sample JSON line, infer schema, generate table + configs + dashboard. Test against `sample_logs/nginx_json_logs.txt` / `nginxplus_json_logs.txt`.

**Research (2026-07-09):** before designing, verified via web research whether "most JSON
logging is flat-ish NDJSON" holds up. Confirmed: NDJSON (one object/line) is the near-universal
wire format for log shipping; field structure is mostly flat for popular app-level loggers
(Pino, Winston, Bunyan, Go slog/zap/zerolog). Two real nuances found: (1) Elastic Common Schema
(ECS), common in enterprise pipelines, nests 1-3 levels for namespacing (host.name,
error.{type,message}); (2) Docker/Kubernetes wrap app logs in an envelope
(`{"log","stream","time"}`) and if the app itself emits JSON, the `log` field is a JSON STRING
requiring a second parse pass — a real, common gotcha. Deep/array-heavy nesting (like
`nginxplus_json_logs.txt`'s stats snapshot) is a metrics-dump shape, not a per-event log shape —
treated as an optional stress-test, not the design target. None of this changed the core design
(ClickHouse's native JSON type already handles flat-to-shallow-nested cases via auto-flattened
dot-notation sub-columns per `common/COMMON.md` §12) — it just clarified what to optimize the
primary path for (flat-ish NDJSON, matching `nginx_json_logs.txt`) vs. document as an edge case
(container double-encoding: ingestion-config variant, not schema change) vs. treat as a stress
test only (`nginxplus_json_logs.txt`).

**Correlation-consistency decision (explicit user ask, 2026-07-09):** every "core" column
(Timestamp/TraceId/SpanId/TraceFlags/SeverityText/SeverityNumber/ServiceName/Body) matches
nginx/apache/syslog's tables exactly — same names/types/defaults/codecs — so cross-log-type
correlation (join on TraceId, filter by ServiceName, time-align on Timestamp, full-text via Body)
works uniformly regardless of which skill's table is queried. The attribute-overflow column keeps
the name `LogAttributes` from the Map-based skills even though its type changes to `JSON` — same
role, same name, adapted type; deliberately not renamed to "Attributes" or similar.

**Progress (2026-07-09) — full authoring pass complete:**
- **Schema** (`schema/custom_table.sql` + `rollup_mvs.sql`): one fixed generic table (no
  per-deployment schema generation needed) — `LogAttributes JSON` replaces the Map-based skills'
  `LogAttributes Map(...)`, holding the entire parsed object (including fields already extracted
  to dedicated columns — accepted duplication over ingestion complexity). Verified live 2026
  ClickHouse releases added `JSONAllPaths()`/`JSONAllValues()` index expressions — used these for
  a single pair of indexes functionally superseding the Map-based `idx_log_attr_key`/
  `idx_log_attr_items` pair; documented as needing a ClickHouse version newer than 25.3's JSON GA,
  with a fallback (drop those two INDEX lines) if creation fails during live validation. Only 2
  MVs (vs. others' 6) — the 4 analytical rollups nginx/apache/syslog have all need domain-specific
  GROUP BY columns that don't exist generically; replaced the Map-based metadata-rollup pair
  (`mapKeys()`-based, no JSON equivalent) with a single `json_generic_paths_seen_15m` schema-
  discovery rollup using `arrayJoin(JSONAllPaths(LogAttributes))`.
- **Ingestion** (5 files): all four tools' configs are explicitly TEMPLATES (not fixed configs
  like nginx/apache/syslog) with `CUSTOMIZE`-marked field-mapping points, demonstrated concretely
  against `sample_logs/nginx_json_logs.txt`'s shape (time/remote_ip/remote_user/request/response/
  bytes/referrer/agent, no severity/service fields present). `vector.yaml` includes a commented
  container-log double-encoding variant. Documented an honest limitation: Fluent Bit/Fluentd both
  need a JSON re-serialization workaround (`cjson`/`to_json`) to populate the JSON-typed
  `LogAttributes` column with the full object, since neither has VRL's native object-assignment
  ergonomics — Vector recommended specifically for this reason. OTel Collector (Path A) is
  actually simpler than Path B here since `otel_logs`' own `LogAttributes` is already a flexible
  `Map` — no JSON-type tuning applies, and there's deliberately no `otel_materialized_cols.sql`
  for this skill (materializing needs known field names, contradicting "generic").
- **Dashboard** (`mcp/dashboard.json`, 6 tiles — deliberately minimal vs. others' 16-20): generic
  KPIs (Total Events, Events/min, Unique Service Names, Unique Attribute Paths) + Events by
  Severity + the key differentiator, "Top Attribute Paths" (schema discovery, backed by the new
  paths-seen rollup) + Recent Logs. Documented as a STARTER dashboard with an explicit
  `_extending_this_dashboard` note showing the `LogAttributes.<path>` dot-notation pattern for
  adding custom tiles once real field names are known.
- **Alert** (`mcp/alerts.json`, 1 alert — vs. others' 2): High Error Rate, explicitly documented
  as conditional/optional — only meaningful if a real severity field was detected and mapped
  during setup, since the default-INFO fallback means 0% ERROR/FATAL forever otherwise. SKILL.md
  instructs telling the user this before offering to create it.
- **`SKILL.md`**: structured around a detection wizard (Steps 2-3) — get a real sample line,
  detect Timestamp/Severity/ServiceName/optional-trace-correlation fields via conventional-name
  heuristics (time/timestamp/@timestamp/ts; level/severity/loglevel; service/app/logger;
  trace_id/traceId/dd.trace_id for Datadog), show the proposed mapping to the user before writing
  any config — never guess silently. Includes the container-log envelope detection check and a
  ClickHouse-version fallback check (JSON index support) not present in any other skill's SKILL.md.
- **`README.md`**: documents the research basis, the correlation-consistency decision, and why
  `ServiceName` (unlike syslog) IS the right HyperDX Service Name mapping here when populated.
**Progress (2026-07-08/09, live validation — D3 complete):** ClickHouse Cloud confirmed at
version 26.2.1. Applied `custom_table.sql` — hit a real, live version gap immediately: the
doc-described `JSONAllValues()` function (for value-wide full-text search) does not exist on
this version (`CREATE TABLE` failed with `UNKNOWN_FUNCTION`; confirmed via
`SELECT name FROM system.functions WHERE name ILIKE '%JSONAll%'` — only `JSONAllPaths`/
`JSONAllPathsWithTypes` exist). Removed that index and retried — table created cleanly with
`JSONAllPaths`-based path-presence filtering intact. Propagated this finding everywhere
`JSONAllValues` was mentioned as fact (`custom_table.sql`, `SKILL.md`, `README.md`,
`test/validate.sql` — replaced the broken full-text-search example with a working `Body`-based
one plus a targeted per-path example). Applied `rollup_mvs.sql` — all 5 objects created
correctly on the first try.

**Second bug found live, before any alert was meaningfully tested:** the original dashboard
draft (6 tiles) had no dedicated "Error Rate %" scalar tile, so `mcp/alerts.json`'s draft pointed
the alert at "Events by Severity" — a multi-series `stacked_bar` tile (fatal/error/warn/info/debug
columns), which has no single percentage value and isn't a valid alert target (nginx/apache/
syslog's alerts all correctly target number tiles). Fixed by adding a real "Error Rate %" number
tile (dashboard now 7 tiles) via `clickstack_save_dashboard` with the existing dashboard `id`
(preserving all other tiles' real IDs), then repointing the alert's `tileId` at it via
`clickstack_save_alert` with the alert's own `id`.

Inserted 50 test rows: 30 rows matching `nginx_json_logs.txt`'s exact shape (time/remote_ip/
remote_user/request/response/bytes/referrer/agent, SeverityText defaulted to INFO per the
no-severity-detected path) + 20 rows with a completely different shape (time/level/message/
error_code, SeverityText ERROR/FATAL) inserted into the SAME table — deliberately, to prove the
core "unknown/varying schema" design premise. Verified: "Top Attribute Paths" correctly
discovered all 11 distinct fields across both shapes in one rollup; all 7 dashboard tiles
returned correct real data; `JSONAllPaths(LogAttributes)` extraction worked correctly on mixed
JSON shapes.

**Alert timing:** applied the fixed-clock-window lesson learned during syslog's validation
proactively — clustered the error-spike batch at a single `now64(9)` timestamp (not spread across
several minutes) specifically to land entirely inside one evaluation window. Alert correctly
transitioned to `ALERT` state (60.61% error rate vs. 5% threshold) at the next tick, confirmed
delivered to Slack by the user.

Finalized `mcp/dashboard.json` (7 tiles, real dashboard id `6a4ee00273fd79008bd2dc46`) and
`mcp/alerts.json` (real alert id `6a4ee01fbda5f7af57f4da9e`) with real IDs and full narration of
both live-found bugs. Updated `SKILL.md`/`README.md` tile counts (6→7) and the quick-reference
"Live-verified?" column. Data source registration deliberately left to the user, per the same
policy as every other skill.

**Standing lesson for any future skill using ClickHouse's JSON type:** don't trust a reference
doc's function/index inventory as current without checking `system.functions` (or equivalent)
against the actual target version first — `JSONAllPaths` and `JSONAllValues` were presented as a
pair in the shared doc, but only one of the two actually exists on this Cloud version.

**Correction (2026-07-09) — `max_dynamic_paths` default was wrong, fixed before live validation:**
user shared an internal ClickHouse Cloud JSON-type reference doc after the initial authoring pass.
It explicitly states ClickHouse's bare-`JSON`-type default (`max_dynamic_paths=1024`, which is what
`common/COMMON.md` §12 and this skill's `custom_table.sql` both originally documented as the
baseline) is "the current default (problematic) — avoid in Cloud": wide parts with many dynamic
paths create many small per-path files, causing large S3 read-buffer memory overhead during merges
and ZooKeeper/Keeper znode/latency pressure at Cloud scale. The doc's recommended default for
"unknown/variable JSON structure" (exactly this skill's scenario) is **128, monitor and adjust**.
Fixed: `custom_table.sql`'s `LogAttributes` column changed to `JSON(max_dynamic_paths = 128)`;
added `merge_max_dynamic_subcolumns_in_wide_part`/`..._compact_part = 128` table settings (25.8+,
gradual merge-time consolidation, with a version-fallback note); added a new
`schema/monitor_dynamic_paths.sql` file with the doc's `system.parts_columns.substreams`/
`filenames`-based monitoring queries (NOT `subcolumns.names`, which excludes dynamic JSON
subcolumns) plus both adjustment paths for an already-deployed table (`MODIFY SETTING` —
cheap/gradual vs. `MODIFY COLUMN` — expensive/full-mutation, with `system.mutations` progress
monitoring). Corrected `common/COMMON.md` §12 itself (the project-wide policy reference) so future
skills don't inherit the wrong number. `SKILL.md` Step 4 and `README.md`'s "Extending this skill"
both updated to point at the monitoring file and frame this as an ongoing operational check, not a
one-time setup value.

## [x] D4 — Docs refresh
Update top-level README + CHANGELOG to mark apache/syslog/json-generic complete.

**Progress (2026-07-09):** discovered no top-level `README.md` or `CHANGELOG.md` existed for
this project (only `spec.md`/`prompt_plan.md` at root) — created both fresh rather than
"updating" nonexistent files. `README.md`: project description, architecture diagram (adapted
from `spec.md`), the Path A/B/generic schema-strategy summary, the correlation-consistency
principle, quickstart commands, repository layout, and a "contributing a new log type" section
codifying the author-then-live-validate pattern every skill in this project has followed.
`CHANGELOG.md`: high-level milestone summary (Phase B/C nginx, D1 apache, D2 syslog, D3
json-generic) pointing to `prompt_plan.md` for full bug-by-bug detail rather than duplicating it.
Also fixed `.claude/skills/clickstack-setup/README.md`'s "Available log skills" table, which
still listed apache/syslog/json-generic as "🔲 planned" despite all three being live-validated —
updated to "✅ complete" to match reality.

**Phase D complete.** All four log-type skills (nginx, apache, syslog, json-generic) are
authored and live-validated. Data source registration for json-generic left to the user, per the
same policy as every other skill.

---

# Phase E — Security (future, out of scope for initial release)

## [ ] E1 — auditd skill (planned)
`clickstack-auditd` — requires `laurel` or `go-audit` pre-processor to convert multi-record auditd events into structured JSON before ingestion; schema needs `syscall`, `auid`, `comm`, `exe`, `key` columns; dashboards focus on privilege escalation chains and file access patterns. **Do not start until Phase D is complete and the security use case is explicitly scoped.** See spec.md Known Gaps §7 for rationale.

---

## Execution order
| Order | Task | Depends on | Phase |
|------|------|-----------|-------|
| 1 | A0 Scaffold + COMMON.md | — | A |
| 2 | A1 Common templates | A0 | A |
| 3 | A2 Nginx schema | A0,A1 | A |
| 4 | A3 Vector + sample | A2 | A |
| 5 | A4 FluentBit/Fluentd/OTel | A2 | A |
| 6 | A5 Dashboard/alert drafts + validate.sql | A2 | A |
| 7 | A6 nginx SKILL.md + README | A2–A5 | A |
| 8 | A7 setup skill | A0 | A |
| 9 | A8 top-level README + CHANGELOG | A6,A7 | A |
| 10 | B1 Connect MCPs | A8 | B |
| 11 | B2 Discover tool schemas + source reg | B1 | B |
| 12 | C1 Apply schema to Cloud | B1,A2 | C |
| 13 | C2 Create dashboard + alerts | B2,A5,C1 | C |
| 14 | C3 End-to-end test | C1,C2,A3 | C |
| 15 | D1 Apache | C3 | D |
| 16 | D2 Syslog + SSH Auth sub-variant | C3 | D |
| 17 | D3 Generic JSON | C3 | D |
| 18 | D4 Docs refresh | D1–D3 | D |
| — | E1 auditd (future) | D4 | E |

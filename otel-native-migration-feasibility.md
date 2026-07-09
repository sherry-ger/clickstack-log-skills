# Feasibility: Converting Raw Logs to ClickStack's Native `otel_logs` Format

Research note, 2026-07-08. Answers: can/should nginx/apache/syslog (and future log
types) write into the shared `otel_logs` table (Path A) instead of — or in addition
to — their own dedicated tables (Path B)? Is this a common-schema win worth chasing,
and should it be its own project or folded into current work?

## TL;DR

**Feasible, officially supported, and a real common-schema win — but not small, and
not free.** It should be a **separate follow-on project**, not an add-on task bolted
onto Phase D. Nginx is the natural pilot: two of the three artifacts it needs
(`otel-collector.yaml`, `otel_materialized_cols.sql`) already exist from Phase A, but
neither is production-ready, and the rollup MVs + dashboard would need a full rewrite
against the shared table. Apache/syslog have zero of this started.

## What "converting" actually means

Today every skill is **Path B**: a dedicated table (`logs.nginx_access`,
`logs.apache_access`, `logs.syslog`), typed columns, its own `ORDER BY`, its own
rollup MVs. "Converting to the ClickStack OTel format" means moving to **Path A**:
OTel Collector's `filelog` receiver parses each log type and writes into the single,
ClickStack-managed `otel_logs` table, with `ServiceName` (via a `resource` processor
setting `service.name`) distinguishing nginx rows from apache rows from syslog rows.
Parsed fields live in `LogAttributes` (a generic map) unless promoted to a
`MATERIALIZED` column.

Both paths are already documented as valid, coexisting options in `spec.md` and
`common/COMMON.md` §1 — this isn't a proposal to deprecate Path B, it's evaluating
whether to also build out Path A properly.

## The common-schema case (why this is worth doing)

- **`otel_logs` is pre-registered as a ClickStack source out of the box.** Every
  dedicated Path B table we've built (`nginx_access`, and apache/syslog once applied)
  needs a manual HyperDX UI registration step — confirmed in
  `setup/data_source_registration.md`: no MCP/REST tool can do this. `otel_logs`
  sidesteps that gap entirely for every log type at once.
- **One table, one search experience.** A user can free-text search or filter across
  nginx + apache + syslog + application logs in a single HyperDX view, instead of
  jumping between per-type sources/dashboards.
- **Materialized columns can be shared across log types.** If nginx and apache both
  populate the standard OTel key `http.response.status_code`, ONE materialized column
  (`http_status_code`) serves both — no duplication. This is a genuine "common schema"
  outcome that Path B structurally can't offer (each dedicated table has its own
  `status` column, no sharing possible).
- **Officially supported extension pattern**, confirmed via ClickHouse docs (not
  assumed): `ALTER TABLE otel_logs ADD COLUMN <name> <type> MATERIALIZED
  <mapExpr>` followed by `ALTER TABLE otel_logs MATERIALIZE COLUMN <name>` to backfill.
  Same mechanism ClickStack itself uses for its own `__hdx_materialized_k8s.*` columns.

## What it costs (the real tradeoffs)

1. **A concrete inconsistency already exists in this project that undercuts the
   "shared columns" benefit.** `common/COMMON.md` §13 documents generic,
   shareable names (`http_status_code`, `http_method`, `url_path`,
   `client_address`, `http_body_size`, `user_agent`) — but the actual nginx
   artifact, `clickstack-nginx/schema/otel_materialized_cols.sql`, ignores that and
   uses nginx-prefixed names (`nginx_status`, `nginx_method`, ...). As written today,
   apache could **not** reuse nginx's materialized columns even though both would
   populate the same OTel keys. This is a cheap, standalone fix worth doing before
   anything else, since it's the difference between "common schema" and "same table,
   still siloed columns."
2. **`otel_logs`' `ORDER BY` is fixed and shared.** It's
   `(toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)` — no room for a
   per-log-type secondary key the way Path B tables get (`status` for HTTP logs,
   `hostname` for syslog). Every log type's point-lookup/filter performance depends
   on `ServiceName` clustering alone; a materialized column doesn't change physical
   sort order unless you also touch the table's `ORDER BY`, which means altering a
   ClickStack-managed table's core definition — a bigger, riskier change than adding
   columns, and one that could conflict with future ClickStack-side schema updates.
3. **Compression/performance tradeoff is explicit and already documented** —
   `common/COMMON.md` §1 / `spec.md` §2 call this out: Path B gives "better query
   performance and compression" precisely because fields are typed columns, not map
   entries. Every field NOT promoted to a materialized column stays a `String` in a
   `Map(LowCardinality(String), String)`, with map-lookup overhead on every query
   that touches it (bloom_filter/set/minmax skip indexes on the dedicated table don't
   exist here — only the generic `mapKeys`/`LogAttributeItems` text indexes apply,
   and only if we add them per the pattern in `common/COMMON.md` §5).
4. **Rollup MVs need a full rewrite, not a port.** Every `SELECT ... FROM
   logs.nginx_access` in `rollup_mvs.sql` becomes `SELECT ...
   toUInt16OrDefault(LogAttributes['...']) ... FROM otel_logs WHERE ServiceName =
   'nginx'` (or off the materialized column, once it exists and is backfilled). Same
   analytical questions, different plumbing — the thinking transfers, the SQL doesn't.
5. **Dashboard tiles need the same rewrite** as the C1/C2 rollup migration we just did
   for the MV-naming-convention fix — same shape of work, applied again for a
   different reason.
6. **Type fidelity is weaker for structured fields.** `remote_addr` is `IPv4` in
   Path B; in `LogAttributes` it's a string (`client.address`), so anything relying
   on `IPv4`-specific functions (`IPv4NumToString`, CIDR matching, etc.) needs an
   explicit cast wrapped in the materialized column.
7. **syslog's dedicated `message` column (and its own full-text index) has no home.**
   It would become another materialized column with its own `text(tokenizer=...)`
   index added by hand — supported, but one more per-log-type customization on a
   shared table, not something `otel_logs` gives you by default.

## Effort estimate, per log type

| Artifact | Nginx | Apache | Syslog |
|---|---|---|---|
| OTel Collector config | Exists (`ingestion/otel-collector.yaml`, Phase A4) — not production-verified | Not started | Not started |
| Materialized columns | **Fixed 2026-07-08** — generic names (`http_status_code`, ...) + `MATERIALIZE COLUMN` backfill | **Done 2026-07-08** — identical file to nginx's, shares the same columns | Not started — no stable OTel semantic convention to target until Path A ingestion is designed; see D2 progress note in `prompt_plan.md` |
| Custom indexes on `otel_logs` (attribute/message full-text, point lookups) | Not started | Not started | Not started |
| Rollup MVs against `otel_logs` | Not started (current MVs target `logs.nginx_access`) | Not started | Not started |
| Dashboard rewrite | Not started | Not started | Not started |

Nginx and apache now share correctly-named materialized columns; the OTel Collector config,
custom indexes, rollup MVs, and dashboard rewrite are still the bulk of the work and remain
undone for all three. Syslog has no Path A artifacts at all, and can't get materialized columns
until its ingestion design settles on actual attribute names. This is realistically
comparable in size to redoing Phase A2/A5 + the C1/C2 live work per log type — not a
quick add-on.

## Recommendation

- **Don't fold this into Phase D.** Apache/syslog are mid-flight on Path B; adding a
  Path A rewrite now doubles their scope and blocks the "nginx is green, replicate the
  pattern" plan this project is built around.
- **Treat it as a separate, explicitly-scoped follow-on project** — e.g. "Path A
  hardening" — with **nginx as the pilot**, precisely because two of five artifacts
  already exist there (even if they need fixing). Success criteria: nginx logs
  queryable via `otel_logs` with parity to the existing `Nginx Overview` dashboard,
  before touching apache/syslog.
- **First, cheap, standalone step regardless of when this project starts:** fix the
  nginx materialized-column naming to match `common/COMMON.md` §13's generic scheme
  and add the missing `MATERIALIZE COLUMN` backfill statements. That's the one piece
  of this that's low-cost today and directly determines whether "common schema"
  across log types is actually achievable later, or whether each skill will keep
  reinventing its own prefixed columns on a table that was supposed to be shared.

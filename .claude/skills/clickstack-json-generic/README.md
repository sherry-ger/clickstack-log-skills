# clickstack-json-generic

End-to-end ingestion for arbitrary NDJSON application logs with an unknown
schema, using ClickHouse's native `JSON` type.

Invoke with: `ingest json logs`, `set up generic json logging`,
`clickstack json-generic`, or any similar phrase.

**Status:** schema + all drafts authored; **nothing has been applied to or
tested against live ClickHouse Cloud yet.** Treat every file here as correct
in intent, not yet proven.

---

## How this is different from nginx/apache/syslog

Those skills ship a fixed schema for one known log format, hand-typed per
field. This skill ships **one generic table schema**, created once per JSON source
under a name you pick (`logs.json_generic` by default; e.g. `logs.app_logs` for API
logs and `logs.auth_events` for SSO events). Its only domain-specific column is
`LogAttributes JSON`: the entire parsed log object, auto-split into typed
sub-columns by ClickHouse. The "dynamic" part is `SKILL.md`'s detection wizard. It
inspects a real sample line, decides which field maps to Timestamp, Severity,
ServiceName and trace context, proposes **type hints** for ID fields (request,
tenant, user, session, client IP) so they're real columns for joins and lookups,
then generates a customized ingestion config. Every object name is derived from the
table name, so one skill serves many sources. See `SKILL.md` for the full wizard and
`examples/` for two worked mappings.

---

## Research basis for this design

Before building, we researched whether "most JSON logging is flat-ish
NDJSON" holds up. It does, with two real nuances:
- **NDJSON (one object per line) is the near-universal wire format** for log
  shipping — confirmed across every logging ecosystem checked.
- **Field structure is mostly flat** for popular application loggers (Pino,
  Winston, Bunyan, Go `slog`/zap/zerolog) — matches `sample_logs/nginx_json_logs.txt`'s
  shape well.
- **Elastic Common Schema (ECS)**, common in enterprise pipelines, nests 1–3
  levels for namespacing (`host.name`, `error.{type,message}`).
- **Docker/Kubernetes wrap logs in an envelope** (`{"log": "...", "stream":
  "stdout", "time": "..."}`) — if the app itself emits JSON, that's a JSON
  string requiring a second parse pass. A real, common gotcha — handled as a
  documented ingestion-config variant, not a schema change (see
  `ingestion/vector.yaml`'s commented section).
- **Deep/array-heavy nesting** (like `sample_logs/nginxplus_json_logs.txt`'s
  stats snapshot) is a metrics-dump shape, not a per-event log shape — treated
  as an optional stress-test, not the design target.

ClickHouse's native `JSON` type (GA since 25.3) handles the flat-to-shallow-nested
common case natively via auto-flattened dot-notation sub-columns, which is why
the schema doesn't need to special-case ECS-style nesting — it just works.

---

## Correlation consistency with other skills

Every "core" column — `Timestamp`, `TraceId`, `SpanId`, `TraceFlags`,
`SeverityText`, `SeverityNumber`, `ServiceName`, `Body` — matches nginx/apache/
syslog's tables exactly (same names, types, defaults, codecs), so
cross-log-type correlation works uniformly: join on `TraceId`, filter by
`ServiceName`, time-align on `Timestamp`, full-text search via `Body`,
regardless of which skill's table you're querying.

`LogAttributes` also keeps its name from the Map-based skills — same role
(attribute overflow), only the type changes (`JSON` instead of
`Map(LowCardinality(String), String)`) to fit an unknown schema. This is a
deliberate choice: same name everywhere for anyone scanning schemas across
skills, even though the underlying type and query syntax differ
(`LogAttributes.path.to.field` dot notation for JSON vs `LogAttributes['key']`
bracket notation for Map).

---

## Prerequisites

- **ClickHouse Cloud** service running (HTTPS, port 8443), **version with
  `JSON` type support (25.3+ required; `JSONAllPaths` index support needs a
  more recent 2026 release — see below). Confirmed live on 26.2.1: `JSONAllPaths`
  exists, but the docs' companion `JSONAllValues` function does not (verify via
  `SELECT name FROM system.functions WHERE name ILIKE '%JSONAll%'` on your own
  instance) — full-text search over arbitrary attribute values has no
  dedicated index until that ships; see `schema/custom_table.sql`'s
  `idx_attrs_paths` comment for the fallback.**
- **mcp-clickhouse** connected with `CLICKHOUSE_ALLOW_WRITE_ACCESS=true`
- **ClickStack MCP** connected (optional — skill degrades gracefully without it)
- Run `clickstack-setup` first to validate connections and create the `logs` database

---

## Schema overview

### `logs.json_generic` (Path B — generic table)

| Column | Type | Notes |
|--------|------|-------|
| `Timestamp` | `DateTime64(9)` | Extracted from whatever field the detection wizard finds |
| `ServiceName` | `LowCardinality(String)` | Detected field, or a static per-deployment value |
| `SeverityText` | `LowCardinality(String)` | Defaults to `INFO` if no severity field is detected |
| `Body` | `String` | Original raw JSON line — full-text indexed |
| `TraceId` / `SpanId` | `String` | Only populated if trace-correlation fields are detected |
| `LogAttributes` | `JSON` | The entire parsed object — every field, auto-split into typed sub-columns |

**TTL:** 30 days (configurable — see `schema/custom_table.sql`)
**Indexes:** full-text on `Body`, `TraceId`; `JSONAllPaths` on `LogAttributes`
for path-presence filtering — a partial equivalent of nginx/apache/syslog's
Map-based `idx_log_attr_key`/`idx_log_attr_items` pair. The docs describe a
companion `JSONAllValues` for full-text search across every attribute value
(the other half of that equivalence), but **confirmed live it doesn't exist
yet on ClickHouse Cloud 26.2.1** — `Body`'s full-text index still covers raw-line
search, and known hot paths can get a targeted per-column index once
discovered (see `custom_table.sql`'s `idx_attrs_paths` comment).

### Materialized views

Only 2 (vs. nginx/apache/syslog's 6) — the other 4 analytical rollups those
skills have all `GROUP BY` domain-specific columns (status, request_uri, ...)
that don't exist generically here.

| MV | Engine | Feeds |
|----|--------|-------|
| `json_generic_events_per_min` | AggregatingMergeTree | Total Events, Events/min, Events by Severity tiles |
| `json_generic_paths_seen_15m` | SummingMergeTree | "Top Attribute Paths" schema-discovery tile — the JSON-type equivalent of the Map-based skills' key/value autocomplete rollups |

Once you know your real field names, add your own analytical rollups
following the same per-minute/`AggregatingMergeTree` pattern documented in
`common/COMMON.md` §9 — this skill deliberately doesn't guess at your schema.

---

## Ingestion paths

All four configs are **templates** with explicit `CUSTOMIZE` comments marking
exactly what changes per deployment — see `SKILL.md`'s detection wizard for
how those get filled in from a real sample line.

### Path B — Vector (recommended)

```bash
# Vector >= 0.57 (tested on 0.64.0) does not expand ${VAR} in config files, so
# credentials come from a secrets file built from the .env clickstack-setup wrote.
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
sudo install -m 600 -o vector clickstack-secrets.json /etc/vector/   # owner = the user Vector runs as

# Edit the `include:` path (CUSTOMIZE). Default /var/log/app/app.log.
export JSON_SERVICE_NAME=myapp   # optional; read at runtime by VRL get_env_var()

vector --config .claude/skills/clickstack-json-generic/ingestion/vector.yaml
```

Vector is recommended specifically because VRL's `parse_json` + native object
assignment cleanly populates the `JSON`-typed `LogAttributes` column with the
full original object in one step — Fluent Bit and Fluentd both need a
workaround for this (see their files' notes).

**Container-log double-encoding variant:** if your logs go through Docker/
Kubernetes and the app itself emits JSON, use the commented envelope-unwrapping
variant at the bottom of `vector.yaml` instead of the default config.

### Path B — Fluent Bit / Fluentd

See `ingestion/fluent-bit.conf` and `ingestion/fluentd.conf` — both work, but
carry an explicit caveat about `LogAttributes` population requiring extra
JSON re-serialization (`cjson` for Fluent Bit, `to_json` for Fluentd) since
neither tool has VRL's native object-assignment ergonomics.

### Path A — OTel Collector (shelved)

> **Shelved — not offered by the skill.** Path A sends to ClickStack's shared `otel_logs`
> table, which this project rejected (`spec.md` §2). The config passes `otelcol-contrib
> validate` on 0.167.0 but has never sent live data. Kept for reference only.


```bash
export CLICKSTACK_OTLP_ENDPOINT=https://abc123.us-east-1.aws.clickhouse.cloud:4318
export CLICKHOUSE_USER=clickstack_ingest   # insert-only user from clickstack-setup — never `default`
export CLICKHOUSE_PASSWORD=<password>
export JSON_LOG_PATH=/var/log/app/app.log
export JSON_SERVICE_NAME=myapp

otelcol-contrib --config .claude/skills/clickstack-json-generic/ingestion/otel-collector.yaml
```

Path A writes to `otel_logs`, not `logs.json_generic`. Simpler than Path B
here — `otel_logs`' own `LogAttributes` is already a flexible `Map`, so no
JSON-type tuning applies, and there's no `otel_materialized_cols.sql` for this
skill (materializing specific columns needs known field names, which
contradicts "generic").

---

## Dashboard — JSON Generic Overview (7 tiles)

Deliberately minimal — a STARTER dashboard, not a complete one. Live
validation found the original 6-tile draft had no dedicated "Error Rate %"
scalar tile, which meant the alert had nothing valid to point at — see
`mcp/dashboard.json`'s `_note` for the fix.

| Tile | Purpose |
|------|---------|
| Total Events, Events/min | Generic volume KPIs |
| **Error Rate %** | Scalar KPI backing the optional alert below |
| Unique Service Names, Unique Attribute Paths | Generic cardinality gauges |
| Events by Severity | Stacked bar — flat "INFO" bar if no severity field was mapped (expected, not a bug) |
| **Top Attribute Paths** | Schema discovery — shows which JSON fields actually exist in your data |
| Recent Logs | Raw event browsing |

Once you know your real fields (from "Top Attribute Paths"), add custom tiles
using `LogAttributes.<path>` dot notation — see `test/validate.sql`'s Section 2
for worked examples against `sample_logs/nginx_json_logs.txt`'s actual fields
(`remote_ip`, `request`, `response`, `bytes`, `agent`).

---

## Alert (optional)

| Alert | Condition | Window |
|-------|-----------|--------|
| High Error Rate | > 5% of events are ERROR/FATAL severity | 5 minutes |

Only useful if a real severity field was mapped during setup — otherwise
every event defaults to INFO and this alert never fires. `SKILL.md` tells the
user this explicitly before offering to create it.

---

## Data source registration (required for Search)

The skill registers `logs.json_generic` with `clickstack_save_source`, live-validated on managed
ClickStack 2026-12-15. Mappings: Timestamp → `Timestamp`, Body → `Body`, default search
(implicit) column → `Body`, Severity Text → `SeverityText`, Service Name → `ServiceName`
(unlike syslog, it does identify the emitting service here). No event-attributes mapping:
`LogAttributes` is a `JSON` column, not a Map.

Manual fallback (no MCP, or the tool errors): ClickHouse Cloud console → your service →
ClickStack/HyperDX tab → Team Settings → Sources → Add Source → `logs` database →
`json_generic` table → the mappings above.

---

## Manual execution (no MCPs)

1. **Schema:** run `schema/custom_table.sql` then `schema/rollup_mvs.sql` in
   the ClickHouse Cloud SQL editor. If the `idx_attrs_paths` (`JSONAllPaths`)
   index line fails, remove it and retry (older ClickHouse version).
2. **Dashboard:** create "JSON Generic Overview" in HyperDX UI using
   `mcp/dashboard.json` as reference (replace `<connectionId>` placeholders).
3. **Alert:** create in HyperDX UI using `mcp/alerts.json` as reference, only
   if a real severity field exists in your data.
4. **Ingestion:** customize the chosen config's CUSTOMIZE points for your
   actual field names, then deploy.

---

## Validation

```sql
-- Confirm rows are arriving
SELECT count(), max(Timestamp) FROM logs.json_generic;

-- Confirm MVs are populated
SELECT name, count() AS rows FROM system.tables
WHERE database = 'logs' AND name LIKE 'json_generic%';

-- Discover your real field names
SELECT attr_path, sum(count) AS occurrences
FROM logs.json_generic_paths_seen_15m
GROUP BY attr_path ORDER BY occurrences DESC LIMIT 50;
```

Run `test/validate.sql` via `mcp-clickhouse run_query` — Section 1 is generic
(works regardless of your schema), Section 2 has worked examples querying
`LogAttributes.<path>` against the reference sample's actual fields.

---

## Extending this skill

- **Domain-specific analytical rollups:** once you know your real fields, add
  MVs following the per-minute/`AggregatingMergeTree` pattern in
  `common/COMMON.md` §9 — e.g. a `json_generic_status_per_min` grouping by
  `LogAttributes.response` if your data has an HTTP-status-like field.
- **Monitor and adjust `max_dynamic_paths`:** the schema ships with
  `max_dynamic_paths = 128` (not ClickHouse's bare-type default of 1024,
  which an internal Cloud reference doc calls out as problematic at scale —
  see `common/COMMON.md` §12). Run `schema/monitor_dynamic_paths.sql`
  periodically to check actual path/file counts via `system.parts_columns`
  and decide whether to raise or lower the cap for your real data's path
  cardinality — that file also has the two adjustment options (cheap/gradual
  vs. expensive/immediate) for an already-deployed table.
- **Multiple JSON shapes in one deployment:** the generic schema handles
  inconsistent shapes fine (each row's paths are independent), but dashboard
  tiles built for one shape won't apply to others — consider separate
  `ServiceName` values per shape so you can filter cleanly.

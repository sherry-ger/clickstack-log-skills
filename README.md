# ClickStack Log Skills

A library of Claude Code skills that automate end-to-end log ingestion into
**ClickStack Cloud** (ClickHouse's managed observability platform). Each skill
covers one log type — point it at your logs, and it creates the ClickHouse
schema, materialized views, an ingestion config, a HyperDX dashboard, and
alerts, all via MCP.

## Status

| Skill | Status | Invoke with |
|-------|--------|-------------|
| `clickstack-nginx` | ✅ complete, live-validated — **two paths** (typed table + OTel gateway) | "set up nginx logs" |
| `clickstack-apache` | ✅ complete, live-validated | "ingest apache logs" |
| `clickstack-syslog` | ✅ complete, live-validated (incl. SSH Auth sub-variant) — **two paths** (typed table + OTel gateway) | "set up syslog" |
| `clickstack-json-generic` | ✅ complete, live-validated | "ingest json logs" |

"Live-validated" means schema, dashboard, and alerts were applied to real
ClickHouse Cloud and verified with test data — not just authored. See
`prompt_plan.md` for the full task-by-task history, including every bug found
during validation and how it was fixed.

Ingestion configs are validated separately. **Live-ingested as the insert-only user:** all 5
Vector configs (Vector 0.64.0), all 4 Fluent Bit configs (5.2.1), all 4 Fluentd configs (1.20),
and both Path C OTel gateways (otelcol-contrib 0.167.0). Fluent Bit and Fluentd have no SSH Auth
config; use Vector or Path C for that. The Path A `otel-collector.yaml` files are shelved and
only pass `validate`.

**Known gap:** registering a ClickHouse table as a HyperDX "data source" (
required for the Search tab to show anything) has no working MCP tool or REST
API today — it's a manual, one-time step per table via the HyperDX UI. This
looks like a bug in the managed ClickStack API, not an intentional limitation.

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                      Claude Code + Skills                   │
│                                                             │
│  ┌─────────────-─┐   ┌─────────────────────┐                │
│  │ mcp-clickhouse│   │ ClickStack MCP      │                │
│  │               │   │ (clickstack_*)      │                │
│  │ • run_query   │   │ • clickstack_       │                │
│  │ • list_dbs    │   │   save_dashboard    │                │
│  │ • list_tables │   │ • clickstack_       │                │
│  └──────┬───────-┘   │   save_alert        │                │
│         │            │ • clickstack_       │                │
│         │            │   list_sources      │                │
│         │            │ • clickstack_search │                │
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
┌────────┴──────────────────────────────────────────────────┐
│          Ingestion Layer                                  │
│                                                           │
│  Path B                              Path C               │
│  ┌────────┐ ┌───────────┐ ┌────────┐ ┌─────────────────┐  │
│  │ Vector │ │ Fluent Bit│ │Fluentd │ │ OTel Collector  │  │
│  └────────┘ └───────────┘ └────────┘ │ (gateway)       │  │
│       │           │           │      └─────────────────┘  │
│       ▼           ▼           ▼               ▼           │
│   logs.<type>  (typed columns)      logs.<type>_otel_logs │
│                                     (Body + LogAttributes)│
│          (user-deployed)                                  │
└───────────────────────────────────────────────────────────┘
```

### Ingestion paths

Two live, supported paths. Both write to a **dedicated per-log-type table** — never a shared one.

- **Path B (dedicated typed table)** — Vector / Fluent Bit / Fluentd → hand-typed columns per
  known field. Best query performance. Available in all four skills.
  - *nginx, apache, syslog:* typed columns per known field, `LogAttributes Map(...)` for overflow.
  - *json-generic:* one fixed table where `LogAttributes JSON` (ClickHouse's native
    semi-structured type) absorbs an entire unknown schema, auto-split into typed sub-columns.
- **Path C (dedicated OTel-shaped table)** — one OTel Collector gateway, one pipeline per log
  type, each ending in its own `clickhouse` exporter pointed at that type's own
  `<type>_otel_logs` table. Parsed fields live in `LogAttributes Map(...)`, not typed columns —
  a hard constraint of the exporter's fixed `INSERT` column list, not a design choice. Pick it
  when you want to standardize on OTel Collector as the ingestion agent across log types.
  **Live-validated for `clickstack-nginx` and `clickstack-syslog` today**; apache and
  json-generic repeat the same pattern in a future phase.
  - Parity varies by log type and is documented per skill: nginx's Path C drops 2 of 20
    tiles and substitutes one alert (no latency data in that pipeline), while syslog's
    reaches full 16-tile, both-alert parity. Syslog also proves the multi-pipeline shape —
    one collector running a `syslog` TCP receiver and a `file_log` tail into one table.

**Path A (OTel-native, shared `otel_logs` table) was researched and shelved — not offered.**
Writing every log type through ClickStack's managed OTLP endpoint into the one shared `otel_logs`
table is feasible and officially supported, but was rejected: everything from every log type
lands in a single table, which is a known bad outcome to manage. The research is preserved in
`otel-native-migration-feasibility.md` and the decision in `spec.md` §2; each skill keeps its
Path A `ingestion/otel-collector.yaml` for institutional memory only. No skill presents it as an
option. These configs pass `otelcol-contrib validate` on 0.167.0 but have never sent live data. Note Path C does *not* inherit Path A's cross-log-type search or trace-correlation
benefit — it has the same `Body`+`LogAttributes` shape, just per-log-type tables.

Every skill's core columns (`Timestamp`, `TraceId`, `SpanId`, `SeverityText`,
`SeverityNumber`, `ServiceName`, `Body`, `LogAttributes`) are identical in name,
type, and default across the whole project — see `common/COMMON.md` §6 — so
cross-log-type correlation (join on `TraceId`, filter by `ServiceName`,
time-align on `Timestamp`) works the same way regardless of which skill's
table you're querying.

## Using these skills in Claude Code

### How Claude Code finds them

Claude Code auto-discovers **project-local skills**: any directory under
`.claude/skills/` containing a `SKILL.md` with YAML frontmatter (`name`,
`description`) is automatically available the moment you open this repo in
Claude Code — no install step, no registration command. This is already true
for this repo today; the five skills here (`clickstack-setup` +
the four log-type skills) just work as soon as you `cd` into it and start a
Claude Code session.

**Using these skills in a different project:** project-local skills are
scoped to the repo they live in. To use them elsewhere, copy the relevant
`.claude/skills/clickstack-*` directories AND `common/` (the shared
conventions/templates every skill reads) into the target repo's `.claude/skills/`
and `common/` respectively — the skills reference `common/COMMON.md` by
relative path, so it needs to travel with them. Packaging these as a proper
Claude Code **plugin** (installable across projects without copying files) is
a documented future option — see `spec.md`'s "Distribution note" — but isn't
set up yet; today, copying the directories is the supported path.

### How to invoke a skill

Two ways, both work:

1. **Natural language** — just describe what you want in a normal message,
   using language close to a skill's trigger phrases (each skill's `SKILL.md`
   frontmatter lists several). Claude Code matches your request against every
   available skill's `description` and invokes the right one automatically.
   No special syntax needed.
2. **Explicit slash-style invocation** — type `/<skill-name>` (e.g.
   `/clickstack-nginx`) to invoke a specific skill directly, bypassing
   automatic matching. Useful when you know exactly which skill you want and
   don't want to rely on phrasing.

Either way, once invoked, the skill's `SKILL.md` runbook takes over — it
interviews you for the details it needs (log file path, retention period,
service name, etc.), then executes the schema/dashboard/ingestion setup steps
itself via the connected MCP servers.

### Trigger phrases by skill

| Skill | Try saying |
|-------|-----------|
| `clickstack-setup` | "set up clickstack", "connect clickstack" |
| `clickstack-nginx` | "set up nginx logs", "ingest nginx access logs" |
| `clickstack-apache` | "ingest apache logs", "set up apache logs" |
| `clickstack-syslog` | "set up syslog", "ssh auth logs", "ssh brute force detection" |
| `clickstack-json-generic` | "ingest json logs", "unknown schema json logs" |

(Full trigger-phrase lists are in each skill's `SKILL.md` frontmatter.)

## Quickstart

```bash
# 1. Connect both MCP servers and validate the environment
# (in Claude Code): "set up clickstack"

# 2. Run any log skill — it interviews you, then builds everything
#    (nginx and syslog ask which ingestion path you want first — B, C, or both)
# (in Claude Code): "set up nginx logs"
# (in Claude Code): "ingest apache logs"
# (in Claude Code): "set up syslog"
# (in Claude Code): "ingest json logs"

# 3. Deploy the generated ingestion config on your log-producing host
#    Path B (Vector >= 0.57; credentials via a secrets file, see the skill README):
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
vector --config .claude/skills/clickstack-nginx/ingestion/vector.yaml
#    Path C (nginx and syslog today):
otelcol-contrib --config .claude/skills/clickstack-nginx/ingestion/otel-gateway.yaml
otelcol-contrib --config .claude/skills/clickstack-syslog/ingestion/otel-gateway.yaml

# 4. Register the table as a HyperDX data source (manual, see "Known gap" above)
#    One registration per table — running both nginx paths means two
# ClickHouse Cloud console → your service → ClickStack/HyperDX tab →
# Team Settings → Sources → Add Source
```

See `.claude/skills/clickstack-setup/README.md` for detailed MCP connection
instructions, and each skill's own `README.md` for its specific schema,
dashboard, and ingestion details.

## Repository layout

```
.
├── spec.md                  # Full project specification
├── prompt_plan.md           # Task-by-task build log — every bug found and fixed
├── README.md                # This file
├── common/
│   ├── COMMON.md             # Cross-skill conventions: schema, severity mapping,
│   │                         #   codecs, indexes, JSON type policy, MV registration
│   ├── enrichment/           # GeoIP / user-agent enrichment SQL, shared across skills
│   └── templates/            # Jinja2 templates for common MV/ingestion patterns
├── setup/
│   ├── mcp_tool_schemas.md          # Verified clickstack_* MCP tool parameter shapes
│   ├── data_source_registration.md  # Full investigation of the data-source-registration gap
│   └── test_dashboard.json          # Schema-discovery scratch dashboard (Task B2)
├── sample_logs/              # Real-world test data for each log type
└── .claude/skills/
    ├── clickstack-setup/      # Meta-skill: connect MCPs, validate environment
    ├── clickstack-nginx/      # schema/ ingestion/ mcp/ test/ SKILL.md README.md
    ├── clickstack-apache/     # (same structure)
    ├── clickstack-syslog/     # (same structure, plus an SSH Auth sub-variant)
    └── clickstack-json-generic/  # (same structure, plus a schema-detection wizard)
```

Every `clickstack-*` skill directory follows the same internal shape:
`schema/` (table + materialized view DDL), `ingestion/` (Vector/Fluent
Bit/Fluentd/OTel Collector configs), `mcp/` (dashboard + alert definitions),
`test/` (sample data + validation queries), `SKILL.md` (the assistant-facing
runbook), `README.md` (the human-facing reference).

In `clickstack-nginx` and `clickstack-syslog`, files carrying both paths are distinguished
by an `otel_gateway_` prefix — `schema/otel_gateway_table.sql`,
`schema/otel_gateway_rollup_mvs.sql`, `ingestion/otel-gateway.yaml`,
`mcp/otel_gateway_dashboard.json`, `mcp/otel_gateway_alerts.json` are Path C; the
unprefixed equivalents are Path B. The similarly-named `ingestion/otel-collector.yaml` is
the **shelved Path A** config, not Path C.

## Contributing a new log type

1. Read `common/COMMON.md` first — schema conventions, severity mapping,
   codec/index rules, and the JSON-vs-Map type policy apply to every skill.
2. Copy an existing skill's directory structure as a starting point — nginx
   for a fixed-schema HTTP-like log, json-generic for an unknown-schema log.
3. Author the schema and all artifacts first (matching the "Phase A" pattern
   in `prompt_plan.md`), then apply to live ClickHouse Cloud and validate with
   real test data before considering it complete — every skill in this
   project has found at least one real bug during live validation that static
   authoring alone didn't catch.
4. Update this file's status table and `.claude/skills/clickstack-setup/README.md`'s
   skill table when done.

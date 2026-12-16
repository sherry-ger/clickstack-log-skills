# ClickStack Log Skills

A library of Claude Code skills that automate end-to-end log ingestion into
**ClickStack Cloud** (ClickHouse's managed observability platform). Each skill
covers one log type — point it at your logs, and it creates the ClickHouse
schema, materialized views, an ingestion config, a HyperDX dashboard, and
alerts, all via MCP.

## Status

| Skill | Status | Invoke with |
|-------|--------|-------------|
| `clickstack-nginx` | ✅ live-validated — Vector, Fluent Bit, Fluentd, OTel gateway | "set up nginx logs" |
| `clickstack-apache` | ✅ live-validated — Vector, Fluent Bit, Fluentd | "ingest apache logs" |
| `clickstack-syslog` | ✅ live-validated (incl. SSH Auth) — Vector, Fluent Bit, Fluentd, OTel gateway | "set up syslog" |
| `clickstack-json-generic` | ✅ live-validated — Vector, Fluent Bit, Fluentd | "ingest json logs" |
| `clickstack-security` | ✅ live-validated on a planted attack — 2 detection rules (refreshable MVs), IOC index, entity timeline | "clickstack security", "hunt an IP" |

"Live-validated" means schema, dashboard, and alerts were applied to real
ClickHouse Cloud and verified with test data — not just authored. See
`prompt_plan.md` for the full task-by-task history, including every bug found
during validation and how it was fixed.

Every agent config was live-ingested as the insert-only user and checked for parity: the
same input through each agent produces identical typed columns in the same table (Phase K,
2026-12-15; Vector 0.64.0, Fluent Bit 5.2.1, Fluentd 1.20, otelcol-contrib 0.167.0). Where agents
differ outside the typed columns (syslog, json-generic), the skill's README lists it. Fluent Bit
and Fluentd have no SSH Auth config; use `vector-ssh-auth.yaml` or the OTel gateway.

**Data source registration (resolved 2026-12):** registering a table as a HyperDX data source
(needed for the Search tab and bare-text search) now works through the ClickStack MCP's
`clickstack_save_source`. Each skill does it automatically. Tested paths:
`POST /api/v2/sources` returned HTTP 404 (2026-07); the Cloud OpenAPI spec had `GET` only on
`.../clickstack/sources` (2026-07); `clickstack_save_source` create + update succeeded with no
error (2026-12-15). The beta control-plane `POST .../clickstack/sources` was not needed and
not tested. Details: `.claude/skills/clickstack-setup/README.md`.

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
│  ┌────────┐ ┌───────────┐ ┌────────┐ ┌─────────────────┐  │
│  │ Vector │ │ Fluent Bit│ │Fluentd │ │ OTel Collector  │  │
│  └────────┘ └───────────┘ └────────┘ │ (gateway)       │  │
│       │           │           │      └─────────────────┘  │
│       └───────────┴─────┬─────┴───────────────┘           │
│                         ▼                                 │
│   logs.<type>: canonical otel_logs schema                 │
│   Body + LogAttributes + typed MATERIALIZED columns       │
│          (user-deployed)                                  │
└───────────────────────────────────────────────────────────┘
```

### One table per log type

Every skill creates one table, `logs.<type>`, on ClickStack's canonical `otel_logs` schema
(`common/schema/otel_logs_base.sql`), and **every agent writes that same table**. So there is
one dashboard, one alert set and one HyperDX source per log type, whichever agent you run.

- **Parsed fields** go into `LogAttributes` under OTel semantic-convention keys
  (`http.response.status_code`, `client.address`, ...). json-generic flattens nested JSON
  into dot keys (`user.geo.cc`).
- **Hot fields** become typed `MATERIALIZED` columns computed from those keys (`status
  UInt16`, `request_time Float32`, `client_ip IPv6`, `ssh_auth_result`, ...). Dashboards,
  alerts and numeric filters (`status:>=500`) use them. Agents never write them.
- **Rollups:** HyperDX autocomplete rollups on every table; per-log-type analytical rollups;
  and an `<table>_ip_hourly` rollup (RunReveal's design) for IP/CIDR hunting on every table
  with a client IP.
- **Why this shape:** the OTel `clickhouse` exporter can only write `otel_logs` columns, and
  HyperDX's attribute features (facets, autocomplete, row panel) are built for them. Using
  it everywhere removed the old split between a typed table for Vector/Fluent Bit/Fluentd and
  a separate `<type>_otel_logs` table for the OTel gateway.
- **Not offered:** shipping everything to ClickStack's shared `otel_logs` table via the
  managed OTLP endpoint. It works, but mixes every log type in one table.

Conventions (columns, indexes, codecs, MV rules, severity mapping): `common/COMMON.md`.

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
| `clickstack-security` | "detection rules", "credential stuffing detection", "hunt an IP", "entity timeline" |

(Full trigger-phrase lists are in each skill's `SKILL.md` frontmatter.)

## Quickstart

```bash
# 1. Connect both MCP servers and validate the environment
# (in Claude Code): "set up clickstack"

# 2. Run any log skill — it interviews you, then builds everything
#    (each asks which agent you run; they all write the same table)
# (in Claude Code): "set up nginx logs"
# (in Claude Code): "ingest apache logs"
# (in Claude Code): "set up syslog"
# (in Claude Code): "ingest json logs"

# 3. Deploy the generated ingestion config on your log-producing host
#    Vector >= 0.57 (credentials via a secrets file, see the skill README):
python3 common/scripts/write_vector_secrets.py --out clickstack-secrets.json
vector --config .claude/skills/clickstack-nginx/ingestion/vector.yaml
#    or the OTel Collector gateway (nginx and syslog):
otelcol-contrib --config .claude/skills/clickstack-nginx/ingestion/otel-gateway.yaml
otelcol-contrib --config .claude/skills/clickstack-syslog/ingestion/otel-gateway.yaml

# 4. Register the table as a HyperDX data source: the skill does this with
#    clickstack_save_source. Manual fallback: ClickHouse Cloud console → your
#    service → ClickStack/HyperDX tab → Team Settings → Sources → Add Source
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
│   │                         #   codecs, indexes, JSON type policy, MV rules
│   ├── schema/               # otel_logs_base.sql — the canonical table; otel_traces.sql — spans
│   ├── ingestion/            # otel-traces-gateway.yaml — OTLP JSON files → logs.otel_traces
│   ├── scripts/              # ingest user, Vector secrets, MV DEFINER lint
│   ├── enrichment/           # GeoIP / user-agent enrichment SQL, shared across skills
│   └── templates/            # Jinja2 templates for common MV/ingestion patterns
├── sample_logs/              # Real-world test data for each log type
├── tools/loggen/             # Deterministic multi-source log generator (see its README)
└── .claude/skills/
    ├── clickstack-setup/      # Meta-skill: connect MCPs, validate environment
    ├── clickstack-nginx/      # schema/ ingestion/ mcp/ test/ SKILL.md README.md
    ├── clickstack-apache/     # (same structure)
    ├── clickstack-syslog/     # (same structure, plus an SSH Auth sub-variant)
    ├── clickstack-json-generic/  # (same structure, plus a schema-detection wizard)
    └── clickstack-security/   # schema/ rules/ queries/ mcp/ test/ — detections + hunting over logs.*
```

Every `clickstack-*` skill directory follows the same internal shape:
`schema/` (table + materialized view DDL), `ingestion/` (Vector/Fluent
Bit/Fluentd/OTel Collector configs), `mcp/` (dashboard + alert definitions),
`test/` (sample data + validation queries), `SKILL.md` (the assistant-facing
runbook), `README.md` (the human-facing reference).

`schema/custom_table.sql` is an `ALTER TABLE` adding the skill's typed MATERIALIZED columns
to the base table; `schema/rollup_mvs.sql` holds its rollups. `ingestion/otel-gateway.yaml`
(nginx, syslog) is the OTel Collector config; it writes the same table as the other agents.

## Contributing a new log type

1. Read `common/COMMON.md` first — the canonical table, typed-column pattern, severity
   mapping, index rules and the MV `DEFINER` rule apply to every skill. Run
   `python3 common/scripts/lint_mv_definer.py` before applying SQL.
2. Copy an existing skill's directory structure as a starting point — nginx
   for a fixed-schema HTTP-like log, json-generic for an unknown-schema log.
3. Author the schema and all artifacts first (matching the "Phase A" pattern
   in `prompt_plan.md`), then apply to live ClickHouse Cloud and validate with
   real test data before considering it complete — every skill in this
   project has found at least one real bug during live validation that static
   authoring alone didn't catch.
4. Update this file's status table and `.claude/skills/clickstack-setup/README.md`'s
   skill table when done.

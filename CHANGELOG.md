# Changelog

High-level milestones. For the full task-by-task history — every bug found
during live validation and exactly how it was fixed — see `prompt_plan.md`.

## 2026-12-15 — Phase K: one canonical table per log type

- Every skill now creates one table on ClickStack's canonical `otel_logs`
  schema (`common/schema/otel_logs_base.sql`), and every agent — Vector,
  Fluent Bit, Fluentd and the OTel Collector gateway — writes it. The old
  split (hand-typed table for the agents, separate `<type>_otel_logs` table
  for the gateway) and its duplicate dashboards, alerts and sources are gone.
- Parsed fields live in `LogAttributes` under OTel semantic-convention keys;
  hot fields are typed MATERIALIZED columns computed from them.
  json-generic flattens nested JSON into dot keys; its native-`JSON` table
  is kept as an opt-in variant.
- Added `idx_timestamp` minmax to the base schema (raw-SQL time filters now
  prune) and RunReveal-style `<table>_ip_hourly` rollups for IP/CIDR hunting.
- Every MV runs as `clickstack_mv_definer`; a missing DEFINER caused
  half-written inserts in K3. `common/scripts/lint_mv_definer.py` checks it.
- Parity-tested per skill: the same input through each agent produced
  identical typed columns.

## 2026-07-09 — D3: clickstack-json-generic complete

- Added `clickstack-json-generic`: ingestion for arbitrary NDJSON logs with
  an unknown schema, using ClickHouse's native `JSON` type instead of
  per-field typed columns. Includes a detection wizard (`SKILL.md`) that
  inspects a real sample line and proposes Timestamp/Severity/ServiceName/
  trace-correlation field mappings before generating an ingestion config.
- Researched real-world JSON logging shapes before designing (NDJSON is
  near-universal; most app-level loggers are flat-to-shallow-nested; ECS
  nests 1-3 levels; Docker/K8s double-encode JSON inside a log envelope).
- Live validation found the shared `max_dynamic_paths` reference doc's
  recommended default (128, not ClickHouse's own 1024) was correct and
  needed applying retroactively; also found `JSONAllValues()` (described in
  the same doc as a full-text-search index) doesn't exist on this ClickHouse
  Cloud version (26.2.1) — removed it, kept `JSONAllPaths()`.
- Live validation also caught a design bug: the original dashboard had no
  scalar "Error Rate %" tile, so the alert had no valid target. Fixed by
  adding the tile and repointing the alert — confirmed firing with real data.
- `common/COMMON.md` §12 corrected project-wide (was documenting 1024 as an
  acceptable default; now documents 128 with the full rationale).

## 2026-07-08 — D2: clickstack-syslog complete (includes SSH Auth sub-variant)

- Added `clickstack-syslog`: one schema (`logs.syslog`) serving both
  wire-protocol syslog (RFC 3164/5424 over UDP/TCP) and an SSH Auth
  sub-variant (direct `/var/log/auth.log` tail, no `<PRI>` prefix).
- Live validation found and fixed a real bug proactively before deployment:
  the `*_top_senders_per_hour` MV used `toStartOfHour` bucketing (the same
  bug just found live in nginx/apache — see below), fixed before this
  skill's first deployment.
- Live validation found a second bug: `vector-ssh-auth.yaml` defaulted
  `severity_code` to 0 for SSH events, which collides with EMERG on the real
  severity scale — every SSH Auth event was silently inflating the
  Critical/Error dashboard KPIs. Fixed to derive `severity_code` from the
  existing SeverityText heuristic instead.
- Found and fixed a username-extraction regex bug in the SSH Auth dashboard
  tiles (`(?:Invalid user|for)` matched the bare word "for" before reaching
  "invalid user" on combined message lines, returning empty usernames).
- Discovered a project-wide finding: HyperDX alerts evaluate fixed
  clock-aligned windows, not a rolling "last N minutes" — test data must
  land entirely inside one such window to reliably cross a threshold.

## 2026-07-08 — D1: clickstack-apache complete

- Added `clickstack-apache`: mirrors the nginx pattern for Apache combined
  log format, correct from the start (all lessons from nginx's live
  validation — settings, indexes, MV bucketing convention — applied
  proactively rather than needing a live fix).
- Live validation found the same `toStartOfHour` MV-bucketing bug already
  present in nginx (see below) had been copied into apache's schema too —
  fixed in both skills, live, via a temporary `CLICKHOUSE_ALLOW_DROP` flip.

## 2026-07-07/08 — Phase B/C: clickstack-nginx complete, MCP environment validated

- Connected and validated both MCP servers (`mcp-clickhouse`,
  managed ClickStack MCP) against live ClickHouse Cloud.
- Discovered and documented live `clickstack_save_dashboard`/
  `clickstack_save_alert` parameter schemas (undocumented in HyperDX's own
  docs) — recorded in `setup/mcp_tool_schemas.md`.
- Added `clickstack-nginx`: full schema, dashboard, alerts, ingestion
  configs. Live validation found and fixed several real bugs:
  `LowCardinality(UInt16)` is invalid in ClickHouse (numeric types can't be
  LowCardinality); a "Total Requests" tile used `count()` instead of
  `sum(count)` (counted grouped rows, not real requests); a `formatDateTime`
  bug used POSIX `%M` (month) where MySQL-convention `%i` (minutes) was
  intended.
- Investigated and documented the ClickStack data-source-registration gap:
  no MCP tool and no working REST API to register a table as a HyperDX
  source — concluded this is a likely bug/rollout gap in the managed
  service (self-hosted HyperDX has full CRUD on sources), not an
  intentional limitation. See `setup/data_source_registration.md`.
- Established the project's common-schema principle (`common/COMMON.md` §6):
  every skill's core columns are named/typed identically for cross-log-type
  correlation — fixed a materialized-column naming bug in nginx's Path A
  support that violated this before it was formalized.

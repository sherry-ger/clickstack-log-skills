---
name: clickstack-security
description: >
  Add security detection and threat hunting on top of the logs the other
  clickstack-* skills ingest. Creates logs.detections (a searchable HyperDX log
  source), detection rules as refreshable materialized views
  (credential_stuffing, sensitive_action_after_new_ip_login), an IOC index
  (logs.ioc_index: entity → source → hour, fed by one MV per log table), a
  cross-table logs.entity_events view, and two hunting queries (ioc_hunt.sql,
  entity_timeline.sql). Trigger phrases: "clickstack security", "detection
  rules", "credential stuffing detection", "account takeover detection",
  "hunt an IP", "IOC hunt", "threat hunting clickhouse", "entity timeline",
  "security detections clickstack"
---

# clickstack-security

Detections and hunting in SQL over the `logs.*` tables the ingestion skills create. The rules
hold their own logic, run inside ClickHouse every 5 minutes, and write hits to
`logs.detections`. HyperDX searches that table, pivots from it to traces and alerts on it (Step 8, one inline
alert per rule).

**Status (2026-12-15, J7): live-validated against a loggen account-takeover run (seed 47).**
- `ioc_hunt.sql` for the attacker IP returns per-source counts and first/last-seen timestamps
  that equal the raw tables (auth_events 401, nginx_access 482, app_logs 81).
- `entity_timeline.sql` for the compromised admin reads, in order: stuffing → success →
  pii/bank reads → export → export job.
- Each rule found exactly its ground-truth entity. There were 0 false positives across 24 h,
  including the crawler and NAT decoys. Without the login↔action tie, rule 2 would have
  fired on 18 NAT users.
- Re-running a refresh wrote 0 rows. The refresh status shows no exception.
- `tools/loggen/verify.py --security` checks all of the above on any run.

Read `common/COMMON.md` before touching this skill.

---

## Step 1 — Check prerequisites

- **mcp-clickhouse** with write access (`CLICKHOUSE_ALLOW_WRITE_ACCESS=true`). Run
  `clickstack-setup` first if it isn't connected.
- **The log tables:** at least `logs.auth_events` (rule 1, rule 2) and `logs.app_logs`
  (rule 2), created by clickstack-json-generic (`examples/auth_events.*`, `examples/app_logs.*`).
  `logs.nginx_access`, `logs.apache_access` and `logs.syslog` are optional extras.
  List what exists:
  ```sql
  SELECT name FROM system.tables WHERE database = 'logs'
    AND name IN ('auth_events','app_logs','nginx_access','apache_access','syslog');
  ```
- **The MV definer user:** `clickstack_mv_definer` (SELECT, INSERT ON logs.*). It exists if any
  ingestion skill ran. Every MV here, rules included, carries
  `DEFINER = clickstack_mv_definer SQL SECURITY DEFINER`.
- **ClickStack MCP** (optional) for Step 6. Without it, print the source JSON for the user to
  enter in the HyperDX UI.

## Step 2 — Tables

Run in order:
1. `schema/detections.sql`
2. `schema/ioc_index.sql`
3. `schema/sensitive_endpoints.sql`. Ask the user for their sensitive routes first. The seed
   rows are the loggen endpoint catalog; replace them with the user's `(method,
   endpoint-template, category)` triples. Categories: `pii`, `bank`, `export` (rule 2 fires on
   `export`).

## Step 3 — Entity mapping → ioc_index MVs + entity_events view

`schema/entity_map.json` says which column of each table holds each entity (ip, user,
username, tenant, session, request_id, trace_id, summary). Keep only tables that exist (Step 1),
add any other table with entity columns, then render:

```bash
python3 .claude/skills/clickstack-security/schema/render_entity_sql.py --tables auth_events,app_logs,nginx_access
```

Apply each statement (they end with `;`). It renders:
- `logs.<table>_ioc_mv`, one MV per table into `logs.ioc_index`;
- `logs.entity_events`, a UNION ALL view across the tables.

**Existing data:** the MVs index only rows inserted after they're created. To index history,
note the time the MVs were created, then render with `--backfill '<that time>'` and run only
the `INSERT` statements, once. Anything older than the cutoff is backfilled; anything newer
came through the MVs.

**Changing the mapping later:** MVs: `DROP VIEW logs.<table>_ioc_mv`, then re-apply. The view:
`DROP VIEW logs.entity_events`, then re-apply. The renderer emits `IF NOT EXISTS`, because
mcp-clickhouse refuses `CREATE OR REPLACE`.

## Step 4 — Detection rules

Apply `rules/credential_stuffing.sql` and `rules/sensitive_action_after_new_ip_login.sql`.
Each file's header holds its logic, thresholds and tuning. Before applying:
- Remove the `syslog` / `apache_access` branches from `credential_stuffing.sql` if those tables
  don't exist. The MV fails to create against a missing table.
- Set `lookback`. 24 h suits test replays and demos. In steady production use ~1 h (plus the
  60-min follow window for rule 2); the anti-join makes overlap safe.
- Rule 2's `baseline` (24 h demo → 14–30 days in production) and `trigger_categories`.

Both rules refresh every 5 minutes, starting at creation. They append only `(entity,
window_start)` keys not already present, so a hit is written once, with `Timestamp` = the
first time it was detected.

## Step 5 — Validate

Run `test/validate.sql` as an admin:
- the objects exist;
- the refreshes succeed with an empty `exception`;
- a forced refresh writes 0 rows (idempotent);
- the ioc lookup uses the primary key;
- the index matches the raw table.

To prove true and false positives on planted data, use loggen:

```bash
python -m tools.loggen --config tools/loggen/examples/incidents.yaml --seed 47 --out out/sec
python -m tools.loggen.load --run out/sec
python -m tools.loggen.verify --run out/sec --security   # waits for the next refresh
python -m tools.loggen.cleanup --run out/sec             # deletes the run's detections too
```

## Step 6 — Register `logs.detections` as a HyperDX log source

Take `mcp/detections_source.json` and replace:
- `<connectionId>` (from `clickstack_list_sources` → connections);
- `<traceSourceId>` (the otel_traces source, or drop the key).

Then pass the non-`_` keys to `clickstack_save_source`. Check with `clickstack_search` on the
new source: `LogAttributes.rule_id:"credential_stuffing"`.

## Step 7 — Hunt

Run both queries with mcp-clickhouse `run_query` `params`, or `clickhouse-client --param_<name>`.
- `queries/ioc_hunt.sql`: `entity_type` (ip | user | username), `entity`, `start`, `end`.
  Statement 1 is the per-source summary from `ioc_index`; statement 2 drills into the raw rows
  of the hours found.
- `queries/entity_timeline.sql`: `entity_type` (ip | user | username | tenant | session |
  request_id | trace_id), `entity`, `start`, `end`. Keep the range to the incident.

Typical flow:
1. Start from a detection row.
2. Hunt its IP with `ioc_hunt`.
3. Run the timeline for the user it compromised.
4. Open the export's `trace_id` in HyperDX.

## Step 8 — Alerts on detections

Take each entry of `mcp/alerts.json`, replace `<detectionsSourceId>` (Step 6) and `<webhookId>`
(`clickstack_get_webhook`), strip the `_` keys, and pass it to `clickstack_save_alert`. That
gives one inline alert per rule: count of the rule's rows > 0 in 5 minutes. The logic stays
in the rule SQL; the alert only counts new rows.

Because `Timestamp` is the first-detection time and each key is written once, an alert fires in
exactly one 5-minute window per new detection and resolves at the next evaluation. Latency
from evidence landing to ALERT is at most 10 minutes (one rule refresh plus one alert window).

To live-fire both alerts, load only the tables the rules read:

```bash
python -m tools.loggen --config tools/loggen/examples/attack_now.yaml --out out/attack
python -m tools.loggen.load --run out/attack --targets auth_events,app_logs
python -m tools.loggen.cleanup --run out/attack        # full cleanup also deletes the detections
```

---

## Fallback behaviour

| Situation | Action |
|---|---|
| A mapped table doesn't exist | Drop it from `--tables` (and from rule 1's branches) |
| No `auth_events`-style table | Rules don't apply; ioc_index / entity_events still work for the tables you have |
| ClickStack MCP unavailable | Print `mcp/detections_source.json` for manual entry in HyperDX |
| `CREATE OR REPLACE` refused | Expected (mcp-clickhouse guard); use DROP + CREATE as in Step 3 |
| Refresh `exception` non-empty | Run the rule's SELECT (the part after `AS`) by hand to see the error |

## Quick reference — files in this skill

| File | Purpose |
|---|---|
| `schema/detections.sql` | `logs.detections`: otel_logs core columns + rule columns, RMT on (rule_id, entity, window_start) |
| `schema/ioc_index.sql` | `logs.ioc_index`: AggregatingMergeTree, sorted by (entity_type, entity, hour, source) |
| `schema/sensitive_endpoints.sql` | Endpoint template → category, user-editable, seed rows |
| `schema/entity_map.json` | Per-table entity columns |
| `schema/render_entity_sql.py` | Map → ioc MVs, backfill, entity_events view |
| `rules/credential_stuffing.sql` | Rule 1 (refreshable MV) |
| `rules/sensitive_action_after_new_ip_login.sql` | Rule 2 (refreshable MV) |
| `queries/ioc_hunt.sql` | Index summary + raw drill-down |
| `queries/entity_timeline.sql` | Ordered events for one entity across tables |
| `mcp/detections_source.json` | HyperDX log source for detections |
| `mcp/alerts.json` | One inline alert per rule (count > 0, 5 min) |
| `test/validate.sql` | Post-install checks (admin) |

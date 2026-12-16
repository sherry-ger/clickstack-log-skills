# clickstack-security

Detection rules and threat hunting in plain ClickHouse SQL, over the `logs.*` tables the
ingestion skills create.
- Two rules (credential stuffing, a sensitive action after a login from a new IP) run as
  refreshable materialized views every 5 minutes. They write hits to `logs.detections`, which
  HyperDX treats as an ordinary log source (search, facets, trace pivot, alerts).
- An IOC index (`logs.ioc_index`) answers "where has this IP / user / username been?" from a
  few granules, over any time range.
- A cross-table view (`logs.entity_events`) gives the ordered kill chain for any entity.

## Architecture

```mermaid
flowchart LR
    subgraph raw["log tables (ingestion skills)"]
        A[logs.auth_events]
        P[logs.app_logs]
        N[logs.nginx_access]
        S[logs.syslog / apache_access]
    end
    A & P & N & S -- "&lt;table&gt;_ioc_mv (per insert)" --> I[(logs.ioc_index<br/>entity → source → hour)]
    A & P & N & S -. UNION ALL view .-> E[logs.entity_events]
    SE[(logs.sensitive_endpoints)] --> R2
    A & S & N --> R1[rule_credential_stuffing<br/>REFRESH EVERY 5 MINUTE]
    A & P --> R2[rule_sensitive_action_after_new_ip_login<br/>REFRESH EVERY 5 MINUTE]
    R1 & R2 -- APPEND, new keys only --> D[(logs.detections)]
    D --> H[HyperDX source 'detections'<br/>search · trace pivot · alerts]
    I --> Q1[queries/ioc_hunt.sql]
    E --> Q1
    E --> Q2[queries/entity_timeline.sql]
```

## Quickstart

```bash
# Tables (via mcp-clickhouse or clickhouse-client, in order)
schema/detections.sql  schema/ioc_index.sql  schema/sensitive_endpoints.sql

# Per-table index MVs + entity_events view, for the tables you have
python3 .claude/skills/clickstack-security/schema/render_entity_sql.py \
    --tables auth_events,app_logs,nginx_access > /tmp/entity.sql   # apply each statement

# Rules (edit the header parameters first)
rules/credential_stuffing.sql  rules/sensitive_action_after_new_ip_login.sql

# Prove it on planted data
python -m tools.loggen --config tools/loggen/examples/incidents.yaml --out out/sec
python -m tools.loggen.load --run out/sec
python -m tools.loggen.verify --run out/sec --security
python -m tools.loggen.cleanup --run out/sec
```

Full walkthrough: `SKILL.md`.

## Design notes

**Why refreshable MVs for rules.** A plain MV sees only the inserted block, so it can't count
failures over 10 minutes or join a login to a later export. A refreshable MV runs the whole
SELECT on a schedule. Each rule lives in one file of SQL; no service runs beside ClickHouse.

**Exactly-once detections.** Each refresh reads a lookback window and skips
`(entity, window_start)` keys already in `logs.detections`. As a result:
- re-runs and overlapping windows append nothing;
- `Timestamp` stays the first-detection time, so an alert on "new rows in 5 min" fires once.

`ReplacingMergeTree` on `(rule_id, entity, window_start)` is the safety net. It's partitioned
by `window_start`, so duplicates always share a partition and can merge.

**credential_stuffing** (per IP, 10-min window):
- Thresholds: failures ≥ 20, distinct usernames ≥ 10, failure ratio ≥ 0.9, over IdP logins
  (`auth_events`) and SSH attempts (`syslog`).
- The username and ratio terms reject an office NAT: volume alone flags it, but it has many
  real users and mostly successes.
- Edge 401s on login paths are corroboration only: they carry no username.

**sensitive_action_after_new_ip_login.** Fires on a success from an IP the user hasn't used
in the baseline (the user must have a baseline at all), followed within 60 min by an `export`
action tied to that login by **IP or session**. The tie matters: on the loggen data, dropping
it fires on 18 NAT-decoy users, whose background exports come from their usual IP. With the
tie, only the attacker fires.

**ioc_index vs `{table}_ip_hourly`.**
- `ioc_index` keys on the entity as text, across all tables and entity types, with exact
  first/last seen.
- The per-table `ip_hourly` rollups stay the tool for CIDR ranges: their IPv6 keys are
  range-scannable.

**Cleanup.** `tools/loggen/cleanup.py`:
- rebuilds `ioc_index` one `source` at a time (it's shared across tables);
- skips refreshable MVs in its rollup rebuild;
- deletes the run's detections only on a full cleanup. After a partial `--targets` cleanup,
  leftover evidence would be re-detected with a new Timestamp and re-fire alerts.

**Alerts.** One inline HyperDX alert per rule (`mcp/alerts.json`): the count of that rule's
rows > 0 in a 5-minute window. Detections are written once, at their first-detection time, so
each alert fires for one window per new hit and resolves by itself. Live-fire with
`tools/loggen/examples/attack_now.yaml`.

## Known limits

- **Cold-start accounts:** rule 2 doesn't flag a login by a user with no baseline.
- **Thresholds fixed per refresh:** a burst that first crosses the thresholds mid-window is
  reported with the counts at that refresh; later, fuller counts for the same window aren't
  re-reported.
- **Granule pruning:** `ioc_index` lookups are primary-key range reads. Granule pruning only
  shows once a part holds more than one 8192-row granule; a 24 h test run indexes ~7.4k rows.
- **`system.view_refreshes`** needs a grant the ingest and loggen users don't have, so refresh
  health is checked as admin (`test/validate.sql`).

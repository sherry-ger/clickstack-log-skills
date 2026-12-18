# Demo runbook: logging use case (30 min of content)

The call is 60 min. Intro and Q&A belong to the presenter; this runbook covers the 30 min of
content. Every tenant, person, domain and IP in the data is fictional (`.example` domains,
RFC 5737 and 10.0.0.0/8 addresses).

## Agenda

| Slot | Min | Segment | Storyline file |
|---|---|---|---|
| C+0 | 3 | **Context:** the ingest you ran beforehand (show and tell), one table per log type, the Service Overview dashboard, alerts as code | (this file, below) |
| C+3 = **S** | 12 | **A. Incident investigation:** a 5xx alert is firing and Claude finds the cause cold | [storylines/incident.md](storylines/incident.md) |
| S+12 | 8 | **C. Attack story:** the credential-stuffing detection, the IOC hunt, the attack timeline, the trace | [storylines/attack.md](storylines/attack.md) |
| S+20 | 5 | **B. Scale and cost:** a 1-second lookup on 250M rows, plus the sizing story | [storylines/scale.md](storylines/scale.md) |
| S+25 | 2 | **Buffer** | |

**C** = when content starts. **S** = when storyline A starts (C + 3 min). Fix **S** in UTC
before the call, because every command below is relative to it.

## The day before: onboarding show and tell

"Your app" is already logging: `tools.loggen.tail` (started 2026-12-17, detached) writes
`out/onboard/live/api.ndjson` and `jobs.ndjson`, 16:00Z history plus new lines in real time until
2026-12-18 22:00Z. Check it with `pgrep -f tools.loggen.tail`; if it's gone, restart it with
`nohup .venv/bin/python -m tools.loggen.tail --run out/onboard --streams api,jobs --to out/onboard/live > out/onboard/tail.log 2>&1 &`.

If you dry-ran this before (and dropped `logs.app_logs_onboard`), first stop that Vector and
`rm -rf out/app_logs_onboard`: a leftover `ship/data` checkpoint makes Vector resume near the
end of the files and skip the 16:00Z history.

In a fresh terminal (**tab A**) run the ingest once and leave the session open for the call:

```
/clickstack-json-generic table app_logs_onboard, my logs are out/onboard/live/api.ndjson and out/onboard/live/jobs.ndjson
```

Accept the proposed mappings and the job fields. Say yes to the Service Overview (6b) and both
alerts, pick Vector, and **yes to "start the collector now" (8b)**. The run ends with rows
landed, a populated dashboard and the first log patterns. Vector keeps tailing overnight, so the
onboard dashboard is live on the call. Never use `app_logs` (the demo table) or `json_generic`.
Use **tab B** (a fresh `claude`) for the storyline prompts.

The laptop sleeping overnight is fine: the appender and Vector catch up on wake.

## Pre-demo timeline

**Friday 2026-12-18:** the call is at 11:00 PT with ~10 min of intro, so content starts at 11:10
and **S = 11:13 PT (19:13Z)**. A pre-call sync runs from 10:00, so all prep happens 9:30–9:50 and
nothing is needed during the sync. If the intro length changes, set S = content start + 3 min
**before generating**. Once the replay runs, S is fixed.

Run from the repo root in zsh. Set S once:

```zsh
S=2026-12-18T19:13:00Z          # storyline A start, UTC (11:13 PT)
at() { date -u -j -f "%Y-%m-%dT%H:%M:%SZ" -v"$1" "$S" +%Y-%m-%dT%H:%M:%SZ; }
END=$(at +30M)                  # data, and the spike, run until S+30 min
echo "attack streams in at $(at -30M), alert check at $(at -15M), data/spike end $END"
```

Generate and replay can start any time before S−30: the data is dated relative to S, so an early
replay streams the attack and the spike in live at the same moments. Starting early also leaves
time to regenerate if the replay dies (don't reload after S−15).

| Friday (PT) | Rel. to S | Step | Done when |
|---|---|---|---|
| 9:30 | S−103 | **Keep the Mac awake:** `caffeinate -dis -t 10800 &` (3 h, covers to 12:30). The 2026-12-16 dry run lost 35 min when the laptop slept mid-prep. | |
| 9:30 | | **Onboarding still live:** `pgrep -f tools.loggen.tail` and `pgrep -f "ship/vector.yaml"` each print a PID (restart commands under "The day before"). | Two PIDs |
| 9:30 | | **Pre-flight.** In tabs A and B, `/mcp` shows `clickstack` and `mcp-clickhouse` connected. Ask Claude: *"list the ClickStack sources"*. The service wakes if it was idle. | 15 sources, including `app_logs`, `app_logs_onboard` and `App Logs (scale, 250M)` |
| 9:30 | | **Alerts baseline.** Open the Alerts tab. | Every project alert is `OK`. The only ones in ALERT belong to other projects (`6a83ab20…`, `6a87599e…`, `6a87599f…`, `6a8759a3…`) |
| 9:30 | | **Pause the second detection rule** so the demo shows one detection. Ask Claude: *"Use mcp-clickhouse to run `SYSTEM STOP REPLICATED VIEW logs.rule_sensitive_action_after_new_ip_login`, then show me system.view_refreshes for logs."* (The ClickStack MCP can't disable an alert; pausing the rule silences both its detections and its alert. Use REPLICATED: on ClickHouse Cloud a plain `STOP VIEW` pauses only the replica that ran it.) | `rule_sensitive_action_after_new_ip_login` status `Disabled`; `rule_credential_stuffing` `Scheduled` |
| 9:40 | ≤ S−30 | **Set S, then generate the data** (first block below). It's silent for ~2 s. Don't press any key until the prompt returns. | It prints `run … → out/demo_incident {…}` |
| 9:40 | ≤ S−30 | **Start the replay** (second block below) in its own terminal tab and leave it running. Rows dated up to now load in ~15 s; the rest, including the attack (from S−30) and the spike, stream in as their time comes, until S+30. | It prints `follow: N lines to feed until 2026-12-18T19:43:00Z`, then a progress line every minute |
| 9:45 | | **Warm the scale table.** In the scale tab, search for any `request_id` once. | Results come back in ~1 s |
| 9:45 | | **Open the tabs** (below). Terminal font large. | |
| 10:00 | | Pre-call sync. Leave the laptop alone. | |
| after sync, by 10:58 | S−15 | **Confirm both alerts.** Alerts tab: *"Service Overview — app_logs 5xx error rate"* (`6b21b7ac…`) is in ALERT. *"Security — credential_stuffing"* (`6b21eb6c…`) fired around S−20 (~10:53) and has a Slack message (it returns to OK one tick later, as designed). Re-run both `pgrep`s; the replay tab is still printing progress. | 5xx `ALERT`; credential_stuffing has an ALERT entry in its history |
| 10:58 | | Clear the storyline Claude session in tab B (`/clear`). Optionally repeat the scale search so its cache is fresh. | |
| 11:00 / 11:10 / 11:13 | S | Call starts / content (Context) / storyline A | |

```zsh
# 1. Generate (Friday 9:40, ≤ S−30): silent for ~2 s
.venv/bin/python -m tools.loggen --config tools/loggen/examples/demo_incident.yaml \
    --end "$END" --out out/demo_incident
```

```zsh
# 2. Replay (right after), in its own tab: wait for the `follow:` line
.venv/bin/python -m tools.loggen.load --run out/demo_incident --targets app_logs,traces,auth_events --follow
```

- **Never add `nginx` to `--targets`.** The deploy spike would trip the nginx 5xx alert.

- **Why `--follow`:** the run ends at S+30, so the spike is still going during the demo. With
  `--follow`, no row dated in the future ever exists. A cold Claude in the dry run noticed
  future-dated rows and said so.
- **The replay died or was interrupted:** Ctrl-C it, run cleanup (see Reset), then regenerate
  with `END=$(at +31M)` and restart it. Reloading identical files within an hour is silently
  deduplicated, and `load` refuses to; a new `--end` gives new data. Any reload leaves alert
  history that doesn't match the data, and a cold Claude flagged that in the dry run. Avoid
  reloading after S−15.
- **credential_stuffing never fired:** check `logs.detections` has a row for 203.0.113.200.
  If it does, the attack segment still works from step 2 (the detections search).
- **Alert not in ALERT by S−5:** go ahead anyway. Open storyline A on the Service Overview
  error-rate tile instead of the Alerts tab; the investigation doesn't depend on the alert.

## Tabs to open (left to right)

1. **Alerts:** https://hyperdx.clickhouse.cloud/alerts
2. **Service Overview — app_logs:** https://hyperdx.clickhouse.cloud/dashboards/6b21b7a5f6b94c9b375cec18
   (last 1h)
3. **Search, app_logs:** https://hyperdx.clickhouse.cloud/search?source=6b20b0670ec4261177152538
4. **Search, detections:** https://hyperdx.clickhouse.cloud/search?source=6b21c30331fe1d22e5e64421 (last 1h)
5. **Search, App Logs (scale, 250M):** https://hyperdx.clickhouse.cloud/search?source=6b22e429863447399ef00f45.
   Check that the source dropdown says **"App Logs (scale, 250M)"** (in the rehearsal it had
   reverted to app_logs and the lookup found nothing). Set the time range to
   **Nov 29 00:00 – Dec 16 00:00 UTC**; the table holds no recent data.
6. **Service Pulse app:** https://hyperdx.clickhouse.cloud/apps/6b246a032595842301050828 (last 1h)
7. **Service Overview app:** https://hyperdx.clickhouse.cloud/apps/6b24699a225d2ee32097ef14 (backup, if asked for a plainer view)
8. **Terminal tab A:** the onboarding session from the day before. **Tab B:** Claude Code for the storyline prompts.

## Context segment (3 min, C+0)

Show your pre-run ingest (show and tell): scroll tab A, open its onboard Service Overview link
(live since last night), then tabs 2 → 1 → 3. Talking points:
- **The ingest, one step:** "here are my log files." The json-generic skill read them, proposed
  the field mappings and typed columns, created the table, rollups, dashboard and alert, wrote
  the collector config, started it, and showed the first log patterns. Same session, no YAML
  hand-written.
- **The dashboard:** req/s, error rate, p50/p95/p99 and 5xx % by endpoint, top tenants,
  slowest requests (a row opens its trace), job queue and failures. Service and Tenant filters
  at the top narrow every tile.
- **The eye candy:** open the Service Pulse app (tab 6): "same table, built as a ClickStack App."
  The heat map shows the three employees endpoints turning red at the yellow deploy marker
  while bank_accounts stays dark. Don't explain it yet; storyline A does.
- **One table per log type** (nginx, apache, syslog, app JSON, auth) on ClickStack's
  canonical otel_logs schema. Typed columns are pulled out of the JSON, and every source is
  searchable in HyperDX.
- **The dashboard and alert came out of the same Claude skill run that built the table.**
  Nobody hand-wrote the error-rate alert.
- **The alert is firing right now.** Hand off to storyline A.

## Reset (after the call)

First stop the replay with Ctrl-C in its tab, or wait for it to exit at S+30. Then:

```zsh
.venv/bin/python -m tools.loggen.cleanup --run out/demo_incident     # full: rows AND detections
python3 common/scripts/ship_local.py stop --work out/app_logs_onboard/ship   # onboarding Vector
pkill -f tools.loggen.tail                                           # onboarding appender
```

Then restart the paused rule. Ask Claude: *"Use mcp-clickhouse to run `SYSTEM START REPLICATED VIEW
logs.rule_sensitive_action_after_new_ip_login` and then `SYSTEM START VIEW` on the same view."* Both are
needed if a plain `STOP VIEW` was ever run too: each stop only clears with its own start (2026-12-18).

| Check | Expected |
|---|---|
| `cleanup` output | 0 rows left for the run in every touched table and rollup, detections included |
| `system.view_refreshes` | both rules `Scheduled` |
| Alert `6b21b7ac4fa01c869eb45e17` after the next 5-min tick | `OK` |
| Alerts tab | All project alerts `OK` |

If cleanup is skipped, the replay stops at S+30 and the alert resolves by itself on the next
tick after that. The rows stay in the tables until the 30-day TTL. **Don't skip the
`SYSTEM START … VIEW`:** a paused rule stays paused.

**The scale table is kept** until it's explicitly dropped: 250M rows, 107.75 GiB, TTL 90 days
(the first partitions drop around 2027-02-27). To remove it:

```zsh
.venv/bin/python -m tools.scale.drop --table app_logs_scale    # as clickstack_scale
```

Then delete the HyperDX source `6b22e429863447399ef00f45` ("App Logs (scale, 250M)").

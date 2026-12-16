# Demo runbook: logging use case (30 min of content)

The call is 60 min. Intro and Q&A belong to the presenter; this runbook covers the 30 min of
content. Every tenant, person, domain and IP in the data is fictional (`.example` domains,
RFC 5737 and 10.0.0.0/8 addresses).

## Agenda

| Slot | Min | Segment | Storyline file |
|---|---|---|---|
| C+0 | 3 | **Context:** one table per log type, the Service Overview dashboard, and alerts as code | (this file, below) |
| C+3 = **S** | 15 | **A. Incident investigation:** a 5xx alert is firing and Claude finds the cause cold | [storylines/incident.md](storylines/incident.md) |
| S+15 | 10 | **B. Scale and cost:** live queries on 250M rows, plus the sizing story | [storylines/scale.md](storylines/scale.md) |
| S+25 | 2 | **Buffer.** Optional security pointer (below) | |

**C** = when content starts. **S** = when storyline A starts (C + 3 min). Fix **S** in UTC
before the call, because every command below is relative to it.

## Pre-demo timeline

Run from the repo root in zsh. Set S once:

```zsh
S=2026-12-18T18:13:00Z          # storyline A start, UTC
at() { date -u -j -f "%Y-%m-%dT%H:%M:%SZ" -v"$1" "$S" +%Y-%m-%dT%H:%M:%SZ; }
END=$(at +30M)                  # data, and the spike, run until S+30 min
echo "load at $(at -25M), alert check at $(at -15M), data/spike end $END"
```

| When | Step | Done when |
|---|---|---|
| S−60 | **Keep the Mac awake:** `caffeinate -dis -t 7200 &`. The 2026-12-16 dry run lost 35 min when the laptop slept mid-prep. | |
| S−60 | **Pre-flight.** `/mcp` in Claude Code shows `clickstack` and `mcp-clickhouse` connected. Ask Claude: *"list the ClickStack sources"*. The service wakes if it was idle. | 14 sources, including `app_logs` and `App Logs (scale, 250M)` |
| S−60 | **Alerts baseline.** Open the Alerts tab. | Every project alert is `OK`. The only ones in ALERT belong to other projects (`6a83ab20…`, `6a87599e…`, `6a87599f…`, `6a8759a3…`) |
| S−25 | **Start the incident replay** in its own terminal tab (command below) and leave it running. Past rows load in ~15 s; later rows stream in as their time comes, until S+30. | It prints `follow: N lines to feed until <S+30>`, then a progress line every minute |
| S−15 | **Confirm the alert.** Alerts tab: *"Service Overview — app_logs 5xx error rate"* (`6b21b7ac4fa01c869eb45e17`). | State `ALERT`; the Slack message has arrived |
| S−10 | **Warm the scale table.** In the scale tab, search for any `request_id` once. | Results come back in ~1 s |
| S−5 | **Open the tabs** (below). Terminal font large; clear the Claude Code session (`/clear`). | |

```zsh
.venv/bin/python -m tools.loggen --config tools/loggen/examples/demo_incident.yaml \
    --end "$END" --out out/demo_incident
.venv/bin/python -m tools.loggen.load --run out/demo_incident --targets app_logs,traces --follow
```

- **Why `--follow`:** the run ends at S+30, so the spike is still going during the demo. With
  `--follow`, no row dated in the future ever exists. A cold Claude in the dry run noticed
  future-dated rows and said so.
- **The replay died or was interrupted:** Ctrl-C it, run cleanup (see Reset), then regenerate
  with `END=$(at +31M)` and restart it. Reloading identical files within an hour is silently
  deduplicated, and `load` refuses to; a new `--end` gives new data. Any reload leaves alert
  history that doesn't match the data, and a cold Claude flagged that in the dry run. Avoid
  reloading after S−15.
- **Alert not in ALERT by S−5:** go ahead anyway. Open storyline A on the Service Overview
  error-rate tile instead of the Alerts tab; the investigation doesn't depend on the alert.

## Tabs to open (left to right)

1. **Alerts:** https://hyperdx.clickhouse.cloud/alerts
2. **Service Overview — app_logs:** https://hyperdx.clickhouse.cloud/dashboards/6b21b7a5f6b94c9b375cec18
   (last 1h)
3. **Search, app_logs:** https://hyperdx.clickhouse.cloud/search?source=6b20b0670ec4261177152538
4. **Search, App Logs (scale, 250M):** https://hyperdx.clickhouse.cloud/search?source=6b22e429863447399ef00f45.
   Set the time range to **Nov 29 00:00 – Dec 16 00:00 UTC**; the table holds no recent data.
5. **Terminal:** Claude Code in this repo.

## Context segment (3 min, C+0)

Show tabs 2 → 1 → 3. Talking points:
- **One table per log type** (nginx, apache, syslog, app JSON, auth) on ClickStack's
  canonical otel_logs schema. Typed columns are pulled out of the JSON, and every source is
  searchable in HyperDX.
- **The dashboard and alert came out of the same Claude skill run that built the table.**
  Nobody hand-wrote the error-rate alert.
- **The alert is firing right now.** Hand off to storyline A.

## Optional security pointer (buffer, S+25)

Use this only if time allows. Do not load attack data for it.
- The `detections` source (https://hyperdx.clickhouse.cloud/search?source=6b21c30331fe1d22e5e64421)
  is where the detection rules write: credential stuffing, and a sensitive action after a
  login from a new IP. Its two alerts are `6b21eb6c91a7e20a49c688f1` and
  `6b21eb6ec84b361e0e727674`.
- The point to make: detections are SQL over the same log tables, written as rows that HyperDX
  searches and alerts on. No separate SIEM pipeline.
- The source is empty unless attack data was loaded, so show the alert definitions, not results.

## Reset (after the call)

First stop the replay with Ctrl-C in its tab, or wait for it to exit at S+30. Then:

```zsh
.venv/bin/python -m tools.loggen.cleanup --run out/demo_incident --targets app_logs,traces
```

| Check | Expected |
|---|---|
| `cleanup` output | 0 rows left for the run in every touched table and rollup |
| Alert `6b21b7ac4fa01c869eb45e17` after the next 5-min tick | `OK` |
| Alerts tab | All project alerts `OK` |

If cleanup is skipped, the replay stops at S+30 and the alert resolves by itself on the next
tick after that. The rows stay in the tables until the 30-day TTL.

**The scale table is kept** until it's explicitly dropped: 250M rows, 107.75 GiB, TTL 90 days
(the first partitions drop around 2027-02-27). To remove it:

```zsh
.venv/bin/python -m tools.scale.drop --table app_logs_scale    # as clickstack_scale
```

Then delete the HyperDX source `6b22e429863447399ef00f45` ("App Logs (scale, 250M)").

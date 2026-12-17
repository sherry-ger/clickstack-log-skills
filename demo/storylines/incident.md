# Storyline A: incident investigation (12 min)

**What it proves:** an engineer types one plain-English question, and Claude finds the cause of a
live production incident from the logs in about a minute, with the evidence. No SQL, no
dashboards built in advance for this incident, no prior knowledge of the data.

**Prep:** `DEMO_RUNBOOK.md` → Pre-demo timeline. At S, the replay is running in its tab and
alert `6b21b7ac4fa01c869eb45e17` is in ALERT. The incident is a full cutover of api-gateway to
version 2026.12.2 at S−25, after which ~30% of requests to the employee endpoints return
500/502/503. It is still happening during the demo.

**Ground truth** (from `out/demo_incident/ground_truth.json`, so check it there; never let Claude read `out/`):

| Fact | Value |
|---|---|
| Service | api-gateway |
| Change | 2026.12.1 → **2026.12.2**, full cutover at **S−25** |
| Endpoints | `GET /v1/employees`, `GET /v1/employees/{id}`, `PATCH /v1/employees/{id}` (low traffic) |
| 5xx rate on those endpoints | **~30%**; other endpoints ~0% |
| Not the cause | any tenant or client IP (errors spread evenly), and the database (DB spans are OK) |

## Steps

| # | Min | You do or type | Expected tool path | Expected answer | Say | Fallback |
|---|---|---|---|---|---|---|
| 1 | 1.5 | Alerts tab → open **"Service Overview — app_logs 5xx error rate"** | — | State ALERT. History shows OK, then 11–21% per 5-min window | "This fired on its own about 20 minutes ago. Slack got it. Now pretend I'm the on-call engineer who just got paged." | Not in ALERT: open the Service Overview error-rate tile instead (tab 2) |
| 2 | 0.5 | Terminal, fresh Claude Code session. Type the prompt below, verbatim | — | — | "One question, in plain English. Note the last sentence; I'll come back to it." | — |
| 3 | 1.5 | Watch Claude work | `list_sources` → `describe_source` app_logs → `timeseries` 5xx by hour, then by 2 min → `table` endpoint × version → `event_patterns` on errors → `event_deltas` 5xx vs OK (tenant, IP) → `table` version first-seen → `table` otel_traces error spans. Dry runs: 9–10 calls, 50–60 s | — | Narrate each call: "It finds the log source, learns the schema, sees when the errors start, then splits them by endpoint and version." | Stalls more than 3 min or drifts: Esc, and show `demo/fallbacks/incident_answer.md` |
| 4 | 2 | Read the answer aloud | — | **Release 2026.12.2 at ~S−25 broke `/v1/employees` and `/v1/employees/{id}` (~30% 5xx); 2026.12.1 had 0%; not a tenant or IP; roll back** | "Version, endpoints, start time to the minute, what it isn't, and what to do. That's the incident write-up." | Answer is wrong or vague: the fallback file, then step 5 by hand |
| 5 | 3.5 | **Verify it yourself in HyperDX.** Tab 2, Service Overview: the **"Latency & 5xx by endpoint"** tile (sorted by 5xx %). Then tab 3, app_logs search, last 1h: `status:>=500` with `LogAttributes.version` as a column. Click one row, then **Trace** | — | Tile: GET /v1/employees ~32%, GET /v1/employees/{id} ~30%, PATCH ~22% (low traffic), everything else ~0%, **including `/v1/employees/{id}/bank_accounts`**. Search: every 5xx row is 2026.12.2. Trace: the `SELECT hr.employees` DB span is OK and the request fails after it | "Don't trust the AI, check it. Same numbers on the dashboard. bank_accounts shares the URL prefix and is clean, so it's specific handlers, not the whole path. The DB call succeeded and the gateway failed afterwards, so this is application code, not Postgres." | Search slow: the tile alone is enough |
| 6 | 1 | Close | — | — | "**Logs are the complete record.** Traces are sampled, so error *rates* come from logs; that's what the last sentence of the prompt was for. With unsampled logs in ClickHouse, the answer is exact: 30.8%, not an estimate." | — |
| 7 | 0.5 | Bridge to the attack story (no prompt) | — | — | For the security people: "First question a SOC asks: is this an attack? Errors are spread across every tenant and client, so no, it's our own deploy. But there *was* an attack in these logs today. Let's look at it." | — |

**Prompt (step 2), verbatim:**

```
Our API's 5xx error-rate alert just fired. What's going on? Find the root cause and show me the evidence. Use the API logs for counts and error rates — our traces are sampled.
```

**Optional follow-up, only if someone asks "is it an attack?" before step 7:**

```
Could this be an attack — one client IP or tenant hammering those endpoints? Check the logs.
```

## Why the prompt says "use the API logs"

In the first dry run, without that sentence, Claude computed error rates from trace spans and
reported **85%**. The real rate is **30%**: every error span is kept, but only ~5% of successful
requests are sampled, and a plain count doesn't weight them back up. With the sentence, all
later runs reported 28–34%. Use it on stage as the logging point in step 7.

## Known quirks (observed in dry runs)

- Claude sometimes runs `event_patterns` on raw `Body` first. Body is the whole JSON line, so
  every row is its own pattern. That's harmless and costs one call; it moves on.
- It may say the traces have "no downstream spans". It filtered to error spans, and the DB
  spans aren't errors. Step 5's trace view shows the DB span. Correct it there.
- It may mention the PATCH endpoint or leave it out. PATCH is low traffic (7 errors per hour).
- The alert history from the dry runs (2026-12-16) stays in HyperDX. It's days old and outside a
  1h view.

## Reset

`DEMO_RUNBOOK.md` → Reset: Ctrl-C the replay, run `cleanup`, and the alert returns to OK on the
next tick.

## Dry run, 2026-12-16 (task J11b)

| Run | Data | Prompt | Tool calls | Claude time | Result |
|---|---|---|---|---|---|
| 1 | load at S−25 | — | — | — | Alert ALERT at S−19 (one tick after the spike began). The cold step was skipped: the laptop slept for 35 min, so `caffeinate` was added to the runbook |
| 2 | future-dated rows | without "use the API logs" | 10 | 60 s | Right cause, but **85%** rate (sampled traces) |
| 2b | same | with it | 10 | 63 s | Right cause, 28%/34%. It flagged the future-dated rows, which led to the `--follow` replay |
| 3 | `--follow` replay | with it | 9 | 50 s | **All facts match:** 20:16:01 vs 20:16, 30.8%/30.6%, GET+PATCH, no tenant or IP, rollback. Nothing flagged |

Load: ~15 s for 26h of history. Ctrl-C on the replay stops both agents cleanly. Cleanup leaves 0 rows each time.

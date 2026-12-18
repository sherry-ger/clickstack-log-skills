# Storyline C: the attack story (8 min)

**What it proves:** a detection written as SQL in ClickHouse catches credential stuffing and
ignores the two classic false positives. One hunt query then follows the attacker IP across
every log table, and one timeline query lays out the kill chain: stuffing → takeover →
bank/PII reads → bulk payroll export, ending in a trace. Logs only, no SIEM.

**Prep:** the runbook's combined replay (`demo_incident.yaml`) contains the attack. It runs
S−30 → S−16, so everything is in the past when you start. The second detection rule is paused
for the demo (runbook S−60), so exactly one rule and one alert are in play.

## Ground truth (S-relative; read exact values from `out/demo_incident/ground_truth.json`)

| Phase | When | What |
|---|---|---|
| Credential stuffing | S−30 → S−28 | 203.0.113.200: 400 failed logins across 150 usernames at tnt_harborlane |
| Takeover | S−27:40 | 1 success for **rowan.castillo0@harborlane.example** (`usr_17944`, **admin**, tnt_harborlane), from the attacker IP; their home IP is 203.0.113.103. Before that, 4 failures on that account |
| Detection | first refresh after S−28 (≈ S−22) | `credential_stuffing` row: entity 203.0.113.200, 400 failures / 1 success / 150 usernames |
| Alert | the next 5-min tick (≈ S−20) | "Security — credential_stuffing" goes to ALERT, posts to Slack, and is back to OK one tick later. It counts *new* detections per window |
| Bank/PII reads | S−26:40 → S−16:40 | 80 requests as the admin, from the attacker IP |
| Export | S−16:10 | `POST /v1/payroll/reports/export` 201, then a `payroll_report_export` job on the **same trace_id** |
| Decoys (not detected) | around S | Crawler 192.0.2.200 (2,400 requests, no logins). Office NAT 198.51.100.200 (tnt_brightpath: 24 failures, 80 successes, 77% success) |

## Steps

| # | Min | You do or type | Expected tool path | Expected answer | Say | Fallback |
|---|---|---|---|---|---|---|
| 1 | 1 | **Alerts tab**: open "Security — credential_stuffing". Show the ALERT entry in its history (≈ S−20) and the Slack message | — | ALERT at one tick, OK after | "This fired about 20 minutes before the call. The detection is SQL: a refreshable materialized view in ClickHouse, every 5 minutes, writing to a detections table. The alert counts *new* detections, so it fires once per burst instead of staying red." | History not showing: go to step 2, where the detection row is the same evidence |
| 2 | 1 | Tab 4, **detections source**, last 1h: search `rule_id:"credential_stuffing"`. Expand the row | — | 1 row: 203.0.113.200, failures 400, successes 1, usernames 150, sources auth_events | "One IP, 400 failures across 150 usernames, and one success. That one success is the problem. Two lookalikes are in the same data and *not* flagged: a crawler with 2,400 requests and an office NAT with real users mistyping passwords. Many usernames *and* almost all failures is the stuffing shape. Volume alone isn't." | — |
| 3 | 0.5 | Terminal: `/clear`, then type the prompt below, verbatim | — | — | "Now the investigation, in plain English." | — |
| 4 | 2.5 | Watch Claude work | Read the clickstack-security `SKILL.md`, `ioc_hunt.sql`, `entity_timeline.sql` → `run_query` latest detections → ioc_hunt **summary** on the IP (auth_events 401, app_logs 81) → an aggregate of the IP's login outcomes → entity_timeline on `usr_17944` (~110 rows) → a baseline check of the user's earlier IPs. About 12–15 calls | **One IP, 203.0.113.200, tried 400 logins in 2 minutes: 290 against usernames that don't exist and 110 against 40 real accounts with a bad password. 1 succeeded: rowan.castillo0 (admin, tnt_harborlane), from an IP new for that user. Next came 26 employee-record reads and 54 bank-account reads, then `POST /v1/payroll/reports/export` 201, and the `payroll_report_export` job succeeded on the same trace. The real user was active from their home IP the whole time** | "The hunt query reads an IOC index first (entity → source → hour), so a 90-day hunt costs the same as a 1-hour one. The timeline query lines up every log table on that entity, in order. Look at the last point: two sessions from two IPs on one account, side by side, and the real user never noticed." | Stalls more than 2 min: Esc, then `demo/fallbacks/attack_answer.md` |
| 5 | 1.5 | **Verify in HyperDX, log → trace.** Tab 3 (app_logs search), last 1h: `TraceId:"40c07e21cab921fe3434cc2678ae9b08"` (the export's trace from Claude's answer; the same ID every run, because the seed is fixed). Click the `POST /v1/payroll/reports/export 201` row, then the **Trace** tab | — | 4 log rows: the export request, then the `payroll_report_export` job queued, started and succeeded. Trace: `POST /v1/payroll/reports/export` → `INSERT hr.payroll_reports` → `publish exports` → job-worker `process exports` (~17 s) | "Same trace ID from the API call to the background job that produced the file. That's the exfiltration, end to end, one click from the log line." | Search the traces source for the same `TraceId:"…"` |
| 6 | 0.5 | Close | — | — | "One rule, one hunt, one timeline, every log table. Response: kill the session, reset rowan.castillo0's credentials, block 203.0.113.200, and pull the exported file." | — |

**Prompt (step 3), verbatim:**

```
Our credential-stuffing alert just fired. Who's attacking us, did they get into any account, and what did they do once inside? Use the clickstack-security queries: the ioc_hunt.sql summary on the attacker IP, then entity_timeline.sql on any account they got into. Show me the timeline.
```

"Summary" matters. The ioc_hunt drill-down returns ~480 full rows for this IP, which overflows
the MCP response limit on stage. Claude recovers, but with an error first.

## Known quirks (observed in the 2026-12-17 dry run)

- **The alert returns to OK** one 5-min window after it fires. Show its history, not its state.
- **Claude may notice that the second rule is paused** (it can read `system.view_refreshes`)
  and report "no account-takeover detection fired for the export". Say: "Right. We run a second
  rule for exactly that, takeover followed by export, and I paused it for this demo so we'd
  look at one detection. Claude checks the detection pipeline itself, not just the data."
- **400 vs 401:** the detection counts 400 failures. The hunt counts 401 auth events: the
  400 failures plus the 1 success.
- **Two sources, not five.** The demo loads auth + app logs (and traces), not nginx: the deploy
  spike would trip the nginx 5xx alert. If asked: "edge logs feed the same index; they're left
  out of this dataset."
- **Round-second timestamps** on the login success and the export (the generator plants them).
  Cosmetic, and only a sharp eye will notice.
- **Exact timestamps shift with S.** Quote phases relative to the alert ("2 minutes of
  stuffing, a login 20 seconds later, the export 11 minutes after that").
- **Don't bring up the second detection yourself.** It's paused for the demo; restart it at
  reset.

## Dry run, 2026-12-17 (task J11f/J11g), S = 21:02 UTC

| Check | Result |
|---|---|
| Detection | `credential_stuffing` 203.0.113.200 at 20:40:00 (S−22): 400 failures, 1 success, 150 usernames. No row for the crawler or the NAT |
| Alerts | credential_stuffing ALERT at the 20:45 tick (S−17); the 5xx alert ALERT at the same time; the paused rule's alert silent |
| Cold incident prompt (with the attack in the data) | Same answer as J11b: cutover 20:37:00, 27.8% on the employees endpoints (4 min in), bank_accounts clean, DB span OK, roll back. Didn't get pulled into the security data |
| Rehearsal (presenter) | Under 10 min end to end, as scripted |
| Cold attack prompt | 15 calls, 90 s. All facts match ground truth. One drill-down overflowed the MCP limit (fixed by asking for the summary); it found the paused rule |
| Export trace | `POST /v1/payroll/reports/export` → `INSERT hr.payroll_reports` → `publish exports` → job-worker `process exports` (17.3 s), one trace |

## Reset

The full cleanup in `DEMO_RUNBOOK.md` → Reset deletes the run's rows *and* its detections.
Then restart the paused rule: `SYSTEM START REPLICATED VIEW logs.rule_sensitive_action_after_new_ip_login`, then `SYSTEM START VIEW` on it (see the runbook Reset).

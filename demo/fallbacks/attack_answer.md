# Fallback: Claude's answer from the J11f/J11g dry run

Captured 2026-12-17. In this run S was 21:02 UTC and the stuffing ran 20:32–20:34 UTC. On the
day, times will differ (the stuffing is always at S−30); the attacker, account, counts and
shape are the same, because the generator seed is fixed.

**Short version:** one IP, **203.0.113.200**, ran a credential-stuffing attack and got into
**one account**: `rowan.castillo0@harborlane.example` (`usr_17944`, admin, tenant
`tnt_harborlane`). Over the next 11 minutes it read employee records and bank-account details
through that session, then **exported a payroll report. The export job succeeded.**

**Who is attacking**
- The detection is `credential_stuffing` on 203.0.113.200 (10-min window 20:30, first detected
  20:40:00): 400 failures across 150 usernames, failure ratio 0.998.
- `ioc_hunt.sql` summary on the IP, over two days. This is the IP's only activity:

| source | events | first seen | last seen |
|---|---|---|---|
| auth_events | 401 | 20:32:00.476 | 20:34:20 |
| app_logs | 81 | 20:35:20.487 | 20:45:50 |

**Did they get in? Yes, into one account.**
- 401 logins in 2 minutes:
  - 290 used usernames that don't exist.
  - 110 hit 40 real accounts with a wrong password.
  - **1 succeeded:** rowan.castillo0 at 20:34:20.
- The IP was new for this user. All of Rowan's earlier logins and traffic came from 203.0.113.103.

**What they did inside** (`entity_timeline.sql` on `usr_17944`, 20:30–21:00)

| Time (UTC) | Source | Event | IP / session |
|---|---|---|---|
| 20:30–20:31 | app_logs | Real Rowan working normally | .103 / ses_a72d981e2a5d |
| 20:32:33–20:33:53 | auth_events | 4 failed logins (bad_password) | **.200** |
| **20:34:20** | auth_events | **login success**, new session | **.200 / ses_e8cd0d13edfe** |
| 20:35:20–20:45:17 | app_logs | **26× GET /v1/employees/{id}, 54× GET /v1/employees/{id}/bank_accounts** | .200 |
| **20:45:50** | app_logs | **POST /v1/payroll/reports/export → 201** | .200 |
| 20:45:50–20:46:08 | app_logs (job-worker) | `payroll_report_export` queued → started → **succeeded**, trace `40c07e21cab921fe3434cc2678ae9b08` | — |

The real Rowan stayed active from .103 throughout. Two sessions from two IPs ran on one
account, side by side.

**Do now**
1. Kill session `ses_e8cd0d13edfe`. Reset rowan.castillo0's password and enforce MFA. Block 203.0.113.200.
2. Treat the payroll export as exfiltrated. Open its trace in HyperDX and check whether the file was downloaded.
3. List the employees whose bank details were read.
4. Force resets or step-up auth on the 40 real accounts that got bad_password hits.

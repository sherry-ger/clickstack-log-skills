# Fallback: Claude's answer from the J11b dry run

Captured 2026-12-16 from run 3. In this run S was 20:41 UTC and the deploy happened at 20:16
UTC. On the day, times will differ (the deploy is always at S−25); the shape and the rates
are the same.

**Root cause: the api-gateway release 2026.12.2, rolled out at 20:16 UTC, broke the employee endpoints (`/v1/employees` and `/v1/employees/{id}`). Roll back to 2026.12.1.**

All counts come from the api-gateway logs. Traces were not used for counting.

- **When:** 5xx was 0 in every 2-minute bucket from 20:00 to 20:14. From 20:16 it ran at 13–22% per bucket and was still going. Traffic stayed flat at about 75 requests per 2 minutes, so this is not load. The usual rate over the previous day was about 0.2% (182 of 90,702 on 2026.12.1).
- **What changed:** version 2026.12.2 first appears at **20:16:01**, the same minute the errors start. 2026.12.1 stops at the same time, so this was a full cutover with no canary.
- **Where:** 185 of the 186 5xx since 20:16 are on `/v1/employees*`, and all of them are on 2026.12.2.

| Endpoint | Version | Requests | 5xx | 5xx % |
|---|---|---|---|---|
| /v1/employees/{id} | 2026.12.2 | 347 | 107 | 30.8% |
| /v1/employees | 2026.12.2 | 252 | 77 | 30.6% |
| /v1/employees/{id} | 2026.12.1 (before 20:16) | 182 | 0 | 0% |
| /v1/employees | 2026.12.1 (before 20:16) | 138 | 0 | 0% |
| all other endpoints | 2026.12.2 | about 330 | 0 | 0% |

- **Ruled out:** no single tenant or client is behind it. The failing and healthy employee requests have almost the same mix of tenants and client IPs (all within 3.5 points).
- **Error mix:** 53% 500, 26% 503, 21% 502, on both GET and PATCH. The failures are fast (about 6–150 ms).

**What to do:** roll api-gateway back to 2026.12.1 now; the 5xx rate should drop back to about 0.2%. Then look at the 2026.12.2 diff for the employees handler.

Tool path (9 calls, 50 s): list_sources → describe_source → timeseries (1h, then 2m) → table endpoint × version → event_patterns → event_deltas → table version first-seen → table otel_traces error spans.

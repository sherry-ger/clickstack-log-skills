# Storyline B: scale and cost (5 min slot)

**What it proves:** ClickHouse answers questions over 250M log lines in seconds on one
8-vCPU service, finds a single request in about a second, and the storage cost is stated
honestly, with the formula and the levers.

**Short on time:** do step 1, skip steps 2–4 (Claude), and give talking points 1, 4 and 6.

**Prep:** none beyond the runbook. The data is already loaded: `logs.app_logs_scale`, 250M
rows, Nov 29–Dec 15 (17 days), 107.75 GiB. It's registered in HyperDX as **"App Logs (scale,
250M)"** (`6b22e429863447399ef00f45`) with a query guard (`max_memory_usage` 10 GB) and no
alerts. Optional: run step 1's search once before the call (runbook: Friday 9:45) to warm the cache.

**Numbers source:** every figure below comes from `tools/scale/SCALE_NOTE.md` or the 2026-12-16
dry run. Don't quote anything else.

## Steps

| # | Min | You do or type | Expected tool path | Expected answer | Say | Fallback |
|---|---|---|---|---|---|---|
| 1 | 1.5 | Tab 5. Check the source dropdown says **"App Logs (scale, 250M)"** (in the rehearsal it was app_logs and found nothing). **Nov 29 00:00 – Dec 16 00:00 UTC**. Search `request_id:"req_c4d8bacdd44f03dd"` | — | 1 row, Dec 12 12:00:00, tnt_0033, GET /v1/employees 200. ~1 s | "250 million log lines, 17 days, one service with 8 vCPUs. One request ID, found in about a second. It read 0.1% of the table, thanks to a bloom filter on request_id that costs 1.8 bytes per row." | Slow: use step 3's lookup result instead |
| 2 | 0.5 | Terminal, fresh session. Type the prompt below, verbatim | — | — | "Now the same data through Claude, in plain English." | — |
| 3 | 1 | Watch Claude work | `list_sources` → `describe_source` → `table` count + count_distinct user_id, tenant_id over 17 days (**6 s**, 250M rows) → `table` p95 by tenant × endpoint on Dec 15, having ≥200 (**2.3 s**, 14.2M rows) → `search` request_id (**1.3 s**, 242,600 rows read). About 30 s of Claude time | — | "Every one of those is a live query on the full table. No pre-aggregation, no rollup tables." | Stalls more than 2 min: Esc, then `demo/fallbacks/scale_answer.md` |
| 4 | 2 | Read the answer | — | **250,000,000 lines, 750,000 users, 1,999 tenants. The slowest pairs are almost all `/v1/payroll/reports/export` (p95 ~800–960 ms) across many tenants: an endpoint problem, not a tenant one. The request is found in ~1.3 s** | "7,619 tenant × endpoint pairs qualified out of about 18,000 in one day, computed in a single GROUP BY. High cardinality isn't a cost problem here: no per-facet pricing, no index to pre-declare." | — |
| 5 | 4 | **Sizing.** Open `tools/scale/SCALE_NOTE.md` ("Bottom line", "Where the bytes go", "Extrapolating") | — | — | Talking points below, in order | — |
| 6 | 1 | Close | — | — | "Measured, not marketed. The formula is in the repo; plug in your daily volume." | — |

**Prompt (step 2), verbatim:**

```
Look at the 'App Logs (scale, 250M)' source: 17 days of API logs, Nov 29 – Dec 15. How big is it — log lines, distinct users, distinct tenants? On Dec 15, which tenant × endpoint pairs with at least 200 requests had the worst p95 latency? And find request req_c4d8bacdd44f03dd anywhere in those 17 days — how long did the lookup take?
```

## Sizing talking points (step 5)

All numbers are from SCALE_NOTE.md.
1. **What's measured:** 462 B per log line on disk. Each column compresses **4.47×**.
2. **Be honest about the headline ratio:** raw NDJSON in vs bytes on disk is **~1.0**
   (46,539,459,263 raw bytes vs 46,182,014,938 on disk at 100M rows). Two reasons:
   - The schema stores each event twice: `Body` holds the original JSON, and `LogAttributes`
     holds it flattened.
   - The text indexes that make every field searchable (**25.0 GB**) are bigger than the data
     (**21.2 GB**). Body, LogAttributes and their two indexes take **375 of 462 B/row**.
3. **What those bytes buy:** free-text search and search on any attribute without declaring
   facets in advance, exact answers on unsampled logs (storyline A's 30.8%), and point lookups
   that read 0.1% of the table.
4. **Extrapolation:** 200 TB/day of raw logs comes to **~198 TB/day** on disk with this schema:
   **5.95 PB at 30 days, 17.9 PB at 90, 72.4 PB at 365**.
5. **Levers, measured or estimated:**
   - **Trace-ID bloom filter instead of a text index:** −94% on that index, about 185 TB/day.
     Recommended follow-up.
   - **Not storing each event twice:** the column data alone is **~91 TB/day**. That's a
     design decision (it changes which searches HyperDX can run), not a tuning knob.
6. **Caveat to say out loud:** synthetic data, 100M-row measurements extrapolated, real logs
   compress differently. The formula holds; the factor needs real data.

## Known quirks (observed in dry runs)

- **Exact distinct counts:** HyperDX's `count_distinct` is exact (`COUNTDistinct`). A distinct
  count of `request_id` over all 17 days would need ~19 GiB, so the source's guard stops it at
  ~9.3 GiB with "memory limit exceeded". If Claude hits it, say: "exact distinct count on 250M
  unique strings; the guard did its job." The prompt doesn't ask for it.
- **Don't drill into one user or IP on this data.** The synthetic generator draws users,
  tenants and IPs independently, so one user shows up in 160+ tenants. Security people will
  spot that. Entity drill-downs belong to storyline A's data.
- **Endpoint is in the LogAttributes map, not a typed column.** Grouping by it reads ~5.7 GB per
  day, so keep endpoint questions to one day. Questions on typed columns (status, tenant_id,
  user_id, duration_ms) are fine over all 17 days.
- **Small groups dominate p95 rankings** (pairs with 2–18 requests) unless a minimum is set. The
  prompt sets ≥200.

## Reset

Nothing to reset. The table and source stay until they are dropped after the demo
(`DEMO_RUNBOOK.md` → Reset).

## Dry run, 2026-12-16 (task J11c)

| Run | Prompt | Calls | Claude time | Live query times | Result |
|---|---|---|---|---|---|
| 1 | size, p95 on Dec 15, tenant 5xx over 17 days | 5 | 39 s | 8.0 / 4.9 / 4.0 s | Correct, but the tenant 5xx answer is flat (0.62–0.67%), no story. Replaced |
| — | (probe) one user across 17 days | — | — | 1.8 s | Fast, but exposed the synthetic user↔tenant flaw. Not used |
| 2 | **final prompt** | 5 | 29 s | 6.1 / 2.3 / 1.3 s | All correct: 250M / 750,000 / 1,999; payroll export dominates p95; lookup 242,600 rows read |

Guard test: exact `count_distinct(request_id)` over 17 days failed at 9.31 GiB (code 241), as intended.

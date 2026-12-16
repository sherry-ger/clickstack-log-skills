# Scale note: `app_logs` schema at 1M / 10M / 100M rows

Measured on 2026-12-16 against ClickHouse Cloud 26.8, on 1 replica with 8 vCPU and 28.8 GiB.
The table is `logs.app_logs_scale`: an exact copy of the shipped `logs.app_logs` DDL (canonical
otel_logs schema, 9 text indexes, MATERIALIZED typed columns) plus a `bloom_filter(0.001)` on
`request_id`. It is filled server-side by `build.py` with synthetic api-gateway/job-worker
NDJSON. Every timing comes from `system.query_log`. Every byte count comes from
`system.parts_columns`, `system.data_skipping_indices` and `system.parts` (active parts only).
Both cross-checks against `system.parts` came out at 0.000% at every stage.

## Bottom line

**On disk, this schema takes about as many bytes as the raw NDJSON it ingests (raw:disk ≈ 1.0).**
The columns compress well (4.3–4.5×, and `Body` alone 5.6×), but the schema stores each event twice:
`Body` holds the full JSON and `LogAttributes` holds the same JSON flattened. On top of that, the
text indexes are larger than all the columns combined. Don't quote the 4.5× column ratio as
"storage compression". For sizing, the raw:disk number is the one that matters.

## Results per stage

| | Stage 1 | Stage 2 | Stage 3 |
|---|---|---|---|
| Rows | 1,000,000 | 10,000,000 | 100,000,000 |
| Time span | 7 days | 1 day | 7 days |
| Active parts when measured | 7 (unmerged) | 1 | 35 (5 per day) |
| Build time | 108.7 s ¹ | 93.8 s | 949.5 s (15.8 min) |
| Insert rate (per batch) | 31–41k rows/s ¹ | 111–115k rows/s | 99–120k rows/s (median 112k) |
| Raw NDJSON bytes/row ² | 464.4 | 465.4 | 465.4 |
| Column bytes, compressed | 215 MB | 2.13 GB | 21.2 GB |
| Column bytes, uncompressed | 930 MB | 9.49 GB | 94.7 GB |
| **Column ratio** | **4.32** | **4.46** | **4.47** |
| Skip/text index bytes | 208 MB | 2.54 GB | 25.0 GB |
| Disk bytes/row | 423.4 | 466.5 | 461.8 |
| **Raw:disk ratio** | **1.10** | **1.00** | **1.01** |

¹ Stage 1 used 143k-row batches and ran partly before the scale-up from 3 vCPU. Stages 2–3 used
1M-row batches.
² Computed as `length(Body) + 1` per row (the shipped NDJSON line). At stage 3 this was measured
directly: 46,539,459,263 raw bytes against 46,182,014,938 bytes on disk.

### Where the 461.8 bytes/row go (stage 3)

| Item | Bytes/row | Note |
|---|---|---|
| `idx_log_attr_items`, text(array) | 110.7 | backs `LogAttributes.k:"v"` search |
| `idx_lower_body`, text(splitByNonAlpha) | 104.3 | backs free-text search |
| `Body` | 84.8 | 5.57× |
| `LogAttributes` | 75.5 | 3.62×, holds the same content as Body |
| `idx_trace_id`, text(array) | 32.9 | every TraceId is unique |
| `TraceId`, `request_id`, `SpanId` | 36.7 | high-entropy hex, 2.2–3.0× |
| All other columns | ~15 | |
| `idx_request_id_bf`, bloom_filter(0.001) | 1.8 | |

### Build resources (stage 3)

- 105 batches of 952k rows. No retries, partial batches or back-pressure waits. Active parts
  before each batch peaked at 54.
- After the build, merges settled to 35 parts with 0 merges running.
- Peak memory:
  - Server: 8.51 GiB, or 29.6% of 28.8 GiB.
  - Per insert: 6.34 GiB (about 7.2 KB/row in the insert block).
  - Per merge: 379 MiB. The largest merge covered 11.4M rows and took 140 s; at most 6 merges ran concurrently.
- Merges stream, so memory stays flat as parts grow. Memory scales with insert batch size,
  not with table size.

## Query timings (3 runs each, min–max ms)

| Query | Stage 1 (1M) | Stage 2 (10M) | Stage 3 (100M) | Stage 3 read_rows | Stage 3 peak mem |
|---|---|---|---|---|---|
| `uniqExact(request_id)` | 39–48 | 182–215 | 2,103–2,268 | 100% | 7.59 GiB |
| `uniqExact(user_id)` | 22–23 | 122–137 | 674–783 | 100% | 904 MiB |
| `uniqExact(tenant_id)` | 8–9 | 35–43 | 326–345 | 100% | 74 MiB |
| p95 by tenant × endpoint | 91–93 | 683–720 | 6,506–6,947 | 99.6% | 749 MiB |
| top-N users, last 24h | 13–14 | 130–148 ³ | 163–171 | 14.3% | 496 MiB |
| point lookup by request_id | 6–8 | 6–7 | 9–73 | **0.103%** | 39 MiB |
| point lookup, index ignored | 4–12 | 5–6 ⁴ | 7–542 | 99.9% | 208 MiB |

³ Stage 2 held only one day, so the 24h filter read 100% of rows.
⁴ At stage 2 the lookup row happened to fall in the first primary-key granule, so the lookup stayed
cheap without the index. Stage 3 shows the real cost: 542 ms against 9 ms on a cold read.

Takeaways:

- Full-scan aggregations scale linearly: ×10 rows gives ×9–11 time.
- The point lookup stays flat at about 1 granule, thanks to the bloom filter.
- `uniqExact` on a unique-per-row string costs ~81 bytes of memory per distinct value: 7.6 GiB at
  100M, so ~76 GiB at 1B. At that scale use `uniq()`, which is approximate and constant-memory.

## Extrapolating to a stated daily volume

```
disk_per_day   = raw_per_day × (disk_bytes_per_row ÷ raw_bytes_per_row)
disk_retained  = disk_per_day × retention_days
```

The worked example uses 200 TB/day of uncompressed NDJSON and the stage 3 factor 461.8 ÷ 465.4 = 0.992.

| Retention | Shipped schema (0.992) | With trace bloom ⁵ (~0.925) | Columns only, no text indexes (~0.46) |
|---|---|---|---|
| 1 day | 198 TB | 185 TB | 91 TB |
| 30 days | 5.95 PB | 5.55 PB | 2.74 PB |
| 90 days | 17.9 PB | 16.7 PB | 8.2 PB |
| 365 days | 72.4 PB | 67.6 PB | 33.3 PB |

⁵ These are estimates, not stage 3 measurements. "Trace bloom" replaces `idx_trace_id`'s
32.9 B/row with a ~1.8 B/row bloom filter, using the ratio from the 2M-row study below.
"Columns only" is the 212 B/row of column data with no search indexes. It shows the ceiling of
index savings; it isn't a recommended configuration.

## Caveats

- **The data is synthetic.** It comes from deterministic hash-based generators with 12 endpoints and
  a fixed JSON key set. Real logs vary more in message text and key sets: `Body` may
  compress worse, and `idx_lower_body` grows with vocabulary. Treat 5.6× for Body as optimistic.
- **The run is 100M rows, not 1B.** The ratios were stable from 10M to 100M (column ratio 4.46 → 4.47,
  disk/row 466 → 462), and index bytes/row levelled off once parts merged. Expect 1B to land
  close to these figures, but this wasn't measured.
- **The ID fields are unique per row** (request_id, trace_id, span_id), which is the worst case
  for both column compression and `idx_trace_id`. Real traces share a TraceId across several log
  lines.
- **The service was 1 replica with 8 vCPU and 28.8 GiB.** Stage 1 ran partly at 3 vCPU / 10.6 GiB, before the
  scale-up. Query times scale with vCPU, and multi-replica parallel replicas would change
  the full-scan timings.
- **Part counts differed between stages** (7, 1 and 35 active parts), and that moves index
  bytes/row. Stage 1's lower disk/row (423) comes mainly from its unmerged parts.

## Text-index optimizations studied (2M rows, 26.8)

| Change | Index size | Search behaviour | Verdict |
|---|---|---|---|
| `idx_trace_id` text(array) → bloom_filter | **−94%** (61 → 3.4 MiB) | same 8,192 rows read, counts correct | **Recommended follow-up**: change `common/schema/otel_logs_base.sql`, then verify HyperDX trace → log correlation |
| Postprocessor on `LogAttributeItems` (keep only listed keys) | −80% | keys left out of the index become full scans (8,192 → 2M rows, 7 → 228 ms), and kept keys lose the fast path (7 → 110 ms) | Rejected |
| Postprocessor on `lower(Body)` | — | `hasAnyTokens` on a dropped token returns 0 (wrong results) | Rejected |
| `posting_list_codec = bitpacking` | −1–3% at equal part counts | docs say slower SELECTs | Rejected |
| `posting_list_codec = pfor` | — | not available until 26.11 | Revisit after upgrade |

The bigger lever is outside the index settings: `Body` and `LogAttributes` store the same JSON, and each carries
a text index. Together they take 375 of 462 B/row. Dropping either one changes what HyperDX
search can do: free text needs `Body`, and attribute filters need `LogAttributes`. That is a
json-generic design decision, not a tuning knob, and it wasn't changed here.

## Demo dataset: 250M rows (kept, not dropped)

After stage 3, 150M more rows were appended for the demo:

```
python -m tools.scale.build --rows 150000000 --days 10 --end 2026-12-09 --offset 100000000 --users 1000000
```

- **Layout:** 15M rows/day over Nov 29–Dec 8, before stage 3's Dec 9–15. Row numbers 100M–250M,
  so the IDs don't collide. A spot check found every sampled request_id exactly once, and
  `uniq(request_id)` ≈ 250.07M.
- **Build:** 1613 s, 150 batches. Median 108k rows/s per batch, with no retries and no back-pressure.
  One batch took 84 s on the client but 10.1 s on the server, which matches the known macOS connect stall.
- **Memory:**
  - Server peak: 9.06 GiB (31%).
  - Insert peak: 6.45 GiB.
  - Merge peak: 385 MiB (largest merge 10M rows, 129 s).
- **Table now:** 250,000,000 rows, 17 day partitions, 75 parts, 107.75 GiB on disk, 462.8 B/row,
  column ratio 4.47. The ratios match stage 3.
- **Differs from the shipped DDL:** the TTL is 90 days, not 30
  (`ALTER TABLE logs.app_logs_scale MODIFY TTL toDateTime(Timestamp) + toIntervalDay(90)`), so the
  data survives until the demo. Partitions start dropping 2027-02-27.

## Reproduce

```
.venv/bin/python -m tools.scale.create_user              # admin, once; writes .env.scale
.venv/bin/python -m tools.scale.build --rows 100000000   # as clickstack_scale
.venv/bin/python -m tools.scale.measure --runs 3
.venv/bin/python -m tools.scale.drop --table app_logs_scale
```

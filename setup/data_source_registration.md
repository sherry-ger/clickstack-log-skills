# Does a new ClickHouse table auto-register as a ClickStack source?

Tested 2026-07-07 against ClickHouse Cloud service `r8fc2baa03`.

## Test

```sql
CREATE TABLE IF NOT EXISTS logs._source_test (
  id UInt32,
  message String,
  ts DateTime DEFAULT now()
) ENGINE = MergeTree ORDER BY id;

INSERT INTO logs._source_test (id, message) VALUES
  (1, 'mcp source registration test row 1'),
  (2, 'mcp source registration test row 2');
```

Executed via `mcp-clickhouse` `run_query` (has `CLICKHOUSE_ALLOW_WRITE_ACCESS=true`).

## Result: no auto-discovery

`clickstack_list_sources` was called both before and after table creation —
identical result both times, still exactly the 4 pre-existing sources
(`Metrics`, `Sessions`, `Logs`, `Traces`, all under connection `Default` /
`69c188d82d0b5aa1a07fb49f`). The new table never appeared.

**Custom ClickHouse tables do NOT auto-register as ClickStack sources**,
regardless of database (`logs`) or naming.

## No MCP tool exists to register a source, and the REST API doesn't work today

Checked the full `clickstack_*` tool catalog — there is no
`create_source`/`register_source`/`save_source` tool. The only
"save"/"patch"-style tools are for dashboards (`clickstack_save_dashboard`,
`clickstack_patch_dashboard`), alerts (`clickstack_save_alert`), and saved
searches (`clickstack_save_saved_search`).

**2026-07-08 investigation (full story, corrected twice):**
1. First pass: concluded UI-only (this section, originally).
2. Second pass: found what looked like `POST /api/v2/sources` documented at
   https://clickhouse.com/docs/clickstack/api-reference, with a full schema. Spent real
   effort (and two exposed API key secrets — see `prompt_plan.md`) trying to call it. Every
   attempt 404'd against `api.clickhouse.cloud` with a generic non-ClickHouse error page.
3. **Root cause found via the actual OpenAPI spec, downloaded and parsed directly (not a
   page summary)**: that reference page documents **self-hosted HyperDX's own API** — its
   "Download spec" link points to `raw.githubusercontent.com/hyperdxio/hyperdx/.../openapi.json`,
   and its base URL is a placeholder ("Your HyperDX instance"). It does not describe the
   **managed ClickStack** service this project actually uses.
4. The real managed-ClickStack API is part of the general ClickHouse Cloud OpenAPI, fetched
   directly from `https://api.clickhouse.cloud/v1` (public, no auth needed to download the
   spec itself). Parsed with Python's `json` module for certainty:
   `.../clickstack/sources` → **`get` only**. No `post`. Confirmed alongside it:
   `.../clickstack/webhooks` → **`get` only** too. `.../clickstack/dashboards` and
   `.../clickstack/alerts` both have full CRUD (`get`/`post`/`put`/`delete`) — not needed
   here since the MCP tools already cover those, but real if ever useful.

**Current status (2026-07-08): the documented `POST /api/v2/sources` endpoint does not
work for this managed ClickStack service — every attempt 404s.** The user's read is that
this is likely a bug or rollout gap rather than an intentional limitation, since
`https://clickhouse.com/docs/clickstack/api-reference` is ClickHouse's own official docs
and reads as if it should apply here. That's plausible and not ruled out — the real
ClickHouse Cloud OpenAPI spec shows the managed-service equivalent
(`.../clickstack/sources`) as `GET`-only today, but that could itself be the gap (spec not
yet updated to match intended `createSource` support) rather than a permanent
architectural fact.

**Sources vs. webhooks — these are not the same kind of gap.** Self-hosted HyperDX's spec
(step 3 above) has full CRUD on sources, which is exactly why the managed service's
`GET`-only behavior looks like a bug: the capability demonstrably exists in the product.
Webhooks are different — even the self-hosted spec only has `GET /api/v2/webhooks`, no
create/update/delete at all. That one looks like a feature that hasn't been built anywhere,
not something broken specifically for managed users.

**Impact — don't undersell this.** Every `clickstack-*` skill's whole pitch is "point at
your logs and it works." Without automated source registration, every skill run ends with a
manual, easy-to-forget UI step before HyperDX Search shows anything at all — dashboards and
alerts work fine without it, but Search (arguably the single most-used feature) does not.
This is a real functional gap in what these skills deliver, not a footnote.

**Action for now:** register sources manually via the HyperDX UI (Team Settings → Sources
→ Add Source). **Revisit this investigation later** — retry `POST /api/v2/sources` (or
re-check the real OpenAPI spec for a `post` method on `.../clickstack/sources`) once there's
reason to believe it's been fixed/rolled out, rather than treating this file's conclusion as
final. Don't re-litigate the whole investigation from scratch next time — start from the
"real OpenAPI spec" technique in step 4 above, since it's the one grounded in verifiable
ground truth rather than page-summary tooling.

**Confirmed working end-to-end (2026-07-08):** the user manually registered both
`logs.nginx_access` and `logs.apache_access` via the HyperDX UI. Verified via
`clickstack_list_sources` — both now appear as `kind: "log"` sources
(`nginx_access` id `6a4ec63b6d6d0c3f883097d5`, `apache_access` id
`6a4ecf3173fd79008bd2bd39`). `clickstack_search` against both returned real rows
with full column detail (`Timestamp`/`ServiceName`/`SeverityText`/`Body`), and
`clickstack_describe_source` returned the complete schema including sampled
low-cardinality values. The manual UI path is fully functional — the only actual
gap is the automation (no MCP tool, no working REST endpoint), not the
underlying feature.

## Workaround: query unregistered tables directly with `clickstack_sql`

Even without registration, `clickstack_sql` can read an arbitrary table by
`connectionId` alone (no `sourceId` needed unless using `$__sourceTable`/
`$__filters` macros):

```json
{
  "connectionId": "69c188d82d0b5aa1a07fb49f",
  "sql": "SELECT id, message, ts FROM logs._source_test ORDER BY id LIMIT 10"
}
```

This returned both rows correctly. So: **dashboards/alerts/timeseries/table/
search tools require a registered source, but raw SQL access via
`clickstack_sql` does not.** For a new log-skill table (e.g.
`logs.nginx_access`) to power dashboard tiles, timeseries queries, or search
tiles, it must be registered as a source in the HyperDX UI first — plan for
a manual UI step in any new log-ingestion skill's setup instructions.

## Cleanup

`logs._source_test` (2 rows) was **left in place** — `CLICKHOUSE_ALLOW_DROP`
is not enabled on the `mcp-clickhouse` connection, and the user opted to
drop it manually later rather than temporarily widening MCP write
permissions. To remove it:

```sql
DROP TABLE logs._source_test;
```

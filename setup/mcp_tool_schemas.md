# HyperDX (`clickstack`) MCP tool schemas — verified against live Cloud

Probed 2026-07-07 against ClickHouse Cloud service `r8fc2baa03` / ClickHouse
`26.2.1.474`, ClickStack `clickstack` MCP (managed, OAuth). Source used for
testing: `Logs` (id `69cdf6b56a223ec214f7a438`, connection
`69c188d82d0b5aa1a07fb49f`), backed by the OTel demo dataset.

All shapes below were exercised for real (dashboard created, tiles queried
with `clickstack_query_tile`, dashboard deleted) except `clickstack_save_alert`,
which could not be live-tested — see **Alerts** below.

---

## `clickstack_save_dashboard`

Create: omit `id`. Update: include `id` plus every existing filter's `id`
(server generates ids for new filters/tiles on create).

Minimal working call (5 tiles, one of each `displayType` family):

```json
{
  "name": "MCP Schema Test",
  "tags": ["mcp-schema-probe"],
  "tiles": [
    {
      "name": "Log Volume",
      "x": 0, "y": 0, "w": 12, "h": 4,
      "config": {
        "displayType": "line",
        "sourceId": "<logSourceId>",
        "groupBy": "ServiceName",
        "select": [{ "aggFn": "count", "alias": "Logs" }]
      }
    },
    {
      "name": "Top Services",
      "x": 12, "y": 0, "w": 12, "h": 4,
      "config": {
        "displayType": "table",
        "sourceId": "<logSourceId>",
        "groupBy": "ServiceName",
        "select": [{ "aggFn": "count", "alias": "Requests" }],
        "orderBy": "Requests DESC"
      }
    },
    {
      "name": "Total Logs",
      "x": 0, "y": 4, "w": 6, "h": 3,
      "config": {
        "displayType": "number",
        "sourceId": "<logSourceId>",
        "select": [{ "aggFn": "count", "alias": "Total" }],
        "numberFormat": { "output": "number", "thousandSeparated": true }
      }
    },
    {
      "name": "Recent Errors",
      "x": 6, "y": 4, "w": 18, "h": 4,
      "config": {
        "displayType": "search",
        "sourceId": "<logSourceId>",
        "where": "SeverityText:ERROR",
        "whereLanguage": "lucene"
      }
    },
    {
      "name": "Notes",
      "x": 0, "y": 8, "w": 24, "h": 2,
      "config": {
        "displayType": "markdown",
        "markdown": "Free text."
      }
    }
  ]
}
```

Notes learned from the response (not just the request schema):
- The server echoes back every `select` item with `valueExpression: ""`,
  `where: ""`, `whereLanguage: "lucene"` filled in even when omitted from the
  request — safe to omit these on write, but expect them on read.
- `id` is auto-generated per tile (`<dashboardId>` + suffix pattern observed,
  but treat as opaque) and per dashboard.
- Full tile-type catalog (from the tool's JSON Schema, not all exercised
  live): `line`, `stacked_bar`, `table`, `number`, `pie`, `heatmap` (trace
  sources only), `search`, `markdown`, and a raw-SQL variant selectable via
  `config.configType: "sql"` (any of `line|stacked_bar|table|number|pie` as
  `displayType`, requires `connectionId` + `sqlTemplate`, supports
  `$__timeFilter`, `$__timeInterval`, `$__sourceTable`, `$__filters` macros).
- **Always call `clickstack_query_tile` after saving** — the save call does
  not validate that a tile's query actually returns data; only that the
  shape is structurally valid.

## `clickstack_query_tile`

```json
{ "dashboardId": "<id>", "tileId": "<id>", "startTime": "2026-07-06T00:00:00Z", "endTime": "2026-07-07T23:59:59Z" }
```
- Without `startTime`/`endTime` it defaults to the last 15 minutes — in this
  environment that window was empty (demo data trickles in, not steady), so
  an empty `data: []` with a "No data found" hint does NOT mean the tile is
  broken. Always retry with a wider window (e.g. 24–48h) before concluding a
  tile query is wrong.
- Response `meta` lists real ClickHouse column names/types for the result set
  — useful for confirming aliasing worked as expected.

## `clickstack_get_dashboard`

- No `id`: returns `[]` (list) — empty array when no dashboards exist, not an
  error.
- With `id`: returns the full dashboard object, same shape as the
  `save_dashboard` response.

## `clickstack_delete_dashboard`

```json
{ "id": "<dashboardId>" }
```
Cascades to any alerts attached to the dashboard's tiles (per tool
description — not exercised live since no alert existed on the test
dashboard).

## `clickstack_get_webhook`

```json
{}
```
Returns `[]` in this environment — **no webhook destinations are configured**.
A webhook must be created in the HyperDX UI (Team Settings → Webhooks or
similar) before `clickstack_save_alert` can be used, since `channel.webhookId`
is required and there is nothing to reference yet.

## `clickstack_save_alert` — schema only, NOT live-tested

Blocked on the missing webhook destination above. Documenting the shape from
the tool's JSON Schema for future use once a webhook exists:

```json
{
  "source": "tile",
  "dashboardId": "<dashboardId>",
  "tileId": "<tileId — must be a line, stacked_bar, or number tile>",
  "threshold": 100,
  "thresholdType": "above",
  "interval": "5m",
  "channel": { "type": "webhook", "webhookId": "<from clickstack_get_webhook>" },
  "name": "My Alert",
  "message": "optional Handlebars template"
}
```
- `source: "saved_search"` is the alternative path — requires `savedSearchId`
  and `groupBy` instead of `dashboardId`/`tileId`.
- `thresholdType: "between" | "not_between"` additionally requires
  `thresholdMax >= threshold`.
- `interval` enum: `1m 5m 15m 30m 1h 6h 12h 1d`.
- **Action item**: create a webhook destination in HyperDX, then re-run this
  probe to confirm the shape actually saves and fires.

## `clickstack_timeseries`

```json
{
  "sourceId": "<logSourceId>",
  "select": [{ "aggFn": "count", "alias": "Logs" }],
  "groupBy": "SeverityText",
  "granularity": "1 hour",
  "startTime": "2026-07-06T00:00:00Z",
  "endTime": "2026-07-07T23:59:59Z"
}
```
- Verified: returns one row per `(groupBy value, time bucket)`, bucket column
  named `__hdx_time_bucket`.
- `granularity` must be spelled out (`"1 hour"`, not `"1h"`) — abbreviations
  are rejected by the schema description, not just silently wrong.

## `clickstack_search`

```json
{
  "sourceId": "<logSourceId>",
  "where": "SeverityText:ERROR",
  "startTime": "2026-07-06T00:00:00Z",
  "endTime": "2026-07-07T23:59:59Z",
  "maxResults": 3
}
```
- Verified: default columns returned were `Timestamp, service, level, Body`
  (aliased/simplified from the raw `SeverityText`/`ServiceName` column
  names) — pass `columns` explicitly if you need the raw schema names.
- `rows_before_limit_at_least` in the response tells you the true match count
  even when `maxResults` truncates — useful for "how many errors" without a
  separate count query.

## `clickstack_sql`

```json
{
  "connectionId": "<connectionId>",
  "sourceId": "<logSourceId>",
  "sql": "SELECT ServiceName, count() AS n FROM $__sourceTable WHERE $__timeFilter(TimestampTime) GROUP BY ServiceName ORDER BY n DESC LIMIT 5",
  "startTime": "2026-07-06T00:00:00Z",
  "endTime": "2026-07-07T23:59:59Z"
}
```
- Verified: `$__sourceTable` and `$__timeFilter(...)` both resolved correctly
  against the `Logs` source's underlying table.
- `sourceId` is optional in general but required for `$__sourceTable`/
  `$__filters` macros to resolve — pass it whenever using those macros.

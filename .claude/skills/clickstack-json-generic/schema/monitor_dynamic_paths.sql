-- =============================================================================
-- monitor_dynamic_paths.sql — Monitor and adjust JSON type dynamic-path usage
-- =============================================================================
-- JSON-TYPE VARIANT ONLY. That variant's LogAttributes is JSON(max_dynamic_paths = 128)
-- (see schema/json_type_variant.sql for why 128, not ClickHouse's bare-type default
-- of 1024). This file is the operational counterpart: check how many dynamic
-- paths/files are actually being created per part, and how to adjust the cap
-- if your data's real path cardinality turns out higher or lower than 128.
--
-- Source: internal ClickHouse Cloud JSON-type reference doc (shared 2026-07-09,
-- see prompt_plan.md D3 for the full context). Run these periodically as part
-- of normal operational monitoring, not just at initial setup — path
-- cardinality can grow as an application's log shape evolves.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. Per-part substream (file) count for LogAttributes, worst offenders first.
-- NOTE: system.parts_columns.subcolumns.names does NOT include dynamic JSON
-- subcolumns — use `substreams` or `filenames` instead (they're normally the
-- same set of strings, except very long substream names get hashed into
-- `filenames` instead).
-- -----------------------------------------------------------------------------
SELECT
    table,
    name AS part_name,
    column,
    length(substreams) AS num_substreams,
    substreams
FROM system.parts_columns
WHERE database = 'logs'
  AND table = 'json_generic'
  AND column = 'LogAttributes'
ORDER BY num_substreams DESC
LIMIT 20;


-- -----------------------------------------------------------------------------
-- 2. Total substreams (files) across all parts — a rough trend indicator.
-- Rising over time means real path cardinality is growing; if it's
-- consistently near or over 128 * (number of parts), dynamic paths are likely
-- saturating and more data is landing in shared storage (still correct,
-- slower for those specific paths — see json_type_variant.sql's comment).
-- -----------------------------------------------------------------------------
SELECT
    table,
    name AS part_name,
    sum(length(substreams)) AS total_substreams
FROM system.parts_columns
WHERE database = 'logs'
  AND table = 'json_generic'
GROUP BY table, name
ORDER BY total_substreams DESC
LIMIT 20;


-- -----------------------------------------------------------------------------
-- 3. List every physical file for the LogAttributes column in a given part —
-- useful when diagnosing a specific part flagged by query 1 above.
-- -----------------------------------------------------------------------------
SELECT
    table,
    name AS part_name,
    column,
    filenames
FROM system.parts_columns
WHERE database = 'logs'
  AND table = 'json_generic'
  AND column = 'LogAttributes'
LIMIT 10;


-- =============================================================================
-- Adjusting max_dynamic_paths on this already-deployed table
-- =============================================================================
-- Two options, very different cost profiles. Pick based on urgency.

-- -----------------------------------------------------------------------------
-- OPTION A (safer, recommended first) — no immediate rewrite. Only affects
-- future merges: existing parts consolidate toward the new cap gradually as
-- normal background merges happen. Requires ClickHouse 25.8+ (matches the
-- merge_max_dynamic_subcolumns_in_* settings already set in json_type_variant.sql).
-- Very large parts that no longer merge naturally won't be affected by this
-- alone.
-- -----------------------------------------------------------------------------
-- ALTER TABLE logs.json_generic MODIFY SETTING
--     merge_max_dynamic_subcolumns_in_wide_part = 64,      -- example: tightening from 128
--     merge_max_dynamic_subcolumns_in_compact_part = 64;
--
-- -- Optionally force merges to accelerate convergence instead of waiting:
-- OPTIMIZE TABLE logs.json_generic;

-- -----------------------------------------------------------------------------
-- OPTION B (expensive) — triggers a mutation that rewrites ALL existing parts
-- to match the new column definition. High memory consumption during the
-- mutation; for large tables this can take hours to days. Only use when you
-- need the column definition itself to permanently reflect the new value
-- (e.g. before further schema documentation/tooling that reads
-- SHOW CREATE TABLE), not just future-merge behavior.
-- -----------------------------------------------------------------------------
-- ALTER TABLE logs.json_generic
-- MODIFY COLUMN LogAttributes JSON(max_dynamic_paths = 64);
--
-- -- Monitor mutation progress (can run for a long time on large tables):
-- SELECT * FROM system.mutations
-- WHERE table = 'json_generic' AND NOT is_done;

-- -----------------------------------------------------------------------------
-- Which direction to adjust:
--   Query 1/2 above consistently near/over the cap, few paths actually
--   queried  -> LOWER max_dynamic_paths (more goes to shared data, which is
--               fine for rarely-queried paths — see json_type_variant.sql).
--   Real path cardinality is well under 128 and stable                 -> LEAVE
--               as-is; no action needed, 128 has headroom.
--   Specific, frequently-queried paths keep falling into shared data because
--   cardinality is genuinely > 128 distinct paths                      -> RAISE
--               max_dynamic_paths, or add explicit type hints for just the
--               hot paths (see json_type_variant.sql's header comment on type
--               hints via JSON(max_dynamic_paths=N, known_field Type, ...)).
-- -----------------------------------------------------------------------------

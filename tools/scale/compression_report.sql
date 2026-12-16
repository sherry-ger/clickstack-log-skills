-- J10 compression report for logs.__TABLE__ (active parts only). Run by tools/scale/measure.py,
-- which also cross-checks the column totals against a manual system.parts sum.

-- name: columns
-- Per column, summed over active parts. system.parts_columns, not system.columns: the table
-- stores _block_number/_block_offset (enable_block_number_column / enable_block_offset_column,
-- written on merge), which system.columns does not list, so its sums fall short of
-- system.parts (stage 2: 160 MB = 10M rows x 16 B). MATERIALIZED columns are stored and count;
-- ALIAS columns are not stored.
SELECT
    column,
    any(type) AS type,
    sum(column_data_compressed_bytes) AS compressed,
    sum(column_data_uncompressed_bytes) AS uncompressed,
    round(uncompressed / greatest(compressed, 1), 2) AS ratio,
    round(compressed / (SELECT sum(rows) FROM system.parts
                        WHERE database = 'logs' AND table = '__TABLE__' AND active), 2) AS bytes_per_row
FROM system.parts_columns
WHERE database = 'logs' AND table = '__TABLE__' AND active
GROUP BY column
HAVING compressed > 0
ORDER BY compressed DESC;

-- name: indexes
-- Skip and text indexes are stored beside the columns and are part of the real cost.
SELECT name AS index, type_full AS type, data_compressed_bytes AS compressed, data_uncompressed_bytes AS uncompressed
FROM system.data_skipping_indices
WHERE database = 'logs' AND table = '__TABLE__'
ORDER BY compressed DESC;

-- name: table
-- Aliases avoid column names: a SELECT alias shadows the column inside other aggregates.
SELECT
    sum(rows) AS total_rows,
    count() AS active_parts,
    sum(data_compressed_bytes) AS col_compressed,
    sum(data_uncompressed_bytes) AS col_uncompressed,
    round(col_uncompressed / greatest(col_compressed, 1), 2) AS col_ratio,
    sum(secondary_indices_compressed_bytes) AS idx_compressed,
    sum(bytes_on_disk) AS disk_bytes,
    round(disk_bytes / greatest(total_rows, 1), 1) AS disk_bytes_per_row
FROM system.parts
WHERE database = 'logs' AND table = '__TABLE__' AND active;

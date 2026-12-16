"""Measure a J10 scale table: compression report (+ cross-check) and cardinality query timings.

1. Runs compression_report.sql and checks that the per-column totals (system.columns) match a
   manual system.parts sum within 1%.
2. Runs each cardinality_queries.sql query --runs times, tagged with log_comment, then reads
   query_duration_ms, read_rows and memory_usage back from system.query_log.
   The request_id point lookup also runs with each request_id index disabled
   (ignore_data_skipping_indices), so the indexes can be compared on the same data.
   Pass: the default point lookup reads < 1% of the table's rows.

Usage:
    python -m tools.scale.measure [--table app_logs_scale] [--runs 3]
"""
import argparse
import re
import sys
import time
from pathlib import Path

from tools.loggen.ch import CH, quote
from tools.scale.build import check_table_name

HERE = Path(__file__).resolve().parent


def named_statements(path: Path, table: str) -> dict[str, str]:
    """Split a file on `-- name: x` markers; comments stay inside each statement."""
    text = path.read_text().replace("__TABLE__", table)
    parts = re.split(r"^-- name: (\w+)\n", text, flags=re.M)
    return {parts[i]: parts[i + 1].strip().rstrip(";") for i in range(1, len(parts), 2)}


def show(title: str, header: list[str], rows: list[list]) -> None:
    print(f"\n== {title}")
    print("  " + " | ".join(header))
    for r in rows:
        print("  " + " | ".join(f"{v:,}" if isinstance(v, int) else str(v) for v in r))


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--table", default="app_logs_scale")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--env-file", default=".env.scale")
    args = ap.parse_args()
    check_table_name(args.table)
    ch = CH(args.env_file)
    ok = True

    # 1. Compression report + cross-check.
    rep = named_statements(HERE / "compression_report.sql", args.table)
    cols = ch.rows(rep["columns"])
    show("columns", ["column", "type", "compressed", "uncompressed", "ratio", "bytes/row"], cols)
    idx = ch.rows(rep["indexes"])
    show("indexes", ["index", "type", "compressed", "uncompressed"], idx)
    tbl = ch.rows(rep["table"])[0]
    show("table", ["rows", "parts", "col_compressed", "col_uncompressed", "ratio", "index_compressed",
                   "bytes_on_disk", "disk_bytes/row"], [tbl])
    total_rows = int(tbl[0])
    for label, report_sum, parts_sum in [("compressed", sum(int(r[2]) for r in cols), int(tbl[2])),
                                         ("uncompressed", sum(int(r[3]) for r in cols), int(tbl[3]))]:
        diff = abs(report_sum - parts_sum) / max(parts_sum, 1)
        good = diff <= 0.01
        ok &= good
        print(f"{'PASS' if good else 'FAIL'}  column {label} sum {report_sum:,} vs system.parts {parts_sum:,} ({diff:.3%})")

    # 2. Cardinality queries.
    fq = f"logs.{args.table}"
    end = ch.query(f"SELECT max(Timestamp) FROM {fq}").strip()
    # A request_id from the middle of the time range: cheap to find (primary key prunes by time).
    rid = ch.query(f"SELECT any(request_id) FROM {fq} WHERE request_id != '' AND Timestamp >= "
                   f"(SELECT fromUnixTimestamp64Nano(intDiv(toUnixTimestamp64Nano(min(Timestamp)) "
                   f"+ toUnixTimestamp64Nano(max(Timestamp)), 2)) FROM {fq})").strip()
    qs = named_statements(HERE / "cardinality_queries.sql", args.table)
    idx_names = {r[0] for r in idx}
    variants = [(name, sql, {}) for name, sql in qs.items()]
    rid_idx = sorted(i for i in idx_names if i.startswith("idx_request_id"))
    lookup = qs["point_lookup_request_id"]
    for i in rid_idx:  # each index alone
        others = [j for j in rid_idx if j != i]
        if others:
            variants.append((f"point_lookup_only_{i}", lookup, {"ignore_data_skipping_indices": ",".join(others)}))
    if rid_idx:
        variants.append(("point_lookup_no_index", lookup, {"ignore_data_skipping_indices": ",".join(rid_idx)}))

    run_id = str(int(time.time()))
    params = {"param_end": end, "param_rid": rid}
    for name, sql, settings in variants:
        for i in range(args.runs):
            ch.query(sql + " FORMAT Null", timeout=1800, log_comment=f"j10:q:{args.table}:{run_id}:{name}:{i}",
                     **params, **settings)
    # query_log is per replica, and queries are load-balanced across replicas. SYSTEM FLUSH LOGS
    # only flushes the replica it lands on; the others flush on their own (~7.5 s). So read all
    # replicas and poll until every tagged run is there.
    expected = len(variants) * args.runs
    for _ in range(12):
        ch.query("SYSTEM FLUSH LOGS")
        rows = ch.rows(f"""
            SELECT splitByChar(':', log_comment)[5] AS name, count() AS runs,
                   min(query_duration_ms), max(query_duration_ms), max(read_rows),
                   round(100 * max(read_rows) / {total_rows}, 3) AS read_pct,
                   formatReadableSize(max(memory_usage)), uniqExact(hostname) AS replicas
            FROM clusterAllReplicas(default, system.query_log)
            WHERE type = 'QueryFinish' AND event_date >= yesterday()
              AND log_comment LIKE {quote(f'j10:q:{args.table}:{run_id}:%')}
            GROUP BY name ORDER BY min(event_time_microseconds)""")
        if sum(int(r[1]) for r in rows) >= expected:
            break
        time.sleep(5)
    show(f"queries ({total_rows:,} rows, rid {rid})",
         ["query", "runs", "min_ms", "max_ms", "read_rows", "read_%", "peak_mem", "replicas"], rows)
    lookup_row = next((r for r in rows if r[0] == "point_lookup_request_id"), None)
    good = lookup_row is not None and float(lookup_row[5]) < 1.0
    ok &= good
    print(f"{'PASS' if good else 'FAIL'}  point lookup reads < 1% of rows "
          f"({lookup_row[5] if lookup_row else '?'}%)")
    got = sum(int(r[1]) for r in rows)
    good = len(rows) == len(variants) and got == expected
    ok &= good
    print(f"{'PASS' if good else 'FAIL'}  query_log has {got} of {expected} runs ({len(rows)} of {len(variants)} queries)")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()

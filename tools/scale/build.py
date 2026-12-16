"""Build logs.app_logs_scale (or a throwaway app_logs_scale_* copy) server-side, in batches.

Each batch is one INSERT … SELECT FROM numbers() covering a contiguous time slice inside one
day partition (build_scale_table.sql). The loop is built so that a failure part-way never
leaves a wrong row count:
  * idempotent: before inserting, a batch counts its own time slice. Complete → skip,
    partial → delete the slice and redo it. Never a blind retry: an INSERT whose HTTP call
    timed out may still have landed server-side.
  * insert_deduplicate = 0: a redone batch writes identical rows (all values are hashes of
    the row number), which dedup would otherwise silently drop as a duplicate block.
  * back-pressure: wait while the table has more than --max-parts active parts, so merges
    keep up and the insert never hits "too many parts".

Runs as clickstack_scale (.env.scale), which can only touch logs.app_logs_scale*.

Usage:
    python -m tools.scale.build --rows 1000000                # stage 1
    python -m tools.scale.build --rows 100000 --table app_logs_scale_throwaway
    # append 150M more before existing data (time range must not overlap it):
    python -m tools.scale.build --rows 150000000 --days 10 --end 2026-12-09 --offset 100000000
"""
import argparse
import math
import re
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tools.loggen.ch import CH

HERE = Path(__file__).resolve().parent
NAME_RE = re.compile(r"^app_logs_scale\w*$")
DAY_NS = 86_400 * 10**9


def check_table_name(name: str) -> None:
    # The grant already limits clickstack_scale to app_logs_scale*; this fails earlier and clearer.
    if not NAME_RE.match(name):
        sys.exit(f"refusing table '{name}': must match {NAME_RE.pattern}")


def load_sql(table: str) -> tuple[str, str]:
    create, insert = (HERE / "build_scale_table.sql").read_text().split("-- @insert")
    return create.replace("__TABLE__", table), insert.replace("__TABLE__", table)


def plan(rows: int, days: int, end: datetime, batch: int, offset: int = 0) -> list[dict]:
    """Split rows evenly across `days` day partitions, each day into equal time slices."""
    out, start = [], offset
    first_day = end - timedelta(days=days)
    for d in range(days):
        day_rows = rows // days + (rows % days if d == days - 1 else 0)
        k = max(1, math.ceil(day_rows / batch))
        slice_ns = DAY_NS // k
        day_ns = int((first_day + timedelta(days=d)).timestamp()) * 10**9
        for i in range(k):
            n = day_rows // k + (day_rows % k if i == k - 1 else 0)
            t0 = day_ns + i * slice_ns
            t1 = day_ns + DAY_NS if i == k - 1 else t0 + slice_ns
            # step * n <= t1 - t0, and the jitter is < step, so every row lands in [t0, t1).
            out.append({"start": start, "rows": n, "t0": t0, "t1": t1, "step": (t1 - t0) // n})
            start += n
    return out


def ns_to_sql(ns: int) -> str:
    return f"fromUnixTimestamp64Nano(toInt64({ns}))"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--rows", type=int, required=True)
    ap.add_argument("--table", default="app_logs_scale")
    ap.add_argument("--days", type=int, default=7, help="time span, one partition per day")
    ap.add_argument("--end", help="UTC day the data ends at (default: today 00:00 UTC)")
    # Insert memory is ~7-9 KB/row (stage 1: 1.17 GiB at 143k rows, 4.4 GiB at 700k): the batch is
    # one block and its text indexes are built in memory. 1M rows = max_insert_block_size.
    ap.add_argument("--batch", type=int, default=1_000_000, help="max rows per INSERT")
    ap.add_argument("--users", type=int, help="distinct users (default min(1M, rows/10))")
    ap.add_argument("--max-parts", type=int, default=200, help="pause while active parts exceed this")
    # IDs (request_id, trace_id, ...) are hashes of the row number, so an append run must start
    # past the rows already in the table or it duplicates their IDs.
    ap.add_argument("--offset", type=int, default=0, help="first row number (append runs)")
    ap.add_argument("--env-file", default=".env.scale")
    args = ap.parse_args()
    check_table_name(args.table)

    # --end is UTC; a bare date parses naive and can't be compared with aware datetimes.
    end = (datetime.fromisoformat(args.end.replace("Z", "+00:00")).replace(tzinfo=timezone.utc) if args.end
           else datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0))
    # TTL is 30 days with whole-partition drops: keep every row well inside it.
    if end - timedelta(days=args.days) < datetime.now(timezone.utc) - timedelta(days=25):
        sys.exit("refusing: data would start more than 25 days ago (table TTL is 30 days)")
    if end > datetime.now(timezone.utc):
        sys.exit("refusing: --end is in the future")
    users = args.users or min(1_000_000, max(1, args.rows // 10))

    ch = CH(args.env_file)
    create, insert = load_sql(args.table)
    # CREATE … IF NOT EXISTS is idempotent, so retry it (CH.query only retries SELECT/DELETE);
    # a TLS EOF here once killed a run before its first batch.
    for attempt in range(4):
        try:
            ch.query(create)
            break
        except Exception:  # noqa: BLE001
            if attempt == 3:
                raise
            time.sleep(5 * 2 ** attempt)
    batches = plan(args.rows, args.days, end, args.batch, args.offset)
    fq = f"logs.{args.table}"
    # Every count is scoped to this run's time range, so an append run works on a table that
    # already holds other days. An overlapping range is refused: the partial-batch path would
    # delete rows another run wrote.
    span = f"Timestamp >= {ns_to_sql(batches[0]['t0'])} AND Timestamp < {ns_to_sql(batches[-1]['t1'])}"
    if (have := ch.scalar(f"SELECT count() FROM {fq} WHERE {span}")) > args.rows:
        sys.exit(f"refusing: {have:,} rows already in this time range, more than --rows; overlapping run?")
    print(f"{fq}: {args.rows:,} rows, {len(batches)} batches, {args.days} days ending {end:%Y-%m-%d}, {users:,} users")

    t_start, inserted = time.time(), 0
    for i, b in enumerate(batches, 1):
        where = f"Timestamp >= {ns_to_sql(b['t0'])} AND Timestamp < {ns_to_sql(b['t1'])}"
        # Any error (a stalled TLS connect, an HTTP timeout, a server error) goes back to the
        # recount: the INSERT may have landed even though the client saw a failure.
        for attempt in range(4):
            try:
                have = ch.scalar(f"SELECT count() FROM {fq} WHERE {where}")
                if have == b["rows"]:
                    if attempt == 0:
                        print(f"  batch {i}/{len(batches)}: already complete, skipped")
                    else:
                        inserted += b["rows"]
                        print(f"  batch {i}/{len(batches)}: complete after the error (the insert had landed)")
                    break
                if have:
                    print(f"  batch {i}/{len(batches)}: partial ({have:,}/{b['rows']:,}), deleting and redoing")
                    ch.query(f"DELETE FROM {fq} WHERE {where}", timeout=1800)
                while (parts := ch.scalar(f"SELECT count() FROM system.parts WHERE database = 'logs' "
                                          f"AND table = '{args.table}' AND active")) > args.max_parts:
                    print(f"    {parts} active parts > {args.max_parts}; waiting for merges")
                    time.sleep(10)
                t0 = time.time()
                ch.query(insert, timeout=3600, insert_deduplicate=0,
                         log_comment=f"j10:build:{args.table}:{i}",
                         param_start=b["start"], param_rows=b["rows"], param_t0_ns=b["t0"],
                         param_step_ns=b["step"], param_users=users)
                secs = time.time() - t0
                got = ch.scalar(f"SELECT count() FROM {fq} WHERE {where}")
                if got != b["rows"]:
                    raise RuntimeError(f"expected {b['rows']:,} rows, found {got:,}")
                inserted += b["rows"]
                print(f"  batch {i}/{len(batches)}: {b['rows']:,} rows in {secs:.1f}s "
                      f"({b['rows'] / secs:,.0f} rows/s), active parts {parts}")
                break
            except Exception as e:  # noqa: BLE001 - every failure takes the same recount path
                if attempt == 3:
                    sys.exit(f"  batch {i}: giving up after 4 attempts: {e}")
                print(f"  batch {i}/{len(batches)}: attempt {attempt + 1} failed ({str(e)[:160]}); rechecking")
                time.sleep(5 * 2 ** attempt)

    total = ch.scalar(f"SELECT count() FROM {fq} WHERE {span}")
    secs = time.time() - t_start
    print(f"done: count() in range = {total:,} (expected {args.rows:,}); inserted {inserted:,} in {secs:.1f}s"
          + (f" ({inserted / secs:,.0f} rows/s)" if inserted else ""))
    sys.exit(0 if total == args.rows else 1)


if __name__ == "__main__":
    main()

"""Remove one loggen run's rows from the base tables and every rollup fed by them (J3).

Base tables (every load target, logs.otel_traces included): lightweight DELETE of the
run's rows (its ServiceNames inside its window).

Rollups: some have no ServiceName column (kv/key rollups, nginx_top_urls_per_hour), so a
run's share can't be deleted by filtering. Instead, for every materialized view reading a
touched base table, the whole UTC days the window touches are deleted from the view's
target and recomputed by re-running the view's own SELECT over the remaining base rows.
That is exact for every rollup type and needs no per-table logic.

Caveats: don't run while agents are writing to the same tables and days (rows inserted
mid-rebuild could be counted twice), and only for days still inside the base table's TTL
(older rollup days can't be recomputed; the script refuses).

Usage:  python -m tools.loggen.cleanup --run out/loggen [--check-env .env.loggen]
"""
from __future__ import annotations

import argparse
import json
import re
from datetime import datetime, timedelta, timezone
from pathlib import Path

from .ch import CH, quote
from .load import REPO, run_filter, run_services, select_targets, window_sql

BASE_TTL_DAYS = 30  # common/schema/otel_logs_base.sql


def day_bounds(truth: dict) -> tuple[str, str]:
    """[first UTC midnight, midnight after the last day) covering the run window. Every
    rollup bucket (1 min, 15 min, 1 h) nests inside a day, so whole days are safe to rebuild."""
    parse = lambda s: datetime.fromisoformat(s.replace("Z", "+00:00"))
    d0 = parse(truth["window"]["start"]).replace(hour=0, minute=0, second=0)
    d1 = parse(truth["window"]["end"]).replace(hour=0, minute=0, second=0) + timedelta(days=1)
    if d0 < datetime.now(timezone.utc) - timedelta(days=BASE_TTL_DAYS - 1):
        raise SystemExit("run window is near/after the base-table TTL; rollup days can't be rebuilt")
    fmt = lambda d: quote(d.strftime("%Y-%m-%d %H:%M:%S"))
    return fmt(d0), fmt(d1)


def views_on(ch: CH, table: str) -> list[tuple[str, str, str]]:
    """(view, target table, SELECT) for every MV whose SELECT reads logs.<table>."""
    out = []
    for name, create, select in ch.rows(
            "SELECT name, create_table_query, as_select FROM system.tables "
            "WHERE database = 'logs' AND engine = 'MaterializedView' ORDER BY name"):
        # Refreshable MVs (clickstack-security rules) aren't rollups of the inserted
        # block; re-running their SELECT by day would wipe logs.detections. Skipped here;
        # main() handles detections.
        if re.search(r"\bREFRESH\b", create):
            continue
        if re.search(rf"\bFROM logs\.{table}\b(?!_)", select):
            out.append((name, re.search(r"\bTO logs\.(\w+)", create).group(1), select))
    return out


def rebuild(ch: CH, table: str, view: str, target: str, select: str, d0: str, d1: str) -> int:
    base_cols = [r[0] for r in ch.rows(
        f"SELECT name FROM system.columns WHERE database = 'logs' AND table = '{table}' ORDER BY position")]
    view_cols = [r[0] for r in ch.rows(
        f"SELECT name FROM system.columns WHERE database = 'logs' AND table = '{view}' ORDER BY position")]
    # Same SELECT the view runs, fed only the affected days of the (already cleaned) base
    # table. Listing every column, MATERIALIZED and ALIAS included, keeps them selectable.
    cols = ", ".join(f"`{c}`" for c in base_cols)
    sub = f"(SELECT {cols} FROM logs.{table} WHERE Timestamp >= {d0} AND Timestamp < {d1})"
    body = re.sub(rf"\bFROM logs\.{table}\b(?!_)", f"FROM {sub}", select, count=1)
    # A rollup shared by several base tables (logs.ioc_index) tags each row with its
    # base table in `source`; rebuild only this table's share, or the other sources'
    # rows for those days would be deleted and never recomputed.
    shared = bool(ch.rows(f"SELECT 1 FROM system.columns WHERE database = 'logs' "
                          f"AND table = '{target}' AND name = 'source'"))
    scope = f"Timestamp >= {d0} AND Timestamp < {d1}" + (f" AND source = '{table}'" if shared else "")
    ch.query(f"DELETE FROM logs.{target} WHERE {scope}", lightweight_deletes_sync=2)
    # INSERT … SELECT maps by position, so name the view's output columns explicitly.
    ch.query(f"INSERT INTO logs.{target} ({', '.join(f'`{c}`' for c in view_cols)}) {body}")
    return ch.scalar(f"SELECT count() FROM logs.{target} WHERE {scope}")


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--run", required=True)
    ap.add_argument("--check-env", default=str(REPO / ".env.loggen"))
    ap.add_argument("--targets", help="comma list of target names, as given to load (default all)")
    a = ap.parse_args(argv)
    truth = json.loads((Path(a.run) / "ground_truth.json").read_text())
    ch = CH(a.check_env)
    d0, d1 = day_bounds(truth)
    w0, w1 = window_sql(truth)
    print(f"run {truth['run_id']}: window {truth['window']['start']} .. {truth['window']['end']}, "
          f"rollup days [{d0}, {d1})")
    for t in select_targets(a.targets):
        where = run_filter(truth, t.streams)
        before = ch.scalar(f"SELECT count() FROM logs.{t.table} WHERE {where}")
        ch.query(f"DELETE FROM logs.{t.table} WHERE {where}", lightweight_deletes_sync=2)
        left = ch.scalar(f"SELECT count() FROM logs.{t.table} WHERE {where}")
        print(f"  {t.table}: deleted {before - left}, run rows left {left}")
        services = run_services(truth, t.streams)
        for view, target, select in views_on(ch, t.table):
            n = rebuild(ch, t.table, view, target, select, d0, d1)
            has_svc = bool(ch.rows(f"SELECT 1 FROM system.columns WHERE database = 'logs' "
                                   f"AND table = '{target}' AND name = 'ServiceName'"))
            # Buckets inside the run's own window (start floored to the hour, the coarsest
            # bucket), so another run on the same day with the same ServiceNames isn't counted.
            run_left = (ch.scalar(f"SELECT count() FROM logs.{target} WHERE ServiceName IN ({services}) "
                                  f"AND Timestamp >= toStartOfHour(toDateTime({w0})) AND Timestamp <= {w1}")
                        if has_svc else None)
            print(f"    {target}: rebuilt {n} rows for those days"
                  + (f", run rows left {run_left}" if has_svc else " (no ServiceName; recomputed from base)"))
    # Detections (clickstack-security) derived from the run: their evidence windows lie in
    # the run's synthetic window. Deleted after the base rows, so the next rule refresh
    # can't re-detect them. A refresh already in flight could still insert one; re-run.
    # Only on a full cleanup: with --targets some evidence stays, and a deleted detection
    # would be re-detected with a new Timestamp (re-firing its alert).
    has_detections = ch.rows("SELECT 1 FROM system.tables WHERE database = 'logs' AND name = 'detections'")
    if has_detections and a.targets:
        print("  detections: kept (partial --targets cleanup; run a full cleanup to remove them)")
    elif has_detections:
        in_run = f"window_start >= {w0} AND window_start <= {w1}"
        before = ch.scalar(f"SELECT count() FROM logs.detections WHERE {in_run}")
        ch.query(f"DELETE FROM logs.detections WHERE {in_run}", lightweight_deletes_sync=2)
        print(f"  detections: deleted {before}, left {ch.scalar(f'SELECT count() FROM logs.detections WHERE {in_run}')}")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError) as e:
        # No automatic retry: an INSERT whose first attempt succeeded server-side would
        # double-count a rollup. Re-running is safe: every step deletes before it inserts.
        raise SystemExit(f"cleanup interrupted: {e}\nRe-run the same command; it is idempotent.")

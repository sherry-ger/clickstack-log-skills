"""Drop a J10 scale table (drop_scale_table.sql), refusing anything not named app_logs_scale*.

Usage:
    python -m tools.scale.drop --table app_logs_scale_throwaway
"""
import argparse
import sys
from pathlib import Path

from tools.loggen.ch import CH
from tools.scale.build import check_table_name


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--table", required=True)
    ap.add_argument("--env-file", default=".env.scale")
    args = ap.parse_args()
    check_table_name(args.table)  # exits before any SQL is sent
    ch = CH(args.env_file)
    sql = (Path(__file__).resolve().parent / "drop_scale_table.sql").read_text()
    ch.query(sql.replace("__TABLE__", args.table), timeout=1800)
    if ch.scalar(f"EXISTS TABLE logs.{args.table}"):
        sys.exit(f"logs.{args.table} still exists")
    print(f"dropped logs.{args.table}")


if __name__ == "__main__":
    main()

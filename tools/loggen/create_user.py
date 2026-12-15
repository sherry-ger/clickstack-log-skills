"""Create (or rotate) `clickstack_loggen`, the least-privilege user for loggen's load
check and cleanup.

Grants are exactly what those two tools need on logs.*:
  SELECT        count a run's rows; re-read base rows to rebuild rollup buckets
  INSERT        write the rebuilt rollup buckets back
  ALTER DELETE  lightweight DELETE of a run's base rows and rollup buckets
No DROP, TRUNCATE or DDL. Agents keep using clickstack_ingest (INSERT only).

The password is generated here and written straight to `.env.loggen` (mode 600,
gitignored); it is never printed. Admin credentials come from the environment, as in
common/scripts/create_ingest_user.py:
    CLICKHOUSE_HOST, CLICKHOUSE_ADMIN_USER (default: default), CLICKHOUSE_ADMIN_PASSWORD

Usage:
    CLICKHOUSE_HOST=... CLICKHOUSE_ADMIN_PASSWORD=... \
        python -m tools.loggen.create_user [--env-file .env.loggen]
"""
import argparse
import os
import sys
from pathlib import Path

# Reuse the ingest-user script's password policy, HTTP call and .env writer.
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "common" / "scripts"))
from create_ingest_user import generate_password, run_sql, upsert_env  # noqa: E402

USER = ROLE = "clickstack_loggen"
GRANTS = [f"GRANT SELECT, INSERT, ALTER DELETE ON logs.* TO {ROLE}"]


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--env-file", default=".env.loggen", type=Path)
    args = ap.parse_args()
    host = os.environ.get("CLICKHOUSE_HOST")
    admin_user = os.environ.get("CLICKHOUSE_ADMIN_USER", "default")
    admin_pw = os.environ.get("CLICKHOUSE_ADMIN_PASSWORD")
    if not host or not admin_pw:
        sys.exit("Set CLICKHOUSE_HOST and CLICKHOUSE_ADMIN_PASSWORD in the environment.")
    password = generate_password()
    for sql in [
        f"CREATE ROLE IF NOT EXISTS {ROLE}",
        *GRANTS,
        # OR REPLACE makes re-running this a password rotation.
        f"CREATE USER OR REPLACE {USER} IDENTIFIED WITH sha256_password BY '{password}'",
        f"GRANT {ROLE} TO {USER}",
        f"SET DEFAULT ROLE {ROLE} TO {USER}",
    ]:
        run_sql(host, admin_user, admin_pw, sql)
    upsert_env(args.env_file, {"CLICKHOUSE_HOST": host, "CLICKHOUSE_PORT": "8443",
                               "CLICKHOUSE_USER": USER, "CLICKHOUSE_PASSWORD": password})
    print(f"User '{USER}' created; credentials written to {args.env_file} (mode 600).")


if __name__ == "__main__":
    main()

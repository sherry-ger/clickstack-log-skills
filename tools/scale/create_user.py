"""Create (or rotate) `clickstack_scale`, the user for the J10 scale test (tools/scale/).

It can do anything to tables named logs.app_logs_scale* (create, fill, merge, drop) and
nothing to the real tables, so a bug in a build or drop script cannot touch
logs.app_logs. It can also read the system tables the reports use and flush query_log.

The password is generated here and written straight to `.env.scale` (mode 600,
gitignored); it is never printed. Admin credentials come from the environment:
    CLICKHOUSE_HOST, CLICKHOUSE_ADMIN_USER (default: default), CLICKHOUSE_ADMIN_PASSWORD

Usage:
    CLICKHOUSE_HOST=... CLICKHOUSE_ADMIN_PASSWORD=... \
        python -m tools.scale.create_user [--env-file .env.scale]
"""
import argparse
import os
import sys
from pathlib import Path

# Reuse the ingest-user script's password policy, HTTP call and .env writer.
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "common" / "scripts"))
from create_ingest_user import generate_password, run_sql, upsert_env  # noqa: E402

USER = ROLE = "clickstack_scale"
GRANTS = [
    # Wildcard grant: only tables whose name starts with app_logs_scale.
    f"GRANT CREATE TABLE, DROP TABLE, INSERT, SELECT, ALTER, OPTIMIZE, SHOW TABLES "
    f"ON logs.app_logs_scale* TO {ROLE}",
    # Reports: parts/columns sizes and query timings.
    f"GRANT SELECT ON system.parts TO {ROLE}",
    f"GRANT SELECT ON system.columns TO {ROLE}",
    f"GRANT SELECT ON system.parts_columns TO {ROLE}",
    f"GRANT SELECT ON system.query_log TO {ROLE}",
    f"GRANT SELECT ON system.merges TO {ROLE}",
    f"GRANT SELECT ON system.mutations TO {ROLE}",
    f"GRANT SELECT ON system.part_log TO {ROLE}",               # merge peak memory (stage 2 gate)
    f"GRANT SELECT ON system.data_skipping_indices TO {ROLE}",  # per-index bytes
    f"GRANT SELECT ON system.asynchronous_metrics TO {ROLE}",   # CPU count for the note
    f"GRANT SELECT ON system.query_views_log TO {ROLE}",        # proves no MV fired on the table
    f"GRANT SYSTEM FLUSH LOGS ON *.* TO {ROLE}",
    # clusterAllReplicas(): query_log, part_log and parts are per replica on a multi-replica service.
    f"GRANT READ ON REMOTE TO {ROLE}",
]


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--env-file", default=".env.scale", type=Path)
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

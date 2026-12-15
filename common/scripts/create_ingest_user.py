"""Create (or rotate) the least-privilege `clickstack_ingest` ClickHouse user.

Log agents (Vector, Fluent Bit, Fluentd, OTel Collector) only need to INSERT
into `logs.*`. Running them as `default` means a compromised log host holds
full admin rights over the whole service, so they get their own user.

Also creates `clickstack_mv_definer`, the user every rollup materialized view
runs as (`DEFINER = clickstack_mv_definer SQL SECURITY DEFINER`). Without it, a
view runs with the *inserting* user's rights, so an insert-only agent would
need SELECT on every source table. The definer has `HOST NONE` and a random,
discarded password: nobody can log in as it.

The generated password is written straight into the project's `.env` and is
never printed: anything echoed to a terminal or an AI transcript should be
treated as leaked.

Admin credentials come from the environment (never from .env, which after this
script runs holds only the ingest credentials):
    CLICKHOUSE_HOST            e.g. abc123.us-east-1.aws.clickhouse.cloud
    CLICKHOUSE_ADMIN_USER      default: default
    CLICKHOUSE_ADMIN_PASSWORD  required

Usage:
    CLICKHOUSE_HOST=... CLICKHOUSE_ADMIN_PASSWORD=... \
        python3 common/scripts/create_ingest_user.py [--env-file .env]
"""

import argparse
import base64
import os
import secrets
import string
import sys
import urllib.error
import urllib.request
from pathlib import Path

USER = "clickstack_ingest"
ROLE = "clickstack_ingest"
DEFINER = "clickstack_mv_definer"

# Minimum grants, each proven necessary by a failing agent (prompt_plan.md I1).
# Do not add grants speculatively.
GRANTS = [
    f"GRANT INSERT ON logs.* TO {ROLE}",
]


def generate_password(length: int = 32) -> str:
    """ClickHouse Cloud requires upper, lower, digit and special characters.

    The special-character set avoids $, `, ", ', \\ and # so the value survives
    unquoted in .env files, shell `source`, and agent config interpolation.
    """
    specials = "_-.+=%@"
    alphabet = string.ascii_letters + string.digits + specials
    while True:
        pw = "".join(secrets.choice(alphabet) for _ in range(length))
        if (any(c.islower() for c in pw) and any(c.isupper() for c in pw)
                and any(c.isdigit() for c in pw) and any(c in specials for c in pw)):
            return pw


def run_sql(host: str, user: str, password: str, sql: str) -> None:
    req = urllib.request.Request(f"https://{host}:8443/", data=sql.encode(), method="POST")
    token = base64.b64encode(f"{user}:{password}".encode()).decode()
    req.add_header("Authorization", f"Basic {token}")
    try:
        urllib.request.urlopen(req, timeout=30).read()
    except urllib.error.HTTPError as e:
        # Server errors never contain the request body, so they are safe to print.
        sys.exit(f"ClickHouse error ({e.code}): {e.read().decode()[:500]}")


def upsert_env(env_file: Path, values: dict[str, str]) -> None:
    """Replace or append KEY=value lines, leaving every other line untouched."""
    lines = env_file.read_text().splitlines() if env_file.exists() else []
    remaining = dict(values)
    out = []
    for line in lines:
        key = line.split("=", 1)[0].strip()
        if key in remaining:
            out.append(f"{key}={remaining.pop(key)}")
        else:
            out.append(line)
    out.extend(f"{k}={v}" for k, v in remaining.items())
    env_file.write_text("\n".join(out) + "\n")
    env_file.chmod(0o600)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--env-file", default=".env", type=Path)
    args = parser.parse_args()

    host = os.environ.get("CLICKHOUSE_HOST")
    admin_user = os.environ.get("CLICKHOUSE_ADMIN_USER", "default")
    admin_pw = os.environ.get("CLICKHOUSE_ADMIN_PASSWORD")
    if not host or not admin_pw:
        sys.exit("Set CLICKHOUSE_HOST and CLICKHOUSE_ADMIN_PASSWORD in the environment.")

    password = generate_password()
    statements = [
        # IF NOT EXISTS, never OR REPLACE: dropping the definer, even briefly,
        # breaks every view that runs as it.
        f"CREATE USER IF NOT EXISTS {DEFINER} IDENTIFIED WITH sha256_password "
        f"BY '{generate_password()}' HOST NONE",
        f"GRANT SELECT, INSERT ON logs.* TO {DEFINER}",
        f"CREATE ROLE IF NOT EXISTS {ROLE}",
        *GRANTS,
        # OR REPLACE makes re-running this script a password rotation.
        f"CREATE USER OR REPLACE {USER} IDENTIFIED WITH sha256_password BY '{password}' "
        # An agent retry can resend a block ClickHouse already stored. The base
        # table drops it as a duplicate, but by default the rollup views still
        # count it, so dashboards double-count while the base table is right
        # (proven live, prompt_plan.md I4b). This makes the views dedup too.
        "SETTINGS deduplicate_blocks_in_dependent_materialized_views = 1",
        f"GRANT {ROLE} TO {USER}",
        f"SET DEFAULT ROLE {ROLE} TO {USER}",
    ]
    for sql in statements:
        run_sql(host, admin_user, admin_pw, sql)

    upsert_env(args.env_file, {
        "CLICKHOUSE_HOST": host,
        "CLICKHOUSE_PORT": "8443",
        "CLICKHOUSE_DATABASE": "logs",
        "CLICKHOUSE_USER": USER,
        "CLICKHOUSE_PASSWORD": password,
    })
    print(f"User '{USER}' created with role '{ROLE}'; credentials written to {args.env_file} (mode 600).")


if __name__ == "__main__":
    main()

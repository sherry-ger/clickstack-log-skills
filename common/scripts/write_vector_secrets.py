"""Write the ClickHouse credentials from .env into a Vector `file` secrets backend.

Vector 0.57+ no longer expands ${VAR} in config files unless started with
--dangerously-allow-env-var-interpolation. Our vector*.yaml configs instead
read credentials through a `file` secrets backend:

    secret:
      clickhouse:
        type: file
        path: /etc/vector/clickstack-secrets.json

and reference them as SECRET[clickhouse.host|user|password]. This script builds
that JSON file from the .env that create_ingest_user.py writes, so the password
is never typed, echoed, or printed. It makes no network calls, so re-running it
does not rotate anything.

The output file is written with mode 600. Copy it to the Vector host and make it
readable only by the user Vector runs as.

Usage:
    python3 common/scripts/write_vector_secrets.py [--env-file .env] \
        [--out clickstack-secrets.json]
"""

import argparse
import json
import os
import sys
from pathlib import Path

# .env key -> secret name used in SECRET[clickhouse.<name>]
KEYS = {
    "CLICKHOUSE_HOST": "host",
    "CLICKHOUSE_USER": "user",
    "CLICKHOUSE_PASSWORD": "password",
}


def read_env(env_file: Path) -> dict[str, str]:
    """Parse KEY=value lines. Values are taken verbatim, not shell-unquoted,
    matching how create_ingest_user.py writes them."""
    values = {}
    for line in env_file.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip()
    return values


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--env-file", default=".env", type=Path)
    parser.add_argument("--out", default="clickstack-secrets.json", type=Path)
    args = parser.parse_args()

    env = read_env(args.env_file)
    missing = [k for k in KEYS if not env.get(k)]
    if missing:
        sys.exit(f"{args.env_file} is missing: {', '.join(missing)}. Run create_ingest_user.py first.")
    if env["CLICKHOUSE_USER"] == "default":
        sys.exit("Refusing to write admin credentials: CLICKHOUSE_USER is 'default'. "
                 "Run create_ingest_user.py to create the insert-only user.")

    # Create with mode 600 from the start, so the password is never briefly
    # world-readable between write and chmod.
    fd = os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump({name: env[key] for key, name in KEYS.items()}, f)
    args.out.chmod(0o600)  # O_CREAT's mode is ignored if the file already existed
    print(f"Wrote {args.out} (mode 600) with secrets: {', '.join(KEYS.values())}.")


if __name__ == "__main__":
    main()

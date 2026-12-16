"""Minimal ClickHouse HTTP client for loggen's load check and cleanup (stdlib only).

Credentials come from an env file (default `.env.loggen`, written by create_user.py):
CLICKHOUSE_HOST, CLICKHOUSE_PORT, CLICKHOUSE_USER, CLICKHOUSE_PASSWORD. The password is
only ever sent in the Authorization header; errors print the server's message, which
never contains the request credentials.

Run standalone to check the connection:  python -m tools.loggen.ch [.env.loggen]
"""
from __future__ import annotations

import base64
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


def read_env(path: str | Path) -> dict[str, str]:
    """KEY=value lines, values verbatim (same rule as common/scripts/write_vector_secrets.py)."""
    out = {}
    for line in Path(path).read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


class CH:
    def __init__(self, env_file: str | Path = ".env.loggen"):
        env = read_env(env_file)
        missing = [k for k in ("CLICKHOUSE_HOST", "CLICKHOUSE_USER", "CLICKHOUSE_PASSWORD") if not env.get(k)]
        if missing:
            sys.exit(f"{env_file} is missing {', '.join(missing)}; run python -m tools.loggen.create_user")
        self.url = f"https://{env['CLICKHOUSE_HOST']}:{env.get('CLICKHOUSE_PORT', '8443')}/"
        self.user = env["CLICKHOUSE_USER"]
        self._auth = "Basic " + base64.b64encode(f"{self.user}:{env['CLICKHOUSE_PASSWORD']}".encode()).decode()

    def query(self, sql: str, timeout: int = 300, **settings) -> str:
        url = self.url + ("?" + urllib.parse.urlencode(settings) if settings else "")
        # Every call opens a new TLS connection, and now and then one is cut mid-handshake
        # (SSL UNEXPECTED_EOF). Retry those only for statements that are safe to repeat;
        # an INSERT whose first attempt landed server-side would be counted twice.
        retries = 3 if sql.lstrip()[:6].upper() in ("SELECT", "DELETE") else 0
        for attempt in range(retries + 1):
            req = urllib.request.Request(url, data=sql.encode(), method="POST")
            req.add_header("Authorization", self._auth)
            try:
                return urllib.request.urlopen(req, timeout=timeout).read().decode()
            except urllib.error.HTTPError as e:
                raise RuntimeError(f"ClickHouse {e.code}: {e.read().decode()[:600]}") from None
            except (urllib.error.URLError, ConnectionError) as e:
                if attempt == retries:
                    raise
                time.sleep(2 ** attempt)

    def rows(self, sql: str, **settings) -> list[list]:
        # JSON, not TabSeparated: TSV escapes quotes and backslashes, which corrupts SQL
        # text read back from system tables (e.g. a view's as_select).
        return json.loads(self.query(sql + " FORMAT JSONCompact", **settings))["data"]

    def scalar(self, sql: str) -> int:
        return int(self.query(sql).strip() or 0)


def quote(s: str) -> str:
    return "'" + s.replace("\\", "\\\\").replace("'", "\\'") + "'"


if __name__ == "__main__":
    ch = CH(sys.argv[1] if len(sys.argv) > 1 else ".env.loggen")
    print(ch.query("SELECT currentUser(), version()").strip())

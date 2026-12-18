"""Start (or stop) a skill-generated Vector config on this machine against local log files.

The "ship it now" step of the clickstack-* skills: right after the skill creates the table,
dashboard and alert, this runs the Vector config it generated so rows land in ClickHouse in
the same session. The config is used as is, apart from the host-specific paths:
data_dir, the secrets file, the file source's `include:` entry and the dead-letter directory
(all moved under --work). Vector runs detached and keeps tailing the files until `stop`.

Credentials: the insert-only ingest user from .env goes into a mode-600 secrets file that
exists only until Vector's API reports healthy (Vector resolves SECRET[...] once, at
startup), then it is deleted. Nothing is printed.

Checkpoints: Vector records how far it has read each file in <work>/data, so stop + start
resumes without duplicates. If the table is dropped and recreated, delete <work> first, or
Vector skips everything it already read and the new table misses that history.

Usage:
    python3 common/scripts/ship_local.py start --config out/app_logs_onboard/app_logs_onboard.vector.yaml \
        --input /path/to/api.ndjson [--input /path/to/jobs.ndjson] --work out/app_logs_onboard/ship
    python3 common/scripts/ship_local.py stop --work out/app_logs_onboard/ship
"""

import argparse
import os
import re
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]


def rewrite(text: str, work: Path, secrets: Path, inputs: list[Path]) -> str:
    """Move the host paths under work/. Same rules as tools/loggen/load.py rewrite(), kept
    separate so this customer-facing script has no loggen dependency."""
    text, n = re.subn(r'^data_dir: .*$', f'data_dir: "{work}/data"', text, count=1, flags=re.M)
    if n != 1:
        sys.exit("config has no top-level data_dir")
    text = text.replace("/etc/vector/clickstack-secrets.json", str(secrets))
    # The file source's include entries: replace the whole consecutive run, so a config that
    # tails several files (e.g. api + jobs) doesn't keep its other host paths.
    m = re.search(r'^(\s+)- "/var/log/[^"]*".*$(?:\n\1- "/var/log/[^"]*".*$)*', text, re.M)
    if not m:
        sys.exit('config has no file-source include entry of the form - "/var/log/..."')
    text = text[:m.start()] + "\n".join(f'{m.group(1)}- "{p}"' for p in inputs) + text[m.end():]
    return text.replace("/var/log/vector/", f"{work}/")


def api_address(text: str) -> str:
    m = re.search(r'^api:\s*\n(?:\s+.*\n)*?\s+address:\s*"([^"]+)"', text, re.M)
    if not m:
        sys.exit("config has no api.address; the health check needs Vector's API enabled")
    return m.group(1)


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def start(a) -> None:
    work = Path(a.work).resolve()
    pidfile = work / "vector.pid"
    if pidfile.exists() and alive(int(pidfile.read_text())):
        sys.exit(f"already running (pid {pidfile.read_text().strip()}); stop it first")
    inputs = [Path(p).resolve() for p in a.input]
    missing = [str(p) for p in inputs if not p.exists()]
    if missing:
        sys.exit(f"input file(s) not found: {missing}")
    (work / "data").mkdir(parents=True, exist_ok=True)
    secrets = work / "secrets.json"
    subprocess.run([sys.executable, "-I", str(REPO / "common/scripts/write_vector_secrets.py"),
                    "--env-file", a.env_file, "--out", str(secrets)], check=True, capture_output=True)
    cfg = rewrite(Path(a.config).read_text(), work, secrets, inputs)
    (work / "vector.yaml").write_text(cfg)
    health = f"http://{api_address(cfg)}/health"

    log = open(work / "vector.log", "w")
    # start_new_session: Vector outlives this script and the Claude session's shell.
    proc = subprocess.Popen(["vector", "-c", str(work / "vector.yaml")], stdout=log,
                            stderr=subprocess.STDOUT, start_new_session=True)
    pidfile.write_text(str(proc.pid))
    try:
        for _ in range(30):
            if proc.poll() is not None:
                sys.exit(f"vector exited with code {proc.returncode}; see {work / 'vector.log'}")
            try:
                with urllib.request.urlopen(health, timeout=1) as r:
                    if r.status == 200:
                        break
            except OSError:
                pass
            time.sleep(1)
        else:
            proc.terminate()
            sys.exit(f"vector API never became healthy at {health}; see {work / 'vector.log'}")
    finally:
        secrets.unlink(missing_ok=True)  # resolved at startup; no credentials left on disk
    print(f"vector running: pid {proc.pid}, tailing {len(inputs)} file(s)\n"
          f"  log: {work / 'vector.log'}\n  dead letters: {work}/*dead_letter*\n"
          f"  stop: python3 common/scripts/ship_local.py stop --work {a.work}")


def stop(a) -> None:
    pidfile = Path(a.work).resolve() / "vector.pid"
    if not pidfile.exists():
        sys.exit("not running (no vector.pid)")
    pid = int(pidfile.read_text())
    if alive(pid):
        os.kill(pid, signal.SIGTERM)  # Vector flushes its sink buffers on SIGTERM
        for _ in range(30):
            if not alive(pid):
                break
            time.sleep(1)
    pidfile.unlink()
    print(f"vector stopped (pid {pid})")


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("start")
    s.add_argument("--config", required=True, help="the skill-generated Vector config")
    s.add_argument("--input", action="append", required=True, help="log file to tail (repeatable)")
    s.add_argument("--work", required=True, help="dir for data_dir, log, dead letters and pid")
    s.add_argument("--env-file", default=str(REPO / ".env"), help="insert-only ingest credentials")
    sub.add_parser("stop").add_argument("--work", required=True)
    a = ap.parse_args()
    start(a) if a.cmd == "start" else stop(a)

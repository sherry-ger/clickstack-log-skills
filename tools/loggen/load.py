"""Load one loggen run through the skills' own Vector configs (task J3).

For each target, a temporary copy of the skill's Vector config is made with only the
host-specific bits rewritten (data_dir, secrets path, input files, dead-letter dir);
the parsing and sink are exactly what the skill ships. The copies run concurrently
(their API/metrics ports already differ) until ClickHouse holds every valid line of the
run, then get SIGTERM so they flush and exit.

    edge.log            → clickstack-nginx/ingestion/vector.yaml       → logs.nginx_access (ServiceName edge)
    api + jobs .ndjson  → clickstack-json-generic/examples/app_logs    → logs.app_logs
    auth.ndjson         → clickstack-json-generic/examples/auth_events → logs.auth_events

Usage:
    python -m tools.loggen.load --run out/loggen [--env-file .env] [--check-env .env.loggen]

Vector authenticates as the insert-only ingest user (.env, via a temporary secrets
file deleted at the end). Row counts use the clickstack_loggen user (.env.loggen).
Writes <run>/load_manifest.json and keeps each agent's log and dead letters in <run>/load/.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

from .ch import CH, quote, read_env

REPO = Path(__file__).resolve().parents[2]
# ClickHouse drops an insert block whose hash it already stored for this table within
# replicated_deduplication_window_seconds (3600 on this service) — even if those rows were
# deleted since. loggen output is deterministic, so reloading the same files inside that
# window silently loses some or all rows (depends on how Vector batched them).
DEDUP_WINDOW_S = 3600
DEDUP_HINT = ("ClickHouse insert deduplication drops blocks identical to ones stored in the last hour, "
              "even after cleanup. Regenerate with a different --end or --seed, or wait an hour.")
SKILLS = REPO / ".claude" / "skills"


@dataclass
class Target:
    name: str
    config: Path
    table: str
    streams: list[str]
    env: dict = field(default_factory=dict)


TARGETS = [
    Target("nginx", SKILLS / "clickstack-nginx/ingestion/vector.yaml", "nginx_access", ["edge"],
           {"NGINX_SERVICE_NAME": "edge", "NGINX_SERVICE_HOST": "app.example"}),
    Target("app_logs", SKILLS / "clickstack-json-generic/examples/app_logs.vector.yaml", "app_logs", ["api", "jobs"]),
    Target("auth_events", SKILLS / "clickstack-json-generic/examples/auth_events.vector.yaml", "auth_events", ["auth"]),
]


def run_filter(truth: dict, streams: list[str]) -> str:
    """WHERE clause selecting one run's rows: its ServiceNames inside its window."""
    services = ", ".join(quote(truth["services"][s]) for s in streams)
    start, end = window_sql(truth)
    return f"ServiceName IN ({services}) AND Timestamp >= {start} AND Timestamp <= {end}"


def window_sql(truth: dict) -> tuple[str, str]:
    """Window bounds as quoted 'YYYY-MM-DD HH:MM:SS' (ClickHouse's default DateTime input
    format rejects the ISO 'T…Z' form). Both bounds are inclusive."""
    w = truth["window"]
    return tuple(quote(w[k].replace("T", " ").rstrip("Z")) for k in ("start", "end"))


def sub_once(pattern: str, repl: str, text: str, what: str, flags=re.M) -> str:
    """re.sub that insists on exactly one match, so config drift fails loudly."""
    new, n = re.subn(pattern, lambda m: repl, text, count=1, flags=flags)
    if n != 1:
        raise RuntimeError(f"could not rewrite {what}: pattern not found")
    return new


def rewrite(text: str, work: Path, secrets: Path, inputs: list[Path]) -> str:
    text = sub_once(r'^data_dir: .*$', f'data_dir: "{work}/data"', text, "data_dir")
    text = text.replace("/etc/vector/clickstack-secrets.json", str(secrets))
    m = re.search(r'^(\s+)- "/var/log/[^"]*".*$', text, re.M)  # the file source's include entry
    if not m:
        raise RuntimeError("could not rewrite include: pattern not found")
    lines = "\n".join(f'{m.group(1)}- "{p}"' for p in inputs)
    text = text[:m.start()] + lines + text[m.end():]
    if "/var/log/vector/" not in text:
        raise RuntimeError("could not rewrite dead-letter path: pattern not found")
    return text.replace("/var/log/vector/", f"{work}/")


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--run", required=True, help="loggen output dir (has ground_truth.json)")
    ap.add_argument("--env-file", default=str(REPO / ".env"), help="ingest credentials for Vector")
    ap.add_argument("--check-env", default=str(REPO / ".env.loggen"), help="credentials for row counts")
    ap.add_argument("--stall", type=int, default=60, help="stop after this many seconds without progress")
    a = ap.parse_args(argv)
    run = Path(a.run).resolve()
    truth = json.loads((run / "ground_truth.json").read_text())
    ch = CH(a.check_env)
    if not shutil.which("vector"):
        sys.exit("vector not found in PATH")

    expected = {t.table: sum(truth["counts"][s] for s in t.streams) for t in TARGETS}
    already = {t.table: ch.scalar(f"SELECT count() FROM logs.{t.table} WHERE {run_filter(truth, t.streams)}")
               for t in TARGETS}
    if any(already.values()):
        sys.exit(f"run {truth['run_id']} already has rows {already}; run cleanup first")
    manifest = run / "load_manifest.json"
    if manifest.exists() and time.time() - manifest.stat().st_mtime < DEDUP_WINDOW_S:
        sys.exit(f"run {truth['run_id']} was loaded less than an hour ago. {DEDUP_HINT}")

    work_root = Path(tempfile.mkdtemp(prefix="loggen-load-"))
    secrets = work_root / "secrets.json"
    procs = {}
    try:
        subprocess.run([sys.executable, "-I", str(REPO / "common/scripts/write_vector_secrets.py"),
                        "--env-file", a.env_file, "--out", str(secrets)], check=True, capture_output=True)
        for t in TARGETS:
            work = work_root / t.name
            (work / "data").mkdir(parents=True)
            cfg = rewrite(t.config.read_text(), work, secrets,
                          [run / truth["files"][s] for s in t.streams])
            (work / "vector.yaml").write_text(cfg)
            log = open(work / "vector.log", "w")
            procs[t.name] = subprocess.Popen(["vector", "-c", str(work / "vector.yaml")], stdout=log,
                                             stderr=subprocess.STDOUT, env=dict(os.environ, **t.env))

        # Drain: poll until every table holds its expected rows, or nothing moved for --stall s.
        counts, last_change, prev = {}, time.monotonic(), None
        while True:
            time.sleep(3)
            for name, p in procs.items():
                if p.poll() is not None:
                    raise RuntimeError(f"vector ({name}) exited early with {p.returncode}; see {work_root}/{name}/vector.log")
            counts = {t.table: ch.scalar(f"SELECT count() FROM logs.{t.table} WHERE {run_filter(truth, t.streams)}")
                      for t in TARGETS}
            if counts == expected:
                break
            if counts != prev:
                prev, last_change = counts, time.monotonic()
            elif time.monotonic() - last_change > a.stall:
                print(f"stalled at {counts}, expected {expected}. If these files (same seed and end) "
                      f"were loaded recently: {DEDUP_HINT}")
                break
    finally:
        for p in procs.values():
            if p.poll() is None:
                p.send_signal(signal.SIGTERM)
        for p in procs.values():
            try:
                p.wait(timeout=60)
            except subprocess.TimeoutExpired:
                p.kill()
        secrets.unlink(missing_ok=True)

    # Report, keep logs and dead letters with the run, and prove the password leaked nowhere.
    password = read_env(a.env_file).get("CLICKHOUSE_PASSWORD", "")
    keep = run / "load"
    shutil.rmtree(keep, ignore_errors=True)
    report = {"run_id": truth["run_id"], "window": truth["window"], "tables": {}}
    leaked = False
    for t in TARGETS:
        work = work_root / t.name
        log = (work / "vector.log").read_text(errors="replace")
        dead = sum(len(f.read_text().splitlines()) for f in work.glob("*dead_letter*"))
        dest = keep / t.name
        dest.mkdir(parents=True)
        for f in [work / "vector.log", *work.glob("*dead_letter*")]:
            shutil.copy(f, dest / f.name)
            leaked |= bool(password) and password in f.read_text(errors="replace")
        report["tables"][t.table] = {
            "services": [truth["services"][s] for s in t.streams],
            "expected": expected[t.table], "loaded": counts.get(t.table, 0),
            "vector_errors": len(re.findall(r" ERROR ", log)),
            "dead_letter": dead,
            "malformed_planted": sum(truth.get("malformed", {}).get(s, 0) for s in t.streams),
        }
    shutil.rmtree(work_root)
    report["secrets_file_deleted"] = not secrets.exists()
    report["password_in_logs"] = leaked
    (run / "load_manifest.json").write_text(json.dumps(report, indent=2) + "\n")
    for table, r in report["tables"].items():
        ok = r["loaded"] == r["expected"] and r["vector_errors"] == 0 and r["dead_letter"] == r["malformed_planted"]
        print(f"{'OK  ' if ok else 'FAIL'} {table}: loaded {r['loaded']}/{r['expected']}, "
              f"vector errors {r['vector_errors']}, dead letter {r['dead_letter']}/{r['malformed_planted']} planted")
    print(f"secrets file deleted: {report['secrets_file_deleted']}; password in logs: {leaked}")


if __name__ == "__main__":
    main()

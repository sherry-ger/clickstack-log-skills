"""Act as the app writing its own log files, so a collector has something live to tail.

Copies a loggen run's stream files into --to with only the lines dated up to now, then
appends each later line when its timestamp passes, until the run's end (or Ctrl-C). Used
for onboarding demos: generate a run whose --end is in the future, start this, and point
the skill's "ship it now" step (common/scripts/ship_local.py) at the files in --to.

    python -m tools.loggen --config tools/loggen/examples/baseline.yaml --seed 7 \
        --end 2026-12-18T22:00:00Z --duration 30h --out out/onboard
    python -m tools.loggen.tail --run out/onboard --streams api,jobs --to out/onboard/live
"""
from __future__ import annotations

import argparse
import json
import threading
import time
from pathlib import Path

from .load import feed, split_for_follow


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--run", required=True, help="loggen output dir (has ground_truth.json)")
    ap.add_argument("--streams", default="api,jobs", help="comma list of stream names")
    ap.add_argument("--to", required=True, help="dir the live files are written to")
    a = ap.parse_args(argv)
    run, to = Path(a.run), Path(a.to)
    truth = json.loads((run / "ground_truth.json").read_text())
    to.mkdir(parents=True, exist_ok=True)
    now_ms = int(time.time() * 1000)
    pending = {}
    for s in a.streams.split(","):
        name = truth["files"][s]
        pending[to / name] = split_for_follow(run / name, to / name, now_ms)
        print(f"{to / name}: {sum(1 for _ in open(to / name)):,} lines now, "
              f"{len(pending[to / name]):,} to append until {truth['window']['end']}", flush=True)
    try:
        feed(pending, threading.Event())  # blocks until every line is written
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()

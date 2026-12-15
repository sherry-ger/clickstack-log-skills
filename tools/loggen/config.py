"""Load and validate a loggen YAML config (spec.md J.2).

Run standalone to print a parsed summary:
    python -m tools.loggen.config tools/loggen/examples/baseline.yaml
"""
from __future__ import annotations

import ipaddress
import os
import re
import sys
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone

import yaml

_DURATION_RE = re.compile(r"^(\d+)([smhd])$")
_UNITS = {"s": "seconds", "m": "minutes", "h": "hours", "d": "days"}


def parse_duration(text: str) -> timedelta:
    m = _DURATION_RE.match(str(text).strip())
    if not m:
        raise ValueError(f"bad duration {text!r}; use e.g. 90s, 15m, 24h, 7d")
    return timedelta(**{_UNITS[m.group(2)]: int(m.group(1))})


def parse_end(text: str | None) -> datetime:
    """'now' (default) or ISO 8601. Truncated to whole seconds so a run is reproducible
    from the end value printed in ground_truth.json."""
    if text in (None, "", "now"):
        dt = datetime.now(timezone.utc)
    else:
        dt = datetime.fromisoformat(str(text).replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc).replace(microsecond=0)


@dataclass
class Tenant:
    id: str
    name: str
    domain: str
    users: int
    cidr: ipaddress.IPv4Network


@dataclass
class Endpoint:
    method: str
    path: str  # template, e.g. /v1/employees/{id}
    weight: float
    median_ms: float
    p99_ms: float
    error_rate: float
    client_error_rate: float
    job: str = ""  # job type enqueued on success, if any


@dataclass
class JobType:
    name: str
    queue: str
    wait_median_ms: float
    run_median_ms: float
    fail_rate: float


@dataclass
class Config:
    seed: int
    end: datetime
    duration: timedelta
    requests_per_min: float
    diurnal: list[float]  # 24 multipliers, index = UTC hour
    static_per_request: float
    bot_per_min: float
    login_failure_rate: float
    version: str
    env: str
    tenants: list[Tenant]
    endpoints: list[Endpoint]
    jobs: dict[str, JobType]
    bot_cidr: ipaddress.IPv4Network
    malformed: dict = field(default_factory=dict)  # stream -> planted garbage lines
    trace_sample_rate: float = 0.05  # share of normal (fast, OK) requests that get a trace
    scenarios: list = field(default_factory=list)  # J5

    @property
    def start(self) -> datetime:
        return self.end - self.duration


def load(path: str, seed: int | None = None, end: str | None = None,
         duration: str | None = None) -> Config:
    """CLI values override the file's seed/end/duration."""
    with open(path) as f:
        raw = yaml.safe_load(f)
    if raw.get("extends"):
        # `extends: other.yaml` (relative to this file): this file's top-level keys win.
        with open(os.path.join(os.path.dirname(path), raw.pop("extends"))) as f:
            raw = {**yaml.safe_load(f), **raw}
    rate = raw.get("rate", {})
    diurnal = [float(x) for x in rate.get("diurnal", [1.0] * 24)]
    if len(diurnal) != 24:
        raise ValueError("rate.diurnal needs exactly 24 hourly multipliers (UTC)")
    err = raw.get("errors", {})
    jobs = {j["name"]: JobType(j["name"], j["queue"], float(j["wait_median_ms"]),
                               float(j["run_median_ms"]), float(j.get("fail_rate", 0.01)))
            for j in raw.get("jobs", [])}
    endpoints = []
    for e in raw["endpoints"]:
        ep = Endpoint(e["method"], e["path"], float(e.get("weight", 1)), float(e["median_ms"]),
                      float(e["p99_ms"]), float(e.get("error_rate", err.get("server", 0.002))),
                      float(e.get("client_error_rate", err.get("client", 0.01))), e.get("job", ""))
        if ep.job and ep.job not in jobs:
            raise ValueError(f"endpoint {ep.path} references unknown job type {ep.job!r}")
        endpoints.append(ep)
    return Config(
        seed=int(seed if seed is not None else raw.get("seed", 1)),
        end=parse_end(end if end is not None else raw.get("end")),
        duration=parse_duration(duration or raw.get("duration", "24h")),
        requests_per_min=float(rate.get("requests_per_min", 120)),
        diurnal=diurnal,
        static_per_request=float(rate.get("static_per_request", 0.5)),
        bot_per_min=float(rate.get("bot_per_min", 3)),
        login_failure_rate=float(err.get("login_failure", 0.03)),
        version=str(raw.get("version", "2026.12.1")),
        env=str(raw.get("env", "prod")),
        tenants=[Tenant(t["id"], t["name"], t["domain"], int(t["users"]),
                        ipaddress.ip_network(t["cidr"])) for t in raw["tenants"]],
        endpoints=endpoints,
        jobs=jobs,
        bot_cidr=ipaddress.ip_network(raw.get("bot_cidr", "198.51.100.128/26")),
        malformed={k: int(v) for k, v in (raw.get("malformed") or {}).items()},
        scenarios=raw.get("scenarios", []),
        trace_sample_rate=float((raw.get("traces") or {}).get("sample_rate", 0.05)),
    )


if __name__ == "__main__":
    cfg = load(sys.argv[1] if len(sys.argv) > 1 else "tools/loggen/examples/baseline.yaml")
    print(f"seed={cfg.seed} window={cfg.start.isoformat()} .. {cfg.end.isoformat()}")
    print(f"tenants={[(t.id, t.users) for t in cfg.tenants]}")
    print(f"endpoints={len(cfg.endpoints)} jobs={list(cfg.jobs)} rpm={cfg.requests_per_min}")

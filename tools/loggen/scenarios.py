"""loggen scenarios: planted incidents with exact ground truth (spec.md J.2, task J5).

Each scenario starts `offset` before the run's end and draws only from its own RNG
(seeded from the run seed + scenario name). It never touches the generator's main RNG,
so every background line outside the scenario windows is identical to a run without
scenarios.

  deploy_spike            version bump on api-gateway → 5xx on some endpoints for `duration`,
                          then rollback
  slow_endpoint           one endpoint `factor`× slower (its db child span) for `duration`
  account_takeover_exfil  credential stuffing from one IP → one admin success (new IP) →
                          bank/PII read burst → payroll report export job (same trace_id);
                          decoys: a high-volume crawler and a corporate NAT

Run standalone to print the scenario timeline of a config:
    python -m tools.loggen.scenarios tools/loggen/examples/incidents.yaml
"""
from __future__ import annotations

import dataclasses
import math
import random
import sys

from .config import Endpoint, parse_duration

ATTACKER_UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
               "Chrome/109.0.0.0 Safari/537.36")  # stale browser UA, typical of stuffing tools
CRAWLER_UA = "Mozilla/5.0 (compatible; AhrefsBot/7.0; +http://ahrefs.com/robot/)"
CRAWL_PATHS = ["/", "/pricing", "/about", "/careers", "/blog", "/blog/payroll-tips",
               "/blog/benefits-guide", "/customers", "/security", "/sitemap.xml"]
LOGIN_PATH = "/sso/login"
MIN = 60_000


def iso(ms: int) -> str:
    from .generate import iso_ms  # local import: generate imports this module
    return iso_ms(ms)


def find_endpoint(endpoints: list[Endpoint], key: str) -> Endpoint:
    """'GET /v1/payroll/runs' → the configured Endpoint."""
    method, _, path = key.partition(" ")
    for ep in endpoints:
        if ep.method == method and ep.path == path:
            return ep
    raise ValueError(f"scenario endpoint {key!r} is not in the endpoint catalog")


def lognormal(rng: random.Random, median: float, p99: float) -> float:
    return rng.lognormvariate(math.log(median), math.log(p99 / median) / 2.326)


class Scenario:
    def __init__(self, g, spec: dict):
        self.g, self.spec, self.name = g, spec, spec["name"]
        self.rng = random.Random(f"{g.cfg.seed}:{self.name}")
        self.start_ms = g.end_ms - int(parse_duration(spec["offset"]).total_seconds()) * 1000
        dur = spec.get("duration")
        self.end_ms = self.start_ms + int(parse_duration(dur).total_seconds()) * 1000 if dur else self.start_ms
        if self.start_ms < g.start_ms or self.end_ms > g.end_ms:
            raise ValueError(f"scenario {self.name} ({spec['offset']} before end) falls outside the run window")

    def active(self, ms: int) -> bool:
        return self.start_ms <= ms < self.end_ms

    # Hooks; defaults do nothing.
    def affect(self, ms: int, ep: Endpoint, status: int, dur: float) -> tuple[int, float, bool]:
        return status, dur, False

    def version_at(self, ms: int) -> str | None:
        return None

    def generate(self) -> None:
        pass

    def window(self) -> dict:
        return {"start": iso(self.start_ms), "end": iso(self.end_ms)}


class DeploySpike(Scenario):
    """api-gateway gets `version` at start; targeted endpoints return 5xx at `error_rate`
    until the rollback at start + duration."""

    def __init__(self, g, spec):
        super().__init__(g, spec)
        self.targets = [find_endpoint(g.cfg.endpoints, k) for k in spec["endpoints"]]
        self.rate = float(spec["error_rate"])
        self.requests = self.errors = 0

    def affect(self, ms, ep, status, dur):
        if self.active(ms) and ep in self.targets:
            self.requests += 1
            if self.rng.random() < self.rate:
                status = self.rng.choice([500, 500, 500, 502, 503])
            self.errors += status >= 500
        return status, dur, False

    def version_at(self, ms):
        return self.spec["version"] if self.active(ms) else None

    def truth(self) -> dict:
        return {"name": self.name, "service": "api-gateway", "window": self.window(),
                "version": self.spec["version"], "previous_version": self.g.cfg.version,
                "endpoints": self.spec["endpoints"], "error_rate": self.rate,
                "requests": self.requests, "errors": self.errors}

    def detections(self) -> list[dict]:
        return [{"rule": "error_rate_spike", "entity_type": "service", "entity": "api-gateway",
                 "window": self.window()}]


class SlowEndpoint(Scenario):
    """One endpoint runs `factor`× slower (±20%); the time goes to its db child span."""

    def __init__(self, g, spec):
        super().__init__(g, spec)
        self.ep = find_endpoint(g.cfg.endpoints, spec["endpoint"])
        self.factor = float(spec["factor"])
        self.requests = 0

    def affect(self, ms, ep, status, dur):
        if self.active(ms) and ep is self.ep:
            self.requests += 1
            return status, round(dur * self.factor * self.rng.uniform(0.8, 1.2), 1), True
        return status, dur, False

    def truth(self) -> dict:
        return {"name": self.name, "service": "api-gateway", "endpoint": self.spec["endpoint"],
                "window": self.window(), "factor": self.factor, "requests": self.requests,
                "baseline_p95_ms": round(self.g.p95_ms(self.ep), 1)}

    def detections(self) -> list[dict]:
        return [{"rule": "latency_spike", "entity_type": "endpoint", "entity": self.spec["endpoint"],
                 "window": self.window()}]


class AccountTakeover(Scenario):
    """Phases (from start): stuffing for `stuffing_minutes`; +20 s the admin's success;
    +1 min a `exfil_requests` read burst over 10 min; +30 s the export request + job."""

    def __init__(self, g, spec):
        super().__init__(g, spec)
        self.ip = spec["attacker_ip"]
        self.tenant = next(t for t in g.cfg.tenants if t.id == spec["tenant"])
        users = [u for u in g.users if u.tenant_id == self.tenant.id]
        self.admin = next(u for u in users if u.role == "admin")
        self.stuff_ms = int(spec.get("stuffing_minutes", 8)) * MIN
        self.success_ms = self.start_ms + self.stuff_ms + 20_000
        self.exfil_start = self.success_ms + MIN
        self.exfil_end = self.exfil_start + 10 * MIN
        self.export_ms = self.exfil_end + 30_000
        self.crawler, self.nat = spec["crawler"], spec["nat"]
        if self.start_ms - 10 * MIN < g.start_ms or self.export_ms + 5 * MIN > g.end_ms:
            raise ValueError("account_takeover_exfil needs 10 min before and ~40 min after its offset inside the window")

    def generate(self):
        g, rng = self.g, self.rng
        atk = dataclasses.replace(self.admin, ip=self.ip, ua=ATTACKER_UA)

        # 1. Credential stuffing: every username at least once, then random repeats; the
        # admin is among them. Real usernames fail bad_password, invented ones unknown_user.
        real = {u.username: u for u in g.users}
        pool = [u for u in g.users if u is not self.admin]
        names = [self.admin.username] + [u.username for u in rng.sample(pool, len(pool) // 2)]
        domains = [t.domain for t in g.cfg.tenants]
        from .generate import FIRST, LAST  # local import: generate imports this module
        while len(names) < int(self.spec["usernames"]):
            n = f"{rng.choice(FIRST)}.{rng.choice(LAST)}{rng.randrange(100, 1000)}@{rng.choice(domains)}"
            if n not in real and n not in names:
                names.append(n)
        attempts = names + [rng.choice(names) for _ in range(int(self.spec["attempts"]) - len(names))]
        rng.shuffle(attempts)
        times = sorted(rng.randrange(self.start_ms, self.start_ms + self.stuff_ms) for _ in attempts)
        tenant_by_domain = {t.domain: t.id for t in g.cfg.tenants}
        for ms, name in zip(times, attempts):
            u = real.get(name)
            who = dataclasses.replace(atk, username=name, user_id=u.user_id if u else "",
                                      tenant_id=u.tenant_id if u else tenant_by_domain[name.split("@")[1]])
            g.auth_line(ms, who, "failure", "bad_password" if u else "unknown_user")
            g.edge_line(ms, self.ip, "POST", LOGIN_PATH, 401, rng.randrange(60, 90), ATTACKER_UA, "-")
        self.failures, self.usernames = len(attempts), len(names)
        self.admin_failures = attempts.count(self.admin.username)

        # 2. One success for the admin, from an IP the admin has never used.
        self.sid = f"ses_{g.hex(12, rng)}"
        g.auth_line(self.success_ms, atk, "success", sid=self.sid, mfa="push")
        g.edge_line(self.success_ms, self.ip, "POST", LOGIN_PATH, 200, rng.randrange(300, 600), ATTACKER_UA, "-")

        # 3. Bank/PII read burst under the stolen session.
        bank = find_endpoint(g.cfg.endpoints, "GET /v1/employees/{id}/bank_accounts")
        emp = find_endpoint(g.cfg.endpoints, "GET /v1/employees/{id}")
        n = int(self.spec["exfil_requests"])
        for ms in sorted(rng.randrange(self.exfil_start, self.exfil_end) for _ in range(n)):
            ep = bank if rng.random() < 0.7 else emp
            self._request(atk, ep, ms, 200)
        self.exfil_requests = n

        # 4. Bulk payroll export; its job shares the request's trace_id.
        exp = find_endpoint(g.cfg.endpoints, "POST /v1/payroll/reports/export")
        self.export = self._request(atk, exp, self.export_ms, 201, job="payroll_report_export")

        self._crawler()
        self._nat()

    def _request(self, u, ep, ms, status, job=""):
        g, rng = self.g, self.rng
        path = ep.path.replace("{id}", str(rng.randrange(1000, 100000)))
        dur = round(lognormal(rng, ep.median_ms, ep.p99_ms), 1)
        trace_id, span_id, req_id = g.hex(32, rng), g.hex(16, rng), f"req_{g.hex(12, rng)}"
        g.api_line(ms, u, ep, path, status, dur, self.sid, trace_id, span_id, req_id)
        g.edge_line(ms, u.ip, ep.method, path, status, rng.randrange(200, 8000), u.ua)
        j = g.job(job, u, trace_id, req_id, ms + int(dur), rng=rng, failed=False) if job else None
        # Only the export trace is forced; the read burst is sampled like any traffic.
        g.requests.append({"ms": ms, "dur": dur, "ep": ep, "path": path, "status": status, "u": u,
                           "trace_id": trace_id, "span_id": span_id, "req_id": req_id, "job": j,
                           "slow_db": False, "force": bool(job)})
        return {"ts": iso(ms), "request_id": req_id, "trace_id": trace_id,
                "job_id": j["job_id"] if j else "", "job_done": iso(j["done_ms"]) if j else ""}

    def _crawler(self):
        """Decoy: high-volume crawler around the attack. All 200s, never authenticates."""
        g, rng, c = self.g, self.rng, self.crawler
        t0, t1 = self.start_ms - 10 * MIN, self.start_ms + 20 * MIN
        for ms in sorted(rng.randrange(t0, t1) for _ in range(int(c["requests"]))):
            g.edge_line(ms, c["ip"], "GET", rng.choice(CRAWL_PATHS), 200, rng.randrange(2000, 40000),
                        CRAWLER_UA, "-")
        self.crawler_truth = {"ip": c["ip"], "requests": int(c["requests"]),
                              "window": {"start": iso(t0), "end": iso(t1)}}

    def _nat(self):
        """Decoy: an office NAT, many real users of one tenant logging in through one IP
        over 15 min. Enough failures to trip a naive per-IP threshold, but a high success
        ratio and no read burst."""
        g, rng, c = self.g, self.rng, self.nat
        users = [u for u in g.users if u.tenant_id == c["tenant"]]
        t0 = self.start_ms
        fails = succ = 0
        # Exactly `failures` failed attempts spread over the logins, so the success ratio
        # is fixed by config, not by sampling luck.
        per_login = [0] * int(c["logins"])
        for _ in range(int(c["failures"])):
            per_login[rng.randrange(len(per_login))] += 1
        for i in range(int(c["logins"])):
            u = dataclasses.replace(users[i % len(users)], ip=c["ip"])
            ms = rng.randrange(t0, t0 + 15 * MIN)
            for j in range(per_login[i]):
                fm = ms - (j + 1) * rng.randrange(5_000, 30_000)
                g.auth_line(fm, u, "failure", rng.choice(["bad_password", "mfa_timeout"]))
                g.edge_line(fm, u.ip, "POST", LOGIN_PATH, 401, rng.randrange(60, 90), u.ua, "-")
                fails += 1
            g.auth_line(ms, u, "success", sid=f"ses_{g.hex(12, rng)}", mfa=rng.choice(["push", "totp"]))
            g.edge_line(ms, u.ip, "POST", LOGIN_PATH, 200, rng.randrange(300, 600), u.ua, "-")
            succ += 1
        self.nat_truth = {"ip": c["ip"], "tenant": c["tenant"], "users": min(len(users), int(c["logins"])),
                          "failures": fails, "successes": succ, "success_ratio": round(succ / (succ + fails), 4)}

    def truth(self) -> dict:
        return {
            "name": self.name, "attacker_ip": self.ip, "tenant": self.tenant.id,
            "user": {"user_id": self.admin.user_id, "username": self.admin.username, "role": self.admin.role,
                     "home_ip": self.admin.ip},
            "phases": {
                "stuffing": {"start": iso(self.start_ms), "end": iso(self.start_ms + self.stuff_ms),
                             "failures": self.failures, "usernames": self.usernames,
                             "admin_failures": self.admin_failures},
                "success": {"ts": iso(self.success_ms), "session_id": self.sid},
                "exfil": {"start": iso(self.exfil_start), "end": iso(self.exfil_end),
                          "requests": self.exfil_requests},
                "export": self.export,
            },
            "decoys": {"crawler": self.crawler_truth, "nat": self.nat_truth},
        }

    def detections(self) -> list[dict]:
        return [
            {"rule": "credential_stuffing", "entity_type": "ip", "entity": self.ip,
             "window": {"start": iso(self.start_ms), "end": iso(self.start_ms + self.stuff_ms)}},
            {"rule": "sensitive_action_after_new_ip_login", "entity_type": "user",
             "entity": self.admin.user_id, "tenant": self.tenant.id, "ts": self.export["ts"]},
        ]

    def non_detections(self) -> list[dict]:
        return [{"rule": "credential_stuffing", "entity_type": "ip", "entity": self.crawler["ip"], "decoy": "crawler"},
                {"rule": "credential_stuffing", "entity_type": "ip", "entity": self.nat["ip"], "decoy": "nat"}]


SCENARIOS = {"deploy_spike": DeploySpike, "slow_endpoint": SlowEndpoint,
             "account_takeover_exfil": AccountTakeover}


def build(g) -> list[Scenario]:
    unknown = [s.get("name") for s in g.cfg.scenarios if s.get("name") not in SCENARIOS]
    if unknown:
        raise ValueError(f"unknown scenario(s) {unknown}; known: {sorted(SCENARIOS)}")
    return [SCENARIOS[s["name"]](g, s) for s in g.cfg.scenarios]


if __name__ == "__main__":
    from .config import load
    from .generate import Generator
    g = Generator(load(sys.argv[1] if len(sys.argv) > 1 else "tools/loggen/examples/incidents.yaml"))
    for sc in g.scenarios:
        print(f"{sc.name:24} {iso(sc.start_ms)} .. {iso(sc.end_ms)}")

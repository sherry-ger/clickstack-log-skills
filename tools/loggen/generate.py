"""loggen core generator: deterministic background traffic (spec.md J.2, task J2).

Streams (one file each):
  edge.log      nginx combined  → logs.nginx_access  (ServiceName 'edge' at load time)
  auth.ndjson   SSO logins      → logs.auth_events
  api.ndjson    API gateway     → logs.app_logs      (service api-gateway)
  jobs.ndjson   job worker      → logs.app_logs      (service job-worker, same trace_id)
  traces.otlp.jsonl  OTLP JSON spans → logs.otel_traces (api root → db, enqueue → worker)
plus ground_truth.json (run id, window, line counts per stream).

Traces share trace_id/span_id with the api and job log lines, so HyperDX can pivot
between them. Every 5xx, failed job and slow (≥ endpoint p95) request is kept; the rest
are sampled at traces.sample_rate and carry SampleRate = 1/rate.

Usage:
  python -m tools.loggen --config tools/loggen/examples/baseline.yaml \
      [--end 2026-12-15T12:00:00Z] [--seed 7] [--duration 24h] [--out out/loggen]

Determinism: one seeded random.Random drives everything; timestamps are integer
milliseconds; nothing iterates a set or uses hash(). Same seed + end + duration →
byte-identical files.
"""
from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import math
import os
import random
import time
from dataclasses import dataclass

from . import scenarios
from .config import Config, Endpoint, load

MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
FIRST = ["dana", "lee", "sam", "alex", "jordan", "riley", "casey", "morgan", "taylor", "jamie",
         "avery", "quinn", "rowan", "harper", "emery", "parker", "sage", "reese", "blake", "drew"]
LAST = ["kim", "okafor", "lindqvist", "moreau", "tanaka", "silva", "novak", "haddad", "osei",
        "brennan", "castillo", "iyer", "fischer", "nakamura", "adeyemi", "petrov", "walsh", "ruiz"]
USER_AGENTS = [
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_6) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15",
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:133.0) Gecko/20100101 Firefox/133.0",
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
]
BOT_AGENTS = [
    "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)",
    "Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)",
    "python-requests/2.32.3",
    "Mozilla/5.0 zgrab/0.x",
]
# (path, status) pairs crawlers and scanners hit; the scanner paths 404.
BOT_PATHS = [("/", 200), ("/robots.txt", 200), ("/sitemap.xml", 200), ("/login", 200),
             ("/wp-login.php", 404), ("/.env", 404), ("/.git/config", 404), ("/admin", 404)]
STATIC = ["/static/app.js", "/static/app.css", "/static/vendor.js", "/static/logo.svg", "/favicon.ico"]
SERVER_ERRORS, CLIENT_ERRORS = [500, 502, 503, 504], [400, 403, 404, 409, 422]
# ServiceName per stream. The JSON streams carry it in their `service` field; the edge
# ServiceName is set at load time (NGINX_SERVICE_NAME). load.py and cleanup.py use this
# map to find a run's rows.
SERVICES = {"edge": "edge", "api": "api-gateway", "jobs": "job-worker", "auth": "sso"}
# Planted unparseable lines (ground_truth "malformed"); each agent must dead-letter them.
MALFORMED = {"edge": 'GARBAGE not-a-combined-log-line "unterminated',
             "api": '{"timestamp":"truncated json line',
             "jobs": 'job-worker: plain text, not json',
             "auth": '{"service":"sso","outcome":'}
Z99 = 2.326  # z-score of the 99th percentile; turns (median, p99) into lognormal sigma
Z95 = 1.645  # z-score of the 95th percentile; the "slow request" threshold for trace keeping
# OTLP enums (opentelemetry-proto trace.proto)
KIND = {"server": 2, "client": 3, "producer": 4, "consumer": 5}
STATUS_ERROR = 2
DB_OP = {"GET": "SELECT", "POST": "INSERT", "PATCH": "UPDATE", "PUT": "UPDATE", "DELETE": "DELETE"}
# Planted span without service.name: the traces gateway must dead-letter it.
MALFORMED["spans"] = ('{"resourceSpans":[{"resource":{"attributes":[]},"scopeSpans":[{"scope":{"name":"loggen"},'
                      '"spans":[{"traceId":"00000000000000000000000000000bad","spanId":"0000000000000bad",'
                      '"name":"no service.name","kind":1,"startTimeUnixNano":"0","endTimeUnixNano":"0"}]}]}]}')
SERVICES["spans"] = [SERVICES["api"], SERVICES["jobs"]]  # otel_traces rows of a run


@dataclass
class User:
    tenant_id: str
    user_id: str
    username: str
    role: str
    ip: str
    ua: str


def iso_ms(ms: int) -> str:
    s, rem = divmod(ms, 1000)
    t = time.gmtime(s)
    return f"{t.tm_year:04d}-{t.tm_mon:02d}-{t.tm_mday:02d}T{t.tm_hour:02d}:{t.tm_min:02d}:{t.tm_sec:02d}.{rem:03d}Z"


def nginx_time(ms: int) -> str:
    # Built by hand: strftime's %b is locale-dependent, which would break byte-identity.
    t = time.gmtime(ms // 1000)
    return f"{t.tm_mday:02d}/{MONTHS[t.tm_mon - 1]}/{t.tm_year:04d}:{t.tm_hour:02d}:{t.tm_min:02d}:{t.tm_sec:02d} +0000"


def dumps(obj: dict) -> str:
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False)


def attrs(d: dict) -> list:
    """OTLP JSON attribute list. Ints are int64, which OTLP JSON encodes as strings."""
    return [{"key": k, "value": {"intValue": str(v)} if isinstance(v, int) else {"stringValue": str(v)}}
            for k, v in d.items()]


class Generator:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.rng = random.Random(cfg.seed)
        self.requests: list[dict] = []  # trace candidates, in generation order
        self.start_ms = int(cfg.start.timestamp()) * 1000
        self.end_ms = int(cfg.end.timestamp()) * 1000
        self.out: dict[str, list[tuple[int, str]]] = {"edge": [], "auth": [], "api": [], "jobs": [], "spans": []}
        self.users = self._make_users()
        self.ep_cum = self._cum([e.weight for e in cfg.endpoints])
        self.sessions: dict[tuple[str, int], str] = {}  # (user_id, day) → session_id
        self.scenarios = scenarios.build(self)  # own RNGs; never draw from self.rng

    # ---------- helpers ----------
    @staticmethod
    def _cum(weights):
        acc, out = 0.0, []
        for w in weights:
            acc += w
            out.append(acc)
        return out

    def hex(self, nchars: int, rng: random.Random | None = None) -> str:
        return f"{(rng or self.rng).getrandbits(nchars * 4):0{nchars}x}"

    def ip_in(self, net: ipaddress.IPv4Network) -> str:
        # Skip network/broadcast addresses.
        return str(net.network_address + self.rng.randrange(1, net.num_addresses - 1))

    def lognormal_ms(self, median: float, p99: float) -> float:
        sigma = math.log(p99 / median) / Z99
        return self.rng.lognormvariate(math.log(median), sigma)

    def count(self, lam: float) -> int:
        """Event count for one bucket: floor(lam) plus one more with probability frac(lam).
        Cheap and deterministic; per-minute noise comes from the ±15% jitter on lam."""
        n = int(lam)
        return n + (1 if self.rng.random() < lam - n else 0)

    def emit(self, stream: str, ms: int, line: str) -> None:
        # Lines past the window end (e.g. a job still running at `end`) are not written.
        if self.start_ms <= ms <= self.end_ms:
            self.out[stream].append((ms, line))

    def _make_users(self) -> list[User]:
        users, seen = [], set()  # `seen` is only membership-tested, never iterated
        for t in self.cfg.tenants:
            for i in range(t.users):
                uid = f"usr_{self.rng.randrange(10000, 100000)}"
                while uid in seen:
                    uid = f"usr_{self.rng.randrange(10000, 100000)}"
                seen.add(uid)
                name = f"{self.rng.choice(FIRST)}.{self.rng.choice(LAST)}"
                role = "admin" if i == 0 else ("manager" if self.rng.random() < 0.1 else "employee")
                users.append(User(t.id, uid, f"{name}{i}@{t.domain}", role,
                                  self.ip_in(t.cidr), self.rng.choice(USER_AGENTS)))
        return users

    # ---------- scenario hooks ----------
    def version_at(self, ms: int) -> str:
        for sc in self.scenarios:
            v = sc.version_at(ms)
            if v:
                return v
        return self.cfg.version

    def apply_scenarios(self, ms: int, ep: Endpoint, status: int, dur: float) -> tuple[int, float, bool]:
        slow_db = False
        for sc in self.scenarios:
            status, dur, slow = sc.affect(ms, ep, status, dur)
            slow_db |= slow
        return status, dur, slow_db

    # ---------- streams ----------
    def login(self, u: User, ms: int) -> str:
        """The day's first request triggers an SSO login just before it (sometimes after a
        failure). Returns the session id shared by that user's API calls that day."""
        key = (u.user_id, ms // 86_400_000)
        if key in self.sessions:
            return self.sessions[key]
        sid = f"ses_{self.hex(12)}"
        self.sessions[key] = sid
        at = ms - self.rng.randrange(5_000, 120_000)
        if self.rng.random() < self.cfg.login_failure_rate:
            reason = self.rng.choice(["bad_password", "bad_password", "mfa_timeout"])
            self.auth_line(at - self.rng.randrange(10_000, 40_000), u, "failure", reason)
        self.auth_line(at, u, "success", sid=sid, mfa=self.rng.choice(["push", "totp"]))
        return sid

    def api_line(self, ms: int, u: User, ep: Endpoint, path: str, status: int, dur: float, sid: str,
                 trace_id: str, span_id: str, req_id: str) -> None:
        level = "error" if status >= 500 else ("warn" if status >= 400 else "info")
        self.emit("api", ms, dumps({
            "timestamp": None, "level": level, "service": SERVICES["api"], "version": self.version_at(ms),
            "env": self.cfg.env, "trace_id": trace_id, "span_id": span_id, "request_id": req_id,
            "tenant_id": u.tenant_id, "user_id": u.user_id, "session_id": sid,
            "client_ip": u.ip, "method": ep.method, "endpoint": ep.path, "path": path,
            "status": status, "duration_ms": dur, "message": f"{ep.method} {ep.path} {status}"}))

    def edge_line(self, ms: int, ip: str, method: str, path: str, status: int, size: int, ua: str,
                  referer: str = "https://app.example/") -> None:
        self.emit("edge", ms, f'{ip} - - [{nginx_time(ms)}] "{method} {path} HTTP/1.1" '
                              f'{status} {size} "{referer}" "{ua}"')

    def auth_line(self, ms: int, u: User, outcome: str, reason: str = "", sid: str = "", mfa: str = "",
                  user_id: str | None = None, tenant_id: str | None = None) -> None:
        self.emit("auth", ms, dumps({
            "timestamp": None, "level": "info" if outcome == "success" else "warn",
            "service": SERVICES["auth"], "event_type": "login", "outcome": outcome, "reason": reason,
            "tenant_id": u.tenant_id if tenant_id is None else tenant_id,
            "user_id": u.user_id if user_id is None else user_id, "username": u.username,
            "client_ip": u.ip, "user_agent": u.ua, "mfa": mfa, "session_id": sid,
            "message": f"login {outcome} {u.username}" + (f" {reason}" if reason else "")}))

    def request(self, ms: int) -> None:
        """One background API request. Scenario effects (deploy_spike, slow_endpoint) draw
        from the scenario's own RNG, and a job suppressed by an injected 5xx still makes
        its draws (dry run), so the main RNG stream, and therefore every line outside the
        scenario windows, is identical to a run without scenarios."""
        cfg, rng = self.cfg, self.rng
        u = self.users[rng.randrange(len(self.users))]
        ep: Endpoint = cfg.endpoints[rng.choices(range(len(cfg.endpoints)), cum_weights=self.ep_cum)[0]]
        sid = self.login(u, ms)
        path = ep.path.replace("{id}", str(rng.randrange(1000, 100000)))
        r = rng.random()
        if r < ep.error_rate:
            status = rng.choice(SERVER_ERRORS)
        elif r < ep.error_rate + ep.client_error_rate:
            status = rng.choice(CLIENT_ERRORS)
        else:
            status = 201 if ep.method == "POST" else 200
        dur = round(self.lognormal_ms(ep.median_ms, ep.p99_ms), 1)
        base_status = status
        status, dur, slow_db = self.apply_scenarios(ms, ep, status, dur)
        trace_id, span_id, req_id = self.hex(32), self.hex(16), f"req_{self.hex(12)}"
        self.api_line(ms, u, ep, path, status, dur, sid, trace_id, span_id, req_id)
        # Drawn from the pre-scenario status: randrange over different ranges consumes
        # different amounts of RNG state, so drawing on the injected status would shift
        # every later line. An injected error maps the size into the error-page range.
        size = rng.randrange(80, 400) if base_status >= 400 else rng.randrange(200, 8000)
        if status >= 400 and base_status < 400:
            size = 80 + size % 320
        self.edge_line(ms, u.ip, ep.method, path, status, size, u.ua)
        if rng.random() < cfg.static_per_request:
            sm = ms + rng.randrange(50, 1500)
            st = rng.choice([200, 200, 200, 304])
            self.edge_line(sm, u.ip, "GET", rng.choice(STATIC), st,
                           0 if st == 304 else rng.randrange(1000, 90000), u.ua)
        job = None
        if ep.job and base_status < 400:
            job = self.job(ep.job, u, trace_id, req_id, ms + int(dur), dry=status >= 400)
        self.requests.append({"ms": ms, "dur": dur, "ep": ep, "path": path, "status": status, "u": u,
                              "trace_id": trace_id, "span_id": span_id, "req_id": req_id, "job": job,
                              "slow_db": slow_db, "force": False})

    def job(self, name: str, u: User, trace_id: str, req_id: str, queued_ms: int,
            rng: random.Random | None = None, dry: bool = False, failed: bool | None = None) -> dict | None:
        """Queue → start → finish lines sharing the request's trace_id. `dry` makes the same
        RNG draws but writes nothing (keeps the stream aligned); `failed` forces the outcome."""
        rng = rng or self.rng
        jt = self.cfg.jobs[name]
        job_id, span_id = f"job_{self.hex(12, rng)}", self.hex(16, rng)
        wait = round(rng.lognormvariate(math.log(jt.wait_median_ms), 0.6), 1)
        run = round(rng.lognormvariate(math.log(jt.run_median_ms), 0.5), 1)
        drawn_failed = rng.random() < jt.fail_rate
        if dry:
            return None
        failed = drawn_failed if failed is None else failed
        base = {"timestamp": None, "level": "info", "service": SERVICES["jobs"],
                "version": self.cfg.version, "env": self.cfg.env, "trace_id": trace_id,
                "span_id": span_id, "job_id": job_id, "job_type": name, "queue": jt.queue,
                "request_id": req_id, "tenant_id": u.tenant_id, "user_id": u.user_id}
        started_ms = queued_ms + int(wait)
        done_ms = started_ms + int(run)
        for ms, state, w, r in ((queued_ms, "queued", 0, 0), (started_ms, "started", wait, 0),
                                (done_ms, "failed" if failed else "succeeded", wait, run)):
            line = dict(base, state=state, wait_ms=w, run_ms=r, message=f"job {name} {state}")
            if state == "failed":
                line["level"] = "error"
            self.emit("jobs", ms, dumps(line))
        return {"name": name, "queue": jt.queue, "job_id": job_id, "span_id": span_id,
                "queued_ms": queued_ms, "started_ms": started_ms, "done_ms": done_ms, "failed": failed}

    def bot(self, ms: int) -> None:
        path, status = self.rng.choice(BOT_PATHS)
        ip = self.ip_in(self.cfg.bot_cidr)
        self.emit("edge", ms, f'{ip} - - [{nginx_time(ms)}] "GET {path} HTTP/1.1" {status} '
                              f'{self.rng.randrange(150, 3000)} "-" "{self.rng.choice(BOT_AGENTS)}"')

    # ---------- traces ----------
    def p95_ms(self, ep: Endpoint) -> float:
        sigma = math.log(ep.p99_ms / ep.median_ms) / Z99
        return ep.median_ms * math.exp(Z95 * sigma)

    def traces(self) -> None:
        """One OTLP JSON line per kept request: root SERVER span (= the api log line's
        span_id), a db CLIENT child, and for queued jobs a PRODUCER enqueue span plus the
        worker's CONSUMER span (= the job log lines' span_id).

        Each trace's sampling draw and span details come from an RNG seeded by its own
        trace_id, so whether one trace is kept can never change another."""
        cfg = self.cfg
        self.kept = {"error": 0, "slow": 0, "sampled": 0, "scenario": 0}
        self.n_spans = 0
        for r in self.requests:
            ep, job = r["ep"], r["job"]
            rng = random.Random(r["trace_id"])
            sampled = rng.random() < cfg.trace_sample_rate  # always drawn: fixed draw order
            if r["force"]:
                reason, rate = "scenario", 1
            elif r["status"] >= 500 or (job and job["failed"]):
                reason, rate = "error", 1
            elif r["dur"] >= self.p95_ms(ep):
                reason, rate = "slow", 1
            elif sampled:
                reason, rate = "sampled", round(1 / cfg.trace_sample_rate)
            else:
                continue
            t0 = r["ms"] * 1_000_000
            t1 = t0 + int(r["dur"] * 1_000_000)
            if t1 > self.end_ms * 1_000_000:  # request still in flight at `end`: no trace yet
                continue
            self.kept[reason] += 1
            extra = {"SampleRate": rate} if rate > 1 else {}
            tid, root = r["trace_id"], r["span_id"]

            def span(sid, parent, name, kind, start, end, a, error=""):
                s = {"traceId": tid, "spanId": sid, "parentSpanId": parent, "name": name,
                     "kind": KIND[kind], "startTimeUnixNano": str(start), "endTimeUnixNano": str(end),
                     "attributes": attrs({**a, **extra})}
                if error:
                    s["status"] = {"code": STATUS_ERROR, "message": error}
                return s

            u = r["u"]
            api = [span(root, "", f"{ep.method} {ep.path}", "server", t0, t1, {
                "http.request.method": ep.method, "http.route": ep.path, "url.path": r["path"],
                "http.response.status_code": r["status"], "request_id": r["req_id"],
                "tenant.id": u.tenant_id, "user.id": u.user_id, "client.address": u.ip},
                error=f"HTTP {r['status']}" if r["status"] >= 500 else "")]
            # The db call takes 30–70% of the request, somewhere inside it.
            # Table from the route: /v1/payroll/runs → payroll_runs, /v1/me → users.
            segs = [p for p in ep.path.split("/") if p and not p.startswith("{") and p not in ("v1", "export")]
            table = "users" if segs == ["me"] else "_".join(segs)
            op = DB_OP.get(ep.method, "SELECT")
            # slow_endpoint scenario: the db call is where the time goes.
            frac = rng.uniform(0.85, 0.95) if r["slow_db"] else rng.uniform(0.3, 0.7)
            d0 = t0 + int((t1 - t0) * rng.uniform(0.02, 0.98 - frac))
            api.append(span(self.hex(16, rng), root, f"{op} hr.{table}", "client", d0, d0 + int((t1 - t0) * frac), {
                "db.system.name": "postgresql", "db.namespace": "hr", "db.operation.name": op,
                "db.collection.name": table, "server.address": "pg-primary.internal.example"}))
            worker = []
            if job:
                q_end = job["queued_ms"] * 1_000_000
                enq = self.hex(16, rng)
                msg = {"messaging.system": "rabbitmq", "messaging.destination.name": job["queue"],
                       "messaging.message.id": job["job_id"]}
                api.append(span(enq, root, f"publish {job['queue']}", "producer",
                                q_end - rng.randrange(1, 5) * 1_000_000, q_end,
                                {**msg, "messaging.operation.type": "send"}))
                if job["done_ms"] <= self.end_ms:  # worker span only once the job finished
                    worker.append(span(job["span_id"], enq, f"process {job['queue']}", "consumer",
                                       job["started_ms"] * 1_000_000, job["done_ms"] * 1_000_000,
                                       {**msg, "messaging.operation.type": "process",
                                        "job.type": job["name"], "job.id": job["job_id"],
                                        "tenant.id": u.tenant_id, "user.id": u.user_id},
                                       error="job failed" if job["failed"] else ""))
            res = [(SERVICES["api"], api, self.version_at(r["ms"]))] + \
                  ([(SERVICES["jobs"], worker, cfg.version)] if worker else [])
            line = {"resourceSpans": [
                {"resource": {"attributes": attrs({"service.name": svc, "service.version": ver,
                                                   "deployment.environment.name": cfg.env})},
                 "scopeSpans": [{"scope": {"name": "loggen", "version": cfg.version}, "spans": spans}]}
                for svc, spans, ver in res]}
            self.out["spans"].append((r["ms"], dumps(line)))
            self.n_spans += len(api) + len(worker)

    # ---------- driver ----------
    def run(self) -> None:
        cfg, rng = self.cfg, self.rng
        t0 = self.start_ms
        while t0 < self.end_ms:
            t1 = min(t0 + 60_000, self.end_ms)
            frac = (t1 - t0) / 60_000  # last bucket may be partial
            hour = time.gmtime(t0 // 1000).tm_hour
            lam = cfg.requests_per_min * cfg.diurnal[hour] * frac * rng.uniform(0.85, 1.15)
            for _ in range(self.count(lam)):
                self.request(rng.randrange(t0, t1))
            for _ in range(self.count(cfg.bot_per_min * frac)):
                self.bot(rng.randrange(t0, t1))
            t0 = t1
        for sc in self.scenarios:  # attack + decoy events, after the background
            sc.generate()
        self.traces()

    def write(self, out_dir: str) -> dict:
        os.makedirs(out_dir, exist_ok=True)
        files = {"edge": "edge.log", "auth": "auth.ndjson", "api": "api.ndjson", "jobs": "jobs.ndjson",
                 "spans": "traces.otlp.jsonl"}
        counts, malformed = {}, {}
        for stream, fname in files.items():
            rows = sorted(self.out[stream], key=lambda r: r[0])  # stable: ties keep emit order
            # counts = rows each stream lands in ClickHouse; a traces line holds several spans.
            counts[stream] = self.n_spans if stream == "spans" else len(rows)
            # Planted garbage at seeded positions; it takes the timestamp of the row it
            # precedes only for placement, it carries no timestamp of its own.
            n_bad = int(self.cfg.malformed.get(stream, 0)) if rows else 0
            for pos in sorted((self.rng.randrange(len(rows) + 1) for _ in range(n_bad)), reverse=True):
                rows.insert(pos, (None, MALFORMED[stream]))
            malformed[stream] = n_bad
            with open(os.path.join(out_dir, fname), "w", newline="\n") as f:
                for ms, line in rows:
                    # JSON lines carry "timestamp":null as a placeholder so key order matches
                    # the json-generic samples; fill it in here from the sort key.
                    if ms is not None and line.startswith("{"):
                        line = line.replace('"timestamp":null', f'"timestamp":"{iso_ms(ms)}"', 1)
                    f.write(line + "\n")
        start_iso, end_iso = iso_ms(self.start_ms)[:-5] + "Z", iso_ms(self.end_ms)[:-5] + "Z"
        run_id = hashlib.sha256(f"{self.cfg.seed}|{start_iso}|{end_iso}".encode()).hexdigest()[:12]
        truth = {
            "run_id": run_id, "seed": self.cfg.seed,
            "window": {"start": start_iso, "end": end_iso},
            "files": files, "counts": counts, "malformed": malformed,
            "services": {k: SERVICES[k] for k in files},
            "traces": {"count": len(self.out["spans"]), "kept": self.kept,
                       "sample_rate": self.cfg.trace_sample_rate},
            "scenarios": [sc.truth() for sc in self.scenarios],
            "expected_detections": [d for sc in self.scenarios for d in sc.detections()],
            "expected_non_detections": [d for sc in self.scenarios
                                        for d in getattr(sc, "non_detections", list)()],
        }
        with open(os.path.join(out_dir, "ground_truth.json"), "w", newline="\n") as f:
            json.dump(truth, f, indent=2, sort_keys=True)
            f.write("\n")
        return truth


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(prog="python -m tools.loggen", description=__doc__.split("\n")[0])
    ap.add_argument("--config", required=True)
    ap.add_argument("--end", help="ISO 8601 or 'now' (overrides config)")
    ap.add_argument("--seed", type=int, help="overrides config")
    ap.add_argument("--duration", help="e.g. 24h (overrides config)")
    ap.add_argument("--out", default="out/loggen")
    a = ap.parse_args(argv)
    cfg = load(a.config, seed=a.seed, end=a.end, duration=a.duration)
    t = time.monotonic()
    g = Generator(cfg)
    g.run()
    truth = g.write(a.out)
    print(f"run {truth['run_id']} seed={cfg.seed} {truth['window']['start']} .. {truth['window']['end']} "
          f"→ {a.out}  {truth['counts']}  ({time.monotonic() - t:.1f}s)")


if __name__ == "__main__":
    main()

"""Assert a loaded loggen run's planted incidents against the live tables (task J5).

Every check is driven by the run's ground_truth.json and scoped to the run (its
ServiceNames inside its window). Where the generator knows the exact planted count, the
check asserts equality; the spec's thresholds (spike ≥ N%, < 1% outside, NAT ratio ≥ 0.7,
p95 elevated only inside the window) are asserted as well.

With --security (task J7) it also checks clickstack-security on the attack: the skill's
ioc_hunt.sql / entity_timeline.sql against the raw tables and the planted kill chain, and
that each detection rule found exactly the ground-truth entity and no decoy (waiting up
to --wait seconds for the rules' 5-minute refresh).

Usage:  python -m tools.loggen.verify --run out/loggen [--security] [--check-env .env.loggen]
Exit status 1 if any check fails.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path

from .ch import CH, quote
from .load import REPO, window_sql

SLOW_MIN_RATIO = 0.5   # p95 inside the window ≥ factor × this × p95 outside
SLOW_HOUR_MAX = 2.0    # no other hour's p95 > this × the outside p95
SLOW_HOUR_MIN_N = 30   # ignore hours with fewer requests on the endpoint (p95 too noisy)
SPIKE_MIN_RATIO = 0.8  # injected 5xx share ≥ error_rate × this (sampling slack)
SECURITY_QUERIES = REPO / ".claude/skills/clickstack-security/queries"


def ts(iso: str) -> str:
    """ground-truth ISO ms → ClickHouse DateTime64 literal."""
    return f"toDateTime64({quote(iso.replace('T', ' ').rstrip('Z'))}, 3)"


class Verifier:
    def __init__(self, ch: CH, truth: dict):
        self.ch, self.t = ch, truth
        w0, w1 = window_sql(truth)
        self.w0, self.w1 = w0, w1
        self.run = f"Timestamp >= {w0} AND Timestamp <= {w1}"
        self.failed = 0

    def check(self, name: str, ok: bool, detail: str) -> None:
        self.failed += not ok
        print(f"{'PASS' if ok else 'FAIL'}  {name}: {detail}")

    def q(self, sql: str):
        return self.ch.rows(sql)[0]

    def api(self, where: str) -> str:
        return f"logs.app_logs WHERE ServiceName = 'api-gateway' AND {self.run} AND {where}"

    # ---------- deploy_spike ----------
    def deploy_spike(self, s: dict) -> None:
        a, b = ts(s["window"]["start"]), ts(s["window"]["end"])
        inside = f"Timestamp >= {a} AND Timestamp < {b}"
        targets = " OR ".join(f"(LogAttributes['method'] = {quote(k.split(' ', 1)[0])} AND "
                              f"LogAttributes['endpoint'] = {quote(k.split(' ', 1)[1])})" for k in s["endpoints"])
        n, err = map(int, self.q(f"SELECT count(), countIf(status >= 500) FROM {self.api(f'{inside} AND ({targets})')}"))
        self.check("deploy_spike targeted requests / 5xx = planted",
                   (n, err) == (s["requests"], s["errors"]), f"{n}/{err} vs {s['requests']}/{s['errors']}")
        rate = err / n if n else 0
        self.check(f"deploy_spike 5xx share ≥ {SPIKE_MIN_RATIO} × {s['error_rate']:.0%}",
                   rate >= s["error_rate"] * SPIKE_MIN_RATIO, f"{rate:.1%}")
        n_out, err_out = map(int, self.q(f"SELECT count(), countIf(status >= 500) FROM {self.api(f'NOT ({inside})')}"))
        out = err_out / n_out if n_out else 0
        self.check("api-gateway 5xx < 1% outside the spike", out < 0.01, f"{out:.2%} ({err_out}/{n_out})")
        wrong_in, wrong_out = map(int, self.q(
            f"SELECT countIf({inside} AND LogAttributes['version'] != {quote(s['version'])}), "
            f"countIf(NOT ({inside}) AND LogAttributes['version'] = {quote(s['version'])}) FROM {self.api('1')}"))
        self.check(f"version {s['version']} exactly inside the window (deploy → rollback)",
                   wrong_in == wrong_out == 0, f"{wrong_in} inside without it, {wrong_out} outside with it")

    # ---------- slow_endpoint ----------
    def slow_endpoint(self, s: dict) -> None:
        a, b = ts(s["window"]["start"]), ts(s["window"]["end"])
        method, path = s["endpoint"].split(" ", 1)
        ep = self.api(f"LogAttributes['method'] = {quote(method)} AND LogAttributes['endpoint'] = {quote(path)}")
        inside = f"Timestamp >= {a} AND Timestamp < {b}"
        n_in, p_in, p_out = self.q(
            f"SELECT countIf({inside}), quantileExactIf(0.95)(duration_ms, {inside}), "
            f"quantileExactIf(0.95)(duration_ms, NOT ({inside})) FROM {ep}")
        n_in, p_in, p_out = int(n_in), float(p_in), float(p_out)
        self.check("slow_endpoint requests in window = planted", n_in == s["requests"], f"{n_in} vs {s['requests']}")
        need = s["factor"] * SLOW_MIN_RATIO
        self.check(f"slow_endpoint p95 inside ≥ {need:g}× outside", p_in >= need * p_out,
                   f"{p_in:.0f} ms vs {p_out:.0f} ms ({p_in / p_out:.1f}×)")
        hours = self.ch.rows(
            f"SELECT toStartOfHour(Timestamp) h, count() n, quantileExact(0.95)(duration_ms) p FROM {ep} "
            f"AND NOT ({inside}) GROUP BY h HAVING n >= {SLOW_HOUR_MIN_N} ORDER BY p DESC LIMIT 1")
        worst = float(hours[0][2]) if hours else 0.0
        self.check(f"slow_endpoint no other hour's p95 > {SLOW_HOUR_MAX:g}× outside p95",
                   worst <= SLOW_HOUR_MAX * p_out, f"worst hour {worst:.0f} ms ({hours[0][0] if hours else '-'})")

    # ---------- account_takeover_exfil ----------
    def account_takeover_exfil(self, s: dict) -> None:
        ip, user, ph = s["attacker_ip"], s["user"], s["phases"]
        ip6 = f"toIPv6({quote(ip)})"
        auth = f"logs.auth_events WHERE ServiceName = 'sso' AND {self.run}"
        fails, succ, succ_user, names = self.q(
            f"SELECT countIf(LogAttributes['outcome'] = 'failure'), countIf(LogAttributes['outcome'] = 'success'), "
            f"anyIf(user_id, LogAttributes['outcome'] = 'success'), uniqExact(username) FROM {auth} AND client_ip = {ip6}")
        st = ph["stuffing"]
        self.check("attacker failed logins / distinct usernames = planted",
                   (int(fails), int(names)) == (st["failures"], st["usernames"]),
                   f"{fails}/{names} vs {st['failures']}/{st['usernames']}")
        self.check("attacker exactly 1 success, for the admin", int(succ) == 1 and succ_user == user["user_id"],
                   f"{succ} success(es), user {succ_user or '-'}")
        before = int(self.q(f"SELECT count() FROM {auth} AND user_id = {quote(user['user_id'])} AND client_ip = {ip6} "
                            f"AND LogAttributes['outcome'] = 'success' AND Timestamp < {ts(ph['success']['ts'])}")[0])
        self.check("attacker IP is new for the admin (no earlier success from it)", before == 0, f"{before} earlier")
        e401, e200 = map(int, self.q(
            f"SELECT countIf(status = 401), countIf(status = 200) FROM logs.nginx_access WHERE ServiceName = 'edge' "
            f"AND {self.run} AND remote_addr = {quote(ip)} AND request_uri = '/sso/login'"))
        self.check("edge /sso/login from attacker: 401s = failures, one 200", (e401, e200) == (st["failures"], 1),
                   f"{e401} × 401, {e200} × 200")
        n_api, n_sess = map(int, self.q(
            f"SELECT count(), countIf(LogAttributes['session_id'] = {quote(ph['success']['session_id'])}) "
            f"FROM {self.api(f'client_ip = {ip6}')}"))
        want = ph["exfil"]["requests"] + 1
        self.check("attacker API requests = read burst + export, all on the stolen session",
                   n_api == n_sess == want, f"{n_api} requests, {n_sess} on session, expected {want}")
        ex = ph["export"]
        req_trace = self.ch.rows(f"SELECT TraceId FROM {self.api(f'request_id = {quote(ex['request_id'])}')}")
        job = self.ch.rows(
            f"SELECT count(), uniqExact(TraceId), any(TraceId), groupArray(LogAttributes['state']) FROM logs.app_logs "
            f"WHERE ServiceName = 'job-worker' AND {self.run} AND job_id = {quote(ex['job_id'])}")[0]
        ok = (len(req_trace) == 1 and req_trace[0][0] == ex["trace_id"] and int(job[0]) == 3
              and int(job[1]) == 1 and job[2] == ex["trace_id"])
        self.check("export job shares trace_id with its request (queued/started/succeeded)", ok,
                   f"request trace {req_trace[0][0] if req_trace else '-'}, job lines {job[0]} {job[3]}, "
                   f"job traces {job[1]}")
        spans = self.q(f"SELECT count(), countIf(SpanKind = 'Consumer') FROM logs.otel_traces "
                       f"WHERE TraceId = {quote(ex['trace_id'])}")
        self.check("export trace in otel_traces (root … worker)", int(spans[0]) >= 4 and int(spans[1]) == 1,
                   f"{spans[0]} spans, {spans[1]} consumer")

        cr, nat = s["decoys"]["crawler"], s["decoys"]["nat"]
        cr_auth = int(self.q(f"SELECT count() FROM {auth} AND client_ip = toIPv6({quote(cr['ip'])})")[0])
        cr_n, cr_200 = map(int, self.q(
            f"SELECT count(), countIf(status = 200) FROM logs.nginx_access WHERE ServiceName = 'edge' "
            f"AND {self.run} AND remote_addr = {quote(cr['ip'])}"))
        self.check("decoy crawler: 0 auth events, all planted requests 200",
                   cr_auth == 0 and cr_n == cr_200 == cr["requests"], f"{cr_auth} auth, {cr_200}/{cr_n} × 200")
        nf, ns = map(int, self.q(
            f"SELECT countIf(LogAttributes['outcome'] = 'failure'), countIf(LogAttributes['outcome'] = 'success') "
            f"FROM {auth} AND client_ip = toIPv6({quote(nat['ip'])})"))
        ratio = ns / (ns + nf) if ns + nf else 0
        self.check("decoy NAT: failures/successes = planted, success ratio ≥ 0.7",
                   (nf, ns) == (nat["failures"], nat["successes"]) and ratio >= 0.7,
                   f"{nf} failures, {ns} successes, ratio {ratio:.2f}")

    # ---------- clickstack-security (J7), with --security ----------
    def security(self, s: dict, wait_s: int) -> None:
        """Runs the skill's own query files (queries/*.sql) with HTTP query parameters, so
        what's checked is exactly what ships. Needs the security schema and rules applied."""
        ip, user, ph = s["attacker_ip"], s["user"], s["phases"]
        st, exfil, ex = ph["stuffing"], ph["exfil"], ph["export"]

        # 1. ioc_hunt summary = raw tables = planted counts, per source.
        want = {"auth_events": st["failures"] + 1,                         # failures + the success
                "nginx_access": st["failures"] + 1 + exfil["requests"] + 1,  # login 401s/200, reads, export
                "app_logs": exfil["requests"] + 1}                           # reads + export (jobs carry no IP)
        hunt = {r[0]: (int(r[1]), r[2], r[3]) for r in self.query_file(
            "ioc_hunt.sql", 0, entity_type="ip", entity=ip, start=self.day(s, -1), end=self.day(s, 2))}
        raw = {}
        for src in want:
            n, a, b = self.q(f"SELECT count(), toString(min(Timestamp)), toString(max(Timestamp)) FROM logs.{src} "
                             f"WHERE {self.run} AND client_ip = toIPv6({quote(ip)})")
            raw[src] = (int(n), a, b)
        self.check("ioc_hunt.sql for the attacker IP: per-source count/first/last = raw tables = planted",
                   hunt == raw and {k: v[0] for k, v in hunt.items()} == want,
                   f"hunt {hunt}" + ("" if hunt == raw else f" vs raw {raw}") + f", planted counts {want}")

        # 2. entity_timeline.sql for the compromised user, attack rows in kill-chain order.
        end = (datetime.fromisoformat(ex["job_done"].rstrip("Z")) + timedelta(seconds=2)).strftime("%Y-%m-%d %H:%M:%S")
        rows = self.query_file("entity_timeline.sql", 0, entity_type="user", entity=user["user_id"],
                               start=st["start"].replace("T", " ")[:19], end=end)
        # columns: Timestamp, source, service, summary, ip_text, user, username, tenant, session, request_id, trace_id
        phases = []
        for r in rows:
            if not (r[4] == ip or r[8] == ph["success"]["session_id"] or r[9] == ex["request_id"]):
                continue  # the admin's own traffic from home, interleaved
            label = ("stuffing" if r[1] == "auth_events" and "failure" in r[3] else
                     "success" if r[1] == "auth_events" else
                     "job" if r[3].startswith("job ") else
                     "export" if "export" in r[3] else "pii/bank read")
            if not phases or phases[-1] != label:
                phases.append(label)
        chain = ["stuffing", "success", "pii/bank read", "export", "job"]
        self.check("entity_timeline.sql for the admin: stuffing → success → pii/bank reads → export → job",
                   phases == chain, " → ".join(phases) or "no rows")

        # 3. Detections: true positives exactly the ground-truth entities, no decoys. The
        # rules run every 5 min, so wait for both expected detections first.
        in_run = f"window_start >= {self.w0} AND window_start <= {self.w1}"
        expected = {d["rule"]: d["entity"] for d in self.t["expected_detections"] if "entity_type" in d and d["rule"] in
                    ("credential_stuffing", "sensitive_action_after_new_ip_login")}
        deadline = time.time() + wait_s
        while True:
            got = {}
            for rule, ent in self.ch.rows(f"SELECT rule_id, entity FROM logs.detections FINAL WHERE {in_run}"):
                got.setdefault(rule, set()).add(ent)
            if all(r in got for r in expected) or time.time() > deadline:
                break
            time.sleep(20)
        for rule, ent in expected.items():
            self.check(f"detections {rule}: exactly {{{ent}}} (true positive, no false positives)",
                       got.get(rule) == {ent}, f"{sorted(got.get(rule, []))}")
        decoys = {d["entity"] for d in self.t["expected_non_detections"]}
        hit = decoys & got.get("credential_stuffing", set())
        self.check("decoys (crawler, NAT) not detected", not hit, f"{sorted(hit) or 'none'}")
        n, n_final = self.q(f"SELECT (SELECT count() FROM logs.detections WHERE {in_run}), "
                            f"(SELECT count() FROM logs.detections FINAL WHERE {in_run})")
        self.check("detections: no duplicate keys (count = count FINAL)", int(n) == int(n_final), f"{n} vs {n_final}")

    def day(self, s: dict, offset: int) -> str:
        """Window start day + offset days, as a DateTime parameter."""
        d = datetime.fromisoformat(self.t["window"]["start"].rstrip("Z")).replace(hour=0, minute=0, second=0)
        return (d + timedelta(days=offset)).strftime("%Y-%m-%d %H:%M:%S")

    def query_file(self, name: str, index: int, **params) -> list[list]:
        """Statement `index` of a security query file, run with ClickHouse query parameters."""
        text = (SECURITY_QUERIES / name).read_text()
        stmts = [st for st in ("\n".join(l for l in text.splitlines() if not l.lstrip().startswith("--"))).split(";")
                 if st.strip()]
        return self.ch.rows(stmts[index], **{f"param_{k}": v for k, v in params.items()})


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--run", required=True)
    ap.add_argument("--check-env", default=str(REPO / ".env.loggen"))
    ap.add_argument("--security", action="store_true",
                    help="also check clickstack-security: ioc_hunt, entity_timeline, detections")
    ap.add_argument("--wait", type=int, default=420, help="seconds to wait for detections (rules refresh every 5 min)")
    a = ap.parse_args(argv)
    truth = json.loads((Path(a.run) / "ground_truth.json").read_text())
    v = Verifier(CH(a.check_env), truth)
    print(f"run {truth['run_id']}: {truth['window']['start']} .. {truth['window']['end']}")
    if not truth["scenarios"]:
        print("no scenarios in this run; nothing to verify")
    for s in truth["scenarios"]:
        getattr(v, s["name"])(s)
        if a.security and s["name"] == "account_takeover_exfil":
            v.security(s, a.wait)
    print(f"{'all checks passed' if not v.failed else f'{v.failed} check(s) FAILED'}")
    sys.exit(1 if v.failed else 0)


if __name__ == "__main__":
    main()

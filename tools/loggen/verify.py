"""Assert a loaded loggen run's planted incidents against the live tables (task J5).

Every check is driven by the run's ground_truth.json and scoped to the run (its
ServiceNames inside its window). Where the generator knows the exact planted count, the
check asserts equality; the spec's thresholds (spike ≥ N%, < 1% outside, NAT ratio ≥ 0.7,
p95 elevated only inside the window) are asserted as well.

Usage:  python -m tools.loggen.verify --run out/loggen [--check-env .env.loggen]
Exit status 1 if any check fails.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from .ch import CH, quote
from .load import REPO, window_sql

SLOW_MIN_RATIO = 0.5   # p95 inside the window ≥ factor × this × p95 outside
SLOW_HOUR_MAX = 2.0    # no other hour's p95 > this × the outside p95
SLOW_HOUR_MIN_N = 30   # ignore hours with fewer requests on the endpoint (p95 too noisy)
SPIKE_MIN_RATIO = 0.8  # injected 5xx share ≥ error_rate × this (sampling slack)


def ts(iso: str) -> str:
    """ground-truth ISO ms → ClickHouse DateTime64 literal."""
    return f"toDateTime64({quote(iso.replace('T', ' ').rstrip('Z'))}, 3)"


class Verifier:
    def __init__(self, ch: CH, truth: dict):
        self.ch, self.t = ch, truth
        w0, w1 = window_sql(truth)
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


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--run", required=True)
    ap.add_argument("--check-env", default=str(REPO / ".env.loggen"))
    a = ap.parse_args(argv)
    truth = json.loads((Path(a.run) / "ground_truth.json").read_text())
    v = Verifier(CH(a.check_env), truth)
    print(f"run {truth['run_id']}: {truth['window']['start']} .. {truth['window']['end']}")
    if not truth["scenarios"]:
        print("no scenarios in this run; nothing to verify")
    for s in truth["scenarios"]:
        getattr(v, s["name"])(s)
    print(f"{'all checks passed' if not v.failed else f'{v.failed} check(s) FAILED'}")
    sys.exit(1 if v.failed else 0)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""RT acceptance evaluator (component 4).  Reads rt_bench output (text) or a measurement JSON and a criterion file.

Verdicts: PASS | FAIL | ACCEPTANCE_CRITERION_MISSING | INVALID_MEASUREMENT.
  * No owner-APPROVED criterion  -> ACCEPTANCE_CRITERION_MISSING.  A latency number can never turn that into PASS.  The PROPOSED
    criterion in config/pulseguard/rt_acceptance.json is evaluated for information only and is always labelled PROPOSED_NOT_APPROVED.
  * A measurement that is corrupt (missing fields, NaN, non-monotonic percentiles, n=0) is INVALID_MEASUREMENT, never "fast".
  * Scheduling: if the criterion requires SCHED_FIFO and the run did not obtain it (or does not say), the verdict is FAIL.
Usage: rt_acceptance.py RT_BENCH_OUTPUT.txt|MEASUREMENT.json [--criterion FILE]   exit 0 PASS, 1 FAIL, 2 criterion missing, 3 invalid
"""
import json, math, os, re, sys

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
DEFAULT_CRITERION = os.path.join(REPO, "config", "pulseguard", "rt_acceptance.json")
_PAT = (("min_us", r"\bmin\s+([\d.]+)"), ("mean_us", r"\bmean\s+([\d.]+)"), ("p50_us", r"\bp50\s+([\d.]+)"), ("p99_us", r"\bp99\s+([\d.]+)"),
        ("p999_us", r"\bp99\.9\s+([\d.]+)"), ("max_us", r"\bMAX\s+([\d.]+)"))


def parse_rt_bench(text):
    """rt_bench line: 'wake-up latency (us): min .. mean .. p50 .. p99 .. p99.9 .. MAX ..' + 'samples N | > T us: K | ...' + 'SCHED_FIFO=yes|no'."""
    m = {}
    line = next((l for l in text.splitlines() if "wake-up latency" in l), "")
    for k, pat in _PAT:
        r = re.search(pat, line)
        if r: m[k] = float(r.group(1))
    r = re.search(r"\bsamples\s+(\d+)", text)
    if r: m["n"] = int(r.group(1))
    r = re.search(r">\s*(\d+)\s*us:\s*(\d+)", text)
    if r: m["miss_threshold_us"], m["misses_over_threshold"] = int(r.group(1)), int(r.group(2))
    f = re.search(r"SCHED_FIFO=(\w+)", text)
    m["sched_fifo"] = f.group(1).lower() if f else "unknown"
    b = re.search(r"(\d+)\s+busy thread", text)
    m["busy_threads"] = int(b.group(1)) if b else None
    # rt_bench v2 extras (absent in older output -> None; nothing is guessed):
    r = re.search(r"samples_total\s+(\d+)\s+invalid\s+(\d+)", text)
    m["invalid_samples"] = int(r.group(2)) if r else None
    r = re.search(r"\bstatus=(\w+)", text)
    m["status"] = r.group(1) if r else None
    r = re.search(r"scheduling: requested=(\w+) state=(\w+)", text)
    m["sched_requested"], m["sched_state"] = (r.group(1), r.group(2)) if r else (None, None)
    r = re.search(r"clock: CLOCK_MONOTONIC .*?valid=(yes|NO)", text)
    m["clock_valid"] = (r.group(1) == "yes") if r else None
    r = re.search(r"load: profile=(\w+)", text)
    m["load_profile"] = r.group(1) if r else None
    return m


def from_v2_json(d):
    """Flatten an rt_bench -o / -J JSON (schema prt_rt_bench/2) into the keys used here.  Missing keys stay missing."""
    lat, sch, clk = d.get("latency_us") or {}, d.get("sched") or {}, d.get("clock") or {}
    m = {"min_us": lat.get("min"), "mean_us": lat.get("mean"), "p50_us": lat.get("p50"), "p99_us": lat.get("p99"), "p999_us": lat.get("p999"),
         "max_us": lat.get("max"), "n": d.get("samples_valid"), "invalid_samples": d.get("samples_invalid"), "status": d.get("status"),
         "sched_fifo": "yes" if sch.get("fifo_active") is True else ("no" if sch.get("fifo_active") is False else "unknown"),
         "sched_requested": ("yes" if sch.get("requested") else "no") if "requested" in sch else None, "sched_state": sch.get("state"),
         "clock_valid": clk.get("valid"), "load_profile": (d.get("load") or {}).get("profile"), "platform": d.get("platform"),
         "busy_threads": d.get("busy_threads")}
    return {k: v for k, v in m.items() if v is not None}


def validate(m):
    """Problems that make a measurement untrustworthy (empty list = usable)."""
    pr = []
    for k in ("min_us", "p50_us", "p99_us", "max_us", "n"):
        v = m.get(k)
        if v is None: pr.append("missing %s" % k); continue
        if isinstance(v, float) and (math.isnan(v) or math.isinf(v)): pr.append("%s is not finite" % k)
        if v < 0: pr.append("%s is negative" % k)
    if not pr:
        chain = [m[k] for k in ("min_us", "p50_us", "p99_us", "max_us")]
        if "p999_us" in m: chain.insert(3, m["p999_us"])
        if any(a > b for a, b in zip(chain, chain[1:])): pr.append("percentiles are not monotonic (min<=p50<=p99<=p99.9<=max violated)")
        if m["n"] <= 0: pr.append("sample count is zero")
    if m.get("sched_fifo") not in ("yes", "no", "unknown"): pr.append("sched_fifo value invalid")
    # v2 validity (only when the run reports it): any invalid sample, a non-COMPLETE status or an invalid clock voids the measurement
    if m.get("invalid_samples"): pr.append("%d invalid sample(s): the run is not usable evidence" % m["invalid_samples"])
    if m.get("status") not in (None, "COMPLETE"): pr.append("run status is %s, not COMPLETE" % m["status"])
    if m.get("clock_valid") is False: pr.append("monotonic clock reported invalid (backwards or failed reads)")
    return pr


def _limits(c, m):
    out = []
    if c.get("require_sched_fifo") and m.get("sched_fifo") != "yes":
        out.append("SCHED_FIFO required but run reports '%s'%s" % (m.get("sched_fifo"),
                   (" (scheduling state %s)" % m["sched_state"]) if m.get("sched_state") else ""))
    if c.get("require_load_profile") and m.get("load_profile") != c["require_load_profile"]:
        out.append("load profile %r measured, %r required" % (m.get("load_profile"), c["require_load_profile"]))
    if c.get("min_samples") and m["n"] < c["min_samples"]: out.append("n=%d < min_samples %d" % (m["n"], c["min_samples"]))
    for key, lim in (("p50_us_max", "p50_us"), ("p99_us_max", "p99_us"), ("max_us_max", "max_us")):
        if c.get(key) is not None and m[lim] > c[key]: out.append("%s %.1f > %s %.1f" % (lim, m[lim], key, c[key]))
    return out


def evaluate(m, criterion):
    bad = validate(m)
    res = {"measurement": m, "problems": bad}
    if bad:
        res["verdict"] = "INVALID_MEASUREMENT"; return res
    ap = criterion.get("approved") or {}
    res["proposed_not_approved"] = {"label": "PROPOSED_NOT_APPROVED (information only)", "violations": _limits(criterion.get("proposed") or {}, m),
                                    "rationale": (criterion.get("proposed") or {}).get("rationale")}
    if not ap or not ap.get("approved_by"):
        res["verdict"] = "ACCEPTANCE_CRITERION_MISSING"
        res["reason"] = "no owner-approved numeric criterion in the criterion file; a latency number alone is not acceptance"
        return res
    v = _limits(ap, m)
    res["violations"] = v
    res["verdict"] = "FAIL" if v else "PASS"
    res["criterion_approved_by"] = ap["approved_by"]
    return res


def main(argv):
    if not argv: print(__doc__); return 3
    src = argv[0]
    crit = DEFAULT_CRITERION
    if "--criterion" in argv: crit = argv[argv.index("--criterion") + 1]
    txt = open(src, encoding="utf-8", errors="replace").read()
    if src.endswith(".json"):
        m = json.loads(txt)
        if isinstance(m, dict) and m.get("schema") == "prt_rt_bench/2": m = from_v2_json(m)
    else:
        m = parse_rt_bench(txt)
    r = evaluate(m, json.load(open(crit)))
    print(json.dumps(r, indent=1))
    return {"PASS": 0, "FAIL": 1, "ACCEPTANCE_CRITERION_MISSING": 2, "INVALID_MEASUREMENT": 3}[r["verdict"]]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

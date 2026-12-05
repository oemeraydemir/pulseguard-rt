#!/usr/bin/env python3
"""Deterministic, fail-closed validation of per-zone lane occupancy measurements (component 9).

Input is the 'Z<n> zone=.. lane_now=.. lane_max=..' lines printed by t_lane_diag (or an equivalent JSON list).  The measurement is
validated structurally first; the acceptance verdict needs an OWNER-APPROVED model in config/pulseguard/lane_acceptance.json
({"approved": {"approved_by": str, "model": "handoff_register"|"bounded_queue", "capacity": int>0}}).  No model is invented:
approved == null -> ACCEPTANCE_MODEL_MISSING (never PASS).  A model-only measurement is SIMULATED/host data, not plant evidence.
Verdicts: INVALID_MEASUREMENT | ACCEPTANCE_MODEL_MISSING | FAIL | PASS.  Exit 0 only for PASS.
"""
import json, os, re, sys

DEFAULT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "config", "pulseguard", "lane_acceptance.json")
_LINE = re.compile(r"^Z(\d+)\s+zone=(\d+)\s+lane_now=(-?\d+)\s+lane_max=(-?\d+)")
MODELS = ("handoff_register", "bounded_queue")


def parse(text):
    out = []
    for ln in text.splitlines():
        m = _LINE.match(ln.strip())
        if m:
            out.append({"index": int(m.group(1)), "zone": int(m.group(2)), "lane_now": int(m.group(3)), "lane_max": int(m.group(4))})
    return out


def validate(zones):
    bad = []
    if not isinstance(zones, list) or not zones:
        return ["no zone measurements"]
    seen = set()
    for z in zones:
        if not isinstance(z, dict) or any(not isinstance(z.get(k), int) or isinstance(z.get(k), bool) for k in ("zone", "lane_now", "lane_max")):
            bad.append("zone record malformed: %r" % (z,)); continue
        # Measurements taken from a STALE / unavailable telemetry snapshot are not measurements: acceptance needs a fresh observation.
        if z.get("stale") not in (None, False): bad.append("zone %s measurement is from a stale or unavailable telemetry snapshot" % z.get("zone"))
        if z["zone"] in seen: bad.append("duplicate zone %d" % z["zone"])
        seen.add(z["zone"])
        if z["lane_now"] < 0 or z["lane_max"] < 0: bad.append("zone %d negative occupancy" % z["zone"])
        elif z["lane_now"] > z["lane_max"]: bad.append("zone %d lane_now %d > lane_max %d (lane_max is a high-water mark)" % (z["zone"], z["lane_now"], z["lane_max"]))
    return bad


def _approved_problems(ap):
    p = []
    if not isinstance(ap, dict) or not isinstance(ap.get("approved_by"), str) or not ap["approved_by"].strip(): p.append("approved_by missing")
    if not isinstance(ap, dict) or ap.get("model") not in MODELS: p.append("model must be one of %s" % ", ".join(MODELS))
    cap = ap.get("capacity") if isinstance(ap, dict) else None
    if not isinstance(cap, int) or isinstance(cap, bool) or cap <= 0: p.append("capacity must be a positive integer")
    elif isinstance(ap, dict) and ap.get("model") == "handoff_register" and cap != 1: p.append("handoff_register capacity is 1 by definition")
    return p


def evaluate(zones, criterion):
    bad = validate(zones)
    res = {"zones": zones, "problems": bad, "scope": "model/host measurement; not plant evidence"}
    if bad:
        res["verdict"] = "INVALID_MEASUREMENT"; return res
    ap = (criterion or {}).get("approved")
    if not ap:
        res.update(verdict="ACCEPTANCE_MODEL_MISSING", reason="no owner-approved lane model in the criterion file; occupancy numbers alone are not acceptance"); return res
    ap_bad = _approved_problems(ap)
    if ap_bad:
        res.update(verdict="ACCEPTANCE_MODEL_MISSING", reason="approved block unusable: " + "; ".join(ap_bad)); return res
    viol = ["zone %d lane_max %d > capacity %d" % (z["zone"], z["lane_max"], ap["capacity"]) for z in zones if z["lane_max"] > ap["capacity"]]
    res.update(violations=viol, verdict="FAIL" if viol else "PASS", criterion_approved_by=ap["approved_by"], model=ap["model"], capacity=ap["capacity"])
    return res


def main(argv):
    if not argv: print(__doc__); return 3
    txt = open(argv[0], encoding="utf-8", errors="replace").read()
    zones = json.loads(txt) if argv[0].endswith(".json") else parse(txt)
    crit = argv[argv.index("--criterion") + 1] if "--criterion" in argv else DEFAULT
    r = evaluate(zones, json.load(open(crit)))
    print(json.dumps(r, indent=1))
    return 0 if r["verdict"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

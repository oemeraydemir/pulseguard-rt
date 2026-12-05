#!/usr/bin/env python3
"""hil_gate.py - executable acceptance gate for ROBOT-HIL zero-motion evidence (docs/HIL_ACCEPTANCE_GATE_20261129.md).

PURPOSE: make the HIL acceptance rule of docs/HIL_ROBOT_CONDITIONAL_WORKSTREAM.md section 4 ("independent physical measurement of zero-motion; not
software-simulated") MECHANICAL, so the day a rig exists the verdict is not a judgement call.  This tool is OBSERVATIONAL: it reads files, prints a
verdict, and has no connection to safe_state_manager, any actuator, the cell, or any protective path.  It cannot stop, resume or authorise anything.

WHAT IT REFUSES TO DO (by design):
  * invent acceptance numbers: stop-latency / residual-speed / hold limits come ONLY from an owner-approved criteria file; none -> CRITERIA_NOT_DEFINED
  * accept anything that is not an independent physical measurement (SIMULATED / SYNTHETIC / ACK flags / missing provenance -> HIL_NOT_PHYSICAL)
  * accept an unattested record (HMAC-SHA256 over the canonical record with an owner/rig key; same scheme and key-file format as pgrt/probe_binding.py)
  * treat SAFE_STOP_SENT as proof of anything but the REQUEST: the measurement must reference a real SAFE_STOP_SENT event (run_id, seq) in a supplied events file
  * compare clocks that are not verified-synchronised: without verified sync the stop->zero-motion ordering is not established (a PASS is impossible)
A PASS means: "a key holder attested a physical measurement that meets the owner's criteria for that referenced stop request".  Its trust equals the trust in key
custody and rig calibration - it is NOT certification, NOT SIL / IEC 61508 evidence, and says nothing about any other stop, axis, speed or configuration.

usage: hil_gate.py --measurement M.json --criteria C.json --events EVENTS.jsonl --key KEYFILE [--json]
exit : 0 HIL_PHYSICAL_PASS | 2 HIL_INVALID | 3 HIL_NOT_PHYSICAL | 4 CRITERIA_NOT_DEFINED | 5 HIL_PHYSICAL_UNAUTHENTICATED |
       6 STOP_REF_NOT_CROSS_CHECKED | 7 ORDERING_NOT_ESTABLISHED | 8 HIL_PHYSICAL_FAIL
"""
import argparse, datetime, hashlib, hmac, json, math, os, sys

SCHEMA_M = "hil-zero-motion/1"
SCHEMA_C = "hil-criteria/1"
PROV_PHYSICAL = "PHYSICAL_INDEPENDENT_MEASUREMENT"
STOP_EVENT = "SAFE_STOP_SENT"            # a REQUEST event; never STOP_RECEIVED / STATE_STOPPED / ACK
EXIT = {"HIL_PHYSICAL_PASS": 0, "HIL_INVALID": 2, "HIL_NOT_PHYSICAL": 3, "CRITERIA_NOT_DEFINED": 4, "HIL_PHYSICAL_UNAUTHENTICATED": 5,
        "STOP_REF_NOT_CROSS_CHECKED": 6, "ORDERING_NOT_ESTABLISHED": 7, "HIL_PHYSICAL_FAIL": 8}


class Verdict(Exception):
    def __init__(self, name, why, detail=None):
        super().__init__(why); self.name, self.why, self.detail = name, why, detail or {}


def canonical(rec):
    r = {k: v for k, v in rec.items() if k != "attestation"}
    return json.dumps(r, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def mac_for(key, rec):
    return hmac.new(key, canonical(rec), hashlib.sha256).hexdigest()


def key_id(key):
    return hashlib.sha256(key).hexdigest()[:8]


def load_key(path):
    """same format as pgrt/probe_binding.py: raw bytes or hex string, >= 32 bytes; else None"""
    if not path or not os.path.isfile(path):
        return None
    try:
        with open(path, "rb") as f:
            raw = f.read().strip()
    except OSError:
        return None
    try:
        k = bytes.fromhex(raw.decode("ascii"))
    except (ValueError, UnicodeDecodeError):
        k = raw
    return k if len(k) >= 32 else None


def _num(v, positive=False):
    ok = isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)
    return ok and (v > 0 if positive else v >= 0)


def parse_utc(s):
    try:
        d = datetime.datetime.fromisoformat(str(s).replace("Z", "+00:00"))
    except ValueError:
        return None
    return d if d.tzinfo else None


def check_criteria(c):
    """owner-approved criteria; EVERY number must be present and positive - nothing is defaulted"""
    if not isinstance(c, dict) or c.get("schema") != SCHEMA_C:
        raise Verdict("CRITERIA_NOT_DEFINED", "criteria file missing or not %s" % SCHEMA_C)
    for k in ("approved_by", "approved_utc"):
        if not isinstance(c.get(k), str) or not c[k].strip() or (k == "approved_utc" and parse_utc(c[k]) is None):
            raise Verdict("CRITERIA_NOT_DEFINED", "criteria not approved: %s missing/invalid (owner approval is required, D6)" % k)
    for k in ("max_stop_latency_ms", "max_residual_speed_mm_s", "min_hold_ms"):
        if not _num(c.get(k), positive=(k != "max_residual_speed_mm_s")):
            raise Verdict("CRITERIA_NOT_DEFINED", "criteria value %s is not defined (no default is ever assumed)" % k)
    if not (isinstance(c.get("min_samples_per_axis"), int) and not isinstance(c["min_samples_per_axis"], bool) and c["min_samples_per_axis"] >= 2):
        raise Verdict("CRITERIA_NOT_DEFINED", "criteria value min_samples_per_axis is not defined")
    ax = c.get("required_axes")
    if not (isinstance(ax, list) and ax and all(isinstance(a, str) and a for a in ax) and len(set(ax)) == len(ax)):
        raise Verdict("CRITERIA_NOT_DEFINED", "criteria value required_axes is not defined")
    return c


def check_record(m):
    if not isinstance(m, dict) or m.get("schema") != SCHEMA_M:
        raise Verdict("HIL_INVALID", "measurement is not %s" % SCHEMA_M)
    if m.get("provenance") != PROV_PHYSICAL:
        raise Verdict("HIL_NOT_PHYSICAL", "provenance %r is not %s: simulated / synthetic / flag-derived data can never satisfy the physical gate"
                      % (m.get("provenance"), PROV_PHYSICAL))
    for k in ("rig_id", "measured_utc"):
        if not isinstance(m.get(k), str) or not m[k].strip():
            raise Verdict("HIL_INVALID", "missing %s" % k)
    mt = parse_utc(m["measured_utc"])
    if mt is None:
        raise Verdict("HIL_INVALID", "measured_utc is not a timezone-aware ISO-8601 time")
    s = m.get("sensor")
    if not (isinstance(s, dict) and all(isinstance(s.get(k), str) and s[k].strip() for k in ("id", "kind", "calibration_ref", "calibration_valid_until_utc"))):
        raise Verdict("HIL_INVALID", "sensor{id,kind,calibration_ref,calibration_valid_until_utc} incomplete")
    cu = parse_utc(s["calibration_valid_until_utc"])
    if cu is None:
        raise Verdict("HIL_INVALID", "calibration_valid_until_utc is not a timezone-aware ISO-8601 time")
    if cu < mt:
        raise Verdict("HIL_INVALID", "sensor calibration had expired at measurement time")
    r = m.get("stop_ref")
    if not (isinstance(r, dict) and isinstance(r.get("run_id"), str) and r["run_id"] and isinstance(r.get("seq"), int) and not isinstance(r["seq"], bool)
            and r.get("event_type") == STOP_EVENT):
        raise Verdict("HIL_INVALID", "stop_ref must be {run_id, seq, event_type=%s}: the measurement must name the stop REQUEST it measures" % STOP_EVENT)
    ck = m.get("clock")
    if not (isinstance(ck, dict) and ck.get("domain") == "rig" and isinstance(ck.get("sync"), dict)):
        raise Verdict("HIL_INVALID", "clock{domain=rig, sync{...}} missing")
    if not isinstance(m.get("t_stop_request_rig_ns"), int) or isinstance(m.get("t_stop_request_rig_ns"), bool):
        raise Verdict("HIL_INVALID", "t_stop_request_rig_ns (the stop request expressed in the RIG clock) missing")
    smp = m.get("samples")
    if not (isinstance(smp, list) and smp):
        raise Verdict("HIL_INVALID", "samples missing")
    for i, x in enumerate(smp):
        if not (isinstance(x, dict) and isinstance(x.get("axis"), str) and isinstance(x.get("t_ns"), int) and not isinstance(x.get("t_ns"), bool) and _num(x.get("speed_mm_s"))):
            raise Verdict("HIL_INVALID", "sample %d malformed (axis:str, t_ns:int, speed_mm_s: finite >= 0)" % i)
    return m


def check_attestation(m, key):
    a = m.get("attestation")
    if key is None:
        raise Verdict("HIL_PHYSICAL_UNAUTHENTICATED", "no attestation key supplied: authenticity cannot be established")
    if not (isinstance(a, dict) and a.get("alg") == "HMAC-SHA256" and isinstance(a.get("mac"), str) and isinstance(a.get("kid"), str)):
        raise Verdict("HIL_PHYSICAL_UNAUTHENTICATED", "attestation{alg=HMAC-SHA256,kid,mac} missing")
    if a["kid"] != key_id(key):
        raise Verdict("HIL_PHYSICAL_UNAUTHENTICATED", "attestation key id %s does not match the supplied key (%s)" % (a["kid"], key_id(key)))
    if not hmac.compare_digest(a["mac"], mac_for(key, m)):
        raise Verdict("HIL_PHYSICAL_UNAUTHENTICATED", "attestation MAC mismatch: the record was altered or signed with another key")


def read_events(path):
    ev = []
    if not path or not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8") as f:
        for ln in f:
            ln = ln.strip()
            if ln:
                try:
                    ev.append(json.loads(ln))
                except ValueError:
                    raise Verdict("HIL_INVALID", "events file is not JSON lines")
    return ev


def check_stop_ref(m, events):
    if events is None:
        raise Verdict("STOP_REF_NOT_CROSS_CHECKED", "no events file supplied: the referenced %s event was not cross-checked" % STOP_EVENT)
    r = m["stop_ref"]
    for e in events:
        if isinstance(e, dict) and e.get("run_id") == r["run_id"] and e.get("seq") == r["seq"]:
            if e.get("event_type") != STOP_EVENT:
                raise Verdict("HIL_INVALID", "event (%s,%s) is %r, not %s: STOP_RECEIVED / STATE_STOPPED / ACKs are not the request and prove nothing about motion"
                              % (r["run_id"], r["seq"], e.get("event_type"), STOP_EVENT))
            return
    raise Verdict("STOP_REF_NOT_CROSS_CHECKED", "no event (%s,%s) in the events file" % (r["run_id"], r["seq"]))


def evaluate(m, c):
    sync = m["clock"]["sync"]
    off = sync.get("max_offset_us")
    if not (sync.get("verified") is True and _num(off)):
        raise Verdict("ORDERING_NOT_ESTABLISHED", "rig clock sync is not verified (or no max_offset_us bound): stop->zero-motion latency cannot be computed "
                      "(host/target/rig timestamps are never compared without verified synchronisation)")
    t0 = m["t_stop_request_rig_ns"]
    by = {a: [] for a in c["required_axes"]}
    for x in m["samples"]:
        if x["axis"] in by:
            by[x["axis"]].append((x["t_ns"], float(x["speed_mm_s"])))
    detail = {"axes": {}, "clock_uncertainty_us": off}
    worst = 0.0
    for a, ser in by.items():
        if len(ser) < c["min_samples_per_axis"]:
            raise Verdict("HIL_PHYSICAL_FAIL", "axis %s has %d samples (< %d)" % (a, len(ser), c["min_samples_per_axis"]), detail)
        if any(ser[i][0] >= ser[i + 1][0] for i in range(len(ser) - 1)):
            raise Verdict("HIL_INVALID", "axis %s timestamps are not strictly increasing" % a)
        if ser[0][0] >= t0 or ser[-1][0] <= t0:
            raise Verdict("HIL_PHYSICAL_FAIL", "axis %s samples do not span the stop request (need a sample strictly before AND strictly after it)" % a, detail)
        # settle time = first sample from which EVERY later sample is <= residual limit; it must be held for >= min_hold_ms
        lim = float(c["max_residual_speed_mm_s"])
        settle = None
        for i in range(len(ser) - 1, -1, -1):
            if ser[i][1] <= lim:
                settle = ser[i][0]
            else:
                break
        if settle is None:
            raise Verdict("HIL_PHYSICAL_FAIL", "axis %s never settled at or below %g mm/s (last sample %g mm/s)" % (a, lim, ser[-1][1]), detail)
        hold_ms = (ser[-1][0] - settle) / 1e6
        if hold_ms < c["min_hold_ms"]:
            raise Verdict("HIL_PHYSICAL_FAIL", "axis %s held <= %g mm/s for only %.3f ms (< %g ms)" % (a, lim, hold_ms, c["min_hold_ms"]), detail)
        lat_ms = max(0.0, (settle - t0) / 1e6) + off / 1000.0       # conservative: the clock uncertainty is ADDED to the latency
        detail["axes"][a] = {"settle_latency_ms_upper_bound": round(lat_ms, 3), "hold_ms": round(hold_ms, 3), "samples": len(ser)}
        worst = max(worst, lat_ms)
        if lat_ms > c["max_stop_latency_ms"]:
            raise Verdict("HIL_PHYSICAL_FAIL", "axis %s stop latency upper bound %.3f ms > %g ms" % (a, lat_ms, c["max_stop_latency_ms"]), detail)
    detail["worst_latency_ms_upper_bound"] = round(worst, 3)
    return detail


def judge(measurement, criteria, events, key, key_class=None):
    """key_class: declared custody class of the attestation key ("TEST" | "PRODUCTION" | None = not declared).  A key DECLARED as TEST (a
    probe_binding keygen TEST sidecar) can exercise this gate but can never attest HIL_PHYSICAL_PASS: the verdict is HIL_PHYSICAL_UNAUTHENTICATED."""
    try:
        m = check_record(measurement)                  # provenance is judged BEFORE anything can look like progress
        c = check_criteria(criteria)
        check_attestation(m, key)
        if key_class == "TEST":
            raise Verdict("HIL_PHYSICAL_UNAUTHENTICATED", "attestation key is declared TEST-class (non-production): it cannot authenticate physical HIL evidence")
        check_stop_ref(m, events)
        d = evaluate(m, c)
    except Verdict as v:
        return {"verdict": v.name, "reason": v.why, "detail": v.detail}
    return {"verdict": "HIL_PHYSICAL_PASS", "reason": "attested physical measurement meets the owner-approved criteria for the referenced stop request",
            "detail": d, "rig_id": m["rig_id"], "stop_ref": m["stop_ref"], "criteria_approved_by": c["approved_by"],
            "scope_note": "this stop request / these axes only; not certification, not SIL / IEC 61508 evidence"}


def _load(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def _key_class(path):
    """Declared class from <keyfile>.meta.json (same sidecar as pgrt/probe_binding.py); None when there is no usable sidecar."""
    try:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        from pgrt import probe_binding as pb
        k = load_key(path)
        c = pb.load_key_class(path, k) if k is not None else "UNKNOWN"
        return c if c in ("TEST", "PRODUCTION") else None
    except Exception:
        return None


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--measurement", required=True)
    p.add_argument("--criteria")
    p.add_argument("--events")
    p.add_argument("--key", default=os.environ.get("PRT_HIL_KEY_FILE"))
    p.add_argument("--json", action="store_true")
    a = p.parse_args(argv)
    m = _load(a.measurement)
    c = _load(a.criteria) if a.criteria else None
    try:
        ev = read_events(a.events)
    except Verdict as v:
        r = {"verdict": v.name, "reason": v.why, "detail": {}}
    else:
        r = {"verdict": "HIL_INVALID", "reason": "measurement file unreadable", "detail": {}} if m is None else judge(m, c, ev, (lambda k: k)(load_key(a.key)), _key_class(a.key))
    print(json.dumps(r, indent=2) if a.json else "%s: %s" % (r["verdict"], r["reason"]))
    return EXIT[r["verdict"]]


if __name__ == "__main__":
    sys.exit(main())

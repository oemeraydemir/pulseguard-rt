#!/usr/bin/env python3
"""Classify a virtual_cell <-> Virtual PLC QNX-guest result and bind it to the built binaries.

Verdicts: QNX_GUEST_OBSERVED / HOST_ONLY / FAILED / INVALID
Binding:  BOUND / MISMATCH / UNBOUND
Usage: python tool/check_vplc_cell_guest_result.py <vplc_cell_guest_check.json> [--require-bound]
Exit 0 only for QNX_GUEST_OBSERVED (and BOUND when --require-bound is present).
EVIDENCE CLASS: VIRTUAL_PLC_CELL_SYNTHETIC — one guest, these binaries, these checks; no physical PLC, real-time or isolation claim.
"""
import glob, json, os, sys

MIN_CHECKS = 13
SCHEMA = "pulseguard.vplc_cell_guest/1"
EVIDENCE = "VIRTUAL_PLC_CELL_SYNTHETIC"


def classify(d):
    if not isinstance(d, dict) or d.get("schema") != SCHEMA:
        return "INVALID", "not a %s file" % SCHEMA
    for k in ("result", "checks", "failed", "uname", "evidence_class", "log"):
        if k not in d:
            return "INVALID", "missing field " + k
    if d["evidence_class"] != EVIDENCE:
        return "INVALID", "evidence_class must be " + EVIDENCE
    if d["result"] != "PASS" or d["failed"] != 0:
        return "FAILED", "%s failed check(s)" % d["failed"]
    if not isinstance(d["checks"], int) or d["checks"] < MIN_CHECKS or len(d["log"]) < MIN_CHECKS \
            or not all(isinstance(x, dict) and x.get("pass") for x in d["log"]):
        return "INVALID", "fewer than %d passing checks recorded" % MIN_CHECKS
    sysname = str(d["uname"].get("sysname", ""))
    if sysname == "QNX":
        return "QNX_GUEST_OBSERVED", "probe PASS on QNX %s %s" % (d["uname"].get("release"), d["uname"].get("machine"))
    return "HOST_ONLY", "probe PASS on %s (%s): a host check, not QNX evidence" % (sysname or "unknown OS", d["uname"].get("machine"))


def _read_sums(path):
    out = {}
    with open(path) as f:
        for ln in f:
            p = ln.strip().split(None, 1)
            if len(p) == 2 and len(p[0]) == 64:
                out[os.path.basename(p[1].lstrip("*").strip())] = p[0].lower()
    return out


def _latest(root, pattern):
    c = sorted(glob.glob(os.path.join(root, pattern), recursive=True))
    return c[-1] if c else None


def binding(result_path, build_identity=None, vplc_sums=None):
    d = os.path.dirname(os.path.abspath(result_path))
    guest_file = os.path.join(d, "vplc_cell_guest_hashes.txt")
    if not os.path.exists(guest_file):
        return "UNBOUND", "vplc_cell_guest_hashes.txt missing"
    guest = _read_sums(guest_file)
    root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
    local_identity = os.path.join(d, "BUILD_IDENTITY.json")
    build_identity = build_identity or (local_identity if os.path.exists(local_identity) else _latest(root, "build/qnx-cross/*/*/BUILD_IDENTITY.json"))
    local_sums = os.path.join(d, "vplc_SHA256SUMS.txt")
    vplc_sums = vplc_sums or (local_sums if os.path.exists(local_sums) else _latest(root, "build/qnx-cross-vplc/*/*/SHA256SUMS.txt"))
    expected = {}
    if build_identity and os.path.exists(build_identity):
        with open(build_identity) as f:
            for k, v in json.load(f).get("binaries", {}).items():
                expected[k] = v.lower()
    if vplc_sums and os.path.exists(vplc_sums):
        expected.update(_read_sums(vplc_sums))
    if not expected:
        return "UNBOUND", "no build identity or SHA256SUMS found"
    for n, h in sorted(guest.items()):
        if n in expected and expected[n] != h:
            return "MISMATCH", "%s: built %s... but guest has %s..." % (n, expected[n][:12], h[:12])
    known = [n for n in guest if n in expected]
    if "virtual_cell" not in known or "virtual_plc" not in known:
        return "UNBOUND", "guest hashes do not identify virtual_cell and virtual_plc"
    return "BOUND", "guest binaries match build identity (%s)" % ", ".join(sorted(known))


if __name__ == "__main__":
    try:
        with open(sys.argv[1]) as f:
            data = json.load(f)
    except (IndexError, OSError, ValueError) as e:
        print("INVALID: cannot read result file (%s)" % e)
        sys.exit(2)
    v, why = classify(data)
    print("%s: %s" % (v, why))
    bd, bwhy = binding(sys.argv[1])
    print("binding %s: %s" % (bd, bwhy))
    if v != "QNX_GUEST_OBSERVED":
        sys.exit(1)
    sys.exit(3 if ("--require-bound" in sys.argv and bd != "BOUND") else 0)

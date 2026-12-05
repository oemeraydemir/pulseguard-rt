#!/usr/bin/env python3
"""Classify a Virtual PLC probe result file so a host run cannot be reported as a QNX run.

Verdicts:  QNX_GUEST_OBSERVED   probe PASS, uname.sysname == QNX, expected check count, evidence class SYNTHETIC
           HOST_ONLY            probe PASS but on another OS (a host check, never QNX evidence)
           FAILED               the probe reported failures
           INVALID              missing/ill-formed file or fields
Usage: python tool/check_vplc_guest_result.py <vplc_guest_check.json>      exit 0 only for QNX_GUEST_OBSERVED.
EVIDENCE CLASS note: even QNX_GUEST_OBSERVED covers a software PLC simulator on that guest, at that time, with that binary: no physical PLC, no real-time claim."""
import json, os, sys

MIN_CHECKS = 12


def classify(d):
    if not isinstance(d, dict) or d.get("schema") != "pulseguard.vplc_probe/1":
        return "INVALID", "not a pulseguard.vplc_probe/1 file"
    for k in ("result", "checks", "failed", "uname", "evidence_class"):
        if k not in d:
            return "INVALID", "missing field " + k
    if d["evidence_class"] != "VIRTUAL_PLC_SYNTHETIC":
        return "INVALID", "evidence_class must be VIRTUAL_PLC_SYNTHETIC"
    if d["result"] != "PASS" or d["failed"] != 0:
        return "FAILED", "%s failed check(s)" % d["failed"]
    if not isinstance(d["checks"], int) or d["checks"] < MIN_CHECKS or len(d.get("log", [])) < MIN_CHECKS or not all(x.get("pass") for x in d["log"]):
        return "INVALID", "fewer than %d passing checks recorded" % MIN_CHECKS
    sysname = str(d["uname"].get("sysname", ""))
    if sysname == "QNX":
        return "QNX_GUEST_OBSERVED", "probe PASS on QNX %s %s" % (d["uname"].get("release"), d["uname"].get("machine"))
    return "HOST_ONLY", "probe PASS on %s (%s): a host check, not QNX evidence" % (sysname or "unknown OS", d["uname"].get("machine"))


def _read_sums(path):
    """Parse 'hash  name' / 'hash *name' lines (sha256sum format) into {basename: hash}."""
    out = {}
    with open(path) as f:
        for ln in f:
            parts = ln.strip().split(None, 1)
            if len(parts) == 2 and len(parts[0]) == 64:
                out[os.path.basename(parts[1].lstrip("*").strip())] = parts[0].lower()
    return out


def binding(dirpath, names=("virtual_plc", "t_vplc_wire_probe")):
    """Is the result tied to the binaries that were BUILT?  Compares the build's SHA256SUMS.txt with vplc_guest_hashes.txt (hashes read on the guest).
    BOUND: both files present and every binary matches.  MISMATCH: a hash differs (the guest ran something else).  UNBOUND: a file is missing,
    so the result rests on the probe's own word (uname and pass/fail are self-reported by the probe; a hand-edited JSON would classify the same)."""
    built, guest = os.path.join(dirpath, "SHA256SUMS.txt"), os.path.join(dirpath, "vplc_guest_hashes.txt")
    for f in (built, guest):
        if not os.path.exists(f):
            return "UNBOUND", "%s missing: the binaries' identity on the guest is not recorded" % os.path.basename(f)
    b, g = _read_sums(built), _read_sums(guest)
    for n in names:
        if n not in b or n not in g:
            return "UNBOUND", "no hash for %s in %s" % (n, "build sums" if n not in b else "guest hashes")
        if b[n] != g[n]:
            return "MISMATCH", "%s: built %s... but guest has %s..." % (n, b[n][:12], g[n][:12])
    return "BOUND", "guest binaries match the build (%s)" % ", ".join("%s %s..." % (n, b[n][:12]) for n in names)


if __name__ == "__main__":
    try:
        with open(sys.argv[1]) as f:
            data = json.load(f)
    except (IndexError, OSError, ValueError) as e:
        print("INVALID: cannot read result file (%s)" % e)
        sys.exit(2)
    v, why = classify(data)
    print("%s: %s" % (v, why))
    bd, bwhy = binding(os.path.dirname(os.path.abspath(sys.argv[1])))
    print("binding %s: %s" % (bd, bwhy))
    if v != "QNX_GUEST_OBSERVED":
        sys.exit(1)
    sys.exit(3 if ("--require-bound" in sys.argv and bd != "BOUND") else 0)

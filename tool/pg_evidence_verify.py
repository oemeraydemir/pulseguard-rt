#!/usr/bin/env python3
"""pg_evidence_verify.py — integrity + consistency check of ONE PulseGuard evidence folder.

    python3 tool/pg_evidence_verify.py verify <run_dir> [--json]

What it checks (read-only, nothing is executed, nothing is rewritten):
  * summary.json schema/kind, events.jsonl (consecutive seq, monotonic clock, one run_id),
  * every file listed in SHA256SUMS.txt exists and its SHA-256 matches; unlisted files are reported,
  * assertion counts in summary.json equal a fresh recount of the raw logs,
  * no PASS test with failures / non-zero exit, counts equal the tally of tests,
  * no scenario is PASS while a required part is BLOCKED / NOT RUN,
  * shipped binaries (if present) match the recorded SHA-256.

Result: VERIFIED | VERIFIED_PARTIAL (some listed files/binaries are not shipped) | FAILED.
It does NOT re-run any test and does NOT prove the run happened on the claimed target;
it proves the package is intact and internally consistent.   Exit: 0 ok/partial, 1 FAILED, 2 usage.
"""
import hashlib, json, os, re, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pg_evidence_run as R

KINDS = ("HOST_MODEL_TEST", "QNX_GUEST_TEST")
SELF_FILES = {"SHA256SUMS.txt", "SHA256SUMS.original.txt", "SCRUB_NOTE.md"}

def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    return h.hexdigest()

def safe_rel(rel):
    return bool(rel) and not rel.startswith(("/", "\\")) and ".." not in rel.replace("\\", "/").split("/") and ":" not in rel

def verify(run_dir):
    checks = []
    def add(name, status, detail=""):
        checks.append({"name": name, "status": status, "detail": detail})
    if not os.path.isdir(run_dir):
        return {"result": "FAILED", "checks": [{"name": "run folder", "status": "FAIL", "detail": "not a directory"}]}
    sp = os.path.join(run_dir, "summary.json")
    try:
        s = json.load(open(sp, encoding="utf-8"))
    except Exception as e:
        return {"result": "FAILED", "checks": [{"name": "summary.json", "status": "FAIL", "detail": f"unreadable: {e}"}]}
    ok = s.get("schema") == R.SCHEMA and s.get("source_kind") in KINDS
    add("summary schema / source kind", "PASS" if ok else "FAIL", f"schema={s.get('schema')} kind={s.get('source_kind')}")
    tests = s.get("tests", {}) if isinstance(s.get("tests"), dict) else {}

    # --- manifest -------------------------------------------------------------
    mp = os.path.join(run_dir, "SHA256SUMS.txt")
    listed = {}
    if not os.path.exists(mp):
        add("manifest SHA256SUMS.txt", "MISSING", "no manifest in this folder")
    else:
        bad, miss, good = [], [], 0
        for line in open(mp, encoding="utf-8", errors="replace").read().splitlines():
            m = re.match(r"^([0-9a-f]{64})\s+\*?(.+)$", line)
            if not m: continue
            h, rel = m.groups()
            if not safe_rel(rel): bad.append(rel + " (unsafe path)"); continue
            listed[rel] = h
            p = os.path.join(run_dir, rel)
            if not os.path.exists(p): miss.append(rel)
            elif sha(p) != h: bad.append(rel)
            else: good += 1
        add("manifest hashes", "FAIL" if bad else "PASS", f"{good} match" + (f"; MISMATCH: {', '.join(bad[:8])}" if bad else ""))
        if miss: add("manifest files present", "MISSING", f"{len(miss)} listed file(s) not shipped, e.g. {', '.join(miss[:4])}")
        unl = []
        for root, _, files in os.walk(run_dir):
            for fn in files:
                rel = os.path.relpath(os.path.join(root, fn), run_dir).replace("\\", "/")
                if rel not in listed and fn not in SELF_FILES: unl.append(rel)
        add("unlisted files", "WARN" if unl else "PASS", f"{len(unl)} file(s) not in manifest" + (f": {', '.join(unl[:4])}" if unl else ""))

    # --- events -----------------------------------------------------------------
    ep = os.path.join(run_dir, "events.jsonl")
    if not os.path.exists(ep):
        add("events.jsonl", "MISSING", "no event log")
    else:
        prob, n, last_mono, run_ids, evs = [], 0, -1, set(), []
        for i, line in enumerate(open(ep, encoding="utf-8", errors="replace"), 1):
            try: e = json.loads(line)
            except ValueError: prob.append(f"line {i} not JSON"); continue
            n += 1; evs.append(e)
            if e.get("seq") != n: prob.append(f"seq gap at line {i} (got {e.get('seq')}, expected {n})")
            if not isinstance(e.get("mono_ns"), int) or e["mono_ns"] < last_mono: prob.append(f"clock not monotonic at seq {e.get('seq')}")
            else: last_mono = e["mono_ns"]
            run_ids.add(e.get("run_id"))
        if len(run_ids) > 1: prob.append("more than one run_id")
        if s.get("run_id") and run_ids and run_ids != {s.get("run_id")}: prob.append("event run_id differs from summary")
        if not evs or evs[0].get("event") != "run_start": prob.append("first event is not run_start")
        if not evs or evs[-1].get("event") != "run_end": prob.append("last event is not run_end")
        add("event log", "FAIL" if prob else "PASS", f"{n} events" + (f"; {'; '.join(prob[:4])}" if prob else ""))

    # --- assertion recount + status consistency -----------------------------------
    recount_bad, status_bad, recounted = [], [], 0
    for tid, t in tests.items():
        rp = t.get("raw_stdout")
        if t.get("status") == "PASS" and (t.get("failed", 0) or t.get("exit_code") not in (0, None)):
            status_bad.append(f"{tid}: PASS with failed={t.get('failed')} exit={t.get('exit_code')}")
        if rp and isinstance(t.get("assertions"), int):
            if not safe_rel(rp) or not os.path.exists(os.path.join(run_dir, rp)): continue
            asr = R.parse_assertions(open(os.path.join(run_dir, rp), encoding="utf-8", errors="replace").read())
            recounted += 1
            nf = sum(1 for x in asr if x["result"] == "FAIL")
            if len(asr) != t["assertions"] or nf != t.get("failed", 0):
                recount_bad.append(f"{tid}: summary {t['assertions']}/{t.get('failed')} vs raw {len(asr)}/{nf}")
    add("assertion recount from raw logs", "FAIL" if recount_bad else "PASS", f"{recounted} log(s) recounted" + (f"; {'; '.join(recount_bad[:3])}" if recount_bad else ""))
    tally = {k: sum(1 for t in tests.values() if t.get("status") == k) for k in ("PASS", "FAIL", "BLOCKED", "NOT RUN")}
    if s.get("counts") != tally: status_bad.append(f"counts {s.get('counts')} != tally {tally}")
    for sc in s.get("scenarios", []) or []:
        parts = [sc.get("host_model_status"), sc.get("qnx_guest_status")]
        if sc.get("overall") == "PASS" and any(p in ("BLOCKED", "NOT RUN", "FAIL") for p in parts):
            status_bad.append(f"scenario {sc.get('id')} PASS with part {parts}")
    add("status consistency", "FAIL" if status_bad else "PASS", "; ".join(status_bad[:4]) if status_bad else "counts, PASS/exit codes, scenario rollups consistent")

    # --- binaries -------------------------------------------------------------------
    withbin = {tid: t["binary_sha256"] for tid, t in tests.items() if t.get("binary_sha256")}
    if withbin:
        present = [tid for tid in withbin if os.path.exists(os.path.join(run_dir, "bin", tid))]
        wrong = [tid for tid in present if sha(os.path.join(run_dir, "bin", tid)) != withbin[tid]]
        if wrong: add("shipped binaries", "FAIL", "hash differs: " + ", ".join(wrong))
        elif not present: add("shipped binaries", "MISSING", f"{len(withbin)} recorded hash(es), binaries not shipped in this folder")
        else: add("shipped binaries", "PASS" if len(present) == len(withbin) else "MISSING", f"{len(present)}/{len(withbin)} present and matching")
    else:
        add("shipped binaries", "PASS", "no binary hashes recorded (nothing to compare)")

    st = [c["status"] for c in checks]
    result = "FAILED" if "FAIL" in st else ("VERIFIED_PARTIAL" if "MISSING" in st else "VERIFIED")
    return {"result": result, "run_id": s.get("run_id"), "source_kind": s.get("source_kind"), "checks": checks,
            "scope": "integrity + internal consistency only; tests are NOT re-run; target of the run is NOT proven by this check"}

def main(argv):
    if len(argv) < 3 or argv[1] != "verify":
        print(__doc__); return 2
    out = verify(argv[2])
    if "--json" in argv:
        print(json.dumps(out, indent=2))
    else:
        print(f"{out['result']}  {out.get('run_id', '')}")
        for c in out["checks"]: print(f"  {c['status']:8s} {c['name']}: {c['detail']}")
    return 1 if out["result"] == "FAILED" else 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))

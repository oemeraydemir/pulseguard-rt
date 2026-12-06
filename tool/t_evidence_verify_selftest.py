#!/usr/bin/env python3
"""Self-test of tool/pg_evidence_verify.py on a small SYNTHETIC evidence folder (built here, not a real run)."""
import hashlib, json, os, shutil, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import pg_evidence_verify as V
passed = failed = 0
def ck(c, m):
    global passed, failed
    if c: passed += 1; print("PASS:", m)
    else: failed += 1; print("FAIL:", m)
def sha(b): return hashlib.sha256(b).hexdigest()

def build(root):
    os.makedirs(os.path.join(root, "raw")); os.makedirs(os.path.join(root, "bin"))
    raw = b"PASS: a\nPASS: b\n"
    open(os.path.join(root, "raw", "t1.stdout.log"), "wb").write(raw)
    open(os.path.join(root, "bin", "t1"), "wb").write(b"binary")
    ev = [{"seq": 1, "mono_ns": 10, "run_id": "R1", "event": "run_start", "source": "runner"},
          {"seq": 2, "mono_ns": 20, "run_id": "R1", "event": "assertion", "source": "t1"},
          {"seq": 3, "mono_ns": 30, "run_id": "R1", "event": "run_end", "source": "runner"}]
    open(os.path.join(root, "events.jsonl"), "w").write("\n".join(json.dumps(e) for e in ev) + "\n")
    s = {"schema": "pg-evidence-1", "run_id": "R1", "source_kind": "HOST_MODEL_TEST", "counts": {"PASS": 1, "FAIL": 0, "BLOCKED": 0, "NOT RUN": 0},
         "tests": {"t1": {"id": "t1", "status": "PASS", "exit_code": 0, "assertions": 2, "failed": 0, "raw_stdout": "raw/t1.stdout.log", "binary_sha256": sha(b"binary")}},
         "scenarios": [{"id": "SC01", "host_model_status": "PASS", "qnx_guest_status": "NOT REQUIRED", "overall": "PASS"}]}
    json.dump(s, open(os.path.join(root, "summary.json"), "w"))
    with open(os.path.join(root, "SHA256SUMS.txt"), "w") as f:
        for r, _, fs in os.walk(root):
            for fn in sorted(fs):
                if fn != "SHA256SUMS.txt":
                    p = os.path.join(r, fn); f.write(f"{sha(open(p, 'rb').read())}  {os.path.relpath(p, root)}\n")

def fresh():
    d = tempfile.mkdtemp(); build(d); return d
def result(d): return V.verify(d)["result"]

d = fresh(); ck(result(d) == "VERIFIED", "intact synthetic run is VERIFIED"); shutil.rmtree(d)
d = fresh(); open(os.path.join(d, "raw", "t1.stdout.log"), "ab").write(b"FAIL: x\n")
r = V.verify(d); ck(r["result"] == "FAILED", "tampered raw log -> FAILED")
ck(any(c["name"] == "manifest hashes" and c["status"] == "FAIL" for c in r["checks"]), "manifest names the mismatch")
ck(any(c["name"] == "assertion recount from raw logs" and c["status"] == "FAIL" for c in r["checks"]), "assertion recount catches summary/raw disagreement"); shutil.rmtree(d)
d = fresh(); shutil.rmtree(os.path.join(d, "bin")); r = V.verify(d)
ck(r["result"] == "VERIFIED_PARTIAL", "binaries not shipped -> VERIFIED_PARTIAL (never plain VERIFIED)"); shutil.rmtree(d)
d = fresh(); open(os.path.join(d, "bin", "t1"), "wb").write(b"evil"); ck(result(d) == "FAILED", "tampered binary -> FAILED"); shutil.rmtree(d)
d = fresh(); lines = open(os.path.join(d, "events.jsonl")).read().splitlines(); open(os.path.join(d, "events.jsonl"), "w").write("\n".join([lines[0], lines[2]]) + "\n")
ck(result(d) == "FAILED", "event seq gap -> FAILED"); shutil.rmtree(d)
d = fresh(); s = json.load(open(os.path.join(d, "summary.json"))); s["source_kind"] = "MOCK_SELFTEST"; json.dump(s, open(os.path.join(d, "summary.json"), "w"))
ck(result(d) == "FAILED", "mock/self-test kind is not valid evidence"); shutil.rmtree(d)
d = fresh(); s = json.load(open(os.path.join(d, "summary.json"))); s["scenarios"][0]["qnx_guest_status"] = "BLOCKED"; json.dump(s, open(os.path.join(d, "summary.json"), "w"))
ck(result(d) == "FAILED", "scenario PASS with BLOCKED part is inconsistent -> FAILED"); shutil.rmtree(d)
d = fresh(); open(os.path.join(d, "SHA256SUMS.txt"), "a").write("%s  ../../etc/passwd\n" % ("a" * 64)); r = V.verify(d)
ck(r["result"] == "FAILED" and any("unsafe path" in c["detail"] for c in r["checks"]), "manifest path traversal is rejected"); shutil.rmtree(d)
ck(V.verify("/nonexistent/run")["result"] == "FAILED", "missing folder -> FAILED")
print("RESULT checks=%d fails=%d" % (passed + failed, failed)); sys.exit(1 if failed else 0)

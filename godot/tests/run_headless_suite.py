#!/usr/bin/env python3
"""Run every Godot headless test listed in TEST_STATUS.json and print an honest summary.

Usage:  python3 godot/tests/run_headless_suite.py [--godot /path/to/godot] [--timeout 180]
Godot binary: --godot, else $GODOT, else `godot` / `godot4` on PATH.

Result classes (never merged):
  PASS     exit 0
  BLOCKED  exit 77 (needs_live_bridge tests when no QNX bridge is reachable) - NOT a pass
  FAIL     any other exit code, a SCRIPT ERROR / Parse Error in the log, or a timeout
  UNLISTED headless_*.gd in tests/ that TEST_STATUS.json does not classify (counts as a failure)
Exit code: 0 only if there is no FAIL and no UNLISTED. BLOCKED is reported but does not fail the run.
"""
import argparse, json, os, re, shutil, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
PROJ = os.path.dirname(HERE)

def find_godot(arg):
    for c in (arg, os.environ.get("GODOT"), "godot", "godot4"):
        if c and (os.path.isfile(c) or shutil.which(c)):
            return c
    return None

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--godot"); ap.add_argument("--timeout", type=int, default=180)
    a = ap.parse_args()
    g = find_godot(a.godot)
    if not g:
        print("BLOCKED: no Godot binary (use --godot, $GODOT or put godot on PATH); nothing was run"); return 2
    st = json.load(open(os.path.join(HERE, "TEST_STATUS.json"), encoding="utf-8"))
    listed = set(st["active"]) | set(st["needs_live_bridge"])
    on_disk = {f[:-3] for f in os.listdir(HERE) if f.startswith("headless_") and f.endswith(".gd")}
    unlisted = sorted(on_disk - listed); missing = sorted(listed - on_disk)
    rows = []
    for name in st["active"] + st["needs_live_bridge"]:
        if name not in on_disk:
            rows.append((name, "FAIL", "test file missing")); continue
        try:
            p = subprocess.run([g, "--headless", "--path", PROJ, "-s", "res://tests/%s.gd" % name],
                               capture_output=True, text=True, timeout=a.timeout)
            out = p.stdout + p.stderr; rc = p.returncode
        except subprocess.TimeoutExpired:
            rows.append((name, "FAIL", "timeout")); continue
        err = re.search(r"SCRIPT ERROR|Parse Error", out)
        if rc == 0 and not err: cls = "PASS"
        elif rc == 77 and name in st["needs_live_bridge"]: cls = "BLOCKED"
        else: cls = "FAIL"
        last = [l for l in out.splitlines() if l.startswith(("RESULT", "DISPATCH", "EVIDENCE", "OVERVIEW", "SHDISP", "DISPTEST"))]
        rows.append((name, cls, (last[-1] if last else "rc=%d" % rc)[:80]))
    w = max(len(r[0]) for r in rows)
    for n, c, d in rows: print("%-*s  %-7s %s" % (w, n, c, d))
    for n in unlisted: print("%-*s  %-7s %s" % (w, n, "UNLISTED", "not classified in TEST_STATUS.json"))
    cnt = {k: sum(1 for r in rows if r[1] == k) for k in ("PASS", "BLOCKED", "FAIL")}
    print("SUMMARY PASS=%d BLOCKED=%d FAIL=%d UNLISTED=%d superseded(not run)=%d"
          % (cnt["PASS"], cnt["BLOCKED"], cnt["FAIL"], len(unlisted), len(st.get("superseded", {}))))
    return 1 if (cnt["FAIL"] or unlisted) else 0

if __name__ == "__main__":
    sys.exit(main())

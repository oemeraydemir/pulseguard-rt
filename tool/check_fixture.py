#!/usr/bin/env python3
"""Verify godot/fixtures/sorting_fixture.jsonl against invariants of the C model trace.
Usage: python3 tool/check_fixture.py [fixture.jsonl] [regenerated.jsonl]
Exit 0 = all checks pass.  Host evidence only (no QNX, no Godot)."""
import json, sys
fx = sys.argv[1] if len(sys.argv) > 1 else "godot/fixtures/sorting_fixture.jsonl"
regen = sys.argv[2] if len(sys.argv) > 2 else None
rows = [json.loads(l) for l in open(fx) if l.strip()]
fails = []
def ck(c, m):
    print(("PASS  " if c else "FAIL  ") + m)
    if not c: fails.append(m)
ck(len(rows) > 50, "fixture has transitions (%d lines)" % len(rows))
ck(all(r["accounting_ok"] for r in rows), "accounting invariant true on every line")
ts = [r["t_ms"] for r in rows]
ck(all(b >= a for a, b in zip(ts, ts[1:])), "t_ms monotonic")
ids = []
for r in rows:
    if r.get("has_current"):
        i = r["pkg"]["id"]
        if not ids or ids[-1] != i: ids.append(i)
ck(ids == list(range(len(ids))), "package ids strictly sequential, no collision (%d ids)" % len(ids))
last = rows[-1]; c = last["cnt"]
ck(c["A"] + c["B"] + c["C"] + c["manual"] + c["reject"] == len(ids), "every package counted exactly once at one destination")
ck(last["completed_cycles"] == len(ids), "completed_cycles == packages started")
# protective stop: freeze + identity
stop_rows = [r for r in rows if r["protective_stop"]]
ck(len(stop_rows) >= 1 and all(r["step"] == "SAFE_STOPPED" for r in stop_rows), "protective stop => SAFE_STOPPED on every stop line")
sid = {r["pkg"]["id"] for r in stop_rows if r.get("has_current")}
ck(len(sid) == 1, "exactly one package in flight at stop (id=%s)" % sorted(sid))
if sid:
    p = next(iter(sid)); after = [r for r in rows if r.get("has_current") and r["pkg"]["id"] == p and not r["protective_stop"] and r["t_ms"] > stop_rows[-1]["t_ms"]]
    ck(any(r["step"] == "MANUAL_INSPECTION" for r in after), "interrupted package keeps id and goes to MANUAL_INSPECTION after resume")
    ck(last["cnt"]["interrupted"] == 1, "cnt_interrupted == 1")
order = ["IDLE","INFEED","PACKAGE_DETECTED","IDENTIFICATION","WEIGHING","WEIGHT_STABLE","CLASSIFICATION","ROUTE_SELECTION"]
seq = [r["step"] for r in rows if not r["protective_stop"]]
ok = True
for a, b in zip(seq, seq[1:]):
    if a == b: continue
    if a in order and b in order and order.index(b) not in (order.index(a)+1, 0): ok = False
ck(ok, "no skipped steps in the sensing chain (IDLE..ROUTE_SELECTION)")
routes = {r["pkg"]["dest"] for r in rows if r["step"] == "DESTINATION_VERIFY" and r.get("pkg")} | ({"MANUAL_INSPECTION"} if any(r["step"]=="MANUAL_INSPECTION" for r in rows) else set())
ck({"STATION_A","STATION_B","STATION_C","MANUAL_INSPECTION"} <= routes, "routes exercised: " + ",".join(sorted(routes)))
ck(all(r["cnt"]["reject"] == 0 for r in rows), "NOTE: REJECT is never routed by the current C recipe (no reject in trace)")
if regen:
    ck(open(fx).read() == open(regen).read(), "committed fixture == fresh output of tool/trace_gen (reproducible)")
print("RESULT fails=%d" % len(fails)); sys.exit(1 if fails else 0)

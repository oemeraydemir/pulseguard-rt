#!/usr/bin/env python3
"""Build demo/viewer.html: a self-contained replay of REAL captured frames (demo/*.jsonl). Opens in any browser, no server."""
import json, os
ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..")); D = os.path.join(ROOT, "demo")
def load(n): return [json.loads(l) for l in open(os.path.join(D, n)) if l.strip()]
def slim(fr):
    out = []
    for x in fr:
        if "event" in x: out.append({"t": x["t"], "event": x["event"]}); continue
        f = x["frame"]; fa = f.get("four_arm") or {}
        out.append({"t": x["t"], "ps": f["protective_state"], "fault": f["fault_active"], "why": f["manager_last_reason"], "step": f["sorting_step"],
            "pkg": f["package_id"], "c": [f["cnt_A"], f["cnt_B"], f["cnt_C"], f["cnt_Y"], f["cnt_reject"]], "prov": f["actuator_provenance"], "act": f["actuator_result"],
            "stopped": fa.get("plant_stopped"), "sess": f["bridge_session"],
            "z": [[z["zone"], z["step"], z["hand_package_id"], z["delivered"], z["validity"]] for z in fa.get("zones", [])]})
    return out
data = {"sorting": slim(load("sorting_capture.jsonl")), "safety": slim(load("capture.jsonl")), "log": open(os.path.join(D, "manager.log")).read()}
html = open(os.path.join(ROOT, "tool", "demo_viewer_template.html"), encoding="utf-8").read().replace("/*DATA*/null", json.dumps(data))
open(os.path.join(D, "viewer.html"), "w", encoding="utf-8").write(html); print("viewer.html", len(html) // 1024, "KB")

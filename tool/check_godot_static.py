#!/usr/bin/env python3
"""Supplementary static checks for GDScript (NOT a parser, NOT a Godot run).
Checks: tab indentation, bracket balance, forbidden control/clock calls, removed local model use."""
import re, sys, glob
files = [f for f in glob.glob("godot/**/*.gd", recursive=True) if "/.godot/" not in f]
new = ["godot/cockpit/cockpit_shell.gd", "godot/production/production_adapter.gd", "godot/production/production_mirror.gd",
       "godot/production/fixture_source.gd", "godot/analytics/production_stats.gd", "godot/ai/ops_advisor.gd",
       "godot/hypervisor/hv_status.gd", "godot/scenes/sorting_cell_3d.gd", "godot/scenes/sorting_panel.gd",
       "godot/scenes/sorting_demo.gd", "godot/bridge_snapshot.gd", "godot/main.gd", "godot/tests/headless_shell_test.gd"]
fails = 0
def strip_code(lines):
    out = []
    for l in lines:
        res = []; q = None; k = 0
        while k < len(l):
            ch = l[k]
            if q:
                if ch == "\\": k += 2; continue
                if ch == q: q = None
            elif ch in "\"'": q = ch
            elif ch == "#": break
            else: res.append(ch)
            k += 1
        out.append("".join(res))
    return "\n".join(out)
def bad(m):
    global fails; fails += 1; print("FAIL  " + m)
for f in new:
    src = open(f, encoding="utf-8").read(); lines = src.split("\n")
    for i, l in enumerate(lines, 1):
        if l.startswith(" ") and l.strip() and not l.strip().startswith("#") :
            bad("%s:%d space-indented line" % (f, i)); break
    code = strip_code(lines)
    for o, c in ["()", "[]", "{}"]:
        if code.count(o) != code.count(c):
            bad("%s bracket imbalance %s%s (%d vs %d)" % (f, o, c, code.count(o), code.count(c)))
for f in ["godot/cockpit/cockpit_shell.gd", "godot/production/production_adapter.gd", "godot/production/fixture_source.gd", "godot/ai/ops_advisor.gd", "godot/bridge_client.gd"]:
    s = open(f, encoding="utf-8").read()
    if re.search(r"put_data|put_utf8_string|put_string|time_scale", s): bad(f + " contains socket write / time_scale")
s = open("godot/scenes/sorting_cell_3d.gd", encoding="utf-8").read()
if "SortingRun" in re.sub(r"##.*", "", s) or ".scan(" in s: bad("sorting_cell_3d still references a local production model")
if "change_scene_to_file(\"res://scenes/sorting_demo" in open("godot/cockpit/cockpit_shell.gd", encoding="utf-8").read(): bad("shell navigates to detached demo")
if 'run/main_scene="res://cockpit/cockpit_shell.tscn"' not in open("godot/project.godot", encoding="utf-8").read(): bad("main scene is not the cockpit shell")
print("RESULT fails=%d (supplementary static check only; Godot 4.7.2 parse/run NOT performed)" % fails); sys.exit(1 if fails else 0)

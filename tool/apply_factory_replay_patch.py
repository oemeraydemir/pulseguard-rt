#!/usr/bin/env python3
"""Idempotent patch: registers the Virtual Factory Replay page (cockpit page 17), its two headless tests and the export test in the master chain.
Touches exactly three existing files, keeps their line endings, and refuses to guess: if an anchor is missing it stops and changes nothing.
Usage: python tool/apply_factory_replay_patch.py [repo_root]"""
import json, os, sys

root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")


def rw(rel, fn):
    p = os.path.join(root, rel)
    with open(p, newline="") as f:
        s = f.read()
    nl = "\r\n" if "\r\n" in s else "\n"
    new = fn(s, nl)
    if new == s:
        print("unchanged (already applied):", rel)
        return
    with open(p, "w", newline="") as f:
        f.write(new)
    print("patched:", rel)


def shell(s, nl):
    if '"factory", "17 Virtual Factory Replay"' in s and "FactoryReplayView.new()" in s:
        return s
    a = '["library", "16 Component Library"],' + nl + "]"
    b = "\t# 16 Component library (LEGACY / REFERENCE components): instantiated lazily on first visit"
    if a not in s or b not in s:
        sys.exit("cockpit_shell.gd: anchor not found; nothing changed")
    s = s.replace(a, '["library", "16 Component Library"],' + nl + '\t["factory", "17 Virtual Factory Replay"],' + nl + "]", 1)
    return s.replace(b, "\t# 17 Virtual factory replay: SIMULATION trace player (read-only, no control path)" + nl + '\tvar fcp := _new_page("factory")' + nl + "\tfcp.add_child(FactoryReplayView.new())" + nl + b, 1)


def status(s, nl):
    d = json.loads(s)
    for n in ("headless_factory_replay_test", "headless_factory_replay_view_test", "headless_factory_scene3d_test"):
        if n not in d["active"]:
            d["active"].append(n)
    d["active"] = sorted(d["active"])
    return json.dumps(d, indent=2).replace("\n", nl) + nl


def master(s, nl):
    import re
    m = re.search(r'for mod in \(([^)]*)\):', s[s.find("def stage_virtual_factory"):])
    if not m:
        sys.exit("pg_master.py: S18 anchor not found; nothing changed")
    mods = [x.strip().strip('"') for x in m.group(1).split(",") if x.strip()]
    want = ["test_virtual_plc", "test_virtual_factory", "test_factory_replay_export", "test_vplc_c_parity"]
    if all(w in mods for w in want):
        return s
    new = "for mod in (" + ", ".join('"%s"' % x for x in mods + [w for w in want if w not in mods]) + "):"
    return s.replace("for mod in (" + m.group(1) + "):", new, 1)


def master_skips(s, nl):
    """S18: a core suite that was SKIPPED (no C compiler, ...) must not read as PASS.  Records skips per suite; core-suite skips => BLOCKED."""
    if "skipped_core" in s:
        return s
    t = s.replace("\r\n", "\n")
    a = '        suites[mod] = {"exit": rc, "tests_run": int(ran.group(1)) if ran else None, "tail": out[-300:]}\n        rc_all |= rc\n'
    b = ('        sk = __import__("re").search(r"skipped=(\\d+)", out)\n'
         '        suites[mod] = {"exit": rc, "tests_run": int(ran.group(1)) if ran else None, "skipped": int(sk.group(1)) if sk else 0, "tail": out[-300:]}\n'
         '        rc_all |= rc\n')
    c = '    return st, {"suites": suites, "sim_acceptance": acc, "scope": "SIMULATION:'
    d = ('    CORE = ("test_virtual_plc", "test_virtual_factory", "test_vplc_c_parity")        # these must run, not skip (a skipped suite proves nothing)\n'
         '    skipped_core = [m for m in CORE if m in suites and suites[m].get("skipped")]\n'
         '    if st == "PASS" and skipped_core:\n'
         '        st = "BLOCKED"\n'
         '    return st, {"suites": suites, "skipped_core": skipped_core, "sim_acceptance": acc, "scope": "SIMULATION:')
    if a not in t or c not in t:
        sys.exit("pg_master.py: S18 skip anchors not found; nothing changed")
    t = t.replace(a, b, 1).replace(c, d, 1)
    return t.replace("\n", nl)


rw("godot/cockpit/cockpit_shell.gd", shell)
rw("godot/tests/TEST_STATUS.json", status)
rw("tool/pg_master.py", master)
rw("tool/pg_master.py", master_skips)

#!/usr/bin/env python3
"""PulseGuard RT — reproducible test evidence runner (host side, READ-ONLY w.r.t. product code).

Builds and runs the host C tests + the test-only harness, optionally the Godot headless tests,
records every step as JSONL events (CLOCK_MONOTONIC ns + sequence + source), hashes binaries,
classifies each test and each scenario as PASS / FAIL / BLOCKED / NOT RUN and writes a new,
unique evidence directory.  It never contacts a device, a PLC or a QNX guest.

Classification rules (no loosening):
  test      PASS = built + exit 0 + no FAIL line;  FAIL = built and (exit != 0 or FAIL line);
            BLOCKED = could not be built/run in this environment (reason recorded); NOT RUN = not attempted
  scenario  PASS = >=1 matching test case line and none FAIL; FAIL = any matching FAIL;
            NOT RUN = no matching test case exists; BLOCKED = needs QNX guest/hardware (declared below)

Usage: evidence_runner.py [--godot PATH] [--evidence-root DIR] [--seed N] [--iterations N]
"""
import argparse, hashlib, json, os, platform, re, subprocess, sys, time, datetime, glob, shutil

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CLOCK = time.CLOCK_MONOTONIC
def mono(): return time.clock_gettime_ns(CLOCK)
def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    return h.hexdigest()
def sh(cmd, **kw):
    return subprocess.run(cmd, shell=isinstance(cmd, str), capture_output=True, text=True, errors="replace", **kw)

HOST_TESTS = ["t_sorting_pipeline", "t_sorting_pipeline_detail", "t_sorting_resume", "t_sorting_plc", "t_cell_plc",
              "t_cell_pipeline_plc", "t_plc_model", "t_wire_format", "t_hb_session", "t_bridge_json"]
GODOT_TESTS = ["headless_dispatch_contract_test", "headless_pipeline3_schema_test", "headless_cockpit_dispatch_nav",
               "headless_cockpit_nav_test", "headless_overview_four_arm_test", "headless_ui_test",
               "headless_stagebc_ui_test", "headless_shell_test", "headless_component_library_test"]
# QNX-only: declared BLOCKED with reason + pointer to RECORDED prior evidence (not re-run, not counted)
BLOCKED = [
 ("ack_type_and_ordering", "Needs the QNX guest (safe_state_manager + virtual_cell + message passing). Host model has no ACK path.",
  ["artifacts/validation/stageA_restored_live_20261115/tests/t_cell_ack_scenarios.txt"]),
 ("receipt_ack_then_restart_on_qnx", "ACK(RESUME_RECEIVED) followed by observed restart requires the QNX guest.",
  ["artifacts/validation/stageA_restored_live_20261115/logs/out_ack_resume_ack_happy.log"]),
 ("heartbeat_loss_timeout_watchdog", "Real timer/watchdog behaviour requires the QNX guest.",
  ["artifacts/validation/product_integration_phase1_1/tests/WATCHDOG_ROOTCAUSE.md"]),
 ("process_restart_recovery_real", "Real process kill/restart requires the QNX guest.",
  ["artifacts/validation/20261115_094816/qnx/phase1_guest_battery.txt"]),
 ("host_guest_binary_hash_match", "No QNX guest available in this run; guest-side hashes cannot be compared.", []),
 ("rt_latency_jitter_on_qnx", "Latency/jitter on QNX needs the guest; NOT MEASURED in this run (recorded prior rt_bench data is listed separately).",
  ["artifacts/validation/20261115_094816/benchmarks/light.json"]),
 ("physical_plc_iot_hil", "No hardware, protocol, I/O map or isolated HIL environment exists. Not part of this task.", []),
]
SCENARIOS = [  # id, title, [(test, regex)]
 ("four_zone_sorting_direct_counters", "Sorting to all four zones with direct terminal counters",
  [("t_sorting_pipeline", r"all four storage zones receive"), ("t_evidence_events", r"DETERMINISTIC_REPLAY_MATCH"),
   ("headless_pipeline3_schema_test", r"RESULT checks")]),
 ("safe_stop_freezes_flow_and_state", "SAFE_STOP freezes flow; state transition recorded (host model level)",
  [("t_sorting_resume", r"stop freezes|frozen: no motion"), ("t_evidence_events", r"STATE_STOPPED$|ZERO_MOTION_VERIFIED")]),
 ("resume_receipt_then_model_restart_host", "RESUME receipt, then separately observed model restart (host model level)",
  [("t_evidence_events", r"RESUME_RECEIVED|MODEL_ADVANCED|FLOW_RESTART_CONFIRMED"), ("t_sorting_resume", r"returns to IDLE")]),
 ("heartbeat_session_acceptance_logic", "Heartbeat seq/epoch: duplicate, stale, delayed, rollover rejected/accepted correctly",
  [("t_hb_session", r"duplicate|stale|delayed|rollover|rejected")]),
 ("producer_restart_session_logic", "Producer restart handled as new session (logic level)",
  [("t_hb_session", r"restart|new session|new-session")]),
 ("no_double_package_assignment", "No package owned by two actors",
  [("t_sorting_pipeline", r"never owned by two actors|invariants hold"), ("t_sorting_pipeline_detail", r"single ownership|single-location")]),
 ("weight_fail_and_missing", "Weight FAIL / MISSING handling", [("t_sorting_pipeline_detail", r"weight FAIL|weight MISSING|weight-only MISSING")]),
 ("duplicate_and_unknown_id", "Duplicate / unknown / mismatched ID", [("t_sorting_pipeline_detail", r"unknown scan ID|duplicate|ID_TRACEABILITY|mismatch")]),
 ("sensor_fault_stale_invalid", "FAULT / STALE / INVALID sensor data",
  [("t_sorting_pipeline_detail", r"sensor FAULT|FAULT weight|STALE|stale|INVALID|adapter"), ("t_plc_model", r"sensor FAULT|FAULT weight|STALE|stale|INVALID|adapter"), ("t_wire_format", r"sensor FAULT|FAULT weight|STALE|stale|INVALID|adapter")]),
 ("reject_buffer_full_back_pressure", "Back-pressure when shared reject buffer is full", [("t_sorting_pipeline_detail", r"reject buffer|back-pressure")]),
 ("deterministic_seed_replay", "Same seed gives same sequence", [("t_sorting_plc", r"same seed")]),
]

class Rec:
    def __init__(s, path, run_id): s.f = open(path, "w"); s.n = 0; s.run_id = run_id
    def ev(s, source, kind, detail="", **extra):
        s.n += 1; d = {"run_id": s.run_id, "seq": s.n, "source": source, "clock": "CLOCK_MONOTONIC", "t_mono_ns": mono(), "kind": kind, "detail": detail}
        d.update(extra); s.f.write(json.dumps(d) + "\n"); s.f.flush(); return d

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--godot"); ap.add_argument("--evidence-root", default=os.path.join(REPO, "evidence"))
    ap.add_argument("--seed", type=int, default=20261115); ap.add_argument("--iterations", type=int, default=2000)
    a = ap.parse_args()
    git = lambda *x: sh(["git", "-C", REPO] + list(x)).stdout.strip()
    commit = git("rev-parse", "HEAD"); run_id = "run_%s_%s" % (datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ"), commit[:7])
    out = os.path.join(a.evidence_root, run_id)
    if os.path.exists(out): sys.exit("refusing to overwrite " + out)
    for d in ("logs", "bin", "events", "source"): os.makedirs(os.path.join(out, d))
    rec = Rec(os.path.join(out, "events", "events.jsonl"), run_id)
    t_start_wall = datetime.datetime.now(datetime.timezone.utc).isoformat()
    rec.ev("runner", "RUN_START", "evidence_runner.py", seed=a.seed)

    # ---- environment + source state ----
    env = {"run_id": run_id, "host": platform.platform(), "python": sys.version.split()[0],
           "gcc": sh("gcc --version").stdout.splitlines()[0] if shutil.which("gcc") else "NOT AVAILABLE",
           "qnx_sdp": "NOT AVAILABLE (no qcc/QNX SDK in this environment)", "qnx_guest": "NOT AVAILABLE",
           "git": {"commit": commit, "branch": git("branch", "--show-current"), "status_lines": len(git("status", "--short").splitlines())},
           "clock_source": "CLOCK_MONOTONIC via clock_gettime (runner: time.clock_gettime_ns, harness: C clock_gettime); same host, same clock"}
    godot_ver = "NOT AVAILABLE"
    if a.godot and os.path.exists(a.godot): godot_ver = sh([a.godot, "--version"]).stdout.strip()
    env["godot"] = godot_ver
    open(os.path.join(out, "source", "git_status_short.txt"), "w").write(git("status", "--short") + "\n")
    open(os.path.join(out, "source", "git_diff_tracked.patch"), "w").write(sh(["git", "-C", REPO, "diff"]).stdout)
    man = {}
    for pat in ("src/*.h", "src/*.c", "tool/t_*.c", "tool/evidence_runner.py", "godot/cockpit/*.gd", "godot/dispatch/*.gd", "godot/tests/headless_*.gd"):
        for p in sorted(glob.glob(os.path.join(REPO, pat))): man[os.path.relpath(p, REPO).replace("\\", "/")] = sha256(p)
    json.dump(man, open(os.path.join(out, "source", "source_sha256.json"), "w"), indent=1)

    tests = []
    # ---- host C tests ----
    all_lines = {}   # test -> list of (status, text)
    for t in HOST_TESTS + ["t_evidence_events"]:
        src = os.path.join(REPO, "tool", t + ".c"); binp = os.path.join(out, "bin", t)
        cmd_b = ["gcc", "-std=gnu11", "-O1", "-Wall", "-I", os.path.join(REPO, "src"), "-I", os.path.join(REPO, "tool/host_shim"),
                 "-I", os.path.join(REPO, "tool/host_shim_bridge"), src, "-o", binp, "-lm"]
        rec.ev("runner", "TEST_BUILD_START", t, command=" ".join(cmd_b))
        b = sh(cmd_b); open(os.path.join(out, "logs", t + ".build.log"), "w").write(b.stdout + b.stderr)
        r = {"name": t, "kind": "host_c", "build_command": " ".join(cmd_b)}
        if b.returncode != 0 or not os.path.exists(binp):
            first = next((l for l in (b.stderr + b.stdout).splitlines() if "error" in l), "build failed")
            r.update(classification="BLOCKED", reason="not buildable with gcc on this host: " + first[:200]); tests.append(r)
            rec.ev("runner", "TEST_BLOCKED", t, reason=r["reason"]); continue
        r["binary_sha256"] = sha256(binp)
        if t == "t_evidence_events":
            run = [binp, str(a.seed), os.path.join(out, "events", "harness_events.jsonl"), os.path.join(out, "events", "latency_host_model.json"), run_id, str(a.iterations)]
        else: run = [binp]
        r["command"] = " ".join(run)
        rec.ev("runner", "TEST_START", t, command=r["command"]); t0 = mono(); w0 = datetime.datetime.now(datetime.timezone.utc).isoformat()
        p = sh(run, cwd=os.path.join(out, "logs"), timeout=600); t1 = mono()
        open(os.path.join(out, "logs", t + ".out.txt"), "w").write(p.stdout + p.stderr)
        lines = []
        for ln in (p.stdout + p.stderr).splitlines():
            m = re.match(r"^\s*(PASS|FAIL)[: ]+\s*(.*)$", ln)
            if m: lines.append((m.group(1), m.group(2).strip()))
        all_lines[t] = lines
        nfail = sum(1 for s, _ in lines if s == "FAIL")
        r.update(exit_code=p.returncode, start_utc=w0, duration_ms=round((t1 - t0) / 1e6, 2), cases_pass=sum(1 for s, _ in lines if s == "PASS"), cases_fail=nfail,
                 last_line=(p.stdout.strip().splitlines() or [""])[-1][:160], output_log="logs/%s.out.txt" % t,
                 classification="PASS" if p.returncode == 0 and nfail == 0 else "FAIL")
        for s, txt in lines: rec.ev("test:" + t, "TEST_CASE_" + s, txt)
        rec.ev("runner", "TEST_END", t, exit_code=p.returncode, classification=r["classification"], duration_ms=r["duration_ms"]); tests.append(r)
    # harness events -> merged stream (own seq preserved)
    hev = []
    hp = os.path.join(out, "events", "harness_events.jsonl")
    if os.path.exists(hp):
        for ln in open(hp):
            d = json.loads(ln); hev.append(d); rec.ev("harness:t_evidence_events", d["kind"], d["detail"], harness_seq=d["seq"], harness_t_mono_ns=d["t_mono_ns"], model_clock_ms=d["model_clock_ms"], scenario=d["scenario"])
        all_lines["t_evidence_events"] = [("PASS", d["kind"]) for d in hev if not d["kind"].endswith(("NOT_OBSERVED", "VIOLATED", "NOT_ADVANCED", "NOT_CONFIRMED", "MISMATCH", "REJECTED", "FAIL"))] + \
                                        [("FAIL", d["kind"]) for d in hev if d["kind"].endswith(("VIOLATED", "NOT_ADVANCED", "NOT_CONFIRMED", "MISMATCH", "REJECTED", "FAIL")) or d["kind"] == "STATE_STOPPED_NOT_OBSERVED"]
    # ---- godot headless tests ----
    for t in GODOT_TESTS:
        r = {"name": t, "kind": "godot_headless"}
        scr = os.path.join(REPO, "godot", "tests", t + ".gd")
        if not a.godot or not os.path.exists(a.godot): r.update(classification="NOT RUN", reason="no --godot binary given"); tests.append(r); continue
        if not os.path.exists(scr): r.update(classification="NOT RUN", reason="test script does not exist"); tests.append(r); continue
        cmd = [a.godot, "--headless", "--path", os.path.join(REPO, "godot"), "--script", "res://tests/%s.gd" % t]
        r["command"] = " ".join(cmd); r["binary_sha256"] = sha256(a.godot)
        rec.ev("runner", "TEST_START", t, command=r["command"]); t0 = mono()
        p = sh(cmd, timeout=300); t1 = mono()
        txt = p.stdout + p.stderr; open(os.path.join(out, "logs", t + ".out.txt"), "w").write(txt)
        nf = len(re.findall(r"^\s*FAIL", txt, re.M)); res = [l for l in txt.splitlines() if re.search(r"PASS|RESULT|checks=", l)]
        r.update(exit_code=p.returncode, duration_ms=round((t1 - t0) / 1e6, 2), cases_fail=nf, last_line=(res[-1] if res else "")[:160], output_log="logs/%s.out.txt" % t,
                 classification="PASS" if p.returncode == 0 and nf == 0 else "FAIL")
        all_lines[t] = [("PASS", l.strip()) for l in res]
        rec.ev("runner", "TEST_END", t, exit_code=p.returncode, classification=r["classification"]); tests.append(r)

    # ---- scenarios ----
    scen = []
    for sid, title, rules in SCENARIOS:
        matched, fail = [], 0
        for tname, rx in rules:
            for s, txt in all_lines.get(tname, []):
                if re.search(rx, txt, re.I if tname != "t_evidence_events" else 0):
                    matched.append({"test": tname, "status": s, "case": txt[:140]}); fail += (s == "FAIL")
        cls = "NOT RUN" if not matched else ("FAIL" if fail else "PASS")
        scen.append({"id": sid, "title": title, "classification": cls, "matched_cases": len(matched), "evidence": matched[:6],
                     "scope": "HOST C MODEL / host Godot — not QNX, not hardware"})
        rec.ev("runner", "SCENARIO_" + cls.replace(" ", "_"), sid, matched_cases=len(matched))
    prior = []
    for sid, why, refs in BLOCKED:
        pr = []
        for rf in refs:
            p = os.path.join(REPO, rf)
            if os.path.exists(p): pr.append({"file": rf, "sha256": sha256(p), "note": "RECORDED PRIOR evidence; NOT re-run here; not counted in this run's result"})
        scen.append({"id": sid, "title": sid.replace("_", " "), "classification": "BLOCKED", "reason": why, "prior_recorded_evidence": pr})
        rec.ev("runner", "SCENARIO_BLOCKED", sid, reason=why)

    # ---- latency / jitter ----
    lat = {"host_model_call_time": json.load(open(os.path.join(out, "events", "latency_host_model.json"))) if os.path.exists(os.path.join(out, "events", "latency_host_model.json")) else "NOT MEASURED",
           "qnx_latency_jitter": "NOT MEASURED in this run (no QNX guest)", "safe_stop_to_ack_latency_qnx": "NOT MEASURED",
           "recorded_prior_qnx_rt_bench": []}
    for jp in sorted(glob.glob(os.path.join(REPO, "artifacts/validation/20261115_094816/benchmarks/*.json"))):
        try: d = json.load(open(jp))
        except Exception: continue
        lat["recorded_prior_qnx_rt_bench"].append({"file": os.path.relpath(jp, REPO).replace("\\", "/"), "sha256": sha256(jp), "platform": d.get("platform"), "rate_hz": d.get("rate_hz"),
            "samples": d.get("samples"), "busy_threads": d.get("busy_threads"), "sched_fifo": d.get("sched_fifo"), "latency_us": d.get("latency_us"),
            "note": "RECORDED PRIOR run in a VirtualBox QNX guest; NOT re-measured; wake-up latency, not SAFE_STOP latency; no hard-real-time claim"})
    # ---- summary ----
    cnt = lambda lst, k: sum(1 for x in lst if x["classification"] == k)
    rec.ev("runner", "RUN_END", "evidence_runner.py"); rec.f.close()
    summary = {"run_id": run_id, "started_utc": t_start_wall, "ended_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(), "environment": env,
               "source_kind": "HOST RUN (gcc/Godot on host) — NOT QNX, NOT LIVE, NOT hardware",
               "tests": tests, "scenarios": scen, "latency": lat,
               "totals": {"tests": {k: cnt(tests, k) for k in ("PASS", "FAIL", "BLOCKED", "NOT RUN")}, "scenarios": {k: cnt(scen, k) for k in ("PASS", "FAIL", "BLOCKED", "NOT RUN")}},
               "binary_hashes": {t["name"]: t["binary_sha256"] for t in tests if "binary_sha256" in t},
               "host_guest_hash_match": "BLOCKED (no QNX guest)",
               "events_file": "events/events.jsonl", "event_sources": ["runner", "test:<name>", "harness:t_evidence_events"]}
    json.dump(summary, open(os.path.join(out, "summary.json"), "w"), indent=1)
    md = ["# PulseGuard RT evidence run %s" % run_id, "", "Source kind: **%s**" % summary["source_kind"], "", "| test | class | exit | cases pass/fail | binary sha256 (short) |", "|---|---|---|---|---|"]
    for t in tests: md.append("| %s | %s | %s | %s/%s | %s |" % (t["name"], t["classification"], t.get("exit_code", "-"), t.get("cases_pass", "-"), t.get("cases_fail", "-"), t.get("binary_sha256", "-")[:12]))
    md += ["", "| scenario | class | matched cases |", "|---|---|---|"] + ["| %s | %s | %s |" % (s["id"], s["classification"], s.get("matched_cases", "-")) for s in scen]
    open(os.path.join(out, "SUMMARY.md"), "w").write("\n".join(md) + "\n")
    print(json.dumps({"run_dir": out, "totals": summary["totals"]}))
    return 0

if __name__ == "__main__": sys.exit(main())

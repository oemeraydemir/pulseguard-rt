#!/usr/bin/env python3
"""pg_evidence_run.py — PulseGuard RT test/evidence runner (read-only layer).

Runs the EXISTING host tests (gcc) and Godot headless tests, and records for
every run a fresh, unique evidence folder with raw logs, a machine-readable
event log, binary SHA-256 hashes, environment and source identity.

It does NOT change C sorting/safety behaviour, never connects to a QNX guest
or a device, and never turns a failure into PASS.  Tests that need an
authorised isolated QNX guest are reported BLOCKED (not run, not guessed).

Statuses (only these): PASS | FAIL | BLOCKED | NOT RUN

Usage (repo root = pulseguard-rt):
    python3 tool/pg_evidence_run.py [--godot PATH] [--repeat N] [--out DIR]
"""
import argparse, hashlib, json, os, platform, re, secrets, shutil, subprocess, sys, time
from datetime import datetime, timezone

SCHEMA = "pg-evidence-1"
CLOCK = "time.monotonic_ns() = CLOCK_MONOTONIC (host, single machine)"
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CC = None  # resolved in main() by find_cc(); never hardcode "gcc" (fails on Windows without PATH)

# --- host C tests: id -> (source, extra gcc flags) -----------------------------
HOST_C = {
    "t_sorting_pipeline":        ("tool/t_sorting_pipeline.c", []),
    "t_sorting_pipeline_detail": ("tool/t_sorting_pipeline_detail.c", []),
    "t_sorting_resume":          ("tool/t_sorting_resume.c", []),
    "t_cell_pipeline_plc":       ("tool/t_cell_pipeline_plc.c", []),
    "t_hb_session":              ("tool/t_hb_session.c", []),
    "t_wire_format":             ("tool/t_wire_format.c", []),
    "t_plc_model":               ("tool/t_plc_model.c", []),
    "t_sorting_plc":             ("tool/t_sorting_plc.c", []),
    "t_cell_plc":                ("tool/t_cell_plc.c", ["-Isrc"]),
    "t_bridge_json":             ("tool/t_bridge_json.c",
                                  ["-Wno-type-limits", "-Itool/host_shim_bridge", "-Isrc", "-Dmain=bridge_main"]),
}
HOST_PY = {"t_guest_runner_selftest": "tool/t_guest_runner_selftest.py",
           "t_evidence_verify_selftest": "tool/t_evidence_verify_selftest.py"}   # offline orchestration test of the guest tool (mock ssh)
GODOT_TESTS = [
    "headless_cockpit_nav_test", "headless_cockpit_dispatch_nav",
    "headless_component_library_test", "headless_dispatch_contract_test",
    "headless_pipeline3_schema_test", "headless_shell_test",
    "headless_overview_four_arm_test", "headless_evidence_view_test", "headless_evidence_explorer_test",
]
# need an authorised isolated QNX guest (or HIL) -> never run by this runner
GUEST_ONLY = {
    "headless_bridge_test": "connects to the QNX guest telemetry bridge (192.168.56.103:7777); runner never opens network links to guests",
    "qnx_guest_ack_resume_battery": "tool/guest_run_task3_tests.sh + out_ack_* scenarios need the QNX 8.0 guest (qcc build + ssh deploy)",
    "qnx_guest_heartbeat_timeout_restart": "real watchdog timeout / process restart needs safe_state_manager + rt_controller on the guest",
    "hil_physical_plc_io": "physical PLC / sensor / conveyor / robot HIL — no hardware, protocol or I/O map available",
}

# --- scenario matrix: required (test, regex) assertions ----------------------
# A scenario is PASS only if EVERY listed regex matches >=1 PASS line of that
# test (and that test had 0 FAIL lines and exit code 0).  `guest` lists the
# guest-only parts that stay BLOCKED.
SCENARIOS = [
 ("SC01", "four zones receive packages; direct terminal counters",
  [("t_sorting_pipeline", r"all four storage zones receive"),
   ("t_sorting_pipeline", r"packages complete through the cell")], []),
 ("SC02", "SAFE_STOP freezes flow; state transitions",
  [("t_sorting_pipeline", r"frozen: lanes, robot hands"),
   ("t_cell_pipeline_plc", r"stop -> PLC_STOPPED, no motion")], []),
 ("SC03", "ACK type and SAFE_STOP/RESUME ordering (protocol level)",
  [("t_cell_pipeline_plc", r"no self-resume when stop input drops")],
  ["qnx_guest_ack_resume_battery"]),
 ("SC04", "real flow restart after RESUME (model level); receipt-ACK -> restart on guest",
  [("t_cell_pipeline_plc", r"accept_resume restarts production"),
   ("t_sorting_resume", r"resume keeps SAME package_id")],
  ["qnx_guest_ack_resume_battery"]),
 ("SC05", "heartbeat loss / timeout",
  [("t_hb_session", r"no samples leaves state unchanged")],
  ["qnx_guest_heartbeat_timeout_restart"]),
 ("SC06", "process restart / consistency after restart",
  [("t_hb_session", r"producer restart after fault latch accepted as new session"),
   ("t_hb_session", r"old-session \(epoch 0\) packet rejected")],
  ["qnx_guest_heartbeat_timeout_restart"]),
 ("SC07", "no package assigned twice",
  [("t_sorting_pipeline", r"no package is ever owned by two actors"),
   ("t_sorting_pipeline_detail", r"no duplicate single-location occupancy")], []),
 ("SC08", "weight FAIL / MISSING",
  [("t_sorting_pipeline_detail", r"weight FAIL is detected in the real DWS flow"),
   ("t_sorting_pipeline_detail", r"weight MISSING is detected in the real flow")], []),
 ("SC09", "duplicate / unknown ID",
  [("t_sorting_pipeline_detail", r"unknown scan ID is detected"),
   ("t_sorting_pipeline_detail", r"duplicate ID is detected in the real flow")], []),
 ("SC10", "sensor FAULT / STALE / INVALID / misassociated injection",
  [("t_sorting_pipeline_detail", r"FAULT weight sample is admitted"),
   ("t_sorting_pipeline_detail", r"expired sensor sample has a separate stale-data counter"),
   ("t_sorting_pipeline_detail", r"misassociated sensor bundle is retained fail-closed"),
   ("t_sorting_pipeline_detail", r"INVALID weight status is admitted for explicit hold"),
   ("t_sorting_pipeline_detail", r"out-of-range sensor status is treated as INVALID"),
   ("t_sorting_pipeline_detail", r"sample with sequence 0 is treated as INVALID"),
   ("t_sorting_pipeline_detail", r"sample captured in the future is treated as INVALID")], []),
 ("SC11", "reject buffer full -> back-pressure",
  [("t_sorting_pipeline_detail", r"full shared reject buffer holds the failed package"),
   ("t_sorting_pipeline_detail", r"reject back-pressure never redirects")], []),
 ("SC12", "physical PLC / HIL integration", [], ["hil_physical_plc_io"]),
 ("SC14", "evidence verifier detects tampering (raw log, binary, event gap, manifest traversal) and never reports partial as full",
  [("t_evidence_verify_selftest", r"tampered raw log -> FAILED"),
   ("t_evidence_verify_selftest", r"tampered binary -> FAILED"),
   ("t_evidence_verify_selftest", r"binaries not shipped -> VERIFIED_PARTIAL"),
   ("t_evidence_verify_selftest", r"manifest path traversal is rejected")], []),
 ("SC13", "guest-evidence tool orchestration (offline self-test: refusals, hash MISMATCH blocks, FAIL stays FAIL)",
  [("t_guest_runner_selftest", r"tampered binary on guest -> hash MISMATCH"),
   ("t_guest_runner_selftest", r"failing battery stays FAIL"),
   ("t_guest_runner_selftest", r"public IP guest refused")], []),
]

class Rec:
    def __init__(self, run_dir, run_id):
        self.dir, self.run_id, self.seq = run_dir, run_id, 0
        self.f = open(os.path.join(run_dir, "events.jsonl"), "w", encoding="utf-8")
    def ev(self, event, source, **kw):
        self.seq += 1
        d = {"seq": self.seq, "mono_ns": time.monotonic_ns(),
             "wall_utc": datetime.now(timezone.utc).isoformat(timespec="microseconds"),
             "run_id": self.run_id, "event": event, "source": source}
        d.update(kw)
        self.f.write(json.dumps(d, ensure_ascii=False) + "\n"); self.f.flush()
        return d
    def close(self): self.f.close()

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    return h.hexdigest()

def sh(cmd, cwd=REPO, timeout=300, env=None):
    t0 = time.monotonic_ns()
    try:
        p = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, errors="replace", env=env)
        return p.returncode, p.stdout, p.stderr, time.monotonic_ns() - t0
    except subprocess.TimeoutExpired as e:
        return 124, e.stdout or "", (e.stderr or "") + "\nTIMEOUT", time.monotonic_ns() - t0
    except FileNotFoundError as e:
        return 127, "", str(e), time.monotonic_ns() - t0

def tool_version(cmd):
    rc, o, e, _ = sh(cmd, timeout=20)
    return (o or e).strip().splitlines()[0] if rc == 0 and (o or e).strip() else "NOT AVAILABLE"

def find_cc():
    """Host C compiler.  On Windows gcc is often installed OUTSIDE PATH (portable MinGW), and a bare
    "gcc" then makes every host test exit 127 = BUILD FAILED for a reason that has nothing to do with
    the code.  Resolve explicitly; tool/pg_master.py uses the same order."""
    for n in ("gcc", "cc", "clang"):
        p = shutil.which(n)
        if p:
            return p
    for c in (os.path.expanduser("~/AppData/Local/pulseguard_tools/mingw64/bin/gcc.exe"),
              "C:/msys64/mingw64/bin/gcc.exe", "C:/MinGW/bin/gcc.exe"):
        if os.path.isfile(c):
            return c
    return None

def parse_assertions(text):
    out = []
    for i, line in enumerate(text.splitlines(), 1):
        m = re.match(r"^\s*(PASS|FAIL)[:\s]\s*(.*)$", line)
        if m: out.append({"line": i, "result": m.group(1), "text": m.group(2).strip()}); continue
        # guest_phase1_tests.sh prints "<label>    PASS - <detail>" with the
        # verdict in the middle of the line; do not silently count zero assertions.
        m = re.match(r"^\s*.{1,80}?\s+(PASS|FAIL)\s+-\s+(.*)$", line)
        if m: out.append({"line": i, "result": m.group(1), "text": m.group(2).strip()}); continue
        m = re.match(r"^\s*ok:\s*(.*)$", line)              # pipeline3 / library test style
        if m: out.append({"line": i, "result": "PASS", "text": m.group(1).strip()})
    return out

def jitter_stats(samples_ns):
    n = len(samples_ns)
    if n == 0: return "NOT MEASURED"
    mean = sum(samples_ns) / n
    var = sum((x - mean) ** 2 for x in samples_ns) / (n - 1) if n > 1 else 0.0
    return {"n": n, "min_ns": min(samples_ns), "max_ns": max(samples_ns),
            "mean_ns": round(mean), "stddev_ns": round(var ** 0.5),
            "peak_to_peak_ns": max(samples_ns) - min(samples_ns),
            "formula": "peak_to_peak = max-min of n host-process wall durations; stddev = sample std-dev (n-1)",
            "raw_ns": samples_ns}

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--godot", default=os.environ.get("GODOT_BIN", ""))
    ap.add_argument("--repeat", type=int, default=5, help="repeat count for host process-duration samples")
    ap.add_argument("--out", default=os.path.join(REPO, "artifacts", "test_evidence"))
    ap.add_argument("--skip-godot", action="store_true")
    a = ap.parse_args()

    global CC
    CC = find_cc()

    utc = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    run_id = f"PGEV_{utc}_{secrets.token_hex(3)}"
    run_dir = os.path.join(a.out, run_id)
    os.makedirs(run_dir, exist_ok=False)            # never overwrite
    for d in ("raw", "bin", "build"): os.makedirs(os.path.join(run_dir, d))
    rec = Rec(run_dir, run_id)
    t_start = time.monotonic_ns()
    rec.ev("run_start", "runner", argv=sys.argv[1:], clock=CLOCK)

    # ---- source identity --------------------------------------------------
    g = lambda *c: sh(["git"] + list(c))[1].strip()
    git = {"branch": g("branch", "--show-current"), "commit": g("rev-parse", "HEAD"),
           "status_short": g("status", "--short").splitlines()}
    with open(os.path.join(run_dir, "git_status_short.txt"), "w") as f: f.write("\n".join(git["status_short"]) + "\n")
    with open(os.path.join(run_dir, "git_diff_tracked.patch"), "w") as f: f.write(sh(["git", "diff"])[1])
    rec.ev("source_identity", "git", branch=git["branch"], commit=git["commit"], dirty_entries=len(git["status_short"]))
    # The development tree is not always a git checkout; bind the run to the exact sources by tree hash too.
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import source_manifest as _SM
    src_id = _SM.identity(REPO)
    _SM.main(["--root", REPO, "--write", os.path.join(run_dir, "source_manifest.json")])
    rec.ev("source_identity", "tree", tree_sha256=src_id["tree_sha256"], file_count=src_id["file_count"])

    watch = ["src/sorting_pipeline.h", "src/cell_pipeline_plc.h", "src/prt_proto.h", "src/prt_hb_session.h",
             "src/virtual_cell.c", "src/safe_state_manager.c", "src/telemetry_bridge.c",
             "godot/cockpit/cockpit_shell.gd", "godot/cockpit/overview_four_arm.gd",
             "godot/evidence/evidence_reader.gd", "godot/dispatch/dispatch_cell.gd"]
    src_hash = {p: (sha256(os.path.join(REPO, p)) if os.path.exists(os.path.join(REPO, p)) else "MISSING") for p in watch}
    for t, (s, _) in HOST_C.items(): src_hash[s] = sha256(os.path.join(REPO, s))
    with open(os.path.join(run_dir, "source_sha256.txt"), "w") as f:
        for p, h in sorted(src_hash.items()): f.write(f"{h}  {p}\n")

    # ---- environment --------------------------------------------------------
    env = {"os": platform.platform(), "python": sys.version.split()[0], "gcc": tool_version([CC, "--version"]) if CC else "NOT AVAILABLE",
           "godot": "NOT CONFIGURED", "qnx_sdp": "NOT AVAILABLE (host run; no qcc)", "qnx_guest": "NOT USED",
           "clock": CLOCK}
    godot = a.godot if a.godot and os.path.exists(a.godot) else ""
    if godot:
        env["godot"] = tool_version([godot, "--version"]); env["godot_binary_sha256"] = sha256(godot)
    with open(os.path.join(run_dir, "environment.json"), "w") as f: json.dump(env, f, indent=2)
    rec.ev("environment", "runner", **{k: v for k, v in env.items() if k != "clock"})

    tests = {}

    def finish(tid, kind, status, **kw):
        tests[tid] = dict(id=tid, kind=kind, status=status, **kw)
        rec.ev("test_end", tid, status=status, exit_code=kw.get("exit_code"))

    # ---- host C tests ---------------------------------------------------------
    for tid, (src, flags) in HOST_C.items():
        rec.ev("test_start", tid, kind="host_c")
        binp = os.path.join(run_dir, "bin", tid)
        if not CC:
            # No host compiler: this is an environment limit, not a code failure.  Report BLOCKED so the
            # summary never overstates (a FAIL would read as "the code is broken").
            finish(tid, "host_c", "BLOCKED", exit_code=None, reason="BLOCKED: no host C compiler found")
            continue
        shim = [] if "-Itool/host_shim_bridge" in flags else ["-Itool/host_shim"]   # documented build of t_bridge_json uses only host_shim_bridge
        # MinGW-w64 maps the POSIX socket headers to winsock2; the host-only bridge
        # shim therefore needs ws2_32 at link time.  Linux/QNX builds never add it.
        libs = ["-lws2_32"] if (os.name == "nt" and "-Itool/host_shim_bridge" in flags) else []
        bcmd = [CC, "-O2", "-Wall", "-Wextra"] + shim + flags + ["-o", binp, src] + libs
        rec.ev("build_start", tid, command=" ".join(bcmd))
        rc, o, e, d = sh(bcmd)
        with open(os.path.join(run_dir, "build", tid + ".build.log"), "w") as f: f.write(f"$ {' '.join(bcmd)}\n{o}{e}\nexit={rc}\n")
        rec.ev("build_end", tid, exit_code=rc, duration_ns=d)
        # MinGW appends .exe to the -o target; Linux does not.  Resolve the real artifact
        # before judging the build, otherwise every Windows host test is a false FAIL.
        exe = binp if os.path.exists(binp) else (binp + ".exe" if os.path.exists(binp + ".exe") else None)
        if rc != 0 or exe is None:
            finish(tid, "host_c", "FAIL", exit_code=rc, reason="BUILD FAILED (see build log) — not converted to PASS",
                   command=" ".join(bcmd), build_log=f"build/{tid}.build.log")
            continue
        # for the bridge test the documented build uses main renamed -> binary is the test main
        samples, first = [], None
        for i in range(max(1, a.repeat)):
            if i == 0: rec.ev("command_sent", tid, command=exe)
            rc, o, e, d = sh([exe], timeout=300)
            if i == 0:
                first = (rc, o, e)
                rec.ev("process_exit", tid, exit_code=rc, duration_ns=d)
            samples.append(d)
            if rc != first[0] or o != first[1]:
                rec.ev("repeat_mismatch", tid, run_index=i, note="output/exit differs between repeats")
        rc, o, e = first
        raw = os.path.join(run_dir, "raw", tid + ".stdout.log")
        with open(raw, "w") as f: f.write(o)
        with open(os.path.join(run_dir, "raw", tid + ".stderr.log"), "w") as f: f.write(e)
        asr = parse_assertions(o)
        for x in asr: rec.ev("assertion", tid, **x)
        nf = sum(1 for x in asr if x["result"] == "FAIL")
        status = "PASS" if (rc == 0 and nf == 0 and asr) else "FAIL"
        finish(tid, "host_c", status, exit_code=rc, assertions=len(asr), failed=nf,
               command=exe, build_command=" ".join(bcmd), binary_sha256=sha256(exe),
               raw_stdout=f"raw/{tid}.stdout.log", process_wall_duration=jitter_stats(samples),
               measurement_note="HOST process wall duration only; NOT control-loop latency/jitter and no real-time claim")

    for tid, script in HOST_PY.items():
        rec.ev("test_start", tid, kind="host_py")
        cmd = [sys.executable, script]
        rec.ev("command_sent", tid, command=" ".join(cmd))
        rc, o, e, d = sh(cmd, timeout=300)
        rec.ev("process_exit", tid, exit_code=rc, duration_ns=d)
        open(os.path.join(run_dir, "raw", tid + ".stdout.log"), "w").write(o)
        open(os.path.join(run_dir, "raw", tid + ".stderr.log"), "w").write(e)
        asr = parse_assertions(o)
        for x in asr: rec.ev("assertion", tid, **x)
        nf = sum(1 for x in asr if x["result"] == "FAIL")
        finish(tid, "host_py", "PASS" if (rc == 0 and nf == 0 and asr) else "FAIL", exit_code=rc, assertions=len(asr), failed=nf,
               command=" ".join(cmd), script_sha256=sha256(os.path.join(REPO, script)), raw_stdout=f"raw/{tid}.stdout.log",
               note="mock ssh/scp orchestration test — NOT QNX evidence")

    # ---- Godot headless tests ------------------------------------------------
    import_status = "NOT RUN"
    if godot and not a.skip_godot:                   # fresh clones have no .godot class cache: import first, record it
        icmd = [godot, "--headless", "--path", "godot", "--import"]
        rec.ev("command_sent", "godot_import", command=" ".join(icmd))
        rc, o, e, d = sh(icmd, timeout=600)
        rec.ev("process_exit", "godot_import", exit_code=rc, duration_ns=d)
        with open(os.path.join(run_dir, "raw", "godot_import.log"), "w") as f: f.write(o + "\n--- stderr ---\n" + e)
        import_status = "OK" if rc == 0 else f"exit {rc}"
    for tid in GODOT_TESTS:
        rec.ev("test_start", tid, kind="godot_headless")
        script = f"godot/tests/{tid}.gd"
        if args_skip(a) or not godot:
            finish(tid, "godot_headless", "NOT RUN", reason="Godot binary not configured / --skip-godot"); continue
        if not os.path.exists(os.path.join(REPO, script)):
            finish(tid, "godot_headless", "NOT RUN", reason="test script not present: " + script); continue
        cmd = [godot, "--headless", "--path", "godot", "--script", f"res://tests/{tid}.gd", "--quit-after", "900"]
        rec.ev("command_sent", tid, command=" ".join(cmd))
        rc, o, e, d = sh(cmd, timeout=300)
        rec.ev("process_exit", tid, exit_code=rc, duration_ns=d)
        with open(os.path.join(run_dir, "raw", tid + ".stdout.log"), "w") as f: f.write(o)
        with open(os.path.join(run_dir, "raw", tid + ".stderr.log"), "w") as f: f.write(e)
        asr = parse_assertions(o)
        for x in asr: rec.ev("assertion", tid, **x)
        nf = sum(1 for x in asr if x["result"] == "FAIL")
        verdict = re.findall(r"(?:RESULT|DISPATCH_CONTRACT|SHDISP|RESULT checks)[^\n]*", o)
        failed_marker = any(re.search(r"\bFAIL\b|fails=[1-9]", l) for l in verdict)
        passed_marker = any(re.search(r"\bPASS\b|fails=0", l) for l in verdict)
        status = "PASS" if (rc == 0 and nf == 0 and not failed_marker and (passed_marker or asr)) else "FAIL"
        finish(tid, "godot_headless", status, exit_code=rc, assertions=len(asr), failed=nf,
               command=" ".join(cmd), raw_stdout=f"raw/{tid}.stdout.log",
               note="headless PASS is NOT visual acceptance")

    for tid, why in GUEST_ONLY.items():
        rec.ev("test_blocked", tid, reason=why)
        finish(tid, "guest_only", "BLOCKED", reason=why)

    # ---- scenario matrix ------------------------------------------------------
    cache = {}
    def load(tid):
        if tid not in cache:
            p = os.path.join(run_dir, "raw", tid + ".stdout.log")
            cache[tid] = parse_assertions(open(p).read()) if os.path.exists(p) else None
        return cache[tid]
    matrix = []
    for sid, title, reqs, guest in SCENARIOS:
        evid, host_ok, host_state = [], True, "PASS"
        for tid, rx in reqs:
            asr, t = load(tid), tests.get(tid)
            if t is None or asr is None or t["status"] == "NOT RUN":
                host_state = "NOT RUN"; host_ok = False; continue
            hits = [x for x in asr if re.search(rx, x["text"])]
            if not hits or any(x["result"] == "FAIL" for x in hits) or t["status"] != "PASS":
                host_state = "FAIL" if (hits and any(x["result"] == "FAIL" for x in hits)) or t["status"] == "FAIL" else "NOT RUN"
                host_ok = False
            evid.append({"test": tid, "pattern": rx, "matched": [{"line": x["line"], "result": x["result"]} for x in hits][:5],
                         "raw": f"raw/{tid}.stdout.log"})
        if not reqs: host_state = "NOT RUN"
        guest_state = "BLOCKED" if guest else "NOT REQUIRED"
        matrix.append({"id": sid, "title": title, "host_model_status": host_state, "qnx_guest_status": guest_state,
                       "guest_blockers": guest, "evidence": evid,
                       "overall": ("BLOCKED" if guest and host_state in ("PASS", "NOT RUN") and not reqs else
                                   host_state if not guest else ("FAIL" if host_state == "FAIL" else "BLOCKED" if host_state == "PASS" else host_state))})
    note_invalid = "SC10 covers FAULT, STALE, misassociated and INVALID (status, out-of-range, sequence 0, future timestamp) sensor injection at model level"

    # ---- SAFE_STOP / RESUME chain (6 observations kept separate) ---------------
    chain = [
     ("1_safe_stop_sent",          "model-level: stop input asserted by test harness", "t_cell_pipeline_plc", r"stop -> PLC_STOPPED"),
     ("2_cell_stopped",            "model-level: cell reaches PLC_STOPPED / SAFE_STOPPED", "t_cell_pipeline_plc", r"stop -> PLC_STOPPED"),
     ("3_zero_motion_verified",    "model-level: lanes/hands/AMRs/counters unchanged while stopped", "t_sorting_pipeline", r"frozen: lanes, robot hands"),
     ("4_ack_sent_received",       "ACK type/meaning needs safe_state_manager<->virtual_cell IPC (QNX guest)", None, None),
     ("5_resume_received",         "RESUME_RECEIVED is a RECEIPT ack only (guest IPC); NOT 'resume applied'", None, None),
     ("6_model_progressed_again",  "model-level: accept_resume restarts production, same package_id kept", "t_cell_pipeline_plc", r"accept_resume restarts production")]
    chain_out = []
    for k, desc, tid, rx in chain:
        if tid is None:
            chain_out.append({"step": k, "status": "BLOCKED", "observation": "NOT OBSERVED", "meaning": desc}); continue
        hit = [x for x in (load(tid) or []) if re.search(rx, x["text"])]
        st = "PASS" if hit and all(x["result"] == "PASS" for x in hit) else ("FAIL" if hit else "NOT RUN")
        chain_out.append({"step": k, "status": st, "observation": "OBSERVED (model level)" if st == "PASS" else st, "meaning": desc, "raw": f"raw/{tid}.stdout.log",
                          "line": hit[0]["line"] if hit else None})
    with open(os.path.join(run_dir, "safe_stop_resume_chain.json"), "w") as f: json.dump(chain_out, f, indent=2)

    # ---- historical raw logs (NOT part of this run's classification) ------------
    hist = []
    base = os.path.join(REPO, "artifacts", "validation")
    for root, _, files in os.walk(base):
        for fn in files:
            if fn.startswith(("out_ack_", "phase1_battery", "stageA_task3_suite", "task3_suite", "t_cell_ack_scenarios")) and fn.endswith((".log", ".txt")):
                p = os.path.join(root, fn)
                hist.append({"path": os.path.relpath(p, REPO), "sha256": sha256(p)})
    hist = sorted(hist, key=lambda x: x["path"])[:60]

    # ---- binary hash table + summary ------------------------------------------
    with open(os.path.join(run_dir, "binary_sha256.txt"), "w") as f:
        for tid, t in sorted(tests.items()):
            if t.get("binary_sha256"): f.write(f"{t['binary_sha256']}  bin/{tid}\n")
    t_end = time.monotonic_ns()
    counts = {s: sum(1 for t in tests.values() if t["status"] == s) for s in ("PASS", "FAIL", "BLOCKED", "NOT RUN")}
    summary = {
        "schema": SCHEMA, "run_id": run_id, "source_kind": "HOST_MODEL_TEST",
        "source_note": "host gcc model tests + Godot headless; NOT live QNX, NOT physical PLC",
        "target": {"tier": "T0_HOST_MODEL", "label": "Host model (gcc + Godot headless)"}, "scenario_count": len(matrix),
        "started_wall_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "duration_ns": t_end - t_start, "clock": CLOCK, "git": {k: git[k] for k in ("branch", "commit")}, "source_tree": src_id,
        "git_dirty_entries": len(git["status_short"]), "environment": env,
        "counts": counts, "tests": tests, "scenarios": matrix, "scenario_notes": [note_invalid],
        "safe_stop_resume_chain": chain_out,
        "command_ack_latency": "NOT MEASURED", "heartbeat_jitter": "NOT MEASURED",
        "host_guest_binary_hash_match": "NOT APPLICABLE (no QNX guest run)",
        "historical_raw_references": {"label": "HISTORICAL — pre-existing raw logs, NOT re-run, NOT counted in this classification",
                                      "files": hist},
        "disclaimer": "Not a safety certification, not a hard-real-time guarantee; results apply to the listed binaries/environment only.",
    }
    with open(os.path.join(run_dir, "summary.json"), "w", encoding="utf-8") as f: json.dump(summary, f, indent=2, ensure_ascii=False)
    rec.ev("run_end", "runner", counts=counts, duration_ns=t_end - t_start)
    rec.close()
    # checksums of the whole evidence folder
    with open(os.path.join(run_dir, "SHA256SUMS.txt"), "w") as f:
        for root, _, files in os.walk(run_dir):
            for fn in sorted(files):
                if fn == "SHA256SUMS.txt": continue
                p = os.path.join(root, fn)
                # forward slashes always (the verifier normalises the walk the same way;
                # on Windows os.path.relpath would otherwise emit backslashes)
                rel = os.path.relpath(p, run_dir).replace("\\", "/")
                f.write(f"{sha256(p)}  {rel}\n")
    with open(os.path.join(a.out, "LATEST.json"), "w") as f:
        json.dump({"run_id": run_id, "summary": f"{run_id}/summary.json"}, f)
    print(f"EVIDENCE {run_id} counts={counts} dir={run_dir}")
    return 0 if counts["FAIL"] == 0 else 1

def args_skip(a): return a.skip_godot

if __name__ == "__main__":
    sys.exit(main())

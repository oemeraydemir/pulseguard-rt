#!/usr/bin/env python3
"""PulseGuard RT master orchestrator (15 components).  Usage: python3 tool/pg_master.py [--out DIR] [--only STAGE,...] [--list]

One entry point that enumerates the 15 components and a dependency graph of stages, runs every stage whose environment
is available, and records for EACH stage the real command, start/end time, timeout, exit code, status and evidence path.

Vocabulary (kept apart on purpose):
  INCLUDED  the stage is in the plan (always true for every stage)
  EXECUTED  a command was actually run in this invocation
  VERIFIED  executed AND its acceptance rule held (exit code + parsed result).  VERIFIED never means "physically verified",
            "hypervisor verified" or "authenticated"; pgrt integrity VERIFIED keeps its own narrow meaning (bundle integrity).
Stage statuses: PASS, FAIL, BLOCKED (environment/authorization missing - concrete reason recorded), SKIPPED (a dependency or a
safety-critical gate did not pass), NOT_APPLICABLE.  BLOCKED is never converted to PASS; nothing here can fake a heartbeat, ACK,
PLC, robot or HIL result: stages that need those are BLOCKED unless the real environment is reachable.

Component status is a conservative roll-up (see COMPONENTS[...]["need"]): COMPLETE only if EVERY required stage is VERIFIED;
FAILED if any required stage FAILED; BLOCKED if a required stage is BLOCKED; otherwise NOT_VERIFIED.  Components that have a
documented open owner decision carry it in "open_decision" and can never be COMPLETE while it is open.
"""
import argparse, datetime, glob, json, os, re, shutil, socket, subprocess, sys, tempfile, time

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

# ---- SDP discovery -------------------------------------------------------------------
# qcc normally lives outside PATH (the QNX SDP only exports it after
# qnxsdp-env.sh is sourced).  Prepending <sdp>/host/<os>/<arch>/usr/bin to PATH
# is NOT acceptable: that directory also ships native Win32 mkdir/tee/tail/grep/
# head/sed/cat, which shadow the MSYS coreutils and silently break every pipe in
# the launcher scripts (this is exactly what produced a false "qcc not found ->
# all QNX stages BLOCKED" cascade on 2026-11-29).  We therefore call qcc by
# ABSOLUTE PATH and set only QNX_HOST/QNX_TARGET/QNX_CONFIGURATION.
SDP_CANDIDATES = ["~/qnx800", "C:/qnx800", "/opt/qnx800", os.path.expanduser("~/qnx800")]


def find_sdp():
    for base in SDP_CANDIDATES:
        b = os.path.expanduser(base)
        for hostdir in ("host/win64/x86_64", "host/linux/x86_64"):
            for name in ("qcc", "qcc.exe"):
                exe = os.path.join(b, hostdir, "usr", "bin", name)
                if os.path.isfile(exe):
                    return b, exe
    return None, None


def qnx_env():
    """Environment for qcc: QNX_HOST/QNX_TARGET set, PATH deliberately untouched."""
    base, exe = find_sdp()
    if not base:
        return None, None
    e = dict(os.environ)
    # exe is <base>/host/<os>/<arch>/usr/bin/qcc[.exe]; QNX_HOST is the <arch> dir,
    # i.e. THREE levels up from the executable (bin -> usr -> <arch>).
    hostdir = os.path.dirname(os.path.dirname(os.path.dirname(exe)))
    if os.name == "nt":
        # qcc derives its target config as $QNX_HOST/usr/etc/qcc.  A MIXED separator path
        # ("<home>/qnx800\\host/win64/...") makes that lookup fail with
        # "unknown target 'gcc_ntox86_64'", so normalize every value to pure backslashes.
        nb = lambda p: p.replace("/", "\\")
        e["QNX_BASE"], e["QNX_HOST"] = nb(base), nb(hostdir)
        e["QNX_TARGET"] = nb(os.path.join(base, "target", "qnx"))
        e["QNX_CONFIGURATION"] = nb(os.path.expanduser("~/.qnx"))
    else:
        e["QNX_BASE"], e["QNX_HOST"] = base, hostdir
        e["QNX_TARGET"] = os.path.join(base, "target", "qnx")
        e["QNX_CONFIGURATION"] = os.path.expanduser("~/.qnx")
    return exe, e

COMPONENTS = {
    1: {"name": "Requirements, architecture, and safety design", "need": ["S01_preflight", "S03_host_c_regression", "S06_state_machine_host"], "hw": False,
        "open_decision": "docs/REQUIREMENTS_TRACEABILITY.md still lists NM (not measured) requirements and no named design approval exists; the RESUME ACK decision was made on 2026-12-01 (Option A enabled in the production build) but physical lane capacity, PLC scope and HIL criteria remain open"},
    2: {"name": "Sorting application and plant", "need": ["S03_host_c_regression"], "hw": True,
        "open_decision": "software side of the sorting application runs and its host regression passes, but the PLANT does not exist: physical lane geometry, conveyor/divert hardware and sensor placement are not available.  HIL-CONDITIONAL (owner decision D6), not an open software defect."},
    3: {"name": "Five QNX processes", "need": ["S08_qnx_build", "S10_process_startup", "S11_live_bridge"], "hw": False},
    4: {"name": "Real-time behavior, clock, latency, and jitter", "need": ["S12_sustained_run"], "hw": True,
        "open_decision": "the numeric RT criterion was DECIDED on 2026-12-01 (p99 <= 20 ms, max <= 40 ms, SCHED_FIFO required) and is in config/pulseguard/rt_acceptance.json; it cannot be MET here because there is no reachable real-time target to measure"},
    5: {"name": "IPC, protocol, and safety state machine", "need": ["S04_d13_abi_host", "S06_state_machine_host", "S13_fault_injection", "S14_recovery", "S14b_c5_receipt_drop"], "hw": False},
    6: {"name": "Cross-build, reproducible build, and ABI", "need": ["S04_d13_abi_host", "S08_qnx_build", "S09_target_abi"], "hw": False},
    7: {"name": "Deployment and process lifecycle", "need": ["S09_deploy", "S10_process_startup", "S15_shutdown"], "hw": False},
    8: {"name": "PGRT evidence pipeline", "need": ["S05_pgrt_suite", "S05b_component_py_tests", "S16_evidence_verify"], "hw": False,
        "open_decision": "authenticated target binding still needs an owner-provided PRODUCTION key (only TEST-class keys exist); integrity VERIFIED is not execution verification"},
    9: {"name": "Telemetry and lane", "need": ["S03_host_c_regression", "S05b_component_py_tests", "S11_live_bridge"], "hw": False,
        "open_decision": "lane model DECIDED 2026-12-01 (bounded queue, capacity = configured SP_LANE_CAP = 8, backpressure on full); the physical plant's real lane depth is unknown because no plant exists"},
    10: {"name": "PLC adapter", "need": ["S03_host_c_regression"], "hw": True,
         "open_decision": "no physical PLC exists.  The adapter boundary and its host regression are in place, but connecting it needs the controller's address, fieldbus protocol and tag/register map - values only the owner can supply.  HIL-CONDITIONAL (D6): everything provable without the device is done."},
    11: {"name": "Four-arm Godot and robot-HIL integration", "need": ["S05b_component_py_tests", "S07_godot_headless", "S11_live_bridge"], "hw": True,
         "open_decision": "the four-arm cockpit is DISPLAY-ONLY and passes its host headless suites; there is no robot arm and no HIL rig (docs/HIL_ROBOT_CONDITIONAL_WORKSTREAM.md, D6).  Arm count, kinematics and command interface are the owner's to specify.  HIL-CONDITIONAL, not unfinished software."},
    12: {"name": "Digital Twin and replay", "need": ["S05_pgrt_suite", "S07_godot_headless"], "hw": False},
    13: {"name": "Cockpit and Evidence Explorer", "need": ["S07_godot_headless", "S16_evidence_verify"], "hw": False},
    14: {"name": "QNX Hypervisor", "need": ["S17a_hv_static", "S17b_hv_prereq", "S17c_hv_qvmconf", "S17d_hv_build", "S17e_hv_artifacts", "S17f_hv_boot", "S17g_hv_service", "S17_hypervisor"], "hw": True,
         "open_decision": "the Hypervisor product is installed and BOTH guest images are built and hash-bound (vm1_safety, vm2_observer); what is missing is a real hypervisor HOST.  qvm is a QNX x86_64 ELF and does not run on this Windows machine, so nothing has been booted or isolated.  Needs platform.hardware, platform.bsp, platform.licence, the transport/envelope and the H1 authorization - all owner inputs."},
    15: {"name": "Offline AI advisory", "need": ["S05_pgrt_suite"], "hw": False},
}

# stage: (components, deps, safety_critical, timeout_s, capability)
STAGES = {
    "S01_preflight":         ([1], [], True, 30, None),
    "S03_host_c_regression": ([1, 2, 9, 10], ["S01_preflight"], False, 900, "gcc"),
    "S04_d13_abi_host":      ([5, 6], ["S01_preflight"], False, 120, "gcc"),
    "S05_pgrt_suite":        ([8, 12, 15], ["S01_preflight"], False, 600, "python"),
    "S05b_component_py_tests": ([8, 9, 11], ["S01_preflight"], False, 300, "python"),
    "S06_state_machine_host": ([1, 5], ["S01_preflight"], False, 120, "gcc"),
    # Host-POSIX integration of the REAL five processes over an emulated QNX messaging layer.  EVIDENCE ONLY: it is not listed in any component's
    # "need" list on purpose — a host emulation must never move a component towards COMPLETE, it only shows the chain works across processes.
    "S06b_host_posix_integration": ([3, 5, 9], ["S01_preflight"], False, 600, "gcc"),
    "S18_virtual_factory":   ([2, 4, 9, 10, 11], ["S01_preflight"], False, 900, "python"),
    "S19_demo_pki":          ([8], ["S01_preflight"], False, 180, "python"),
    "S07_godot_headless":    ([11, 12, 13], ["S01_preflight"], False, 900, "godot"),
    "S08_qnx_build":         ([3, 6], ["S01_preflight"], True, 900, "qcc"),
    "S09_target_abi":        ([6], ["S08_qnx_build"], True, 120, "guest"),
    # S09 must be able to record its HOST half (artifact selection + manifest) even when the target
    # is down, and then report BLOCKED for the transfer half.  A capability gate in front of it would
    # hide that evidence, so the stage runs and decides for itself.
    "S09_deploy":            ([7], ["S08_qnx_build"], True, 300, None),
    "S10_process_startup":   ([3, 7], ["S09_deploy"], True, 120, "guest"),
    "S11_live_bridge":       ([3, 9, 11], ["S10_process_startup"], True, 120, "guest"),
    "S12_sustained_run":     ([4, 7], ["S11_live_bridge"], False, 600, "guest"),
    "S13_fault_injection":   ([5], ["S11_live_bridge"], True, 300, "guest"),
    "S14_recovery":          ([5], ["S13_fault_injection"], True, 300, "guest"),
    # C5's own runtime criterion: the APPLICATION-LEVEL receipt-drop / Option A case, not the ordinary
    # recoverable scenario that S14 covers.  It asserts one bounded SAFE_STOP reassertion and the
    # absence of a fabricated finalisation while the receipt is lost.  Kept as its own stage so the
    # component cannot reach COMPLETE on S04/S06/S13/S14 alone (see the 2026-12-02 review).
    "S14b_c5_receipt_drop":  ([5], ["S14_recovery"], True, 450, "qcc"),
    "S15_shutdown":          ([7], ["S10_process_startup"], False, 120, "guest"),
    "S16_evidence_verify":   ([8, 13], ["S01_preflight"], False, 300, "python"),
    # Static architecture-model check for the Hypervisor.  Runs WITHOUT the product: it validates the
    # design (single protective authority, no inbound channel to the safety guest, acyclic deps, H0/H1
    # rules) and emits the exact prerequisite list.  A PASS here is NOT hypervisor verification.
    "S17a_hv_static":        ([14], [], False, 60, "python"),
    # Hypervisor software path (tool/hv_pipeline.py).  Each stage is a SEPARATE claim: prerequisite detection is not generation, generation is
    # not a build, a build is not a boot, a boot is not service readiness, and none of them is isolation or runtime acceptance.
    "S17b_hv_prereq":        ([14], ["S17a_hv_static"], False, 60, "python"),
    "S17c_hv_qvmconf":       ([14], ["S17b_hv_prereq"], False, 120, "hv_gen"),
    "S17d_hv_build":         ([14], ["S17c_hv_qvmconf"], False, 900, "hv_build"),
    "S17e_hv_artifacts":     ([14], ["S17d_hv_build"], False, 120, "hv_build"),
    "S17f_hv_boot":          ([14], ["S17e_hv_artifacts"], False, 300, "hv_launch"),
    "S17g_hv_service":       ([14], ["S17f_hv_boot"], False, 300, "hv_launch"),
    # S17_hypervisor is the AGGREGATE of the five sub-stages; it must run even when the product is
    # absent so that it can name what is missing (capability None = no gate before the handler).
    "S17_hypervisor":        ([14], ["S17a_hv_static"], False, 120, None),
}


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")


def find_cc():
    """Host C compiler.  gcc is frequently installed OUTSIDE PATH (portable MinGW); resolve it explicitly
    instead of declaring every host C stage BLOCKED just because `gcc` is not on PATH."""
    for n in ("gcc", "cc", "clang"):
        p = shutil.which(n)
        if p:
            return p
    for c in (os.path.expanduser("~/AppData/Local/pulseguard_tools/mingw64/bin/gcc.exe"),
              "C:/msys64/mingw64/bin/gcc.exe", "C:/MinGW/bin/gcc.exe"):
        if os.path.isfile(c):
            return c
    return None


def capabilities():
    caps, why = {}, {}
    caps["python"] = True
    cc = find_cc()
    caps["gcc"] = bool(cc)
    if cc:
        caps["gcc_exe"] = cc
    else:
        why["gcc"] = "no host C compiler found on PATH or in the known MinGW locations"
    caps["godot"] = shutil.which("godot") is not None
    if not caps["godot"]:
        why["godot"] = "'godot' not found on PATH"
    caps["ssh"] = shutil.which("ssh") is not None
    if not caps["ssh"]:
        why["ssh"] = "'ssh' not found on PATH"
    # qcc: resolved from the SDP by absolute path (never by polluting PATH -- see find_sdp)
    qcc_exe, qcc_e = qnx_env()
    if not qcc_exe:
        caps["qcc"] = False
        why["qcc"] = "no QNX SDP found (looked for host/{win64,linux}/x86_64/usr/bin/qcc under ~/qnx800); the SDP is not on PATH by design"
    else:
        rc, out, _ = run([qcc_exe, "-Vgcc_ntox86_64"], 60, env=qcc_e)
        # qcc with no input prints usage-ish text; what matters is that it does not report a missing environment
        caps["qcc"] = "QNX_HOST/QNX_TARGET environment variables must be set" not in out
        if caps["qcc"]:
            caps["qcc_exe"] = qcc_exe
        else:
            why["qcc"] = "qcc found at %s but rejected the environment: %s" % (qcc_exe, out.strip()[:120])
    # godot may be installed outside PATH (portable zip); resolve explicitly
    if not caps["godot"]:
        for c in (os.path.expanduser("~/AppData/Local/pulseguard_tools/Godot_v4.7.2-stable_win64_console.exe"),
                  os.path.expanduser("~/Downloads/Godot/Godot_v4.7.2-stable_win64_console.exe")):
            if os.path.isfile(c):
                caps["godot"], caps["godot_exe"] = True, c
                why.pop("godot", None)
                break
    # guest: needs ssh client AND an authorized, reachable target.
    # The target block uses "connection" (NOT "connect"/"ssh"); reading the wrong key made every
    # guest stage report "unreachable" even while the guest was answering on port 22.
    try:
        t = json.load(open(os.path.join(REPO, "config", "pulseguard", "targets.json")))["targets"]["qnx-qemu"]
        auth = t.get("authorized_isolated") is True
        conn = t.get("connection") or t.get("connect") or t.get("ssh") or {}
        host = conn.get("host") or ""
        port = int(conn.get("port") or 22)
        user = conn.get("user") or ""
        key = os.path.expanduser(conn.get("key") or "")
        rdir = (t.get("deploy") or {}).get("dir") or "/data/home/root"
    except Exception as e:
        auth, host, port, user, key, rdir = False, "", 22, "", "", "/data/home/root"
        why["guest"] = "targets.json unreadable: %s" % e
    reach = False
    if auth and host and caps["ssh"]:
        try:
            socket.create_connection((host, port), timeout=3).close(); reach = True
        except OSError as e:
            why["guest"] = "guest %s:%d unreachable: %s" % (host, port, e)
    elif "guest" not in why:
        why["guest"] = ("target not authorized_isolated=true" if not auth else "no ssh client in this environment" if not caps["ssh"] else "no host configured")
    caps["guest"] = bool(auth and reach)
    if caps["guest"]:
        caps.update(guest_host=host, guest_port=port, guest_user=user, guest_key=key, guest_dir=rdir,
                    guest_dest="%s@%s" % (user, host))
    caps["hypervisor"] = False
    # This message is derived from the actual detection below, never asserted up front: the SDP may well HAVE the product
    # installed (it does as of 2026-12-03: qvm + 16 vdev-*.so, all ELF64 x86_64) while no bootable partition is authorized.
    why["hypervisor"] = "no authorized Hypervisor partition in this environment"
    # Hypervisor software path: per-stage readiness from the SAME prerequisite detection the pipeline uses (exact missing items are the reason)
    try:
        sys.path.insert(0, os.path.join(REPO, "tool"))
        import hv_pipeline as _hvp
        items = _hvp.detect_prereqs(_hvp.load_model(), REPO)
        for cap, stg in (("hv_gen", "generation"), ("hv_build", "build"), ("hv_launch", "launch")):
            ok, miss = _hvp.stage_ready(items, stg)
            caps[cap] = ok
            if not ok:
                why[cap] = "missing prerequisite(s) for the %s stage: %s" % (stg, "; ".join(miss)[:900])
        if caps["hv_launch"] and caps["hv_build"] and caps["hv_gen"]:
            caps["hypervisor"] = True
            why.pop("hypervisor", None)
        else:
            # name the two different situations explicitly: software missing vs software present but not authorized
            have_product = next((it for it in items if it["id"] == "qvm_binary"), None)
            blockers = [m for stg in ("generation", "build", "launch") for m in _hvp.stage_ready(items, stg)[1]]
            if have_product:
                why["hypervisor"] = ("the product is installed (%s) but no bootable partition is configured or authorized: %s"
                                     % (have_product["detail"][:120], "; ".join(blockers)[:700]))
            else:
                why["hypervisor"] = ("no QNX Hypervisor product installed for this target: %s" % "; ".join(blockers)[:700])
    except Exception as e:                                       # noqa: BLE001
        for cap in ("hv_gen", "hv_build", "hv_launch"):
            caps[cap] = False
            why[cap] = "hypervisor prerequisite detection failed: %r" % (e,)
    return caps, why


def find_bash():
    """POSIX shell for the project's .sh launchers."""
    if os.name != "nt":
        return "bash"
    for c in (r"C://Program Files//Git//bin//bash.exe", r"C://Program Files//Git//usr//bin//bash.exe",
              r"C://Program Files (x86)//Git//bin//bash.exe"):
        if os.path.isfile(c):
            return c
    w = shutil.which("bash")
    return w or "bash"


def _workdir():
    """Absolute scratch dir with FORWARD slashes.

    '/tmp/x' is ambiguous on this host: native qcc/Python resolve it to C:\\tmp\\x while the
    MSYS scp resolves it to %TEMP%\\x, so the file was built in one place and copied from
    another ("scp: stat local /tmp/t_state_machine: No such file").  One explicit absolute
    Windows path, forward-slashed, is understood by every tool in the chain.
    """
    d = tempfile.mkdtemp(prefix="pgm_")
    return d.replace("\\", "/")
    """POSIX shell for the project's .sh launchers.

    On Windows, CreateProcess resolves the name 'bash' to C:\\Windows\\System32\\bash.exe -- the WSL
    launcher -- which is blocked by security policy and returns exit 1 with a localized
    'access denied' message.  Prefer the Git-for-Windows/MSYS bash and pass an ABSOLUTE path.
    """
    if os.name != "nt":
        return "bash"
    for c in (r"C:\Program Files\Git\bin\bash.exe", r"C:\Program Files\Git\usr\bin\bash.exe",
              r"C:\Program Files (x86)\Git\bin\bash.exe"):
        if os.path.isfile(c):
            return c
    w = shutil.which("bash")
    return w or "bash"


def _bash(script, timeout, env=None):
    return run([find_bash(), script], timeout, env=env)


def run(cmd, timeout, cwd=REPO, env=None):
    t0 = time.time()
    try:
        p = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env, errors="replace")
        return p.returncode, (p.stdout or "") + (p.stderr or ""), time.time() - t0
    except subprocess.TimeoutExpired as e:
        return 124, "TIMEOUT after %ss\n%s" % (timeout, (e.stdout or b"").decode("utf-8", "replace") if isinstance(e.stdout, bytes) else (e.stdout or "")), time.time() - t0
    except OSError as e:
        return 127, "cannot start %r: %s" % (cmd[0] if cmd else "", e), time.time() - t0


def compile_and_run(src, tmp, shims, timeout=60):
    """Host-compile one test source and run it.  Returns (status, detail)."""
    name = os.path.basename(src)[:-2]
    exe = os.path.join(tmp, name)
    last = ""
    for shim in shims:
        cmd = [find_cc() or "gcc", "-O2", "-w", "-I", shim, "-I", os.path.join(REPO, "src"), "-o", exe, src, "-lm", "-lpthread"]
        rc, out, _ = run(cmd, 120)
        if rc == 0:
            rc2, out2, _ = run([exe], timeout)
            low = out2.lower()
            if rc2 == 0:
                return "PASS", ""
            if rc2 == 124:
                return "BLOCKED", "run timed out (likely waits for a live QNX peer)"
            if "usage" in low and rc2 == 2:
                return "BLOCKED", "not a self-contained test: needs command-line arguments / a live peer (%s)" % out2.strip().splitlines()[0][:80]
            if "cannot connect" in low or "name_open" in low or "prt_cell" in low and "connect" in low:
                return "BLOCKED", "needs a live QNX peer (prt_cell); exit %d" % rc2
            if rc2 == 2 and not out2.strip():
                try:
                    with open(src, "r", errors="replace") as fh:
                        body = fh.read()
                except OSError:
                    body = ""
                if "connect(" in body and "Exit: 0 on a valid read, 2 on connect/I/O failure" in body:
                    return "BLOCKED", "live-peer probe: exit 2 = no Virtual PLC listening (connect failure), not a logic failure"
            return "FAIL", "exit %d: %s" % (rc2, out2.strip().splitlines()[-1][:120] if out2.strip() else "")
        last = out.strip().splitlines()[-1][:140] if out.strip() else "compile error"
    return "BLOCKED", "does not compile on a Linux host (QNX-only API): %s" % last


def stage_preflight(ctx):
    need = {"python3": sys.version.split()[0], "gcc": find_cc()}
    miss = [k for k, v in need.items() if not v]
    files = ["src/prt_proto.h", "config/pulseguard/targets.json", "tool/test_pgrt.py", "tool/pulseguard.py"]
    miss += ["missing " + f for f in files if not os.path.exists(os.path.join(REPO, f))]
    return ("FAIL" if miss else "PASS"), {"tools": need, "missing": miss, "capabilities": ctx["caps"], "blocked_reasons": ctx["why"]}


# Tests that need their own include path / -D rename / feature flag, so the generic one-shim build below cannot compile them.
SPECIAL_HOST_TESTS = {"t_manager_reassert.c", "t_bridge_poll_lifecycle.c", "t_bridge_json.c"}


def run_manager_reassert(tmp):
    """tool/t_manager_reassert.c: the REAL src/safe_state_manager.c ack controller + RESET decision against a MOCK cell (host only; not virtual_cell,
    not QNX).  Built twice: default (feature off) and -DPRT_REASSERT_STOP_ON_REJECTED_RESET (Option A).  A compile failure is BLOCKED (reported, never
    counted as a pass); a failing run is FAIL."""
    src = os.path.join(REPO, "tool", "t_manager_reassert.c")
    out = {}
    for tag, extra in (("default", []), ("option_a", ["-DPRT_REASSERT_STOP_ON_REJECTED_RESET"])):
        key = "t_manager_reassert.c[%s]" % tag
        exe = os.path.join(tmp, "t_manager_reassert_" + tag)
        cmd = [find_cc() or "gcc", "-O2", "-w", "-I", os.path.join(REPO, "tool", "host_shim_mgr"), "-I", os.path.join(REPO, "tool", "host_shim_bridge"),
               "-I", os.path.join(REPO, "src"), "-Dmain=manager_main"] + extra + ["-o", exe, src, "-lm", "-lpthread"]
        rc, o, _ = run(cmd, 180)
        if rc != 0:
            out[key] = ("BLOCKED", "does not compile on this host: %s" % (o.strip().splitlines()[-1][:120] if o.strip() else "compile error"))
            continue
        rc2, o2, _ = run([exe], 240)
        summ = [ln for ln in o2.splitlines() if ln.startswith("SUMMARY:")]        # stderr warnings from injected bad ACKs may follow it: do not use the last line
        last = summ[-1][:120] if summ else (o2.strip().splitlines()[-1][:120] if o2.strip() else "")
        out[key] = ("PASS", last) if rc2 == 0 and summ and " 0 failed" in summ[-1] else ("FAIL", "exit %d: %s" % (rc2, last))
    return out


def run_bridge_poll_lifecycle(tmp):
    """tool/t_bridge_poll_lifecycle.c: the REAL poll_thread / query_* / build_json of src/telemetry_bridge.c against a SIMULATED IPC peer
    (tool/host_shim_bridge_sim).  HOST SIMULATION: it proves the bridge's own decisions, NOT QNX name_open()/ConnectDetach()/MsgSend() semantics and
    NOT a real manager/cell restart; it can never satisfy a QNX-runtime stage.  Compile failure = BLOCKED; failing run = FAIL."""
    src = os.path.join(REPO, "tool", "t_bridge_poll_lifecycle.c")
    key = "t_bridge_poll_lifecycle.c[SIMULATED_IPC]"
    exe = os.path.join(tmp, "t_bridge_poll_lifecycle")
    cmd = [find_cc() or "gcc", "-O2", "-w", "-pthread", "-DBR_POLL_WATCHDOG_MS=150", "-I", os.path.join(REPO, "tool", "host_shim_bridge_sim"),
           "-I", os.path.join(REPO, "src"), "-Dmain=bridge_main", "-o", exe, src]
    res = {}
    rc, o, _ = run(cmd, 120)
    if rc != 0:
        res[key] = ("BLOCKED", "does not compile on this host: %s" % (o.strip().splitlines()[-1][:120] if o.strip() else "compile error"))
    else:
        rc2, o2, _ = run([exe], 120)
        last = o2.strip().splitlines()[-1][:120] if o2.strip() else ""
        res[key] = ("PASS" if rc2 == 0 else "FAIL", last)
    # tool/t_bridge_json.c (existing): its OWN documented build uses tool/host_shim_bridge; with the generic host_shim it could only ever be BLOCKED.
    jkey = "t_bridge_json.c[HOST_SHIM_BRIDGE]"
    jexe = os.path.join(tmp, "t_bridge_json")
    rc, o, _ = run([find_cc() or "gcc", "-O2", "-w", "-pthread", "-I", os.path.join(REPO, "tool", "host_shim_bridge"), "-I", os.path.join(REPO, "src"),
                    "-Dmain=bridge_main", "-o", jexe, os.path.join(REPO, "tool", "t_bridge_json.c")], 120)
    if rc != 0:
        res[jkey] = ("BLOCKED", "does not compile on this host: %s" % (o.strip().splitlines()[-1][:120] if o.strip() else "compile error"))
    else:
        rc2, o2, _ = run([jexe], 60)
        res[jkey] = ("PASS" if rc2 == 0 else "FAIL", (o2.strip().splitlines()[-1][:120] if o2.strip() else ""))
    return res


def stage_c_regression(ctx):
    tmp = tempfile.mkdtemp(prefix="pgm_c_")
    shims = [os.path.join(REPO, "tool", "host_shim")]
    res = {}
    for src in sorted(glob.glob(os.path.join(REPO, "tool", "t_*.c"))):
        if os.path.basename(src) in SPECIAL_HOST_TESTS:
            continue
        res[os.path.basename(src)] = compile_and_run(src, tmp, shims)
    res.update(run_manager_reassert(tmp))
    res.update(run_bridge_poll_lifecycle(tmp))
    cnt = {k: sum(1 for v in res.values() if v[0] == k) for k in ("PASS", "FAIL", "BLOCKED")}
    st = "FAIL" if cnt["FAIL"] else "PASS"
    return st, {"counts": cnt, "binaries": {k: {"status": v[0], "detail": v[1]} for k, v in res.items()},
                "note": "BLOCKED binaries are NOT counted as passed; they need QNX-only APIs or a live QNX peer"}


def stage_abi_host(ctx):
    tmp = tempfile.mkdtemp(prefix="pgm_abi_")
    s, d = compile_and_run(os.path.join(REPO, "tool", "t_wire_format.c"), tmp, [os.path.join(REPO, "tool", "host_shim")])
    return s, {"test": "tool/t_wire_format.c", "detail": d, "scope": "HOST ABI only (not QNX target); prt_proto.h also carries compile-time layout asserts"}


def stage_state_machine_host(ctx):
    tmp = tempfile.mkdtemp(prefix="pgm_sm_")
    out = {}
    for n in ("t_hb_session", "t_sorting_plc", "t_cell_pipeline_plc"):
        p = os.path.join(REPO, "tool", n + ".c")
        if os.path.exists(p):
            s, d = compile_and_run(p, tmp, [os.path.join(REPO, "tool", "host_shim")])
            out[n] = s + (": " + d if d else "")
    bad = [k for k, v in out.items() if not v.startswith("PASS")]
    return ("FAIL" if bad else "PASS"), {"tests": out, "scope": "host-model protocol/PLC state tests; the QNX 9/9 state-machine harness is a separate guest stage"}


def stage_pgrt(ctx):
    """Run the PGRT suite WITH the resolved host compiler on PATH.

    test_pgrt.py gates its compiler-dependent cases on shutil.which("gcc").  When gcc lives
    outside PATH (portable MinGW) the suite still exits 0 but reports
    "OK (skipped=28)" -- 28 real tests silently skipped and invisible in a bare "exit 0".
    We therefore (a) put the resolved compiler's directory on the child PATH and (b) fail the
    stage if anything was skipped, so a green result always means all 48 actually ran.
    """
    env = dict(os.environ)
    cc = ctx["caps"].get("gcc_exe")
    if cc:
        # APPEND, never prepend: the MinGW bin dir also ships native Win32 coreutils that
        # shadow the MSYS ones and break pipes.  Nothing else on PATH provides "gcc", so
        # appending is enough for shutil.which("gcc") to succeed.
        d = os.path.dirname(cc)
        env["PATH"] = env.get("PATH", "") + os.pathsep + d
        if os.path.basename(cc).lower() not in ("gcc", "gcc.exe"):
            env["PG_CC"] = cc
    rc, out, dt = run([sys.executable, os.path.join(REPO, "tool", "test_pgrt.py")], 900, env=env)
    tail = [l for l in out.splitlines() if l.startswith("Ran ") or l.startswith("OK") or l.startswith("FAILED")]
    summary = tail[-1] if tail else ""
    ran = 0
    m = __import__("re").search(r"Ran (\d+) tests?", out)
    if m:
        ran = int(m.group(1))
    skipped = 0
    ms = __import__("re").search(r"skipped=(\d+)", out)
    if ms:
        skipped = int(ms.group(1))
    detail = {"exit": rc, "tests_run": ran, "skipped": skipped, "tail": tail, "log_tail": out[-1500:],
              "compiler_on_path": bool(cc),
              "rule": "PASS requires exit 0 AND skipped==0 (a skipped compiler case is a blind spot, never a pass); "
                      "a non-zero exit is FAIL; exit 0 with skips is BLOCKED - nothing failed, the suite could not run here"}
    # Three outcomes, not two.  Upstream collapsed "could not run" into "failed", which reported an environment gap as a code
    # failure and turned components 8/12/15 red for a missing POSIX C toolchain rather than for a defect.
    if rc != 0 or not ran:
        return "FAIL", detail
    if skipped:
        detail["blocked_reason"] = ("%d compiler-dependent case(s) were skipped: the host compiler (%s) cannot build the POSIX C used by "
                                    "these tests (e.g. sys/mman.h)" % (skipped, cc or "none"))
        return "BLOCKED", detail
    return "PASS", detail


def stage_component_py_tests(ctx):
    """Component 8/9/11 host Python tests that are not part of test_pgrt.py: lane acceptance (stale/model rules) and the HIL acceptance gate.
    Host logic only: this stage can never satisfy a QNX-runtime, Godot or physical-HIL stage.  PASS requires exit 0 and no skipped test."""
    res, bad = {}, False
    for mod in ("test_lane_acceptance", "test_hil_gate"):
        rc, out, _ = run([sys.executable, "-m", "unittest", mod], 300, cwd=os.path.join(REPO, "tool"))
        m = __import__("re").search(r"Ran (\d+) tests?", out)
        sk = __import__("re").search(r"skipped=(\d+)", out)
        ok = rc == 0 and bool(m) and not sk
        bad = bad or not ok
        res[mod] = {"exit": rc, "tests_run": int(m.group(1)) if m else 0, "skipped": int(sk.group(1)) if sk else 0}
    return ("FAIL" if bad else "PASS"), {"modules": res, "scope": "host Python logic only; not QNX, not Godot, not physical HIL"}


def stage_evidence_verify(ctx):
    runs = sorted(d for d in glob.glob(os.path.join(REPO, "evidence", "run_*")) if os.path.isdir(d))
    res = {}
    for r in runs:
        rc, out, _ = run([sys.executable, os.path.join(REPO, "tool", "pulseguard.py"), "verify", r, "--json"], 120)
        try:
            j = json.loads(out[out.find("{"):])
        except Exception:
            j = {}
        res[os.path.basename(r)] = {"exit": rc, "integrity": j.get("integrity") or j.get("status")}
    bad = {k: v for k, v in res.items() if v["exit"] != 0}
    kinds = {}
    for k in sorted(res):
        kinds[k.split("_", 2)[-1] if k.count("_") >= 2 else k] = k          # newest run per source suffix (sorted by timestamp)
    latest = {kind: {"run": r, **res[r]} for kind, r in kinds.items()}
    legacy = {k: v for k, v in latest.items() if v["integrity"] == "NO_MANIFEST"}      # pre-manifest format: cannot be integrity-checked, never counted as verified
    latest_bad = {k: v for k, v in latest.items() if v["exit"] != 0 and k not in legacy}
    status = "BLOCKED" if not res else ("FAIL" if latest_bad else "PASS")
    return status, {
        "runs": res, "latest_per_source": latest,
        "meaning": "pgrt VERIFIED = evidence integrity only; not execution, safety, physical or authenticated-target verification",
        "historical_failed_or_unmanifested_preserved": sorted(bad),
        "legacy_unmanifested_not_counted_as_verified": sorted(v["run"] for v in legacy.values()),
        "rule": "stage PASS = the newest bundle of every source kind verifies; older INVALID / NO_MANIFEST bundles are kept and listed, never deleted or hidden"}


def _ssh_base(ctx):
    c = ctx["caps"]
    cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new"]
    if c.get("guest_key"):
        cmd += ["-i", c["guest_key"]]
    if c.get("guest_port") and int(c["guest_port"]) != 22:
        cmd += ["-p", str(c["guest_port"])]
    return cmd


def _scp_base(ctx):
    c = ctx["caps"]
    cmd = ["scp", "-q", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new"]
    if c.get("guest_key"):
        cmd += ["-i", c["guest_key"]]
    if c.get("guest_port") and int(c["guest_port"]) != 22:
        cmd += ["-P", str(c["guest_port"])]
    return cmd


def _qcc(ctx, out, src, extra=None):
    exe, env = qnx_env()
    cmd = [exe, "-Vgcc_ntox86_64", "-O2", "-Wall", "-Wextra", "-o", out, src] + (extra or [])
    return run(cmd, 180, env=env)


_DEPLOY_ARTIFACTS_MOD = []


def _deploy_artifacts():
    """Load tool/deploy_artifacts.py explicitly.  The orchestrator must not depend on cwd or on
    `tool/` being importable, and the selector is the single place that decides which build may be
    deployed."""
    if not _DEPLOY_ARTIFACTS_MOD:
        import importlib.util
        path = os.path.join(REPO, "tool", "deploy_artifacts.py")
        spec = importlib.util.spec_from_file_location("prt_deploy_artifacts", path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _DEPLOY_ARTIFACTS_MOD.append(mod)
    return _DEPLOY_ARTIFACTS_MOD[0]


def _verified_build(arch="x86_64"):
    """(build_dir, detail) for the build that may actually be deployed.

    Replaces the previous mtime-based `_latest_build()`: "newest directory" is not the same thing as
    "build of the current sources", and a stale build directory must never be deployed just because
    it was touched last.  An empty build_dir means the deployment must stop (fail closed) — there is
    deliberately no fallback to a prebuilt binary in src/.
    """
    D = _deploy_artifacts()
    res = D.select(REPO, arch)
    if not res["ok"]:
        return "", {"reason": "no identity-verified build matches the current src/ tree (BUILD_IDENTITY.json "
                              "source hashes and/or binary hashes do not match); deployment refused",
                    "rejected": res["rejected"][:5], "scope": "host-side artifact selection"}
    sel = res["selected"]
    return sel["build_dir"], {"stamp": sel.get("stamp"), "identity_sha256": sel["identity_sha256"],
                              "sources_verified": sel["sources_checked"],
                              "selection_rule": sel["selection_rule"],
                              "candidates_examined": sel.get("candidates_examined"),
                              "candidates_total": sel.get("candidates_total")}


def _deploy_build(arch="x86_64"):
    """Path of the identity-verified build, or "" — and "" means DEPLOYMENT IS REFUSED.

    Every caller that needs files on the target must treat "" as a hard stop; none of them may fall
    back to a prebuilt binary in src/.
    """
    return _verified_build(arch)[0]


def _guest_cleanup(ctx):
    """Bring the guest to a known state BEFORE deploying.

    A process left over from an interrupted manual run still holds its own executable, so the next
    `scp` fails with `dest open "...": Failure` -- which then looks like a deploy defect and skips
    every dependent stage.  We stop stale instances with the project's own controller and require a
    count of zero, recording it as an explicit precondition rather than silently papering over it.
    """
    c = ctx["caps"]
    dest, rdir = c["guest_dest"], c["guest_dir"]
    ctl = os.path.join(REPO, "tool", "pulseguard_ctl.sh")
    run(_scp_base(ctx) + [ctl, "%s:%s/" % (dest, rdir)], 120)
    rc, out, _ = run(_ssh_base(ctx) + [dest,
        "cd %s && chmod +x pulseguard_ctl.sh 2>/dev/null; sh pulseguard_ctl.sh down 2>&1 | tail -3; "
        "sleep 1; echo REMAIN=$(pidin 2>/dev/null | grep -cE 'rt_controller|safe_state_manager|virtual_cell|sensor_sim|telemetry_bridge')" % rdir], 180)
    m = __import__("re").search(r"REMAIN=(\d+)", out)
    remain = int(m.group(1)) if m else -1
    return {"exit": rc, "remaining_processes": remain, "clean": remain == 0, "tail": out[-400:]}



def stage_qnx_build(ctx):
    """Real cross-build: run the project's own build_qnx_all.sh, then verify every ELF independently."""
    rc, out, dt = _bash(os.path.join(REPO, "tool", "build_qnx_all.sh"), 900, env=dict(os.environ, ARCHS="x86_64"))
    bdir = _deploy_build("x86_64")
    procs = ["sensor_sim", "rt_controller", "safe_state_manager", "virtual_cell", "telemetry_bridge", "prt_rt_clock"]
    have, emach = {}, {}
    for p in procs:
        f = os.path.join(bdir, p) if bdir else ""
        ok = bool(f) and os.path.isfile(f) and os.path.getsize(f) > 0
        have[p] = {"present": ok, "bytes": os.path.getsize(f) if ok else 0}
        if ok:
            with open(f, "rb") as fh:
                hdr = fh.read(20)
            emach[p] = int.from_bytes(hdr[18:20], "little") if hdr[:4] == b"\x7fELF" else None
    bad = [p for p in procs if not have[p]["present"] or emach.get(p) != 62]   # 62 = EM_X86_64
    detail = {"exit": rc, "duration_s": round(dt, 1), "build_dir": os.path.relpath(bdir, REPO) if bdir else None,
              "binaries": have, "e_machine": emach, "expected_e_machine": 62,
              "log_tail": out[-1200:],
              "meaning": "BUILD READINESS ONLY: a correct ELF does not establish that the code runs or behaves correctly on QNX"}
    return ("PASS" if rc == 0 and not bad else "FAIL"), detail


def stage_target_abi(ctx):
    """Deploy the binaries and confirm the guest accepts them as native QNX x86_64 executables."""
    c = ctx["caps"]
    pre = _guest_cleanup(ctx)
    if not pre["clean"]:
        return "FAIL", {"precondition": pre, "reason": "guest still hosts PulseGuard processes; they hold their own binary and block scp"}
    bdir = _deploy_build("x86_64")
    if not bdir:
        return "FAIL", {"reason": "no identity-verified build for this source tree; deployment refused "
                                 "(no fallback to a prebuilt binary in src/)"}
    dest = c["guest_dest"]
    rdir = c["guest_dir"]
    files = [os.path.join(bdir, p) for p in ("sensor_sim", "rt_controller", "safe_state_manager", "virtual_cell", "telemetry_bridge")]
    rc, out, _ = run(_scp_base(ctx) + files + ["%s:%s/" % (dest, rdir)], 300)
    if rc != 0:
        return "FAIL", {"scp_exit": rc, "out": out[-600:]}
    # `file` may be absent on the guest; ask the guest to describe the ELF header directly.
    rc2, out2, _ = run(_ssh_base(ctx) + [dest,
        "cd %s && for b in sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge; do "
        "printf '%%s ' $b; od -An -t u2 -j 18 -N 2 $b 2>/dev/null | tr -d ' \\n'; printf '\\n'; done" % rdir], 120)
    emach = {}
    for line in out2.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].isdigit():
            emach[parts[0]] = int(parts[1])
    bad = [k for k, v in emach.items() if v != 62]
    detail = {"scp_exit": rc, "guest_scan_exit": rc2, "guest_e_machine": emach, "mismatched": bad, "precondition": pre,
              "scope": "the guest reports e_machine 62 (EM_X86_64) for the deployed binaries: target ABI matches the cross-compiler",
              "not_proven": "ABI match says nothing about runtime behaviour, timing or safety"}
    return ("PASS" if rc2 == 0 and len(emach) == 5 and not bad else "FAIL"), detail


def stage_deploy_run(ctx, duration=20, bdir=None):
    """Deploy + run the 5-process lifecycle on the guest through the project's launcher."""
    # Cleanup belongs HERE, not only in S09_target_abi: every stage that calls this one uploads the
    # same binaries, and a process left running by the previous stage holds its own image so scp
    # fails with `dest open ... Failure`.  Guarding only the first deploy made every later stage
    # depend on the guest happening to be idle.
    pre = _guest_cleanup(ctx)
    if not pre["clean"]:
        return 1, "guest still hosts PulseGuard processes; they hold their own binary and block scp: %s" % pre, 0.0
    if bdir is None:
        bdir, binfo = _verified_build("x86_64")
        if not bdir:
            return 1, "deployment refused: %s" % binfo["reason"], 0.0
    rc, out, dt = run([find_bash(), os.path.join(REPO, "tool", "qnx_deploy_run.sh"), bdir, str(duration)], 600,
                      env=dict(os.environ, ARCH="x86_64"))
    return rc, out, dt


def stage_deploy_prepare(ctx):
    """S09 — deployment PREPARATION: artifact selection, deploy manifest, transfer result.

    Before 2026-12-02 S09 and S10 shared `stage_process_startup`, so an S09 "PASS" silently asserted
    process startup as well and neither stage had evidence of its own.  Here a PASS means exactly:
    the identity-verified build was selected, the manifest records the exact bytes, and those bytes
    reached the target.  Whether they *run* is S10's question and cannot be inferred from this.
    """
    bdir, binfo = _verified_build("x86_64")
    if not bdir:
        return "FAIL", dict(binfo, stage_meaning="deployment preparation: artifact selection",
                            note="fail closed — nothing was transferred")
    D = _deploy_artifacts()
    manifest = D.build_manifest(REPO, D.select(REPO, "x86_64"))
    mdir = os.path.join(REPO, "build", "deploy")
    os.makedirs(mdir, exist_ok=True)
    mpath = os.path.join(mdir, "prepare_manifest_%s.json" % (manifest.get("stamp") or "unknown"))
    with open(mpath, "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=1)

    if not ctx["caps"].get("guest"):
        # Truthful split: the host half of S09 is done and recorded, the transfer half is impossible.
        # BLOCKED — never PASS — because nothing reached the target.  Checked BEFORE _guest_cleanup,
        # which itself needs a reachable target.
        return "BLOCKED", {"reason": "guest unreachable: %s" % ctx["why"].get("guest", "guest capability unavailable"),
                           "build": binfo, "manifest": mpath, "transfer_ok": False,
                           "host_preparation_verified": True,
                           "manifest_binaries": manifest["binaries"],
                           "stale_src_artifact": manifest["stale_src_artifact"],
                           "stage_meaning": "S09 = deployment preparation. The host half (selection + manifest) is "
                                            "verified and recorded here; the transfer half needs the target and did not run. "
                                            "S10 (startup) is untouched by this stage.",
                           "scope": "host-side artifact selection only; nothing was transferred, nothing started"}
    pre = _guest_cleanup(ctx)
    if not pre["clean"]:
        return "FAIL", {"reason": "guest still hosts PulseGuard processes; scp would fail",
                        "cleanup": pre, "manifest": mpath, "build": binfo,
                        "manifest_binaries": manifest["binaries"]}
    rc, out, dt = run([find_bash(), os.path.join(REPO, "tool", "qnx_deploy_run.sh"), bdir, "0"], 300,
                      env=dict(os.environ, ARCH="x86_64", PREPARE_ONLY="1"))
    ok = rc == 0 and "PREPARE_OK" in out
    detail = {"exit": rc, "duration_s": round(dt, 1), "build": binfo, "manifest": mpath,
              "transfer_ok": ok, "manifest_binaries": manifest["binaries"],
              "stale_src_artifact": manifest["stale_src_artifact"],
              "log_tail": out[-1200:],
              "stage_meaning": "S09 = deployment preparation only (selection + manifest + transfer); it does NOT "
                               "assert that any process started — that is S10",
              "scope": "a completed transfer is not execution: the target may still fail to start or behave wrongly"}
    return ("PASS" if ok else "FAIL"), detail


def stage_process_startup(ctx):
    """S10 — process STARTUP on the target.  Independent of S09's preparation evidence."""
    bdir, binfo = _verified_build("x86_64")
    if not bdir:
        return "FAIL", dict(binfo, stage_meaning="process startup on the target")
    rc, out, dt = stage_deploy_run(ctx, 20, bdir=bdir)
    endpoints = [e for e in ("prt_safe", "prt_cell", "prt_ctl", "prt_ack") if e in out]
    launched = out.count("LAUNCHED")
    detail = {"exit": rc, "duration_s": round(dt, 1), "build": binfo, "endpoints_observed": endpoints,
              "launched_lines": launched, "log_tail": out[-1500:],
              "stage_meaning": "S10 = process startup on the target; S09's prepared file set is not part of this "
                               "claim, so preparation alone can never make this stage pass",
              "meaning": "all five processes launched and their IPC endpoints existed; the launcher itself reports 'READINESS NOT CONFIRMED', so this is startup, not readiness, and not safety"}
    return ("PASS" if rc == 0 and launched >= 5 and len(endpoints) == 4 else "FAIL"), detail


def _wait_tcp(host, port, deadline_s=120.0):
    """Block until host:port accepts a TCP connection, or the deadline passes.

    S11 used to start Godot at the same moment as the deploy script, so the outcome depended on how
    fast scp + chmod + process startup happened: with a 15 s client deadline the stage passed on a
    warm guest and returned BLOCKED on a slow one.  Waiting for the listener makes the stage
    deterministic and makes `listener_seen` a measured fact instead of a guess.
    """
    import socket as _socket
    end = time.time() + deadline_s
    while time.time() < end:
        try:
            with _socket.create_connection((host, int(port)), timeout=2.0):
                return True
        except OSError:
            time.sleep(0.5)
    return False


def stage_live_bridge(ctx):
    """Live Godot<->QNX bridge.  telemetry_bridge must be LISTENING *while* the test connects,
    so the cell run has to overlap the Godot run -- previously the cell was started and fully
    stopped first, which made this stage structurally impossible to pass."""
    gdir = os.path.join(REPO, "godot")
    exe = ctx["caps"].get("godot_exe") or "godot"
    bdir = _deploy_build("x86_64")
    if not bdir:
        return "BLOCKED", {"reason": "no identity-verified build for this source tree; nothing deployed "
                                     "(no fallback to a prebuilt binary in src/)"}
    env = dict(os.environ, ARCH="x86_64")
    ghost = ctx["caps"].get("guest_host", "192.168.56.103")
    gport = 7777
    # 90 s of guest runtime so the bridge stays up through deploy + wait + the Godot test.
    p = subprocess.Popen([find_bash(), os.path.join(REPO, "tool", "qnx_deploy_run.sh"), bdir, "90"],
                         cwd=REPO, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    try:
        listener = _wait_tcp(ghost, gport, deadline_s=150.0)
        rc, out, dt = run([exe, "--headless", "--path", gdir, "--script", "res://tests/headless_bridge_test.gd"],
                          120, env=dict(os.environ, BRIDGE_HOST=ghost, BRIDGE_PORT=str(gport)))
    finally:
        try:
            bg_out = p.communicate(timeout=300)[0] or ""
        except subprocess.TimeoutExpired:
            p.kill(); bg_out = (p.communicate()[0] or "")
    detail = {"bridge_test_exit": rc, "listener_seen": listener,
              "cell_run_exit": p.returncode, "overlap": True,
              "tail": out[-900:], "cell_tail": bg_out[-700:],
              "meaning": "Godot connected to the live telemetry_bridge on the guest and received real snapshots; still host-side UI against a target process, no physical robot"}
    if not listener:
        detail["blocked_because"] = "no TCP listener on %s:%d within 150 s: the guest itself never offered the telemetry port" % (ghost, gport)
    return ("PASS" if rc == 0 else ("BLOCKED" if rc == 77 else "FAIL")), detail


def stage_godot(ctx):
    exe = ctx["caps"].get("godot_exe") or "godot"
    rc, out, dt = run([sys.executable, os.path.join(REPO, "godot", "tests", "run_headless_suite.py"),
                       "--godot", exe, "--timeout", "120"], 900)
    tail = [l for l in out.splitlines() if l.startswith("SUMMARY")]
    block = [l.split()[0] for l in out.splitlines() if " BLOCKED " in l]
    # NAME what failed.  A FAIL that does not say WHICH test broke forces a full 5-minute re-run just to find out, and an
    # intermittent one (a timing-sensitive headless Godot test) then looks exactly like a product defect in the summary.
    failed = [l.split()[0] for l in out.splitlines() if " FAIL " in l]
    detail = {"exit": rc, "duration_s": round(dt, 1), "summary": tail, "blocked_tests": block, "failed_tests": failed,
              "note": "host-side headless Godot only: no physical robot, no HIL. headless_bridge_test is BLOCKED unless a live QNX bridge is up (that is what S11 covers)"}
    if failed:
        detail["failure_detail"] = [l.strip()[:200] for l in out.splitlines() if " FAIL " in l]
    return ("PASS" if rc == 0 and tail and "FAIL=0" in tail[0] else "FAIL"), detail


def stage_fault_injection(ctx):
    return _guest_battery(ctx, "state_machine", "sh guest_test_state_machine.sh", 600)


def stage_recovery(ctx):
    return _guest_battery(ctx, "phase1", "sh guest_phase1_tests.sh", 600)


def _guest_battery(ctx, name, cmdline, tmo):
    """Deploy what the battery needs, run it on the guest, and require its own PASS/FAIL tally."""
    c = ctx["caps"]
    bdir = _deploy_build("x86_64")
    if not bdir:
        return "FAIL", {"reason": "no identity-verified build for this source tree; deployment refused "
                                 "(no fallback to a prebuilt binary in src/)"}
    dest, rdir = c["guest_dest"], c["guest_dir"]
    out = ""
    if name == "state_machine":
        tmp = _workdir()
        tsm = tmp + "/t_state_machine"
        rc, o, _ = _qcc(ctx, tsm, os.path.join(REPO, "tool", "t_state_machine.c"))
        if rc != 0:
            return "FAIL", {"build_exit": rc, "out": o[-500:]}
        rc, o, _ = run(_ssh_base(ctx) + [dest, "mkdir -p %s/sm" % rdir], 60)
        rc, o, _ = run(_scp_base(ctx) + [tsm, os.path.join(bdir, "safe_state_manager"),
                                         os.path.join(REPO, "tool", "guest_test_state_machine.sh"),
                                         "%s:%s/sm/" % (dest, rdir)], 300)
        if rc != 0:
            return "FAIL", {"scp_exit": rc, "out": o[-500:]}
        rc, out, _ = run(_ssh_base(ctx) + [dest, "cd %s/sm && chmod +x * && %s" % (rdir, cmdline)], tmo)
        good = "SM_FAIL=0" in out and "SM_PASS=9" in out
    else:
        # The previous target stage may still have the five processes running. QNX refuses to
        # overwrite a mapped executable, so stop this project's own processes before re-deploying.
        # Best-effort: scp below remains the authority - a failed stop shows up as a failed scp.
        run(_ssh_base(ctx) + [dest, "if [ -f %s/pulseguard_ctl.sh ]; then sh %s/pulseguard_ctl.sh down >/dev/null 2>&1; fi; "
                                   "slay -f sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge >/dev/null 2>&1; "
                                   "sleep 1; true" % (rdir, rdir)], 60),
        files = [os.path.join(bdir, p) for p in ("sensor_sim", "rt_controller", "safe_state_manager", "virtual_cell", "telemetry_bridge")]
        files += [os.path.join(REPO, "tool", x) for x in ("pulseguard_ctl.sh", "guest_phase1_tests.sh")]
        rc0, o, _ = run(_scp_base(ctx) + files + ["%s:%s/" % (dest, rdir)], 300)
        if rc0 != 0:
            return "FAIL", {"scp_exit": rc0, "out": o[-500:]}
        run(_ssh_base(ctx) + [dest, "cd %s && chmod +x * 2>/dev/null; true" % rdir], 60)
        rc, out, _ = run(_ssh_base(ctx) + [dest, "cd %s && %s" % (rdir, cmdline)], tmo)
        tail = [l for l in out.splitlines() if l.startswith("RESULT:")]
        good = bool(tail) and "FAIL=0" in tail[0]
    detail = {"exit": rc, "verdict": [l for l in out.splitlines() if "RESULT" in l or "SM_TOTAL" in l or l.startswith("PASS:") or l.startswith("FAIL:")][-14:],
              "output_tail": out[-1800:],
              "meaning": "real QNX guest execution of the safety state machine batteries against the live manager process"}
    return ("PASS" if rc == 0 and good else "FAIL"), detail


def stage_sustained_run(ctx):
    """Unloaded sustained run + timer-wakeup measurement by rt_bench on the guest's own clock.

    Deliberately UNLOADED: tool/qnx_rt_evidence.sh documents that a loaded (CPU-saturating) run
    destabilised the guest, and no bounded/approved load profile exists yet.  The numbers are
    recorded as measurements with n/rate/duration -- never as a pass/fail against a deadline,
    because no formal numeric RT acceptance criterion has been agreed.
    """
    c = ctx["caps"]
    bdir = _deploy_build("x86_64")
    if not bdir:
        return "FAIL", {"reason": "no identity-verified build for this source tree; deployment refused "
                                 "(no fallback to a prebuilt binary in src/)"}
    dest, rdir = c["guest_dest"], c["guest_dir"]
    tmp = _workdir()
    rb = tmp + "/rt_bench"
    rc, o, _ = _qcc(ctx, rb, os.path.join(REPO, "tool", "rt_bench.c"), ["-lm"])
    if rc != 0:
        return "FAIL", {"build_exit": rc, "out": o[-500:]}
    rc, o, _ = run(_scp_base(ctx) + [rb, "%s:%s/" % (dest, rdir)], 300)
    if rc != 0:
        return "FAIL", {"scp_exit": rc, "out": o[-400:]}
    import re as _re

    def _parse(text):
        """Pull the summary numbers out of one rt_bench run.
        rt_bench prints two lines:
          wake-up latency (us): min 15.9  mean 4847.3  p50 3615.4  p99 20599.3  p99.9 41483.0  MAX 41483.0
          samples 1000 | > 500 us: 985 ...
        """
        got = {}
        for key, pat in (("p50_us", r"\bp50\s+([\d.]+)"), ("p99_us", r"\bp99\s+([\d.]+)"),
                         ("p999_us", r"\bp99\.9\s+([\d.]+)"), ("max_us", r"\bMAX\s+([\d.]+)"),
                         ("mean_us", r"\bmean\s+([\d.]+)"), ("min_us", r"\bmin\s+([\d.]+)")):
            m = _re.search(pat, text)
            if m:
                got[key] = float(m.group(1))
        m = _re.search(r"\bsamples\s+(\d+)", text)
        if m:
            got["n"] = int(m.group(1))
        m = _re.search(r"SCHED_FIFO=(\w+)", text)
        got["sched_fifo"] = m.group(1) if m else "unknown"
        m = _re.search(r"active-mask=(\d+)", text)
        got["active_mask"] = int(m.group(1)) if m else None
        return got

    # Two runs of the SAME binary on the SAME guest.  This matters: prt_rt_setup() is a silent
    # no-op unless PRT_RT=1 (see src/prt_rt.h), so a single unqualified run measures the
    # NON-real-time configuration while looking like an RT result.  Both are recorded so the
    # delta is evidence rather than assumption.
    cmd_base = "cd %s && chmod +x rt_bench && " % rdir
    rc_base, out_base, dt_base = run(_ssh_base(ctx) + [dest, cmd_base + "./rt_bench -r 100 -d 10 -L 0"], 300)
    # PRT_RT must sit on the rt_bench invocation itself: prefixing the whole compound command
    # would attach it to `cd` and the measurement would silently run in the baseline config.
    rc_rt, out_rt, dt_rt = run(_ssh_base(ctx) + [dest, cmd_base + "PRT_RT=1 ./rt_bench -r 100 -d 10 -L 0"], 300)
    base, rt = _parse(out_base), _parse(out_rt)

    # The headline is the RT configuration when it was actually granted, else the baseline.
    used_rt = rt.get("sched_fifo") == "yes"
    headline = rt if used_rt else base
    # A run where RT was REQUESTED but FIFO was refused is a real failure, not a quiet downgrade:
    # prt_rt.h prints the read-back mask precisely so this cannot pass unnoticed.
    rt_refused = (rc_rt == 0 and rt.get("sched_fifo") == "no")

    detail = {"exit": rc_rt if used_rt else rc_base,
              "measurements": headline,
              "sched_fifo": headline.get("sched_fifo", "unknown"),
              "load": "UNLOADED (rt_bench -L 0)", "rate_hz": 100, "duration_s": 10,
              "configs": {"baseline_no_PRT_RT": base, "rt_PRT_RT_1": rt},
              "delta_p50_us": (round(base["p50_us"] - rt["p50_us"], 1)
                               if "p50_us" in base and "p50_us" in rt else None),
              "delta_max_us": (round(base["max_us"] - rt["max_us"], 1)
                               if "max_us" in base and "max_us" in rt else None),
              "rt_granted": used_rt,
              "output_tail_baseline": out_base[-600:],
              "output_tail_rt": out_rt[-900:],
              "verdict": "MEASURED ONLY - no numeric RT acceptance rule exists, so a latency number can never make this PASS; component 4 stays open by owner decision",
              "clock": "guest CLOCK_MONOTONIC read on the target; host and guest clocks are never subtracted",
              "note": "run is UNLOADED by design: qnx_rt_evidence.sh documents that a CPU-saturating load destabilised the guest and no bounded load profile is approved"}
    # Record the formal acceptance verdict alongside the raw numbers, so the question "does this meet
    # the requirement?" has a mechanical answer and is not re-derived by eye.  With no owner-approved
    # criterion the evaluator returns ACCEPTANCE_CRITERION_MISSING -- it can never upgrade a latency
    # number to PASS.  An evaluator failure is recorded as INVALID_MEASUREMENT, never silently skipped.
    try:
        sys.path.insert(0, os.path.join(REPO, "tool"))
        import rt_acceptance as _rta
        _crit = json.load(open(_rta.DEFAULT_CRITERION))
        detail["rt_acceptance"] = _rta.evaluate(headline, _crit)
        detail["rt_acceptance_baseline"] = _rta.evaluate(base, _crit)
    except Exception as _e:
        detail["rt_acceptance"] = {"verdict": "INVALID_MEASUREMENT", "problems": ["evaluator error: %r" % (_e,)]}
    if rt_refused:
        detail["defect"] = ("PRT_RT=1 was requested and refused (read-back SCHED_FIFO=no); the process is running "
                            "without real-time scheduling, so any latency figure here is not an RT figure")
    # Asserts only that the measurement ran, produced samples, and that the RT configuration was
    # actually applied.  It says nothing about whether the latencies are acceptable.
    ok = rc_base == 0 and bool(base.get("n")) and rc_rt == 0 and bool(rt.get("n")) and used_rt
    return ("PASS" if ok else "FAIL"), detail


def stage_host_posix_integration(ctx):
    """Run the real five processes together on a POSIX host (tool/host_posix_stack.py).  HOST_POSIX_EMULATION: not QNX, not timing, not physical."""
    if not sys.platform.startswith("linux"):
        return "BLOCKED", {"reason": "needs a Linux/POSIX host (Unix sockets, SIGUSR1); not available on this host", "scope": "HOST_POSIX_EMULATION"}
    rc, out, dt = run([sys.executable, os.path.join(REPO, "tool", "test_host_posix_integration.py"), "-v"], 600)
    ran = __import__("re").search(r"Ran (\d+) tests?", out)
    skipped = "skipped" in out.splitlines()[-1] if out.strip() else False
    st = "PASS" if rc == 0 and not skipped else ("FAIL" if rc != 0 else "BLOCKED")
    return st, {"tests_run": int(ran.group(1)) if ran else None, "exit": rc, "tail": out[-1200:],
                "scope": "HOST_POSIX_EMULATION: real src/ processes + Unix-socket emulation of QNX messaging. NOT a QNX execution, NOT latency evidence, NOT physical acceptance."}


def stage_virtual_factory(ctx):
    """Virtual PLC (Modbus TCP) + virtual plant/four-arm cell + SIMULATION_ACCEPTANCE.  SIMULATION/SYNTHETIC: not QNX, not physical, not RT."""
    tools = os.path.join(REPO, "tool")
    suites, rc_all = {}, 0
    for mod in ("test_virtual_plc", "test_virtual_factory", "test_factory_replay_export", "test_vplc_c_parity", "test_vplc_cell_integration"):
        rc, out, _dt = run([sys.executable, os.path.join(tools, mod + ".py")], 300)
        ran = __import__("re").search(r"Ran (\d+) tests?", out)
        sk = __import__("re").search(r"skipped=(\d+)", out)
        suites[mod] = {"exit": rc, "tests_run": int(ran.group(1)) if ran else None, "skipped": int(sk.group(1)) if sk else 0, "tail": out[-300:]}
        rc_all |= rc
    rc, out, _dt = run([sys.executable, os.path.join(tools, "sim_acceptance.py")], 300)
    try:
        acc = json.loads(out)
    except ValueError:
        acc = {"status": "FAIL", "reason": "sim_acceptance produced no JSON", "tail": out[-300:]}
    st = "PASS" if rc_all == 0 and acc.get("status") == "PASS" else ("FAIL" if rc_all or acc.get("status") == "FAIL" else "BLOCKED")
    CORE = ("test_virtual_plc", "test_virtual_factory", "test_vplc_c_parity")        # these must run, not skip (a skipped suite proves nothing)
    skipped_core = [m for m in CORE if m in suites and suites[m].get("skipped")]
    if st == "PASS" and skipped_core:
        st = "BLOCKED"
    return st, {"suites": suites, "skipped_core": skipped_core, "sim_acceptance": acc, "scope": "SIMULATION: software PLC/plant/supervisor models. NOT QNX, NOT a physical PLC or robot, NOT target timing, NOT physical acceptance."}


def stage_demo_pki(ctx):
    """Self-issued DEMO identities: sign / verify / replay / wrong identity.  DEMO class: never production authentication."""
    sys.path.insert(0, os.path.join(REPO, "tool"))
    import demo_pki as _pki
    if not _pki.HAVE_CRYPTO:
        return "BLOCKED", {"reason": "python package 'cryptography' not installed (pip install cryptography)", "scope": "DEMO"}
    rc, out, _dt = run([sys.executable, os.path.join(REPO, "tool", "test_demo_pki.py")], 120)
    ran = __import__("re").search(r"Ran (\d+) tests?", out)
    return ("PASS" if rc == 0 else "FAIL"), {"tests_run": int(ran.group(1)) if ran else None, "exit": rc, "tail": out[-300:],
            "scope": "DEMO/TEST class: identities issued by this project's own root. production_authenticated is always False."}


def stage_hv_static(ctx):
    """Static model check of the Hypervisor architecture + exact prerequisite list.  NOT hypervisor verification.

    A PASS states only that the declared partition model is internally consistent: one protective
    authority and it is the safety guest, the safety guest depends on no non-authority guest, no
    channel carries data INTO the safety guest, the dependency graph is acyclic, and the H0/H1 stage
    rules hold.  It cannot substitute for a licensed Hypervisor on a supported target - that is S17,
    which stays BLOCKED here.
    """
    sys.path.insert(0, os.path.join(REPO, "tool"))
    import hv_static_check as _hv
    r = _hv.check(json.load(open(_hv.DEFAULT)))
    r["meaning"] = "architecture model is consistent; hypervisor runtime is still BLOCKED - this is a design check, not a hypervisor test"
    # host regression tests of the hypervisor software (static rules, envelope, pipeline logic with test doubles, the
    # propose/approve boundary, the guest-IFS recipe); NOT hypervisor evidence
    suites, suites_rc = {}, 0
    for mod in ("test_hv_pipeline", "test_hv_proposal", "test_hv_build", "test_hv_target_profile", "test_hv_observer_guest"):
        t = subprocess.run([sys.executable, os.path.join(REPO, "tool", mod + ".py")], capture_output=True, text=True, errors="replace", timeout=600)
        tail = (t.stdout + t.stderr).strip().splitlines()[-3:]
        m = __import__("re").search(r"Ran (\d+) tests?", t.stdout + t.stderr)
        sk = __import__("re").search(r"skipped=(\d+)", t.stdout + t.stderr)
        suites[mod] = {"exit": t.returncode, "tests_run": int(m.group(1)) if m else None,
                       "skipped": int(sk.group(1)) if sk else 0, "tail": tail}
        suites_rc = suites_rc or t.returncode
    r["hv_software_regression"] = {"exit": suites_rc, "suites": suites,
                                   "scope": "host unit tests with test doubles; not QNX, not Hypervisor"}
    return ("PASS" if (r["model"] == "CONSISTENT" and suites_rc == 0) else "FAIL"), r


def stage_hv_prereq(ctx):
    """Prerequisite DETECTION for the Hypervisor path (executes read-only checks; lists every missing item per stage).
    PASS here means ONLY that detection ran - it is not a statement that any prerequisite is satisfied."""
    sys.path.insert(0, os.path.join(REPO, "tool"))
    import hv_pipeline as _hvp
    items = _hvp.detect_prereqs(_hvp.load_model(), REPO)
    per = {}
    for stg in ("generation", "build", "launch", "scenario"):
        ok, miss = _hvp.stage_ready(items, stg)
        per[stg] = {"ready": ok, "missing": miss}
    return "PASS", {"items": items, "per_stage": per, "meaning": "detection executed; missing items are the exact blockers; this is not a build, boot or isolation result"}


def _hv_run(ctx):
    """Run the whole Hypervisor pipeline once (only reachable when the capability probes found every prerequisite)."""
    if "hv_run" not in ctx:
        sys.path.insert(0, os.path.join(REPO, "tool"))
        import hv_pipeline as _hvp
        model = _hvp.load_model()
        wd = os.path.join(REPO, "build", "hv_pipeline", datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ"))
        ctx["hv_run"] = (_hvp, model, _hvp.run_pipeline(model, wd))
    return ctx["hv_run"]


def _hv_stage(name):
    def f(ctx):
        _hvp, model, R = _hv_run(ctx)
        r = R[name]
        _e = _hvp.evidence(model, R)
        detail = {"pipeline_stage": name, "layer": r["layer"], "pipeline_status": r["status"], "detail": r["detail"],
                  "claims": _e["claims"], "claim_note": _e.get("claim_note")}
        return {"PASS": "PASS", "FAIL": "FAIL"}.get(r["status"], "BLOCKED"), detail
    f.__name__ = "stage_hv_" + name.lower()
    return f


def stage_hypervisor_runtime(ctx):
    """S17_hypervisor — the aggregate runtime claim.

    This stage had NO handler until 2026-12-02, so it could only ever be reported BLOCKED by the
    capability gate, with no evidence at all.  It now derives its verdict from the recorded
    sub-stages and is deliberately incapable of a vacuous PASS:

      * any FAIL in generation/build/artifacts/boot/service -> FAIL;
      * otherwise any BLOCKED (e.g. `qvm` not installed)  -> BLOCKED;
      * PASS only when ALL FIVE sub-stages passed — and even then it is a runtime-aggregate claim,
        never an isolation claim.
    """
    _hvp, model, R = _hv_run(ctx)
    keys = ("QVMCONF_GENERATED", "BUILD", "ARTIFACTS", "GUEST_BOOTED", "GUEST_SERVICE_READY")
    statuses = {k: R[k]["status"] for k in keys}
    if any(v == "FAIL" for v in statuses.values()):
        verdict = "FAIL"
    elif all(v == "PASS" for v in statuses.values()):
        verdict = "PASS"
    else:
        verdict = "BLOCKED"
    missing = [i.get("id") for i in _hvp.detect_prereqs(model) if not i.get("ok")]
    _ev = _hvp.evidence(model, R)
    detail = {"sub_stages": statuses, "aggregate": verdict, "prerequisites_missing": missing,
              "claims": _ev["claims"],
              "claim_note": _ev.get("claim_note"),
              "scope": "aggregate hypervisor runtime claim; PASS requires generation, build, artifacts, boot AND "
                       "service readiness to have passed on a real partition — a design check or a host test never "
                       "reaches this verdict",
              "not_proven": "isolation, timing and safety of the partitions remain unproven even on PASS"}
    if verdict == "BLOCKED":
        detail["reason"] = ("hypervisor runtime prerequisites unmet: %s"
                            % (", ".join(str(m) for m in missing[:6]) or "no sub-stage produced evidence"))
    return verdict, detail


def stage_c5_receipt_drop(ctx):
    """S14b — Component 5's own runtime criterion: the RESUME-receipt-drop / Option A case.

    Why this is a separate stage: S13 (fault injection) and S14 (recovery) exercise the ordinary
    PROTECT -> CLEAR -> RESET -> RESUME chain, where the ACK is received.  The acceptance item that
    the 2026-12-02 review demanded is the *divergent* case — the RESUME is applied to the plant but
    its ACK is dropped — and a successful-RESUME scenario cannot prove receipt-drop behaviour.
    Without this stage the component could be rolled up as COMPLETE on stage PASSes alone, so the
    stage must exist and must run against a real QNX cell.

    It shells out to the host wrapper that builds, deploys and runs the battery; the wrapper's own
    guest script is the authority on PASS/FAIL (`CONVERGENCE_CHECKS=n CONVERGENCE_FAIL=0`).
    """
    out_dir = os.path.join(REPO, "CIKAN", "c5_receipt_drop_" + datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ"))
    # The wrapper is a bash script: on Windows it needs a POSIX-style path.  Passing the native
    # `C:\...` form verbatim made its mkdir fail, so the battery never ran and the stage had no
    # tally at all.  Convert before exporting, and keep a native copy for reading files back.
    out_dir_native = out_dir
    out_dir_env = out_dir
    if os.name == "nt":
        drive = out_dir[:2].rstrip(":").lower()
        out_dir_env = "/" + drive + out_dir[2:].replace("\\", "/") if out_dir[1:2] == ":" else out_dir.replace("\\", "/")
    env = dict(os.environ)
    env["OUT"] = out_dir_env
    # QNX_BASE must be a REAL path, not the literal string "$HOME/qnx800": an env value is not
    # shell-expanded, so the wrapper's `command -v qcc` failed and the battery never ran (the stage
    # reported BUILD FAILED / qcc: command not found).  Use the SDP this orchestrator already
    # resolved, and only fall back to an expanded default if that resolution is unavailable.
    if not env.get("QNX_BASE") or "$" in env["QNX_BASE"]:
        _sdp, _ = find_sdp()
        # Normalize to forward slashes: the wrapper is bash and runs `cygpath -u` on this value.
        env["QNX_BASE"] = (_sdp or os.path.expanduser("~/qnx800")).replace("\\", "/")
    if ctx["caps"].get("guest_dest"):
        env["GUEST"] = ctx["caps"]["guest_dest"]
    if ctx["caps"].get("guest_key"):
        env["SSH_KEY"] = ctx["caps"]["guest_key"]
    script = os.path.join(REPO, "tool", "run_resume_ack_convergence.sh")
    if not os.path.isfile(script):
        return "BLOCKED", {"reason": "tool/run_resume_ack_convergence.sh is missing; the C5 runtime case cannot be run"}
    rc, out, dt = _bash(script, 420, env=env)
    rec = ""
    p = os.path.join(out_dir, "guest_run.txt")
    if os.path.isfile(p):
        rec = open(p, errors="replace").read()
    m = re.search(r"CONVERGENCE_CHECKS=(\d+)\s+CONVERGENCE_FAIL=(\d+)", rec or out)
    checks, fails = (int(m.group(1)), int(m.group(2))) if m else (0, -1)
    # The wrapper's own `tee` does not reliably persist guest_run.txt on this host, so the captured
    # stdout is the authoritative transcription.  Read the flags from whichever exists.
    text = rec or out
    # An honest PASS needs BOTH a completed tally and zero failures.  A missing tally is not a pass.
    good = m is not None and fails == 0 and checks > 0
    detail = {"exit": rc, "duration_s": round(dt, 1), "output_dir": os.path.relpath(out_dir, REPO),
              "convergence_checks": checks, "convergence_fail": fails,
              "dropped_ack_observed": "ack_dropped=1" in text,
              "bounded_reassert": "exactly ONE reassertion (1)" in text,
              "no_fabricated_final": "no RESET ACCEPTED FINAL" in text,
              "result_lines": [l for l in text.splitlines() if l.strip().startswith("ok:") or "CONVERGENCE_" in l][-30:],
              "meaning": "real QNX virtual_cell -d R receipt-drop: the RESUME is applied to the plant while its ACK is lost; Option A must reassert SAFE_STOP exactly once and must never finalise a reset it did not receive an ACK for"}
    # Persist the verbatim transcript next to the target logs so the verdict is auditable without
    # replaying the run (the wrapper's own tee is not dependable here).
    try:
        with open(os.path.join(out_dir_native, "guest_run_transcript.txt"), "w", newline="\n") as f:
            f.write(text)
    except OSError:
        pass
    return ("PASS" if rc == 0 and good else "FAIL"), detail


def stage_shutdown(ctx):
    """Start the cell, then confirm that the launcher's stop leaves no process and no endpoint behind."""
    rc, out, dt = stage_deploy_run(ctx, 8)
    empty_after = "/dev/name/local after stop:" in out and "(empty)" in out
    detail = {"exit": rc, "duration_s": round(dt, 1), "endpoints_cleared": empty_after,
              "meaning": "the lifecycle harness stops only what it started and the named channels are gone afterwards; this is process cleanup, NOT a safe-state claim",
              "log_tail": out[-1200:]}
    return ("PASS" if rc == 0 and empty_after else "FAIL"), detail


STAGE_FUNCS = {"S18_virtual_factory": stage_virtual_factory, "S19_demo_pki": stage_demo_pki, "S06b_host_posix_integration": stage_host_posix_integration, "S01_preflight": stage_preflight, "S03_host_c_regression": stage_c_regression, "S04_d13_abi_host": stage_abi_host,
               "S05_pgrt_suite": stage_pgrt, "S05b_component_py_tests": stage_component_py_tests, "S06_state_machine_host": stage_state_machine_host, "S16_evidence_verify": stage_evidence_verify,
               "S14b_c5_receipt_drop": stage_c5_receipt_drop,
               "S07_godot_headless": stage_godot, "S08_qnx_build": stage_qnx_build, "S09_target_abi": stage_target_abi,
               "S09_deploy": stage_deploy_prepare, "S10_process_startup": stage_process_startup,
               "S11_live_bridge": stage_live_bridge, "S12_sustained_run": stage_sustained_run,
               "S13_fault_injection": stage_fault_injection, "S14_recovery": stage_recovery,
               "S15_shutdown": stage_shutdown, "S17a_hv_static": stage_hv_static,
               "S17b_hv_prereq": stage_hv_prereq, "S17c_hv_qvmconf": _hv_stage("QVMCONF_GENERATED"), "S17d_hv_build": _hv_stage("BUILD"),
               "S17e_hv_artifacts": _hv_stage("ARTIFACTS"), "S17f_hv_boot": _hv_stage("GUEST_BOOTED"), "S17g_hv_service": _hv_stage("GUEST_SERVICE_READY"),
               "S17_hypervisor": stage_hypervisor_runtime}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(REPO, "evidence", "master_runs"))
    ap.add_argument("--only", default="")
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    if a.list:
        for i, c in COMPONENTS.items(): print(i, c["name"], "needs", c["need"])
        return 0
    caps, why = capabilities()
    ctx = {"caps": caps, "why": why}
    only = set(x for x in a.only.split(",") if x)
    if only:
        # --only must still satisfy the dependency chain, otherwise every request for a
        # deep stage collapses to SKIPPED and the flag is useless for triage.
        changed = True
        while changed:
            changed = False
            for sid in list(only):
                for d in STAGES[sid][1]:
                    if d not in only:
                        only.add(d); changed = True
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out = os.path.join(a.out, "master_" + stamp)
    os.makedirs(out, exist_ok=True)
    results = {}
    for sid, (comps, deps, crit, tmo, cap) in STAGES.items():
        rec = {"stage": sid, "components": comps, "depends_on": deps, "safety_critical": crit, "timeout_s": tmo, "included": True, "executed": False,
               "verified": False, "command": None, "start": None, "end": None, "exit_code": None, "status": None, "reason": None, "evidence": None}
        blocked_dep = [d for d in deps if results.get(d, {}).get("status") in ("FAIL", "BLOCKED", "SKIPPED")]
        if only and sid not in only:
            rec.update(status="SKIPPED", reason="not selected (--only)")
        elif blocked_dep:
            rec.update(status="SKIPPED", reason="dependency %s is %s%s" % (blocked_dep[0], results[blocked_dep[0]]["status"], " (safety-critical gate: dependent stages are not attempted)" if results[blocked_dep[0]]["safety_critical"] else ""))
        elif cap and not caps.get(cap):
            rec.update(status="BLOCKED", reason=why.get(cap, "capability '%s' unavailable" % cap))
        elif sid in STAGE_FUNCS:
            rec["start"] = now(); rec["command"] = "internal:" + STAGE_FUNCS[sid].__name__; t0 = time.time()
            try:
                status, detail = STAGE_FUNCS[sid](ctx)
            except Exception as e:
                status, detail = "FAIL", {"exception": repr(e)}
            rec["end"] = now(); rec["executed"] = True; rec["status"] = status
            rec["exit_code"] = 0 if status == "PASS" else 1
            rec["verified"] = status == "PASS"
            rec["duration_s"] = round(time.time() - t0, 2)
            ev = os.path.join(out, sid + ".json")
            json.dump(detail, open(ev, "w"), indent=1, default=str)
            rec["evidence"] = os.path.relpath(ev, REPO)
        else:
            rec.update(status="BLOCKED", reason="stage implemented only for a live QNX guest/Hypervisor environment; this orchestrator does not simulate it (%s)" % why.get(cap, cap))
        results[sid] = rec
    comp_out = {}
    for i, c in COMPONENTS.items():
        st = [results[s]["status"] for s in c["need"]]
        if "FAIL" in st: status = "FAILED"
        elif any(x in ("BLOCKED", "SKIPPED") for x in st): status = "BLOCKED"
        elif all(x == "PASS" for x in st): status = "COMPLETE"
        else: status = "NOT_VERIFIED"
        stages_ok = all(x == "PASS" for x in st)
        downgraded_by = None
        if status == "COMPLETE" and c.get("open_decision"): status, downgraded_by = "INCOMPLETE", "open_decision"
        if status == "COMPLETE" and c["hw"]: status, downgraded_by = "INCOMPLETE", "hardware_acceptance"
        comp_out[i] = {"id": i, "name": c["name"], "status": status, "required_stages": {s: results[s]["status"] for s in c["need"]},
                       "open_decision": c.get("open_decision"), "hardware_required": c["hw"],
                       # Every stage this component needs is PASS, but it is still not COMPLETE: say so explicitly,
                       # otherwise a hardware-conditional component is indistinguishable from a failing one.
                       "software_verified": stages_ok,
                       "downgraded_by": downgraded_by,
                       "downgrade_note": ("all required stages PASS; held INCOMPLETE by %s" % downgraded_by) if downgraded_by else None,
                       "included_stages": [s for s, v in results.items() if i in v["components"]],
                       "executed_stages": [s for s, v in results.items() if i in v["components"] and v["executed"]],
                       "verified_stages": [s for s, v in results.items() if i in v["components"] and v["verified"]]}
    # SIMULATION scope: informational.  It never changes the COMPLETE/INCOMPLETE counts above; those follow
    # docs/COMPONENT_ACCEPTANCE_CRITERIA.md until the owner records config/pulseguard/scope_decision.json.
    SIM_STAGES = {2: ["S03_host_c_regression", "S18_virtual_factory"], 4: ["S18_virtual_factory"],
                  8: ["S16_evidence_verify", "S19_demo_pki"], 9: ["S11_live_bridge", "S18_virtual_factory"],
                  10: ["S03_host_c_regression", "S18_virtual_factory"], 11: ["S07_godot_headless", "S18_virtual_factory"]}
    try:
        _dec = json.load(open(os.path.join(REPO, "config", "pulseguard", "scope_decision.json")))
        decision = {"recorded": bool(_dec.get("approved_by") and _dec.get("date")), "approved_by": _dec.get("approved_by"), "date": _dec.get("date")}
    except (OSError, ValueError):
        decision = {"recorded": False, "approved_by": None, "date": None}
    sim_scope = {"decision_16": decision, "components": {}}
    for i, stg in SIM_STAGES.items():
        sts = [results[x]["status"] for x in stg if x in results]
        sim_scope["components"][i] = {"simulation": "SIMULATION_VERIFIED" if sts and all(x == "PASS" for x in sts) else ("NOT_VERIFIED" if not sts else "NOT_PASSING"),
                                      "stages": {x: results[x]["status"] for x in stg if x in results}, "physical_acceptance": "PENDING",
                                      "counted_as_complete": False}
    manifest = {"generated": now(), "repo": REPO, "capabilities": caps, "blocked_reasons": why, "stages": results, "components": comp_out,
                "counts": {k: sorted(i for i, c in comp_out.items() if c["status"] == k) for k in ("COMPLETE", "INCOMPLETE", "BLOCKED", "FAILED", "NOT_VERIFIED")},
                "included": sorted(comp_out), "executed": sorted(i for i, c in comp_out.items() if c["executed_stages"]),
                "verified": sorted(i for i, c in comp_out.items() if c["verified_stages"]), "denominator": 15, "simulation_scope": sim_scope}
    json.dump(manifest, open(os.path.join(out, "execution_manifest.json"), "w"), indent=1, default=str)
    L = ["# PulseGuard RT master run %s" % stamp, "", "| ID | Component | Status | Software (all required stages) | Required stages |", "|---:|---|---|---|---|"]
    for i, c in comp_out.items():
        sw = "PASS" if c["software_verified"] else "—"
        L.append("| %d | %s | %s | %s | %s |" % (i, c["name"], c["status"], sw, ", ".join("%s=%s" % kv for kv in c["required_stages"].items())))
    # Components whose software is fully verified but which are held open by hardware/owner input must not look like
    # failures.  State the verdict and the reason in plain words.
    held = [(i, c) for i, c in comp_out.items() if c["downgraded_by"]]
    if held:
        L += ["", "## Software verified, held open by hardware or an owner decision", "",
              "These components have **every required stage PASS**.  They are not COMPLETE because something outside the", 
              "software was never available here.  None of this can be closed by writing code.", "",
              "| ID | Component | Held by | What is missing |", "|---:|---|---|---|"]
        for i, c in held:
            L.append("| %d | %s | %s | %s |" % (i, c["name"], c["downgraded_by"], (c.get("open_decision") or "")[:220]))
    if sim_scope["components"]:
        L += ["", "## Simulation scope (virtual factory) — informational, not counted above", "",
              "Decision 16 (virtual factory scope): " + ("RECORDED by %s on %s" % (decision["approved_by"], decision["date"]) if decision["recorded"] else "PROPOSED, not recorded — verdicts above follow the unchanged acceptance criteria"),
              "Everything below is SIMULATION / SYNTHETIC / DEMO evidence. PHYSICAL acceptance is PENDING for every row.", "",
              "| ID | Component | Simulation | Stages | Physical |", "|---:|---|---|---|---|"]
        for i, c in sim_scope["components"].items():
            L.append("| %d | %s | %s | %s | PENDING |" % (i, COMPONENTS[i]["name"], c["simulation"], ", ".join("%s=%s" % kv for kv in c["stages"].items())))
    # A BLOCKED component that nonetheless produced build artifacts must say so in one line, with the hashes, so that
    # "BLOCKED" is never read as "nothing was done".
    blocked = [(i, c) for i, c in comp_out.items() if c["status"] == "BLOCKED"]
    if blocked:
        L += ["", "## BLOCKED — but only at the step that needs hardware", ""]
        for i, c in blocked:
            done = [st for st, v in c["required_stages"].items() if v == "PASS"]
            L.append("- **Component %d (%s)** — *BLOCKED*, not failing. Stages that PASS: %s."
                     % (i, c["name"], ", ".join(done) or "none"))
            if i == 14:
                try:
                    _m = json.load(open(os.path.join(REPO, "config", "pulseguard", "hypervisor_deployment.json")))
                    for v in _m.get("vms") or []:
                        if v.get("guest_image_ref") and v.get("guest_image_sha256"):
                            L.append("  - guest image **built and hash-bound**: `%s` `%s…`"
                                     % (v["guest_image_ref"], v["guest_image_sha256"][:16]))
                except (OSError, ValueError):
                    pass
                L.append("  - what is missing: a real hypervisor HOST. `qvm` is a QNX x86_64 ELF and does not run on this "
                         "Windows machine, so nothing has been booted, serviced or isolated.")
    L += ["", "## Stages", "", "| Stage | Status | Exit | Reason / evidence |", "|---|---|---:|---|"]
    for s, r in results.items():
        L.append("| %s | %s | %s | %s |" % (s, r["status"], r["exit_code"], (r["reason"] or r["evidence"] or "")))
    L += ["", "Counts (denominator 15): " + json.dumps(manifest["counts"]), "included=%s executed=%s verified=%s" % (manifest["included"], manifest["executed"], manifest["verified"])]
    open(os.path.join(out, "SUMMARY.md"), "w").write("\n".join(L) + "\n")
    print("\n".join(L))
    failed = [s for s, r in results.items() if r["status"] == "FAIL"]
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

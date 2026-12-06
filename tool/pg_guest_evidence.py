#!/usr/bin/env python3
"""pg_guest_evidence.py — host-side tool that produces a reproducible evidence
package from an AUTHORISED, ISOLATED QNX 8.0 guest (QEMU / VirtualBox / Pi 5).

What it does (all explicit, nothing hidden):
  1. cross-builds the PulseGuard binaries with qcc (or uses --prebuilt-dir),
  2. records SHA-256 of every host binary, copies them to the guest, re-hashes
     them ON the guest and compares (host == guest, or MISMATCH / NOT VERIFIED),
  3. runs the guest test batteries (lifecycle / recovery / restart, SAFE_STOP /
     ACK / RESUME scenarios) and an UNLOADED rt_bench (timer wake-up latency and
     MsgSend round-trip, measured by rt_bench on the guest's own clock),
  4. stores raw stdout/stderr, a machine-readable events.jsonl and summary.json
     (same schema as pg_evidence_run.py, source_kind = QNX_GUEST_TEST).

Safety rules enforced in code:
  * refuses to run without --i-authorise-isolated-guest,
  * refuses any guest address that is not loopback / private (RFC1918) / link-local,
  * never runs the CPU-saturating benchmark (-L); only short unloaded runs,
  * read-only toward the cell: it starts the project's own processes ON THE GUEST
    through the project's scripts; no command path to any real device.
Latency / jitter numbers are reported with n, rate, duration, load and platform.
They are NOT a hard-real-time guarantee or a certification result.
Host and guest clocks are never subtracted from each other.

Statuses: PASS | FAIL | BLOCKED | NOT RUN
"""
import argparse, ipaddress, json, os, re, secrets, shlex, shutil, sys, time
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pg_evidence_run as R          # reuse Rec, sha256, sh, parse_assertions, tool_version, CLOCK
import pg_master                     # resolve qcc from the installed SDP without putting it on PATH

REPO = R.REPO
BUILD = {                              # name -> (source, extra flags)   (docs/BUILD_AND_TEST.md: qcc -O2 -Wall -Wextra)
    "sensor_sim": ("src/sensor_sim.c", []), "rt_controller": ("src/rt_controller.c", []),
    "safe_state_manager": ("src/safe_state_manager.c", []),
    # -P vplc backend uses BSD sockets; QNX needs -lsocket (same as build_qnx_all.sh / S14b fix)
    "virtual_cell": ("src/virtual_cell.c", ["-lsocket"]),
    "telemetry_bridge": ("src/telemetry_bridge.c", ["-lsocket"]),
    "t_cell_ack": ("tool/t_cell_ack.c", []), "rt_bench": ("tool/rt_bench.c", ["-lm"]),
}
SCRIPTS = ["tool/pulseguard_ctl.sh", "tool/guest_phase1_tests.sh", "tool/guest_run_task3_tests.sh"]
GUEST_TESTS = [   # id, remote command (relative to remote dir), mapped scenarios
    ("guest_phase1_battery", "sh guest_phase1_tests.sh", ["SC05", "SC06"]),
    ("guest_task3_suite", "sh guest_run_task3_tests.sh", ["SC03", "SC04"]),
]
SCEN_TITLES = {"SC03": "ACK type and SAFE_STOP/RESUME ordering (protocol level)",
               "SC04": "real flow restart after RESUME on the guest",
               "SC05": "heartbeat loss / timeout on the guest",
               "SC06": "process restart / consistency after restart on the guest"}

def host_ok(guest):
    host = guest.split("@")[-1]
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return host in ("localhost",) or host.endswith(".local")
    return ip.is_loopback or ip.is_private or ip.is_link_local

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--guest", required=True, help="user@host of the isolated QNX guest (private/loopback address only)")
    ap.add_argument("--i-authorise-isolated-guest", action="store_true", required=True,
                    help="confirm the guest is an authorised, isolated test target (not production)")
    ap.add_argument("--remote-dir", default="/data/home/root")
    ap.add_argument("--ssh", default="ssh -o BatchMode=yes -o ConnectTimeout=8 -o LogLevel=ERROR")
    ap.add_argument("--scp", default="scp -q -o BatchMode=yes -o ConnectTimeout=8 -o LogLevel=ERROR")
    ap.add_argument("--prebuilt-dir", default="", help="use already cross-built binaries from this dir (skips qcc)")
    ap.add_argument("--bench-seconds", type=int, default=10)
    ap.add_argument("--bench-ipc-iters", type=int, default=2000, help="MsgSend round trips measured by rt_bench -i (bounded, unloaded; 0 disables)")
    ap.add_argument("--bench-rate", type=int, default=1000)
    ap.add_argument("--target-note", default="QNX 8.0 guest (state VM/QEMU/Pi5 here)", help="free text recorded verbatim")
    ap.add_argument("--out", default=os.path.join(REPO, "artifacts", "test_evidence"))
    a = ap.parse_args()
    if not host_ok(a.guest):
        sys.exit("REFUSED: guest address must be loopback, private (RFC1918) or link-local")
    selftest = os.environ.get("PG_GUEST_SELFTEST") == "1"      # offline orchestration self-test: never shown as QNX

    utc = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    run_id = f"PGEV_QNXG_{utc}_{secrets.token_hex(3)}"
    run_dir = os.path.join(a.out, run_id)
    os.makedirs(run_dir, exist_ok=False)
    for d in ("raw", "bin", "build"): os.makedirs(os.path.join(run_dir, d))
    rec = R.Rec(run_dir, run_id)
    t0 = time.monotonic_ns()
    rec.ev("run_start", "runner", argv=sys.argv[1:], clock=R.CLOCK, guest=a.guest, remote_dir=a.remote_dir)
    g = lambda *c: R.sh(["git"] + list(c))[1].strip()
    git = {"branch": g("branch", "--show-current"), "commit": g("rev-parse", "HEAD"), "dirty": len(g("status", "--short").splitlines())}
    with open(os.path.join(run_dir, "git_diff_tracked.patch"), "w") as f: f.write(R.sh(["git", "diff"])[1])
    import source_manifest as _SM
    src_id = _SM.identity(R.REPO)
    _SM.main(["--root", R.REPO, "--write", os.path.join(run_dir, "source_manifest.json")])
    tests, env = {}, {"host_os": __import__("platform").platform(), "qcc": "NOT AVAILABLE", "guest_target_note": a.target_note,
                      "clock": R.CLOCK + " (host side only; guest numbers come from rt_bench on the guest)"}

    def finish(tid, status, **kw):
        tests[tid] = dict(id=tid, kind="qnx_guest", status=status, **kw)
        rec.ev("test_end", tid, status=status, exit_code=kw.get("exit_code"))

    # A caller-supplied ssh command must not leak OpenSSH warning banners into
    # captured guest output / hash files; force LogLevel=ERROR for evidence runs.
    ssh_base = a.ssh if "LogLevel=ERROR" in a.ssh else a.ssh + " -o LogLevel=ERROR"
    scp_base = a.scp if "LogLevel=ERROR" in a.scp else a.scp + " -o LogLevel=ERROR"
    ssh = lambda cmd, timeout=600: R.sh(shlex.split(ssh_base) + [a.guest, cmd], timeout=timeout)

    # ---- guest identity ---------------------------------------------------------
    rec.ev("command_sent", "guest_uname", command="uname -a")
    rc, o, e, d = ssh("uname -a", 30)
    rec.ev("process_exit", "guest_uname", exit_code=rc, duration_ns=d)
    env["guest_uname"] = o.strip() if rc == 0 else f"NOT AVAILABLE (ssh exit {rc})"
    reachable = rc == 0
    if reachable and not selftest and "QNX" not in o.upper():
        reachable = False; env["guest_uname"] += "  -> NOT QNX: refusing (evidence would be mislabelled)"

    # ---- build ---------------------------------------------------------------------
    binpaths, blocked_reason = {}, ""
    if a.prebuilt_dir:
        for n in BUILD:
            p = os.path.join(a.prebuilt_dir, n)
            if os.path.exists(p): shutil.copy2(p, os.path.join(run_dir, "bin", n)); binpaths[n] = os.path.join(run_dir, "bin", n)
        env["qcc"] = f"NOT USED (prebuilt binaries from {a.prebuilt_dir})"
    else:
        # qcc is NOT on PATH by design (the SDP host bin also shadows coreutils).
        qcc_exe, qcc_env = pg_master.qnx_env()
        if qcc_exe:
            env["qcc"] = qcc_exe   # absolute path; QNX_HOST/QNX_TARGET supplied per subprocess
            for n, (src, fl) in BUILD.items():
                out = os.path.join(run_dir, "bin", n)
                cmd = [qcc_exe, "-O2", "-Wall", "-Wextra", "-o", out, src] + fl
                rec.ev("build_start", n, command=" ".join(cmd))
                rc, o, e, d = R.sh(cmd, env=qcc_env)
                rec.ev("build_end", n, exit_code=rc, duration_ns=d)
                with open(os.path.join(run_dir, "build", n + ".build.log"), "w") as f: f.write(f"$ {' '.join(cmd)}\n{o}{e}\nexit={rc}\n")
                if rc == 0 and os.path.exists(out): binpaths[n] = out
                else: finish("build_" + n, "FAIL", exit_code=rc, reason="qcc build failed (see build log) — never converted to PASS")
        else:
            blocked_reason = "qcc not found in the installed SDP and no --prebuilt-dir"
    with open(os.path.join(run_dir, "binary_sha256.txt"), "w") as f:
        for n, p in sorted(binpaths.items()): f.write(f"{R.sha256(p)}  bin/{n}\n")

    # ---- deploy + guest hash check ---------------------------------------------------
    hash_match = "NOT VERIFIED"
    if reachable and binpaths:
        sdir = os.environ.get("PG_GUEST_SCRIPT_DIR", os.path.join(REPO, "tool"))   # override only for the offline self-test
        files = list(binpaths.values()) + [os.path.join(sdir, os.path.basename(x)) for x in SCRIPTS]
        rec.ev("command_sent", "deploy", command="scp <binaries+scripts> -> guest")
        rc, o, e, d = R.sh(shlex.split(scp_base) + files + [f"{a.guest}:{a.remote_dir}/"], timeout=300)
        rec.ev("process_exit", "deploy", exit_code=rc, duration_ns=d)
        with open(os.path.join(run_dir, "raw", "deploy.log"), "w") as f: f.write(o + e)
        if rc == 0:
            names = " ".join(sorted(binpaths))
            # QNX 8.0 guest has neither sha256sum nor shasum; openssl dgst is
            # present, so fall back to it instead of recording an empty hash file.
            hash_cmd = (
                f"cd {a.remote_dir} && ("
                f"sha256sum {names} 2>/dev/null || "
                f"shasum -a 256 {names} 2>/dev/null || "
                f"for f in {names}; do "
                f"h=$(openssl dgst -sha256 \"$f\" 2>/dev/null | awk '{{print $NF}}'); "
                f"[ ${{#h}} -eq 64 ] && printf '%s  %s\\n' \"$h\" \"$f\"; "
                f"done)"
            )
            rc, o, e, d = ssh(hash_cmd, 60)
            with open(os.path.join(run_dir, "raw", "guest_sha256.txt"), "w") as f: f.write(o + e)
            gh = {l.split()[1].lstrip("*"): l.split()[0] for l in o.splitlines() if len(l.split()) >= 2 and re.fullmatch(r"[0-9a-f]{64}", l.split()[0])}
            if gh:
                bad = [n for n, p in binpaths.items() if gh.get(n) != R.sha256(p)]
                hash_match = "MATCH" if not bad else "MISMATCH: " + ",".join(bad)
        else:
            reachable = False; blocked_reason = f"deploy failed (scp exit {rc})"
    elif not reachable:
        blocked_reason = blocked_reason or "guest not reachable / not QNX"
    elif not binpaths:
        blocked_reason = blocked_reason or "no binaries available"

    # ---- guest tests ------------------------------------------------------------------
    for tid, cmd, _ in GUEST_TESTS:
        rec.ev("test_start", tid, kind="qnx_guest")
        if not (reachable and binpaths) or hash_match.startswith("MISMATCH"):
            finish(tid, "BLOCKED", reason=blocked_reason or "binary hash MISMATCH between host and guest — not running"); continue
        full = f"cd {a.remote_dir} && {cmd}"
        rec.ev("command_sent", tid, command=full)
        rc, o, e, d = ssh(full, 900)
        rec.ev("process_exit", tid, exit_code=rc, duration_ns=d)
        raw = os.path.join(run_dir, "raw", tid + ".stdout.log")
        open(raw, "w").write(o); open(os.path.join(run_dir, "raw", tid + ".stderr.log"), "w").write(e)
        asr = R.parse_assertions(o)
        for x in asr: rec.ev("assertion", tid, **x)
        nf = sum(1 for x in asr if x["result"] == "FAIL")
        ok = rc == 0 and nf == 0 and len(asr) > 0
        finish(tid, "PASS" if ok else "FAIL", exit_code=rc, assertions=len(asr), failed=nf, command=full, raw_stdout=f"raw/{tid}.stdout.log",
               session_wall_duration_ns=d, measurement_note="ssh session duration on the HOST clock; not a latency figure")

    # ---- unloaded rt_bench (timer wake-up latency + MsgSend RTT, guest clock) --------------
    bench = "NOT MEASURED"
    for variant, envp in (("default", ""), ("fifo", "PRT_RT=1 PRT_RT_PRIO=56 ")):
        tid = f"guest_rt_bench_{variant}"
        rec.ev("test_start", tid, kind="qnx_guest")
        if not (reachable and "rt_bench" in binpaths) or hash_match.startswith("MISMATCH"):
            finish(tid, "BLOCKED", reason=blocked_reason or "rt_bench not built/deployed"); continue
        full = f"cd {a.remote_dir} && {envp}./rt_bench -r {a.bench_rate} -d {a.bench_seconds} -i {a.bench_ipc_iters} -o /tmp/pg_rt_{variant}.json && cat /tmp/pg_rt_{variant}.json"
        rec.ev("command_sent", tid, command=full)
        rc, o, e, d = ssh(full, a.bench_seconds + 120)
        rec.ev("process_exit", tid, exit_code=rc, duration_ns=d)
        open(os.path.join(run_dir, "raw", tid + ".stdout.log"), "w").write(o)
        js = None
        for line in reversed(o.splitlines()):
            if line.strip().startswith("{"):
                try: js = json.loads(line); break
                except ValueError: pass
        if rc == 0 and js and "latency_us" in js:
            finish(tid, "PASS", exit_code=rc, command=full, raw_stdout=f"raw/{tid}.stdout.log",
                   measured={"platform": js.get("platform"), "rate_hz": js.get("rate_hz"), "seconds": js.get("seconds"),
                             "busy_threads": js.get("busy_threads"), "sched_fifo": js.get("sched_fifo"), "samples": js.get("samples"),
                             "wakeup_latency_us": js.get("latency_us"), "ipc_rtt_us": js.get("ipc_rtt_us"),
                             "context": a.target_note + "; UNLOADED; guest-clock numbers from rt_bench; no real-time guarantee"})
            bench = "MEASURED (see tests[guest_rt_bench_*].measured)"
        else:
            finish(tid, "FAIL", exit_code=rc, command=full, raw_stdout=f"raw/{tid}.stdout.log", reason="rt_bench produced no valid JSON")

    # ---- scenarios (guest part only) -------------------------------------------------------
    scen = []
    for sid, title in SCEN_TITLES.items():
        ids = [t for t, _, s in GUEST_TESTS if sid in s]
        sts = [tests[i]["status"] for i in ids if i in tests]
        st = "FAIL" if "FAIL" in sts else ("PASS" if sts and all(x == "PASS" for x in sts) else "BLOCKED")
        scen.append({"id": sid, "title": title, "host_model_status": "see host run", "qnx_guest_status": st, "overall": st,
                     "guest_tests": ids})
    counts = {s: sum(1 for t in tests.values() if t["status"] == s) for s in ("PASS", "FAIL", "BLOCKED", "NOT RUN")}
    kind = "MOCK_SELFTEST" if selftest else "QNX_GUEST_TEST"
    summary = {"schema": R.SCHEMA, "run_id": run_id, "source_kind": kind,
               "source_note": "authorised isolated QNX guest; NOT a physical PLC/device" if not selftest else "offline orchestration self-test with mock ssh/scp — NOT QNX evidence",
               "target": {"tier": "T2_QNX_TARGET" if not selftest else "NONE", "label": a.target_note}, "scenario_count": len(scen),
               "duration_ns": time.monotonic_ns() - t0, "clock": R.CLOCK, "git": {"branch": git["branch"], "commit": git["commit"]}, "source_tree": src_id,
               "git_dirty_entries": git["dirty"], "environment": env, "counts": counts, "tests": tests, "scenarios": scen,
               "scenario_notes": ["guest scenarios only; host-model results are in the host run"],
               "host_guest_binary_hash_match": hash_match, "command_ack_latency": "NOT MEASURED",
               "heartbeat_jitter": "NOT MEASURED", "rt_bench": bench,
               "disclaimer": "Not a safety certification, not a hard-real-time guarantee; applies to the listed binaries/environment only."}
    json.dump(summary, open(os.path.join(run_dir, "summary.json"), "w"), indent=2)
    rec.ev("run_end", "runner", counts=counts); rec.close()
    with open(os.path.join(run_dir, "SHA256SUMS.txt"), "w") as f:
        for root, _, files in os.walk(run_dir):
            for fn in sorted(files):
                if fn != "SHA256SUMS.txt": p = os.path.join(root, fn); f.write(f"{R.sha256(p)}  {os.path.relpath(p, run_dir)}\n")
    if not selftest:
        json.dump({"run_id": run_id, "summary": f"{run_id}/summary.json"}, open(os.path.join(a.out, "LATEST_QNX_GUEST.json"), "w"))
    print(f"GUEST-EVIDENCE {run_id} kind={kind} counts={counts} hash={hash_match} dir={run_dir}")
    return 0 if counts["FAIL"] == 0 else 1

if __name__ == "__main__":
    sys.exit(main())

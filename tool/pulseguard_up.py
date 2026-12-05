#!/usr/bin/env python3
"""pulseguard_up.py — one command to build and run the REAL five PulseGuard processes together on a Linux host.

Scope label: HOST_POSIX_EMULATION. The five processes are the real src/*.c, linked against tool/posix_qnx_shim
(Unix-socket emulation of QNX messaging). This is NOT a QNX run and proves nothing about kernel IPC, scheduling or timing.
The telemetry_bridge serves the read-only JSON stream (default 127.0.0.1:7777) that the Godot cockpit consumes.

usage:
  python3 tool/pulseguard_up.py                       # build, start, supervise until Ctrl-C
  python3 tool/pulseguard_up.py --fault-after 20000   # sensor_sim injects a heartbeat fault after 20 s
  python3 tool/pulseguard_up.py --godot /path/godot   # also open the cockpit, auto-connected
  python3 tool/pulseguard_up.py --duration 60         # stop by itself after 60 s
  python3 tool/pulseguard_up.py --status              # print one live snapshot summary of a running stack and exit
Interactive keys on a TTY:  r = operator RESET (SIGUSR1 to safe_state_manager),  s = status,  q = quit.
"""
import argparse, json, os, select, signal, socket, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import host_posix_stack as hps  # noqa: E402

ROOT = hps.ROOT
SCOPE = hps.SCOPE


def snapshot(host, port, timeout=3.0):
    """First complete JSON line from the bridge, or None."""
    try:
        with socket.create_connection((host, port), timeout) as s:
            s.settimeout(timeout)
            buf = b""
            while b"\n" not in buf:
                d = s.recv(4096)
                if not d:
                    break
                buf += d
        if b"\n" in buf:
            return json.loads(buf.split(b"\n", 1)[0])
    except (OSError, ValueError):
        pass
    return None


def summarize(snap):
    if not snap:
        return "bridge: no snapshot"
    fa = snap.get("four_arm") or {}
    return ("protective=%s fault=%s plc=%s cycle=%s stale=%s sorting=%s dest=%s 4arm=%s | %s" % (
        snap.get("protective_state"), snap.get("fault_active"), snap.get("plc_state"), snap.get("completed_cycles"),
        snap.get("stale"), snap.get("sorting_step"), snap.get("package_destination"), fa.get("status"), SCOPE))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=7777)
    ap.add_argument("--workdir", default=None, help="keep logs/jsonl/latch here (default: temp dir, removed on exit unless --keep)")
    ap.add_argument("--keep", action="store_true", help="keep the work directory on exit")
    ap.add_argument("--fault-after", type=int, default=0, metavar="MS", help="sensor_sim -f: inject fault after MS milliseconds")
    ap.add_argument("--resume-after", type=int, default=0, metavar="MS", help="sensor_sim -r: resume heartbeats after MS milliseconds")
    ap.add_argument("--duration", type=float, default=0, help="seconds to run (0 = until stopped)")
    ap.add_argument("--godot", default=os.environ.get("GODOT"), help="path to a Godot 4 binary; opens the cockpit auto-connected")
    ap.add_argument("--status", action="store_true", help="print one snapshot summary from a running bridge and exit")
    a = ap.parse_args()

    if a.status:
        snap = snapshot(a.host, a.port)
        print(summarize(snap))
        return 0 if snap else 1

    print("[up] building five processes (%s)" % SCOPE)
    bindir = hps.build()
    workdir = a.workdir
    if workdir:
        os.makedirs(workdir, exist_ok=True)
    st = hps.Stack(bindir, workdir=workdir, port=a.port)
    sensor_args = []
    if a.fault_after:
        sensor_args += ["-f", a.fault_after]
    if a.resume_after:
        sensor_args += ["-r", a.resume_after]

    stop = {"flag": False}

    def on_sig(*_):
        stop["flag"] = True
    signal.signal(signal.SIGINT, on_sig)
    signal.signal(signal.SIGTERM, on_sig)

    godot = None
    rc = 0
    try:
        # telemetry_bridge in Stack binds 127.0.0.1; honour --host by restarting it with the requested address if different.
        st.start_all(sensor_args=sensor_args)
        if a.host != "127.0.0.1":
            st.stop("telemetry_bridge")
            st.start("telemetry_bridge", "-a", a.host, "-P", st.port)
            time.sleep(0.5)
        print("[up] workdir:", st.dir)
        print("[up] bridge: %s:%d (read-only JSON, one snapshot per line)" % (a.host, st.port))
        snap = None
        for _ in range(30):
            snap = snapshot(a.host, st.port, 1.0)
            if snap:
                break
            time.sleep(0.3)
        if not snap:
            print("[up] ERROR: bridge produced no snapshot; logs in", st.dir, file=sys.stderr)
            return 2
        print("[up] OK  ", summarize(snap))

        if a.godot:
            env = dict(os.environ, COCKPIT_AUTOCONNECT="1", COCKPIT_HOST=a.host, COCKPIT_PORT=str(st.port))
            godot = subprocess.Popen([a.godot, "--path", os.path.join(ROOT, "godot")], env=env)
            print("[up] cockpit started (pid %d)" % godot.pid)

        tty = sys.stdin.isatty()
        if tty:
            print("[up] keys: r = operator RESET, s = status, q = quit")
        t0 = time.time(); last = 0.0
        while not stop["flag"]:
            if a.duration and time.time() - t0 >= a.duration:
                break
            dead = [n for n, p in st.procs.items() if p.poll() is not None]
            if dead:
                print("[up] process exited unexpectedly:", ", ".join("%s(rc=%s)" % (n, st.procs[n].returncode) for n in dead), file=sys.stderr)
                rc = 3
                break
            if godot is not None and godot.poll() is not None:
                print("[up] cockpit closed; stopping stack")
                break
            if tty and select.select([sys.stdin], [], [], 0.5)[0]:
                k = sys.stdin.readline().strip().lower()
                if k == "r":
                    st.operator_reset(); print("[up] RESET sent to safe_state_manager (SIGUSR1)")
                elif k == "s":
                    print("[up]", summarize(snapshot(a.host, st.port)))
                elif k == "q":
                    break
            else:
                time.sleep(0.5 if not tty else 0)
            if time.time() - last >= 10:
                last = time.time()
                print("[up]", summarize(snapshot(a.host, st.port, 1.5)))
    finally:
        if godot is not None and godot.poll() is None:
            godot.terminate()
        st.close(keep=a.keep or bool(a.workdir))
        print("[up] stopped")
    return rc


if __name__ == "__main__":
    sys.exit(main())

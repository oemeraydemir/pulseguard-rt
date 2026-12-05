#!/usr/bin/env python3
"""Capture a REAL run of the five PulseGuard processes (host-POSIX emulation, NOT QNX) for the replay viewer.
Scenario: normal sorting -> injected sensor fault (-f) -> SAFE_STOP latched -> operator RESET.  Output: demo/capture.jsonl + demo/manager.log"""
import json, os, socket, sys, time
sys.path.insert(0, os.path.dirname(__file__))
import host_posix_stack as H
OUT = os.path.join(H.ROOT, "demo"); os.makedirs(OUT, exist_ok=True)
FAULT_MS = int(os.environ.get("FAULT_MS", "6000")); DUR_MS = 24000
b = H.build(os.path.join("/tmp", "prt_demo_bin")); s = H.Stack(b)
s.start_all(("-f", str(FAULT_MS), "-d", str(DUR_MS)))
t0 = time.time(); frames = []; reset_done = False
sock = None
while time.time() - t0 < 22:
    if sock is None:
        try: sock = socket.create_connection(("127.0.0.1", s.port), 1); sock.settimeout(1); buf = b""
        except OSError: time.sleep(0.2); continue
    try:
        d = sock.recv(8192)
        if not d: sock = None; continue
        buf += d
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            try: j = json.loads(line)
            except ValueError: continue
            frames.append({"t": round(time.time() - t0, 3), "frame": j})
    except socket.timeout: pass
    if not reset_done and s.latch_state() and time.time() - t0 > FAULT_MS / 1000 + 5:
        s.operator_reset(); reset_done = True
        frames.append({"t": round(time.time() - t0, 3), "event": "OPERATOR_RESET (SIGUSR1 to safe_state_manager)"})
with open(os.path.join(OUT, "capture.jsonl"), "w") as f:
    for fr in frames: f.write(json.dumps(fr) + "\n")
with open(os.path.join(OUT, "manager.log"), "w") as f: f.write(s.text("safe_state_manager"))
s.close()
print("frames:", len(frames), "reset_done:", reset_done)

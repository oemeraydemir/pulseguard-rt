#!/usr/bin/env python3
"""HOST-POSIX integration stack: the REAL five PulseGuard processes (sensor_sim, rt_controller, safe_state_manager,
virtual_cell, telemetry_bridge) built from src/ against tool/posix_qnx_shim (a Unix-socket emulation of QNX messaging) and run
together on a Linux host.  EVIDENCE CLASS: host integration of protocol/state-machine logic.  It is NOT a QNX run: kernel IPC,
priority inheritance, scheduling and timing are NOT exercised, and nothing here counts toward target or physical acceptance."""
import json, os, shutil, signal, socket, subprocess, sys, tempfile, time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SHIM = os.path.join(ROOT, "tool", "posix_qnx_shim")
PROCS = ["sensor_sim", "rt_controller", "safe_state_manager", "virtual_cell", "telemetry_bridge"]
SCOPE = "HOST_POSIX_EMULATION (not QNX, not physical)"


def build(outdir=None, cc=None, extra=()):
    cc = cc or os.environ.get("CC", "gcc")
    outdir = outdir or os.path.join(ROOT, "build", "host-posix")
    os.makedirs(outdir, exist_ok=True)
    flags = ["-O2", "-Wall", "-Wextra", "-Wno-type-limits", "-pthread", "-I" + SHIM, "-I" + os.path.join(ROOT, "src")] + list(extra)
    for p in PROCS:
        r = subprocess.run([cc] + flags + ["-o", os.path.join(outdir, p), os.path.join(ROOT, "src", p + ".c"), os.path.join(SHIM, "prt_posix_ipc.c")],
                           capture_output=True, text=True)
        if r.returncode:
            raise RuntimeError("build %s failed:\n%s" % (p, r.stderr[-1500:]))
    return outdir


class Stack:
    def __init__(self, bindir, workdir=None, port=0):
        self.bin = bindir; self.dir = workdir or tempfile.mkdtemp(prefix="prt_stack_")
        self.ipc = os.path.join(self.dir, "ipc"); self.latch = os.path.join(self.dir, "latch.txt")
        self.port = port or self._free_port(); self.procs = {}
        self.env = dict(os.environ, PRT_IPC_DIR=self.ipc, PRT_LATCH_FILE=self.latch)

    @staticmethod
    def _free_port():
        s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

    def log(self, name): return os.path.join(self.dir, name + ".log")
    def obs(self, name): return os.path.join(self.dir, name + ".jsonl")

    def start(self, name, *args):
        with open(self.log(name), "ab") as f:
            self.procs[name] = subprocess.Popen([os.path.join(self.bin, name)] + [str(a) for a in args], stdout=f, stderr=subprocess.STDOUT, env=self.env)
        return self.procs[name]

    def start_all(self, sensor_args=(), mgr_args=()):
        """Dependency order from guest_qnx_run_5proc.sh: manager, cell, controller, bridge, sensor."""
        self.start("safe_state_manager", "-R", "-o", self.obs("mgr"), *mgr_args); time.sleep(0.4)
        self.start("virtual_cell", "-o", self.obs("cell")); time.sleep(0.4)
        self.start("rt_controller", "-o", self.obs("ctl")); time.sleep(0.4)
        self.start("telemetry_bridge", "-a", "127.0.0.1", "-P", self.port); time.sleep(0.4)
        self.start("sensor_sim", *sensor_args)

    def stop(self, name, sig=signal.SIGTERM):
        p = self.procs.pop(name, None)
        if p and p.poll() is None:
            p.send_signal(sig)
            try: p.wait(3)
            except subprocess.TimeoutExpired: p.kill(); p.wait()

    def stop_all(self):
        for n in list(self.procs): self.stop(n)

    def operator_reset(self):
        """The explicit RESET is SIGUSR1 to the manager (the only path out of the latch)."""
        self.procs["safe_state_manager"].send_signal(signal.SIGUSR1)

    def text(self, name):
        try:
            with open(self.log(name), errors="replace") as f: return f.read()
        except OSError: return ""

    def wait_for(self, name, needle, timeout=15):
        t = time.time() + timeout
        while time.time() < t:
            if needle in self.text(name): return True
            time.sleep(0.1)
        return False

    def latch_state(self):
        try:
            with open(self.latch) as f: st = f.read().split()[1]
        except (OSError, IndexError): return None
        return None if st == 'CLEAR' else st

    def bridge_snapshot(self, timeout=5):
        """First complete JSON line from the telemetry_bridge TCP port."""
        t = time.time() + timeout
        while time.time() < t:
            try:
                s = socket.create_connection(("127.0.0.1", self.port), 1); s.settimeout(2); buf = b""
                while b"\n" not in buf:
                    d = s.recv(4096)
                    if not d: break
                    buf += d
                s.close()
                if b"\n" in buf: return json.loads(buf.split(b"\n")[0])
            except (OSError, ValueError): time.sleep(0.2)
        return None

    def close(self, keep=False):
        self.stop_all()
        if not keep: shutil.rmtree(self.dir, ignore_errors=True)


if __name__ == "__main__":
    b = build(); print("built host-posix stack in", b, "|", SCOPE)

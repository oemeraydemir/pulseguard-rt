"""virtual_cell <-> Virtual PLC (Modbus TCP) integration on the HOST_POSIX_EMULATION stack.

Scope: EVIDENCE CLASS VIRTUAL_PLC / SYNTHETIC on a Linux host.  The five REAL PulseGuard processes run with `virtual_cell -P vplc`, and
the real `virtual_plc` process is the second party that must agree before a stop/resume is confirmed.  This is NOT a QNX run, NOT timing
evidence, NOT a physical PLC.  It proves the protocol/state-machine integration and the fail-closed behaviour of the new backend.
"""
import os, shutil, socket, socketserver, struct, subprocess, sys, tempfile, threading, time, unittest
sys.path.insert(0, os.path.dirname(__file__))
import host_posix_stack as H

ROOT = H.ROOT
LINUX = sys.platform.startswith("linux") and shutil.which(os.environ.get("CC", "gcc"))


def mb_read_inputs(port, addr=0, n=13):
    s = socket.create_connection(("127.0.0.1", port), 1); s.settimeout(1)
    try:
        s.sendall(struct.pack(">HHHBBHH", 1, 0, 6, 1, 4, addr, n))
        h = b""
        while len(h) < 9: h += s.recv(9 - len(h))
        ln = h[4] * 256 + h[5]; body = b""
        while len(body) < ln - 3: body += s.recv(ln - 3 - len(body))
        return list(struct.unpack(">%dH" % n, body[:2 * n]))
    finally:
        s.close()


def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


class _StuckPlc(socketserver.ThreadingTCPServer):
    """A Modbus TCP peer that identifies as the virtual PLC but IGNORES the safe input: state stays RUN, motion output stays 1.
    Models a PLC that does not obey a stop; the cell must never report such a stop as confirmed."""
    allow_reuse_address = True; daemon_threads = True

class _StuckHandler(socketserver.BaseRequestHandler):
    def handle(self):
        img = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0xB001]
        while True:
            try: h = self.request.recv(7)
            except OSError: return
            if len(h) < 7: return
            tid, _, ln = struct.unpack(">HHH", h[:6]); pdu = b""
            while len(pdu) < ln - 1:
                d = self.request.recv(ln - 1 - len(pdu))
                if not d: return
                pdu += d
            if pdu[0] == 4:
                a, n = struct.unpack(">HH", pdu[1:5]); body = struct.pack(">%dH" % n, *(img + [0] * 64)[a:a + n]); rsp = bytes([4, 2 * n]) + body
            elif pdu[0] == 6: rsp = pdu[:5]
            else: rsp = bytes([pdu[0] | 0x80, 1])
            self.request.sendall(struct.pack(">HHHB", tid, 0, len(rsp) + 1, 1) + rsp)


@unittest.skipUnless(LINUX, "needs Linux + gcc")
class TestCellWithVirtualPlc(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.bin = H.build()
        cls.vplc_bin = os.path.join(tempfile.mkdtemp(prefix="vplc_bin_"), "virtual_plc")
        r = subprocess.run([os.environ.get("CC", "gcc"), "-O2", "-Wall", "-Wextra", "-o", cls.vplc_bin, os.path.join(ROOT, "src", "virtual_plc.c")],
                           capture_output=True, text=True)
        if r.returncode: raise RuntimeError(r.stderr[-1500:])

    def setUp(self):
        self.s = H.Stack(self.bin); self.pp = free_port(); self.vp = None
        self.s.env["PRT_VPLC_ADDR"] = "127.0.0.1:%d" % self.pp

    def tearDown(self):
        self.stop_plc(); self.s.close()

    def start_plc(self):
        self.vp = subprocess.Popen([self.vplc_bin, "--port", str(self.pp), "--scan-ms", "10", "--hb-ms", "300", "--comms-ms", "2000"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(50):
            try: socket.create_connection(("127.0.0.1", self.pp), 0.2).close(); return
            except OSError: time.sleep(0.1)
        self.fail("virtual_plc did not start")

    def stop_plc(self):
        if self.vp and self.vp.poll() is None:
            self.vp.terminate()
            try: self.vp.wait(3)
            except subprocess.TimeoutExpired: self.vp.kill(); self.vp.wait()
        self.vp = None

    def start_stack(self, sensor_args=(), mgr_args=()):
        s = self.s
        s.start("safe_state_manager", "-R", "-o", s.obs("mgr"), *mgr_args); time.sleep(0.4)
        s.start("virtual_cell", "-o", s.obs("cell"), "-P", "vplc"); time.sleep(0.6)
        s.start("rt_controller", "-o", s.obs("ctl")); time.sleep(0.4)
        s.start("telemetry_bridge", "-a", "127.0.0.1", "-P", s.port); time.sleep(0.4)
        s.start("sensor_sim", *sensor_args)

    def test_healthy_chain_with_virtual_plc_running(self):
        self.start_plc(); self.start_stack(("-d", "8000")); time.sleep(2)
        self.assertIn("virtual-plc-modbus", self.s.text("virtual_cell"))
        sn = self.s.bridge_snapshot()
        self.assertIsNotNone(sn); self.assertEqual(sn["protective_state"], "NORMAL")
        self.assertTrue(sn["plc_data_available"], "cell status must flow while the virtual PLC is reachable")
        inp = mb_read_inputs(self.pp)
        self.assertEqual(inp[12], 0xB001); self.assertEqual(inp[0], 1, "virtual PLC in RUN"); self.assertEqual(inp[1], 0); self.assertEqual(inp[10], 1)

    def test_safe_stop_is_confirmed_by_both_model_and_virtual_plc(self):
        self.start_plc(); self.start_stack(("-f", "2000", "-d", "9000"))
        self.assertTrue(self.s.wait_for("safe_state_manager", "SAFE STATE ACTIVATED", 15), self.s.text("safe_state_manager")[-600:])
        self.assertTrue(self.s.wait_for("safe_state_manager", "ACK RECEIVED", 10), "ACK only after the virtual PLC reports motion 0\n" + self.s.text("virtual_cell")[-800:])
        inp = mb_read_inputs(self.pp)
        self.assertEqual(inp[10], 0, "virtual PLC motion output must be 0 after the confirmed stop")
        self.assertNotEqual(inp[0], 1)
        self.assertEqual(self.s.latch_state(), "LATCHED")

    def test_reset_handshake_returns_virtual_plc_to_run(self):
        self.start_plc(); self.start_stack(("-f", "1500", "-r", "3500", "-d", "14000"))
        self.assertTrue(self.s.wait_for("safe_state_manager", "CLEAR observed", 15))
        self.assertEqual(mb_read_inputs(self.pp)[10], 0)
        self.s.operator_reset()
        self.assertTrue(self.s.wait_for("safe_state_manager", "RESET ACCEPTED FINAL", 10), self.s.text("virtual_cell")[-900:])
        time.sleep(0.5)
        inp = mb_read_inputs(self.pp)
        self.assertEqual((inp[0], inp[1], inp[10]), (1, 0, 1), "gated PLC reset must be performed only through the accepted resume")
        self.assertIsNone(self.s.latch_state())

    def test_virtual_plc_absent_never_confirms_stop_but_stop_still_latches(self):
        # fail closed: no PLC -> no confirmation, so no SAFE_STOPPED ACK; the protective latch and the model stop are unaffected
        self.start_stack(("-f", "2000", "-d", "9000"))
        self.assertTrue(self.s.wait_for("safe_state_manager", "SAFE STATE ACTIVATED", 15))
        self.assertTrue(self.s.wait_for("virtual_cell", "SIMULATED SAFE_STOP", 5))
        time.sleep(2.5)
        self.assertNotIn("ACK RECEIVED", self.s.text("safe_state_manager"), "a missing virtual PLC must never yield a SAFE_STOPPED ACK")
        self.assertEqual(self.s.latch_state(), "LATCHED")
        sn = self.s.bridge_snapshot()
        self.assertFalse(sn["plc_data_available"], "an unreachable PLC is never reported healthy")

    def test_plc_that_ignores_the_stop_is_never_confirmed(self):
        srv = _StuckPlc(("127.0.0.1", self.pp), _StuckHandler); threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            self.start_stack(("-f", "2000", "-d", "9000"))
            self.assertTrue(self.s.wait_for("safe_state_manager", "SAFE STATE ACTIVATED", 15))
            time.sleep(4)
            self.assertNotIn("ACK RECEIVED", self.s.text("safe_state_manager"), "motion output still 1 -> no SAFE_STOPPED ACK may be produced\n" + self.s.text("virtual_cell")[-700:])
            self.assertEqual(self.s.latch_state(), "LATCHED")
        finally:
            srv.shutdown(); srv.server_close()

    def test_virtual_plc_restart_reconnects_without_resuming(self):
        self.start_plc(); self.start_stack(("-d", "20000")); time.sleep(1.5)
        self.assertTrue(self.s.bridge_snapshot()["plc_data_available"])
        self.stop_plc(); time.sleep(1.0)
        self.assertFalse(self.s.bridge_snapshot()["plc_data_available"], "lost PLC -> data unavailable, not stale-healthy")
        self.start_plc()
        ok = False
        for _ in range(60):                       # reconnect backoff + 5 s health tick
            sn = self.s.bridge_snapshot()
            if sn and sn["plc_data_available"]: ok = True; break
            time.sleep(0.5)
        self.assertTrue(ok, self.s.text("virtual_cell")[-900:])
        self.assertEqual(self.s.bridge_snapshot()["protective_state"], "NORMAL")


if __name__ == "__main__":
    unittest.main()

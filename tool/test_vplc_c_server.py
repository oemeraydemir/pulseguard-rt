#!/usr/bin/env python3
"""Wire tests for the native Virtual PLC server (src/virtual_plc.c) over real TCP.

EVIDENCE CLASS: SIMULATION (host build with gcc, loopback).  Shows that the C server speaks Modbus TCP correctly and fails closed; it is
not a QNX run, not a qcc build, and not a physical PLC.  Wire-level equivalence with the Python server is checked on time-independent registers.
"""
import os, shutil, signal, socket, struct, subprocess, sys, tempfile, time, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import virtual_plc as vp  # noqa: E402

CC = shutil.which("gcc") or shutil.which("cc")
SRC = os.environ.get("VPLC_C_SRC", os.path.join(HERE, "..", "src", "virtual_plc.c"))   # override only for mutation checks


def frame(tid, pdu, unit=1):
    return struct.pack(">HHHB", tid, 0, len(pdu) + 1, unit) + pdu


def rx(s, n):
    b = b""
    while len(b) < n:
        d = s.recv(n - len(b))
        if not d:
            raise ConnectionError("closed")
        b += d
    return b


def rt(s, tid, pdu, unit=1):
    s.sendall(frame(tid, pdu, unit))
    h = rx(s, 7)
    t, p, ln, u = struct.unpack(">HHHB", h)
    return t, u, rx(s, ln - 1)


@unittest.skipUnless(CC, "no C compiler")
class Server(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.mkdtemp()
        cls.exe = os.path.join(cls.dir, "virtual_plc")
        r = subprocess.run([CC, "-std=c99", "-pedantic", "-O2", "-Wall", "-Wextra", "-Werror", "-o", cls.exe, SRC], capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError("virtual_plc.c does not build strictly: " + r.stderr)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.dir)

    def start(self, *extra):
        p = subprocess.Popen([self.exe, "--port", "0", *extra], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        line = p.stdout.readline()
        self.assertTrue(line.startswith("VIRTUAL_PLC_SYNTHETIC listening on 127.0.0.1:"), line)
        port = int(line.split("127.0.0.1:")[1].split()[0])
        self.addCleanup(self.stop, p)
        return p, port

    def stop(self, p):
        if p.poll() is None:
            p.send_signal(signal.SIGTERM)
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()
        p.stdout.close(); p.stderr.close()

    def client(self, port):
        c = vp.ModbusClient("127.0.0.1", port)
        self.addCleanup(c.close)
        return c

    def conn(self, port):
        s = socket.create_connection(("127.0.0.1", port), timeout=2)
        self.addCleanup(s.close)
        return s

    def test_identity_and_labelled_synthetic(self):
        p, port = self.start()
        c = self.client(port)
        self.assertEqual(c.read_input(vp.I_ID, 1), [vp.ID_CLASS_VIRTUAL])

    def test_command_roundtrip_arm_busy_then_done(self):
        p, port = self.start("--task-scans", "20")
        c = self.client(port)
        c.write_single(vp.H_HB, 1)
        c.write_multiple(vp.H_SEQ, [7, 2, 1, 3])
        end = time.monotonic() + 3
        seen_busy = done = False
        while time.monotonic() < end and not done:
            c.write_single(vp.H_HB, int(time.monotonic() * 1000) & 0xFFFF)
            arm = c.read_input(vp.I_ARM1 + 1, 1)[0]
            seen_busy |= arm == vp.ARM_BUSY
            done = arm == vp.ARM_DONE
            time.sleep(0.01)
        self.assertTrue(done and seen_busy)
        self.assertEqual(c.read_input(vp.I_ACKSEQ, 2), [7, vp.ACK_OK])

    def test_modbus_exceptions_over_the_wire(self):
        p, port = self.start()
        s = self.conn(port)
        for tid, pdu, code in [(1, b"\x2b\x00", 1), (2, struct.pack(">BHH", 4, 60, 10), 2), (3, b"\x10\x00\x01\x00\x02\x03\x00\x01\x00", 3),
                               (4, b"\x03\x00\x00\x00\x00", 3), (5, struct.pack(">BHH", 6, 64, 1), 2), (6, b"\x03\x00", 3)]:
            t, u, r = rt(s, tid, pdu)
            self.assertEqual((t, r[0], r[1]), (tid, pdu[0] | 0x80, code), (tid, r))

    def test_heartbeat_loss_faults_over_the_wire(self):
        p, port = self.start("--hb-ms", "150")
        c = self.client(port)
        c.write_single(vp.H_HB, 1)
        end = time.monotonic() + 1.5
        while time.monotonic() < end and c.read_input(vp.I_STATE, 1)[0] != vp.ST_FAULT:
            time.sleep(0.02)
        self.assertEqual((c.read_input(vp.I_STATE, 1)[0], c.read_input(vp.I_MOTION, 1)[0]), (vp.ST_FAULT, 0))
        self.assertTrue(c.read_input(vp.I_FAULTS, 1)[0] & vp.F_HB)

    def test_fragmented_frame_is_reassembled(self):
        p, port = self.start()
        s = self.conn(port)
        data = frame(9, struct.pack(">BHH", 4, vp.I_ID, 1))
        for b in data:
            s.sendall(bytes([b])); time.sleep(0.005)
        h = rx(s, 7)
        self.assertEqual(struct.unpack(">HHHB", h), (9, 0, 5, 1))
        self.assertEqual(rx(s, 4), bytes([4, 2, 0xB0, 0x01]))

    def test_pipelined_requests_answered_in_order_with_ids_and_unit_echoed(self):
        p, port = self.start()
        s = self.conn(port)
        s.sendall(frame(100, struct.pack(">BHH", 4, vp.I_ID, 1), unit=7) + frame(101, struct.pack(">BHH", 3, 0, 2), unit=9))
        t1, u1, r1 = (lambda h: (h[0], h[3], rx(s, h[2] - 1)))(struct.unpack(">HHHB", rx(s, 7)))
        t2, u2, r2 = (lambda h: (h[0], h[3], rx(s, h[2] - 1)))(struct.unpack(">HHHB", rx(s, 7)))
        self.assertEqual((t1, u1, r1[:2]), (100, 7, bytes([4, 2]))); self.assertEqual((t2, u2, r2[:2]), (101, 9, bytes([3, 4])))

    def test_malformed_frames_close_the_connection(self):
        p, port = self.start()
        for bad in (b"\x00\x01\x00\x07\x00\x02\x01\x03",                 # protocol id != 0
                    struct.pack(">HHHB", 1, 0, 1, 1) + b"",              # length < 2
                    struct.pack(">HHHB", 1, 0, 300, 1) + b"\x03" * 10):  # length > 260
            s = self.conn(port)
            s.sendall(bad)
            s.settimeout(1.5)
            self.assertEqual(s.recv(16), b"", bad)
        s = self.conn(port)                                               # the server survived and still answers
        self.assertEqual(rt(s, 1, struct.pack(">BHH", 4, vp.I_ID, 1))[2][2:], bytes([0xB0, 0x01]))

    def test_many_clients_and_capacity_limit(self):
        p, port = self.start()
        socks = [self.conn(port) for _ in range(8)]
        for i, s in enumerate(socks):
            self.assertEqual(rt(s, i + 1, struct.pack(">BHH", 4, vp.I_ID, 1))[2][2:], bytes([0xB0, 0x01]))
        ninth = self.conn(port)                                           # table full: refused (closed without an answer)
        ninth.sendall(frame(1, struct.pack(">BHH", 4, vp.I_ID, 1)))
        ninth.settimeout(1.5)
        try:
            self.assertEqual(ninth.recv(16), b"")
        except ConnectionResetError:
            pass
        socks[0].close()                                                  # a freed slot is usable again
        time.sleep(0.1)
        s2 = self.conn(port)
        self.assertEqual(rt(s2, 5, struct.pack(">BHH", 4, vp.I_ID, 1))[2][2:], bytes([0xB0, 0x01]))

    def test_client_disconnect_mid_frame_does_not_disturb_others(self):
        p, port = self.start()
        a = self.conn(port); a.sendall(frame(1, struct.pack(">BHH", 3, 0, 1))[:5]); a.close()
        b = self.conn(port)
        self.assertEqual(rt(b, 2, struct.pack(">BHH", 4, vp.I_ID, 1))[2][2:], bytes([0xB0, 0x01]))

    def test_bad_options_are_refused_with_exit_64(self):
        for args in (["--port", "99999"], ["--bind", "999.1.1.1"], ["--scan-ms", "0"], ["--nope", "1"], ["--port"]):
            r = subprocess.run([self.exe, *args], capture_output=True, text=True, timeout=5)
            self.assertEqual(r.returncode, 64, args)

    def test_sigterm_exits_cleanly(self):
        p, port = self.start()
        p.send_signal(signal.SIGTERM)
        self.assertEqual(p.wait(timeout=5), 0)

    def test_wire_equivalence_with_the_python_server_on_time_independent_registers(self):
        p, port = self.start()
        py = vp.ModbusServer(vp.VirtualPLC()).start()
        self.addCleanup(py.stop)
        cs, ps = self.conn(port), self.conn(py.port)
        reqs = [struct.pack(">BHH", 3, 0, 8), struct.pack(">BHH", 3, 2, 3), struct.pack(">BHH", 4, vp.I_ID, 1), struct.pack(">BHH", 6, 2, 3),
                struct.pack(">BHH", 6, 3, 1), b"\x10\x00\x02\x00\x03\x06\x00\x04\x00\x02\x00\x09", struct.pack(">BHH", 3, 2, 3), struct.pack(">BHH", 3, 60, 4),
                struct.pack(">BHH", 3, 61, 4), struct.pack(">BHH", 4, 0, 0), struct.pack(">BHH", 4, 0, 126), struct.pack(">BHH", 6, 200, 1), b"\x2b\x0e\x01",
                b"\x03", b"\x03\x00\x00", b"\x10\x00\x02\x00\x03\x05\x00\x04\x00\x02\x00", b"\x10\x00\x02\x00\x00\x00", b"\x10\x00\x3e\x00\x03\x06" + b"\x00\x01" * 3,
                b"\x00", b"\xff\x01\x02", struct.pack(">BHH", 6, 2, 0xFFFF), struct.pack(">BHH", 3, 2, 1), struct.pack(">BHH", 4, 12, 1)]
        for i, pdu in enumerate(reqs):
            self.assertEqual(rt(cs, i, pdu), rt(ps, i, pdu), "request %d %s" % (i, pdu.hex()))

    def test_round_trip_latency_is_reported_not_asserted(self):
        p, port = self.start()
        c = self.client(port)
        xs = []
        for _ in range(300):
            t0 = time.perf_counter(); c.read_input(0, 13); xs.append((time.perf_counter() - t0) * 1000)
        xs.sort()
        print("C server round trip over loopback: p50=%.3f ms p99=%.3f ms max=%.3f ms (HOST_LOOPBACK, informational)" % (xs[150], xs[297], xs[-1]))
        self.assertTrue(xs)


if __name__ == "__main__":
    unittest.main(verbosity=1)

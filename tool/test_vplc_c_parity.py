#!/usr/bin/env python3
"""Differential test: the C core (src/vplc_core.h) must behave exactly like the Python reference (tool/virtual_plc.py).

EVIDENCE CLASS: SIMULATION.  It shows the C PORT matches the Python reference on identical input; it does not show anything about QNX,
a qcc build, or a physical PLC.  Both implementations are fed the same script (init, bus activity, register writes, scan steps,
sensor fault, raw Modbus PDUs including malformed ones) and every output line - including a full register dump after every operation -
must be identical.  A coverage test checks that the random scripts really reach every PLC state, ACK status, reset outcome and Modbus exception.
"""
import os, random, shutil, struct, subprocess, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import virtual_plc as vp  # noqa: E402

CC = shutil.which("gcc") or shutil.which("cc")
DRIVER_SRC = os.path.join(HERE, "t_vplc_core_driver.c")


def py_run(lines):
    """Execute the driver script on the Python reference; returns the same output lines the C driver prints."""
    plc, out = vp.VirtualPLC(scan_ms=10, hb_timeout_ms=100, comms_timeout_ms=500, task_scans=50), []
    for ln in lines:
        f = ln.split()
        c = f[0]
        if c == "INIT":
            plc = vp.VirtualPLC(scan_ms=int(f[1]), hb_timeout_ms=int(f[2]), comms_timeout_ms=int(f[3]), task_scans=int(f[4])); out.append("OK")
        elif c == "ACT":
            plc.note_activity(int(f[1])); out.append("OK")
        elif c == "W":
            t, addr, n = int(f[1]), int(f[2]), int(f[3])
            try:
                plc.write_holding(addr, [int(x) for x in f[4:4 + n]], t); out.append("OK")
            except IndexError:
                out.append("IDX")
        elif c == "STEP":
            plc.step(int(f[1])); out.append("OK")
        elif c == "R":
            try:
                out.append("V " + " ".join(str(v) for v in plc.read("hold" if int(f[1]) == 0 else "inp", int(f[2]), int(f[3]))))
            except IndexError:
                out.append("IDX")
        elif c == "SENSOR":
            plc.inject_sensor_fault(bool(int(f[1]))); out.append("OK")
        elif c == "PDU":
            r = vp.handle_pdu(plc, bytes(int(x, 16) for x in f[2:]), int(f[1]))
            out.append("P " + " ".join("%02x" % b for b in r))
        elif c == "DUMP":
            out.append("D state=%d faults=%d scans=%d rejected=%d inp: %s hold: %s" % (
                plc.state, plc.faults, plc.scans, plc.reset_requests_rejected,
                " ".join(str(v) for v in plc.inp[:13]), " ".join(str(v) for v in plc.hold[:8])))
    return out


def gen_script(seed, nops=400):
    r = random.Random(seed)
    t = 0
    L = ["INIT 10 %d %d %d" % (r.choice([60, 100, 150, 200]), r.choice([150, 300, 500, 800]), r.choice([5, 20, 50])), "ACT 0", "W 0 0 1 1"]
    seq, hb, armed_old = 0, 1, []
    healthy = seed % 2 == 0           # healthy scripts keep the heartbeat and bus alive (so commands, busy arms and DONE are reached);
    last_hb_t = 0                      # chaotic scripts take big time jumps and keep faulting (so faults, stops and refusals are reached)
    for _ in range(nops):
        t += r.choice([10] * 20 + [0, 1, 7]) if healthy else r.choice([10] * 8 + [0, 1, 7, 250, 1000])
        if healthy and t - last_hb_t >= 40:
            hb = (hb + 1) & 0xFFFF
            L += ["W %d 0 1 %d" % (t, hb), "ACT %d" % t, "STEP %d" % t, "DUMP"]
            last_hb_t = t
        k = r.random()
        if healthy and k >= 0.66 and k < 0.80:
            k = 0.0                    # fewer SAFE_STOP / reset / sensor events while healthy
        if k < 0.30:
            L.append("STEP %d" % t)
        elif k < 0.40:
            L.append("ACT %d" % t)
        elif k < 0.50:
            if r.random() < 0.85:
                hb = (hb + 1) & 0xFFFF
            L.append("W %d 0 1 %d" % (t, hb))
        elif k < 0.64:                                                 # command block: mostly new sequence, sometimes stale/duplicate
            c = r.random()
            seq = (seq + 1) & 0xFFFF if c < 0.7 else (r.choice(armed_old) if armed_old and c < 0.9 else r.randrange(65536))
            armed_old.append(seq)
            L.append("W %d 1 4 %d %d %d %d" % (t, seq, r.choice([1, 2, 3, 4, 4, 0, 5, 9]), r.choice([1, 1, 2, 0, 3]), r.choice([1, 2, 3, 4, 0, 7])))
        elif k < 0.70:
            L.append("W %d 5 1 %d" % (t, r.choice([0, 0, 1] if not healthy else [0, 0, 0, 0, 0, 0, 0, 0, 1])))   # SAFE_STOP demand
        elif k < 0.77:
            L.append("W %d 6 1 %d" % (t, r.choice([0xA55A, 0xA55A, 0xA55A, 1, 0])))   # reset request
        elif k < 0.80:
            L.append("SENSOR %d" % r.choice([0, 1]))
        elif k < 0.84:
            L.append("W %d %d %d %s" % (t, r.choice([58, 60, 63, 64, 70, 6]), r.randrange(1, 7), " ".join(str(r.randrange(70000)) for _ in range(6))))
        elif k < 0.88:
            L.append("R %d %d %d" % (r.randrange(2), r.choice([0, 0, 5, 12, 60, 63, 70]), r.choice([0, 1, 4, 13, 64, 130])))
        elif k < 0.97:
            fc = r.choice([3, 4, 6, 16, 16, 1, 2, 5, 43, 0, 255])
            body = []
            if fc in (3, 4):
                body = [fc] + list(struct.pack(">HH", r.choice([0, 0, 5, 12, 60, 63, 64, 65535]), r.choice([0, 1, 4, 13, 64, 125, 126, 65535])))
            elif fc == 6:
                body = [fc] + list(struct.pack(">HH", r.choice([0, 1, 5, 6, 63, 64]), r.randrange(65536)))
            elif fc == 16:
                n = r.choice([1, 2, 4, 7, 0, 123, 124])
                bc = n * 2 if r.random() < 0.8 else r.randrange(256)
                data = [r.randrange(256) for _ in range(min(bc, 250))]
                body = [fc] + list(struct.pack(">HHB", r.choice([0, 1, 5, 62, 63, 64]), n, bc & 0xFF)) + data[:bc]
                if r.random() < 0.1:
                    body = body[:r.randrange(1, len(body) + 1)]
            else:
                body = [fc] + [r.randrange(256) for _ in range(r.randrange(0, 6))]
            if r.random() < 0.08 and len(body) > 1:
                body = body[:r.randrange(1, len(body))]               # truncated PDU
            if r.random() < 0.06:
                body += [r.randrange(256) for _ in range(3)]           # trailing garbage
            L.append("PDU %d %s" % (t, " ".join("%02x" % b for b in body)))
        else:
            L.append("STEP %d" % t)
        L.append("DUMP")
    return L


@unittest.skipUnless(CC, "no C compiler")
class Parity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.mkdtemp()
        cls.exe = os.path.join(cls.dir, "vplc_driver")
        r = subprocess.run([CC, "-std=c99", "-pedantic", "-O2", "-Wall", "-Wextra", "-Werror", "-o", cls.exe, DRIVER_SRC], capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError("driver does not build strictly: " + r.stderr)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.dir)

    def c_run(self, lines):
        r = subprocess.run([self.exe], input="\n".join(lines) + "\n", capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.splitlines()

    def same(self, lines, label=""):
        a, b = py_run(lines), self.c_run(lines)
        self.assertEqual(len(a), len(b), label)
        for i, (x, y) in enumerate(zip(a, b)):
            if x != y:
                self.fail("%s: first difference at output line %d (input %r)\n  python: %s\n  c     : %s" % (label, i, lines[min(i, len(lines) - 1)], x, y))
        return a

    def test_random_scripts_match_line_for_line(self):
        for seed in range(150):
            self.same(gen_script(seed), "seed %d" % seed)

    def test_random_scripts_reach_every_state_and_outcome(self):
        seen_state, seen_ack, seen_reset, seen_exc, seen_busy = set(), set(), set(), set(), 0
        for seed in range(150):
            for ln in py_run(gen_script(seed)):
                if ln.startswith("D "):
                    f = ln.split()
                    seen_state.add(int(f[1].split("=")[1]))
                    inp = ln.split("inp:")[1].split("hold:")[0].split()
                    seen_ack.add(int(inp[4])); seen_reset.add(int(inp[11]))
                    seen_busy += 1 if "1" in inp[5:9] else 0
                elif ln.startswith("P ") and int(ln.split()[1], 16) & 0x80:
                    seen_exc.add(int(ln.split()[2], 16))
        self.assertTrue({1, 2, 3} <= seen_state, "PLC states reached: %s" % sorted(seen_state))
        self.assertEqual(seen_ack, {0, 1, 2, 3, 4, 5}, "ACK statuses reached: %s" % sorted(seen_ack))
        self.assertEqual(seen_reset, {0, 1, 2}, "reset outcomes reached")
        self.assertEqual(seen_exc, {1, 2, 3}, "Modbus exceptions reached")
        self.assertGreater(seen_busy, 100, "arms were busy often enough")

    def test_directed_heartbeat_loss_and_gated_recovery(self):
        L = ["INIT 10 100 500 50", "ACT 0", "W 0 0 1 1"] + ["STEP %d" % t for t in range(10, 200, 10)] + ["DUMP"]
        L += ["W 200 6 1 42330", "STEP 210", "DUMP", "W 220 0 1 2", "ACT 220", "STEP 230", "DUMP", "W 230 6 1 42330", "STEP 240", "DUMP"]
        d = [x for x in self.same(L, "hb loss + recovery") if x.startswith("D ")]
        self.assertIn("state=3 faults=1", d[0])                      # heartbeat lost -> FAULT with HB_TIMEOUT
        self.assertIn("state=3", d[1]); self.assertIn("rejected=1", d[1])   # reset refused while the heartbeat is still stale
        self.assertIn("state=3", d[2])                               # heartbeat back is not an automatic recovery
        self.assertIn("state=1 faults=0", d[3])                      # explicit reset accepted once the cause is gone

    def test_directed_stale_wraparound_busy(self):
        L = ["INIT 10 100 500 50", "ACT 0", "W 0 0 1 1", "STEP 10", "W 10 1 4 65535 1 1 2", "STEP 20", "DUMP",
             "W 20 1 4 0 1 1 2", "STEP 30", "DUMP", "W 30 1 4 0 2 1 2", "STEP 40", "DUMP", "W 40 1 4 65000 2 1 2", "STEP 50", "DUMP"]
        d = [x.split("inp:")[1].split("hold:")[0].split() for x in self.same(L, "seq") if x.startswith("D ")]
        self.assertEqual((d[0][3], d[0][4], d[0][5]), ("65535", "1", "1"))     # accepted, arm 1 busy
        self.assertEqual((d[1][3], d[1][4]), ("0", "5"))                      # 0 follows 65535 (wraparound): newer, but arm 1 is busy
        self.assertEqual((d[2][3], d[2][4], d[2][6]), ("0", "5", "0"))        # same sequence rewritten with another arm: not judged again, arm 2 idle
        self.assertEqual((d[3][3], d[3][4]), ("65000", "2"))                  # far behind the high-water mark: stale

    def test_directed_safe_stop_and_sensor_fault(self):
        L = ["INIT 10 100 500 50", "ACT 0", "W 0 0 1 1", "STEP 10", "W 10 5 1 1", "STEP 20", "DUMP", "W 20 6 1 42330", "STEP 30", "DUMP",
             "W 30 5 1 0", "W 30 0 1 2", "ACT 30", "STEP 40", "W 40 6 1 42330", "STEP 50", "DUMP", "SENSOR 1", "STEP 60", "DUMP", "SENSOR 0", "W 60 0 1 3", "ACT 60", "STEP 70", "W 70 6 1 42330", "STEP 80", "DUMP"]
        d = [x for x in self.same(L, "safe/sensor") if x.startswith("D ")]
        self.assertIn("state=2", d[0]); self.assertIn("state=2", d[1]); self.assertIn("state=1", d[2]); self.assertIn("state=3", d[3]); self.assertIn("state=1", d[4])

    def test_mutated_c_core_is_detected(self):
        """The parity test is not vacuous: a one-token change in the C core must make a random script diverge."""
        with open(os.path.join(HERE, "..", "src", "vplc_core.h")) as fh:
            src = fh.read()
        muts = [("if (diff == 0 || diff >= 0x8000u) ack = VPLC_ACK_STALE;", "if (diff == 0) ack = VPLC_ACK_STALE;"),
                ("p->inp[VPLC_I_MOTION] = p->state == VPLC_ST_RUN ? 1 : 0;", "p->inp[VPLC_I_MOTION] = 1;"),
                ("if (h[VPLC_H_SAFE] && p->state == VPLC_ST_RUN) p->state = VPLC_ST_STOPPED;", ""),
                ("cause_gone = !h[VPLC_H_SAFE] && ", "cause_gone = "),
                ("if (cnt < 1 || cnt > 125) return vplc_exc(rsp, fc, 3);", "if (cnt < 1 || cnt > 126) return vplc_exc(rsp, fc, 3);")]
        for old, new in muts:
            self.assertIn(old, src)
            d = tempfile.mkdtemp()
            try:
                os.makedirs(os.path.join(d, "src")); os.makedirs(os.path.join(d, "tool"))
                with open(os.path.join(d, "src", "vplc_core.h"), "w") as fh:
                    fh.write(src.replace(old, new, 1))
                shutil.copy(DRIVER_SRC, os.path.join(d, "tool", "t_vplc_core_driver.c"))
                exe = os.path.join(d, "drv")
                self.assertEqual(subprocess.run([CC, "-std=c99", "-O1", "-w", "-o", exe, os.path.join(d, "tool", "t_vplc_core_driver.c")]).returncode, 0)
                diverged = False
                for seed in range(60):
                    lines = gen_script(seed)
                    c = subprocess.run([exe], input="\n".join(lines) + "\n", capture_output=True, text=True).stdout.splitlines()
                    if c != py_run(lines):
                        diverged = True
                        break
                self.assertTrue(diverged, "mutation not detected: " + new)
            finally:
                shutil.rmtree(d)


if __name__ == "__main__":
    unittest.main(verbosity=1)

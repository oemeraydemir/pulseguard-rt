#!/usr/bin/env python3
"""Tests for tool/virtual_plc.py.  EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC -- protocol and fault logic of a
software PLC simulator.  Not a physical PLC, not QNX, not a safety certification."""
import os
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import virtual_plc as vp  # noqa: E402


class Bench:
    """Drives the deterministic core with an explicit clock: 10 ms scans, heartbeat every 50 ms while alive."""

    def __init__(self, **kw):
        self.plc, self.t, self.hb, self.hb_alive = vp.VirtualPLC(**kw), 0, 0, True
        self.plc.note_activity(0)
        self.plc.write_holding(vp.H_HB, [0], 0)

    def run(self, ms):
        end = self.t + ms
        while self.t < end:
            self.t += 10
            if self.hb_alive and self.t % 50 == 0:
                self.hb += 1
                self.plc.write_holding(vp.H_HB, [self.hb], self.t)
            if self.hb_alive:
                self.plc.note_activity(self.t)
            self.plc.step(self.t)

    def cmd(self, seq, arm=1, act=1, zone=2):
        self.plc.write_holding(vp.H_SEQ, [seq, arm, act, zone], self.t)
        self.run(10)
        return self.plc.read("inp", vp.I_ACK, 1)[0]

    def inp(self, i):
        return self.plc.read("inp", i, 1)[0]

    def reset(self):
        self.plc.write_holding(vp.H_RESET, [vp.RESET_MAGIC], self.t)
        self.run(10)
        return self.inp(vp.I_RESETRES)


class TestCore(unittest.TestCase):
    def test_identity_is_virtual(self):
        b = Bench(); b.run(20)
        self.assertEqual(b.inp(vp.I_ID), vp.ID_CLASS_VIRTUAL)
        self.assertEqual(b.plc.status()["provenance"], "VIRTUAL_PLC_SYNTHETIC")

    def test_accepted_command_runs_arm_then_done(self):
        b = Bench(); b.run(20)
        self.assertEqual(b.cmd(1), vp.ACK_OK)
        self.assertEqual(b.inp(vp.I_ARM1), vp.ARM_BUSY)
        b.run(600)
        self.assertEqual(b.inp(vp.I_ARM1), vp.ARM_DONE)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_RUN)

    def test_duplicate_and_stale_sequence_rejected_and_not_reexecuted(self):
        b = Bench(); b.run(20)
        self.assertEqual(b.cmd(5, arm=1), vp.ACK_OK)
        b.run(600)
        # same value written again -> no new judgement, state untouched; an older value -> stale
        self.assertEqual(b.cmd(3, arm=2), vp.ACK_STALE)
        self.assertEqual(b.inp(vp.I_ARM1 + 1), vp.ARM_IDLE)
        self.assertEqual(b.inp(vp.I_ACKSEQ), 3)

    def test_sequence_wraparound_is_newer(self):
        b = Bench(); b.run(20)
        self.assertEqual(b.cmd(65535, arm=1), vp.ACK_OK)
        b.run(600)
        self.assertEqual(b.cmd(0, arm=1), vp.ACK_OK)

    def test_invalid_and_busy_commands(self):
        b = Bench(); b.run(20)
        self.assertEqual(b.cmd(1, arm=9), vp.ACK_INVALID)
        self.assertEqual(b.cmd(2, act=7), vp.ACK_INVALID)
        self.assertEqual(b.cmd(3, zone=0), vp.ACK_INVALID)
        self.assertEqual(b.cmd(4, arm=3), vp.ACK_OK)
        self.assertEqual(b.cmd(5, arm=3), vp.ACK_BUSY)
        self.assertEqual(b.cmd(6, arm=4), vp.ACK_OK)         # a different arm is independent

    def test_heartbeat_loss_faults_deenergises_and_blocks_commands(self):
        b = Bench(); b.run(20)
        b.cmd(1, arm=1)
        b.hb_alive = False
        b.run(300)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_FAULT)
        self.assertTrue(b.inp(vp.I_FAULTS) & vp.F_HB)
        self.assertEqual(b.inp(vp.I_MOTION), 0)
        self.assertEqual(b.inp(vp.I_ARM1), vp.ARM_IDLE)      # running task aborted
        self.assertEqual(b.cmd(2, arm=2), vp.ACK_NOT_RUNNING)

    def test_fault_is_latched_and_reset_needs_the_cause_gone(self):
        b = Bench(); b.run(20)
        b.hb_alive = False; b.run(300)
        self.assertEqual(b.reset(), 2)                       # still no heartbeat
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_FAULT)
        b.hb_alive = True; b.run(100)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_FAULT)     # heartbeat back is NOT an automatic recovery
        self.assertEqual(b.reset(), 1)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_RUN)
        self.assertEqual(b.inp(vp.I_FAULTS), 0)
        self.assertEqual(b.cmd(9, arm=1), vp.ACK_OK)

    def test_safe_stop_latch_and_gated_reset(self):
        b = Bench(); b.run(20)
        b.cmd(1, arm=1)
        b.plc.write_holding(vp.H_SAFE, [1], b.t); b.run(20)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_STOPPED)
        self.assertEqual(b.inp(vp.I_MOTION), 0)
        self.assertEqual(b.inp(vp.I_ARM1), vp.ARM_IDLE)
        self.assertEqual(b.reset(), 2)                       # SAFE_STOP still demanded
        b.plc.write_holding(vp.H_SAFE, [0], b.t); b.run(20)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_STOPPED)   # releasing the demand does not resume by itself
        self.assertEqual(b.reset(), 1)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_RUN)

    def test_comms_loss_faults(self):
        b = Bench(comms_timeout_ms=200); b.run(20)
        b.hb_alive = False                                    # also stops note_activity
        # keep the heartbeat value fresh through the core but no bus activity
        for _ in range(30):
            b.t += 10
            b.plc.write_holding(vp.H_HB, [b.t], b.t)
            b.plc.step(b.t)
        self.assertTrue(b.inp(vp.I_FAULTS) & vp.F_COMMS)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_FAULT)

    def test_sensor_fault_blocks_reset_until_cleared(self):
        b = Bench(); b.run(20)
        b.plc.inject_sensor_fault(True); b.run(20)
        self.assertEqual(b.inp(vp.I_STATE), vp.ST_FAULT)
        self.assertEqual(b.reset(), 2)
        b.plc.inject_sensor_fault(False)
        self.assertEqual(b.reset(), 1)

    def test_no_bus_activity_means_no_fault_before_first_connection(self):
        p = vp.VirtualPLC()
        for t in range(10, 2000, 10):
            p.step(t)
        self.assertEqual(p.status()["state"], vp.ST_RUN)
        self.assertEqual(p.status()["faults"], 0)

    def test_deterministic_replay(self):
        def script():
            b = Bench(); b.run(20)
            b.cmd(1, arm=1); b.cmd(2, arm=2); b.run(200); b.cmd(2, arm=3)
            b.hb_alive = False; b.run(300); b.hb_alive = True; b.run(60); b.reset(); b.cmd(3, arm=4); b.run(700)
            return b.plc.trace_hash()
        self.assertEqual(script(), script())


class TestModbusTcp(unittest.TestCase):
    def setUp(self):
        self.plc = vp.VirtualPLC(hb_timeout_ms=150, comms_timeout_ms=400)
        self.srv = vp.ModbusServer(self.plc).start()
        self.c = vp.ModbusClient("127.0.0.1", self.srv.port)

    def tearDown(self):
        self.c.close(); self.srv.stop()

    def wait(self, pred, secs=2.0):
        end = time.monotonic() + secs
        while time.monotonic() < end:
            if pred():
                return True
            self.c.write_single(vp.H_HB, int(time.monotonic() * 1000) & 0xFFFF)
            time.sleep(0.02)
        return False

    def test_real_frames_identity_and_command_roundtrip(self):
        self.assertEqual(self.c.read_input(vp.I_ID, 1), [vp.ID_CLASS_VIRTUAL])
        self.c.write_single(vp.H_HB, 1)
        self.c.write_multiple(vp.H_SEQ, [7, 2, 1, 3])
        self.assertTrue(self.wait(lambda: self.c.read_input(vp.I_ACK, 1)[0] == vp.ACK_OK))
        self.assertEqual(self.c.read_input(vp.I_ACKSEQ, 1), [7])
        self.assertTrue(self.wait(lambda: self.c.read_input(vp.I_ARM1 + 1, 1)[0] == vp.ARM_DONE, 3.0))
        self.assertEqual(self.c.read_holding(vp.H_ARM, 1), [2])

    def test_modbus_exceptions(self):
        with self.assertRaises(vp.ModbusException) as e:
            self.c.raw(b"\x2b\x00")                            # unsupported function
        self.assertEqual(e.exception.code, 1)
        with self.assertRaises(vp.ModbusException) as e:
            self.c.read_input(60, 10)                          # past the table
        self.assertEqual(e.exception.code, 2)
        with self.assertRaises(vp.ModbusException) as e:
            self.c.raw(b"\x10\x00\x01\x00\x02\x03\x00\x01\x00")   # byte count does not match quantity
        self.assertEqual(e.exception.code, 3)
        with self.assertRaises(vp.ModbusException) as e:
            self.c.raw(b"\x03\x00\x00\x00\x00")                # zero registers
        self.assertEqual(e.exception.code, 3)

    def test_heartbeat_loss_over_the_wire_faults_the_plc(self):
        self.c.write_single(vp.H_HB, 1)
        self.assertTrue(self.wait(lambda: self.c.read_input(vp.I_STATE, 1)[0] == vp.ST_RUN))
        end = time.monotonic() + 1.0                           # keep talking but stop changing the heartbeat
        while time.monotonic() < end and self.c.read_input(vp.I_STATE, 1)[0] != vp.ST_FAULT:
            time.sleep(0.02)
        st, flt, mot = self.c.read_input(vp.I_STATE, 1)[0], self.c.read_input(vp.I_FAULTS, 1)[0], self.c.read_input(vp.I_MOTION, 1)[0]
        self.assertEqual((st, mot), (vp.ST_FAULT, 0))
        self.assertTrue(flt & vp.F_HB)

    def test_malformed_mbap_closes_connection(self):
        self.c.s.sendall(b"\x00\x01\x00\x07\x00\x02\x01\x03")  # protocol id != 0
        self.c.s.settimeout(1.0)
        self.assertEqual(self.c.s.recv(16), b"")


if __name__ == "__main__":
    unittest.main(verbosity=1)

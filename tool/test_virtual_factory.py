#!/usr/bin/env python3
"""Tests for tool/virtual_factory.py.  EVIDENCE CLASS: SIMULATION / SYNTHETIC (plant, PLC and supervisor are software
models; not QNX, not physical hardware, not a safety certification)."""
import os, sys, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import virtual_factory as vf  # noqa: E402


def make(name):
    def t(self):
        f1, checks = vf.SCENARIOS[name]()
        for n, ok, d in checks:
            self.assertTrue(ok, "%s: %s (%r)" % (name, n, d))
        f2, _ = vf.SCENARIOS[name]()
        self.assertEqual(f1.trace_hash(), f2.trace_hash(), "scenario is not reproducible")
    return t


class TestScenarios(unittest.TestCase):
    pass


for _n in vf.SCENARIOS:
    setattr(TestScenarios, "test_" + _n, make(_n))


class TestProperties(unittest.TestCase):
    def test_different_seed_gives_different_trace(self):
        a = vf.sc_normal(1)[0].trace_hash(); b = vf.sc_normal(2)[0].trace_hash()
        self.assertNotEqual(a, b)

    def test_no_product_is_ever_sorted_by_the_wrong_arm_in_any_seed(self):
        for seed in range(10, 16):
            f = vf.Factory(seed); f.run(60000)
            self.assertEqual(f.summary()["wrong_arm"], 0, seed)

    def test_nothing_is_fed_onto_a_stopped_belt(self):
        for name in ("heartbeat_timeout", "plc_link_loss", "sensor_fault", "conveyor_jam"):
            f, _ = vf.SCENARIOS[name]()
            motion = {fr["t_ms"]: fr["plc"]["motion"] for fr in f.frames}
            entries = [e for e in f.elog if e["kind"] == "PRODUCT" and "entered the belt" in e["text"]]
            self.assertTrue(entries, name)
            for e in entries:
                self.assertTrue(motion[e["t_ms"]], "%s: product entered at %d ms while the belt was de-energised" % (name, e["t_ms"]))

    def test_motion_flag_is_zero_whenever_plc_state_is_not_run(self):
        f, _ = vf.sc_heartbeat_timeout()
        for t, state, faults, belt, _x in f.timeline:
            if state != 1:
                self.assertEqual(belt, 0, t)


if __name__ == "__main__":
    unittest.main(verbosity=1)

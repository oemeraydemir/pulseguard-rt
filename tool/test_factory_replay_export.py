#!/usr/bin/env python3
"""Tests for tool/factory_replay_export.py.  EVIDENCE CLASS: SIMULATION / SYNTHETIC trace format; not a PGRT bundle, not physical."""
import copy, os, shutil, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import factory_replay_export as fx  # noqa: E402
import virtual_factory as vf  # noqa: E402
import demo_pki  # noqa: E402


class T(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tr = {n: fx.build(n) for n in ("heartbeat_timeout", "conveyor_jam", "close_pair_defer", "close_pair_strict")}

    def test_traces_are_consistent_and_labelled_simulation(self):
        for n, t in self.tr.items():
            self.assertEqual(fx.problems(t), [], n)
            self.assertEqual((t["evidence_class"]["live"], t["evidence_class"]["physical"], t["evidence_class"]["simulation_trace"]), (False, False, True))
            self.assertTrue(all(c["ok"] for c in t["checks"]), n)

    def test_export_is_reproducible(self):
        a = fx.build("heartbeat_timeout"); b = fx.build("heartbeat_timeout")
        self.assertEqual(a["frames_sha256"], b["frames_sha256"]); self.assertEqual(a["trace_sha256"], b["trace_sha256"])

    def test_export_does_not_change_the_simulation(self):
        self.assertEqual(self.tr["conveyor_jam"]["trace_sha256"], vf.sc_jam()[0].trace_hash())

    def test_edited_frame_is_detected(self):
        t = copy.deepcopy(self.tr["conveyor_jam"]); t["frames"][50]["plc"]["state"] = (t["frames"][50]["plc"]["state"] + 1) % 4
        self.assertIn("frames_sha256 does not match the frames (edited after export)", fx.problems(t))

    def test_time_going_backwards_and_missing_arms_are_detected(self):
        t = copy.deepcopy(self.tr["conveyor_jam"]); t["frames"][5]["t_ms"] = 0
        self.assertTrue(any("back in time" in p for p in fx.problems(t)))
        t = copy.deepcopy(self.tr["conveyor_jam"]); t["frames"][3]["arms"] = [0, 0, 0]
        self.assertTrue(any("four arms" in p for p in fx.problems(t)))

    def test_claiming_physical_or_live_is_rejected(self):
        for k in ("physical", "live"):
            t = copy.deepcopy(self.tr["conveyor_jam"]); t["evidence_class"][k] = True
            self.assertTrue(any("evidence_class" in p for p in fx.problems(t)), k)

    def test_belt_is_never_moving_while_plc_is_not_in_run(self):
        for n in ("heartbeat_timeout", "conveyor_jam"):
            for fr in self.tr[n]["frames"]:
                if fr["plc"]["state"] != 1:
                    self.assertFalse(fr["plc"]["motion"], (n, fr["t_ms"]))

    def test_events_tell_the_story_of_the_jam(self):
        txt = [e["text"] for e in self.tr["conveyor_jam"]["events"]]
        i_jam = next(i for i, x in enumerate(txt) if "SAFE_STOP latched" in x)
        i_stop = next(i for i, x in enumerate(txt) if "PLC RUN -> STOPPED" in x)
        i_run = max(i for i, x in enumerate(txt) if "-> RUN" in x)
        self.assertLess(i_jam, i_run); self.assertLess(i_stop, i_run)
        self.assertTrue(any("de-energised" in x for x in txt))

    def test_strict_policy_shows_the_rejection_defer_does_not(self):
        s = " ".join(e["text"] for e in self.tr["close_pair_strict"]["events"]); d = " ".join(e["text"] for e in self.tr["close_pair_defer"]["events"])
        self.assertIn("rejected_arm_busy", s); self.assertNotIn("rejected_arm_busy", d)

    def test_every_frame_has_four_arms_and_sorted_counters(self):
        for fr in self.tr["close_pair_defer"]["frames"]:
            self.assertEqual(len(fr["arms"]), 4); self.assertEqual(len(fr["counters"]["sorted_by_arm"]), 4)
        self.assertEqual(self.tr["close_pair_defer"]["frames"][-1]["counters"]["sorted_by_arm"], [0, 2, 0, 0])

    @unittest.skipUnless(demo_pki.HAVE_CRYPTO, "cryptography not installed")
    def test_demo_signature_binds_the_frames(self):
        d = tempfile.mkdtemp()
        try:
            demo_pki.init(d)
            t = copy.deepcopy(self.tr["heartbeat_timeout"]); t["signature"] = fx.sign(t, d)
            r = fx.verify_signature(t, d)
            self.assertEqual((r["status"], r["key_class"], r["production_authenticated"]), ("VERIFIED", "DEMO", False))
            t["frames"][10]["arms"] = [2, 2, 2, 2]; t["frames_sha256"] = fx.frames_sha256(t["frames"])   # attacker re-hashes the edit
            self.assertEqual(fx.verify_signature(t, d)["status"], "INVALID")
            self.assertEqual(fx.verify_signature({"frames_sha256": "x"}, d)["status"], "UNSIGNED")
        finally:
            shutil.rmtree(d)


if __name__ == "__main__":
    unittest.main(verbosity=1)

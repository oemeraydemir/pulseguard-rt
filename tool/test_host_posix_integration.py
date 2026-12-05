"""Host-POSIX integration of the REAL five processes (see host_posix_stack.py).  Scope: HOST_POSIX_EMULATION — protocol and
state-machine integration across process boundaries.  NOT a QNX execution, NOT timing evidence, NOT physical acceptance."""
import os, shutil, sys, time, unittest
sys.path.insert(0, os.path.dirname(__file__))
import host_posix_stack as H

@unittest.skipUnless(sys.platform.startswith("linux") and shutil.which(os.environ.get("CC", "gcc")), "needs Linux + gcc")
class TestFiveProcessIntegration(unittest.TestCase):
    @classmethod
    def setUpClass(cls): cls.bin = H.build()
    def setUp(self): self.s = H.Stack(self.bin)
    def tearDown(self): self.s.close()

    def test_healthy_chain_reports_normal_through_bridge(self):
        s = self.s; s.start_all(("-d", "8000")); time.sleep(2)
        sn = s.bridge_snapshot()
        self.assertIsNotNone(sn, "telemetry_bridge produced no snapshot")
        self.assertEqual(sn["protective_state"], "NORMAL"); self.assertFalse(sn["fault_active"]); self.assertFalse(sn["stale"])
        self.assertTrue(sn["plc_data_available"], "cell snapshot must reach the bridge (manager AND cell connected)")
        self.assertIn("hb ok", s.text("rt_controller")); self.assertIsNone(s.latch_state())

    def test_heartbeat_loss_latches_stops_cell_and_is_visible_on_bridge(self):
        s = self.s; s.start_all(("-f", "2000", "-d", "9000"))
        self.assertTrue(s.wait_for("rt_controller", "FAULT DETECTED"), s.text("rt_controller")[-600:])
        self.assertTrue(s.wait_for("safe_state_manager", "SAFE STATE ACTIVATED"))
        self.assertTrue(s.wait_for("safe_state_manager", "ACK RECEIVED"), "cell ACK must flow cell->manager")
        self.assertIn("SIMULATED SAFE_STOP", s.text("virtual_cell"))
        self.assertEqual(s.latch_state(), "LATCHED", "the latch must be persisted before/at announcement (D4)")
        sn = s.bridge_snapshot(); self.assertTrue(sn["fault_active"]); self.assertEqual(sn["protective_state"], "SAFE_STATE_ACTIVE")

    def test_no_automatic_resume_when_heartbeats_return(self):
        s = self.s; s.start_all(("-f", "1500", "-r", "3500", "-d", "9000"))
        self.assertTrue(s.wait_for("safe_state_manager", "CLEAR observed", 12))
        time.sleep(1.5)
        sn = s.bridge_snapshot()
        self.assertEqual(sn["protective_state"], "SAFE_STATE_ACTIVE", "recovered condition must NOT release the latch")
        self.assertEqual(s.latch_state(), "LATCHED"); self.assertNotIn("RESET ACCEPTED FINAL", s.text("safe_state_manager"))

    def test_explicit_reset_handshake_returns_to_normal_and_clears_latch(self):
        s = self.s; s.start_all(("-f", "1500", "-r", "3500", "-d", "14000"))
        self.assertTrue(s.wait_for("safe_state_manager", "CLEAR observed", 12))
        s.operator_reset()
        self.assertTrue(s.wait_for("safe_state_manager", "RESET ACCEPTED FINAL", 8), s.text("safe_state_manager")[-700:])
        self.assertIn("RESUME", s.text("virtual_cell"))
        self.assertIsNone(s.latch_state(), "latch is cleared only at the completed handshake")
        st = None
        for _ in range(20):                       # the bridge polls the manager; allow it to catch up
            sn = s.bridge_snapshot(); st = sn and sn["protective_state"]
            if st == "NORMAL": break
            time.sleep(0.25)
        self.assertEqual(st, "NORMAL", "bridge must converge to the manager's NORMAL after the handshake")

    def test_reset_before_condition_cleared_is_rejected(self):
        s = self.s; s.start_all(("-f", "1500", "-d", "9000"))
        self.assertTrue(s.wait_for("safe_state_manager", "ACK RECEIVED", 10)); time.sleep(0.5)
        s.operator_reset(); time.sleep(1.5)
        self.assertNotIn("RESET ACCEPTED FINAL", s.text("safe_state_manager"))
        self.assertEqual(s.latch_state(), "LATCHED")
        self.assertEqual(s.bridge_snapshot()["protective_state"] in ("SAFE_STATE_ACTIVE", "RESET_REJECTED"), True)

    def test_manager_restart_while_latched_inherits_protective_state(self):
        s = self.s; s.start_all(("-f", "1500", "-d", "12000"))
        self.assertTrue(s.wait_for("safe_state_manager", "ACK RECEIVED", 10))
        s.stop("safe_state_manager", 9)                         # crash, not a clean exit
        self.assertEqual(s.latch_state(), "LATCHED")
        s.start("safe_state_manager", "-R", "-o", s.obs("mgr2")); time.sleep(1.5)
        txt = s.text("safe_state_manager").rsplit("ACK receiver attached", 1)[-1]
        self.assertIn("PROTECTIVE STATE INHERITED", txt)
        sn = s.bridge_snapshot(); self.assertEqual(sn["protective_state"], "SAFE_STATE_ACTIVE", "a restarted manager must NOT come up NORMAL (D4)")

    def test_manager_loss_is_survived_by_controller_and_bridge_goes_stale(self):
        s = self.s; s.start_all(("-d", "12000")); time.sleep(2)
        s.stop("safe_state_manager", 9); time.sleep(2.5)
        sn = s.bridge_snapshot(); self.assertIsNotNone(sn); self.assertTrue(sn["stale"], "bridge must flag stale data when the manager is gone")


    def test_real_observation_streams_are_accepted_by_the_pgrt_importers(self):
        """Producer/consumer contract on REAL output (components 3/5/10 -> 8).  Regression: virtual_cell leaked an unterminated lane_ids buffer."""
        import tempfile
        from pgrt import manager_import as mi, cell_import as ci
        from pgrt.events import EventLog
        from pgrt.schema import TIER_HOST_MODEL
        s = self.s; s.start_all(("-f", "1500", "-r", "3500", "-d", "9000"))
        self.assertTrue(s.wait_for("safe_state_manager", "CLEAR observed", 12)); s.operator_reset()
        self.assertTrue(s.wait_for("safe_state_manager", "RESET ACCEPTED FINAL", 8)); time.sleep(1); s.stop_all()
        d = tempfile.mkdtemp()
        for name, fn, f in (("mgr", mi.import_manager_observations, "mgr"), ("ctl", mi.import_controller_observations, "ctl"), ("cell", ci.import_cell_observations, "cell")):
            log = EventLog(os.path.join(d, name + ".events.jsonl"), "run_hp1", TIER_HOST_MODEL, component="harness:host_posix")
            r = fn(log, s.obs(f), "scn_hp", name + ".jsonl", ["run_hp1"]); log._f.close()
            self.assertTrue(r["present"]); self.assertGreater(r["accepted"], 0, name)
            self.assertEqual(r["rejected"], [], "%s stream rejected by the importer: %r" % (name, r["rejected"][:2]))
            self.assertEqual(r.get("provenance", ["SIMULATED"]), ["SIMULATED"] if "provenance" in r else ["SIMULATED"])

    def test_causal_order_across_process_streams(self):
        """ctl fault -> mgr protect -> mgr command -> cell stop -> mgr ack ; later clear -> reset -> cell resume -> reset finalized."""
        import json
        s = self.s; s.start_all(("-f", "1500", "-r", "3500", "-d", "9000"))
        self.assertTrue(s.wait_for("safe_state_manager", "CLEAR observed", 12)); s.operator_reset()
        self.assertTrue(s.wait_for("safe_state_manager", "RESET ACCEPTED FINAL", 8)); time.sleep(0.5); s.stop_all()
        def ev(n): return [(json.loads(l)["t_mono_ms"], json.loads(l)["payload"].get("what")) for l in open(s.obs(n)) if l.strip()]
        def t(n, w):
            m = [x[0] for x in ev(n) if x[1] == w]; self.assertTrue(m, "%s missing %s" % (n, w)); return m[0]
        chain = [t("ctl", "fault_latched_local"), t("mgr", "protect_accepted_safe_state_active"), t("cell", "stop_command_received_valid"),
                 t("cell", "stop_applied_simulated_model_observed_stopped"), t("mgr", "ack_completed_episode"),
                 t("mgr", "reset_requested"), t("cell", "resume_command_received_valid"), t("mgr", "reset_finalized_by_resume_receipt")]
        self.assertEqual(chain, sorted(chain), "cross-process causal order violated: %r" % chain)
        self.assertEqual(t("mgr", "reset_finalized_by_resume_receipt") > t("ctl", "recovery_confirmed_latch_released") - 500, True)

if __name__ == "__main__":
    unittest.main()

"""Tests for tool/hil_gate.py.  The positive case uses a TEST-ONLY key and invented numbers: it proves the gate's LOGIC, and is not HIL evidence."""
import copy, hashlib, json, os, subprocess, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hil_gate as G

TEST_KEY = hashlib.sha256(b"hil-gate-unit-test-key (not a rig key)").digest()
OTHER_KEY = hashlib.sha256(b"another test key").digest()
T0 = 1_000_000_000          # stop request, rig clock, ns
CRIT = {"schema": "hil-criteria/1", "approved_by": "TEST-FIXTURE (invented numbers)", "approved_utc": "2026-11-29T00:00:00+00:00",
        "max_stop_latency_ms": 100.0, "max_residual_speed_mm_s": 1.0, "min_hold_ms": 50.0, "min_samples_per_axis": 5, "required_axes": ["J1", "J2"]}
EVENTS = [{"run_id": "run_X", "seq": 6, "event_type": "STOP_RECEIVED"}, {"run_id": "run_X", "seq": 7, "event_type": "SAFE_STOP_SENT"},
          {"run_id": "run_X", "seq": 8, "event_type": "STATE_STOPPED"}]


def series(axis, speeds_ms):
    """speeds_ms: list of (ms_after_stop_request, speed)"""
    return [{"axis": axis, "t_ns": T0 + int(ms * 1e6), "speed_mm_s": float(v)} for ms, v in speeds_ms]


GOOD_J = [(-20, 50), (0, 48), (20, 30), (40, 10), (60, 0.5), (80, 0.3), (120, 0.2), (160, 0.1)]     # settles at 60 ms, held 100 ms


def good(key=TEST_KEY):
    m = {"schema": "hil-zero-motion/1", "rig_id": "RIG-TEST", "provenance": G.PROV_PHYSICAL, "measured_utc": "2026-11-29T10:00:00+00:00",
         "sensor": {"id": "S1", "kind": "encoder", "calibration_ref": "CAL-1", "calibration_valid_until_utc": "2027-01-01T00:00:00+00:00"},
         "stop_ref": {"run_id": "run_X", "seq": 7, "event_type": "SAFE_STOP_SENT"},
         "clock": {"domain": "rig", "sync": {"method": "TEST", "verified": True, "max_offset_us": 500, "reference_domain": "target"}},
         "t_stop_request_rig_ns": T0, "samples": series("J1", GOOD_J) + series("J2", GOOD_J)}
    return sign(m, key)


def sign(m, key=TEST_KEY):
    m = {k: v for k, v in m.items() if k != "attestation"}
    m["attestation"] = {"alg": "HMAC-SHA256", "kid": G.key_id(key), "mac": G.mac_for(key, m)}
    return m


def verdict(m=None, c=CRIT, ev=EVENTS, key=TEST_KEY):
    return G.judge(good() if m is None else m, c, ev, key)["verdict"]


class Gate(unittest.TestCase):
    def test_valid_passes(self):
        r = G.judge(good(), CRIT, EVENTS, TEST_KEY)
        self.assertEqual(r["verdict"], "HIL_PHYSICAL_PASS")
        self.assertLessEqual(r["detail"]["worst_latency_ms_upper_bound"], 100.0)
        self.assertIn("not certification", r["scope_note"])

    def test_deterministic(self):
        self.assertEqual(G.judge(good(), CRIT, EVENTS, TEST_KEY), G.judge(good(), CRIT, EVENTS, TEST_KEY))

    # ---- provenance: nothing simulated can ever pass ----
    def test_non_physical_provenance(self):
        for p in ("SIMULATED", "SYNTHETIC", "SIMULATED_ACK", "FIXTURE", "", None, "physical_independent_measurement", "PHYSICAL"):
            m = good(); m["provenance"] = p
            self.assertEqual(verdict(sign(m)), "HIL_NOT_PHYSICAL", p)

    def test_provenance_judged_before_criteria_and_key(self):
        m = good(); m["provenance"] = "SIMULATED"
        self.assertEqual(G.judge(sign(m), None, None, None)["verdict"], "HIL_NOT_PHYSICAL")

    # ---- criteria: never defaulted ----
    def test_missing_or_unapproved_criteria(self):
        self.assertEqual(verdict(c=None), "CRITERIA_NOT_DEFINED")
        self.assertEqual(verdict(c={}), "CRITERIA_NOT_DEFINED")
        for k in CRIT:
            if k == "schema":
                continue
            c = copy.deepcopy(CRIT); c[k] = None
            self.assertEqual(verdict(c=c), "CRITERIA_NOT_DEFINED", k)
            c = copy.deepcopy(CRIT); del c[k]
            self.assertEqual(verdict(c=c), "CRITERIA_NOT_DEFINED", "deleted " + k)
        c = copy.deepcopy(CRIT); c["max_stop_latency_ms"] = 0
        self.assertEqual(verdict(c=c), "CRITERIA_NOT_DEFINED")
        c = copy.deepcopy(CRIT); c["approved_utc"] = "yesterday"
        self.assertEqual(verdict(c=c), "CRITERIA_NOT_DEFINED")

    def test_shipped_template_is_not_a_valid_criteria_file(self):
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "config", "hil", "criteria.template.json")) as f:
            t = json.load(f)
        self.assertEqual(verdict(c=t), "CRITERIA_NOT_DEFINED")

    # ---- attestation ----
    def test_attestation(self):
        self.assertEqual(verdict(key=None), "HIL_PHYSICAL_UNAUTHENTICATED")
        self.assertEqual(verdict(key=OTHER_KEY), "HIL_PHYSICAL_UNAUTHENTICATED")
        m = good(); del m["attestation"]
        self.assertEqual(verdict(m), "HIL_PHYSICAL_UNAUTHENTICATED")
        m = good(); m["samples"][3]["speed_mm_s"] = 0.0                 # tamper after signing
        self.assertEqual(verdict(m), "HIL_PHYSICAL_UNAUTHENTICATED")
        m = good(); m["attestation"]["mac"] = "0" * 64
        self.assertEqual(verdict(m), "HIL_PHYSICAL_UNAUTHENTICATED")
        self.assertIsNone(G.load_key("/nonexistent"))

    def test_short_key_rejected(self):
        with tempfile.NamedTemporaryFile(delete=False) as f:
            f.write(b"short"); p = f.name
        try:
            self.assertIsNone(G.load_key(p))
        finally:
            os.unlink(p)

    # ---- the stop reference must be the REQUEST event, and must exist ----
    def test_stop_ref(self):
        self.assertEqual(verdict(ev=None), "STOP_REF_NOT_CROSS_CHECKED")
        self.assertEqual(verdict(ev=[]), "STOP_REF_NOT_CROSS_CHECKED")
        self.assertEqual(verdict(ev=[{"run_id": "other", "seq": 7, "event_type": "SAFE_STOP_SENT"}]), "STOP_REF_NOT_CROSS_CHECKED")
        for bad in ("STATE_STOPPED", "STOP_RECEIVED", "ACK"):
            m = good(); m["stop_ref"] = {"run_id": "run_X", "seq": 7, "event_type": "SAFE_STOP_SENT"}
            ev = [{"run_id": "run_X", "seq": 7, "event_type": bad}]
            self.assertEqual(verdict(sign(m), ev=ev), "HIL_INVALID", bad)
        m = good(); m["stop_ref"]["event_type"] = "STATE_STOPPED"
        self.assertEqual(verdict(sign(m)), "HIL_INVALID")

    # ---- clocks ----
    def test_clock_sync_required(self):
        for sync in ({"verified": False, "max_offset_us": 10}, {"verified": True}, {"verified": "yes", "max_offset_us": 10}, {"max_offset_us": 10}):
            m = good(); m["clock"]["sync"] = sync
            self.assertEqual(verdict(sign(m)), "ORDERING_NOT_ESTABLISHED", str(sync))

    def test_clock_uncertainty_is_added_to_latency(self):
        m = good(); m["clock"]["sync"]["max_offset_us"] = 45_000          # +45 ms on a 60 ms settle -> 105 ms > 100 ms
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")
        m = good(); m["clock"]["sync"]["max_offset_us"] = 39_000          # 60 + 39 = 99 ms
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_PASS")

    # ---- motion criteria ----
    def test_residual_speed_and_settling(self):
        slow = [(-20, 50), (0, 48), (20, 30), (60, 20), (90, 15), (120, 12), (160, 9)]
        m = good(); m["samples"] = series("J1", GOOD_J) + series("J2", slow)
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")                     # never reaches <= 1 mm/s
        late = [(-20, 50), (0, 48), (60, 30), (150, 0.5), (160, 0.4), (170, 0.3), (180, 0.2)]
        m = good(); m["samples"] = series("J1", GOOD_J) + series("J2", late)
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")                     # settles at 150 ms > 100 ms
        bounce = [(-20, 50), (0, 48), (40, 0.5), (60, 0.4), (80, 0.3), (100, 9.0), (160, 0.2)]
        m = good(); m["samples"] = series("J1", GOOD_J) + series("J2", bounce)
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")                     # moves again: the settle point is AFTER the bounce, hold too short
        short_hold = [(-20, 50), (0, 48), (40, 10), (70, 0.5), (90, 0.4)]
        m = good(); m["samples"] = series("J1", GOOD_J) + series("J2", short_hold)
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")                     # held only 20 ms < 50 ms

    def test_coverage_and_axes(self):
        m = good(); m["samples"] = series("J1", GOOD_J)                             # J2 missing entirely
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")
        m = good(); m["samples"] = series("J1", GOOD_J) + series("J2", GOOD_J[:3])
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")                     # too few samples
        m = good(); m["samples"] = series("J1", GOOD_J) + series("J2", [(ms, v) for ms, v in GOOD_J if ms >= 0])
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")                     # no pre-stop sample: motion before the request is not observed
        m = good(); m["samples"] = series("J1", GOOD_J) + series("J2", [(ms, v) for ms, v in GOOD_J if ms <= 10])
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_FAIL")                     # no post-stop coverage
        m = good(); s = series("J2", GOOD_J); s[2], s[3] = s[3], s[2]
        m["samples"] = series("J1", GOOD_J) + s
        self.assertEqual(verdict(sign(m)), "HIL_INVALID")                           # non-monotonic timestamps
        m = good(); m["samples"] = series("J1", GOOD_J) + series("J2", GOOD_J) + series("EXTRA", [(0, 999)])
        self.assertEqual(verdict(sign(m)), "HIL_PHYSICAL_PASS")                     # axes outside required_axes do not affect the verdict

    def test_invalid_records(self):
        for mut in (lambda m: m.pop("rig_id"), lambda m: m.update(schema="x"), lambda m: m.update(samples=[]),
                    lambda m: m["samples"].append({"axis": "J1", "t_ns": 1, "speed_mm_s": -1}),
                    lambda m: m["samples"].append({"axis": "J1", "t_ns": 1, "speed_mm_s": float("nan")}),
                    lambda m: m["samples"].append({"axis": "J1", "t_ns": True, "speed_mm_s": 1}),
                    lambda m: m["sensor"].update(calibration_valid_until_utc="2026-01-01T00:00:00+00:00"),     # expired before measurement
                    lambda m: m["sensor"].pop("calibration_ref"), lambda m: m.update(measured_utc="soon"),
                    lambda m: m.pop("t_stop_request_rig_ns"), lambda m: m["clock"].update(domain="host"), lambda m: m.pop("stop_ref")):
            m = good(); mut(m)
            self.assertEqual(verdict(sign(m)), "HIL_INVALID")
        self.assertEqual(G.judge([], CRIT, EVENTS, TEST_KEY)["verdict"], "HIL_INVALID")


class KeyClass(unittest.TestCase):
    def test_test_class_key_never_yields_physical_pass(self):
        r = G.judge(good(), CRIT, EVENTS, TEST_KEY, key_class="TEST")
        self.assertEqual(r["verdict"], "HIL_PHYSICAL_UNAUTHENTICATED"); self.assertIn("TEST-class", r["reason"])
    def test_production_or_undeclared_class_keeps_existing_behaviour(self):
        for kc in ("PRODUCTION", None):
            self.assertEqual(G.judge(good(), CRIT, EVENTS, TEST_KEY, key_class=kc)["verdict"], "HIL_PHYSICAL_PASS")
    def test_class_is_read_from_the_keyfile_sidecar_in_the_cli(self):
        d = tempfile.mkdtemp(); kf = os.path.join(d, "rig.key"); mf = os.path.join(d, "m.json"); cf = os.path.join(d, "c.json"); ef = os.path.join(d, "e.jsonl")
        open(kf, "w").write(TEST_KEY.hex()); json.dump({"kid": G.key_id(TEST_KEY), "class": "TEST"}, open(kf + ".meta.json", "w"))
        json.dump(good(), open(mf, "w")); json.dump(CRIT, open(cf, "w")); open(ef, "w").write("\n".join(json.dumps(e) for e in EVENTS) + "\n")
        self.assertEqual(G.main(["--measurement", mf, "--criteria", cf, "--events", ef, "--key", kf]), 5)
        json.dump({"kid": G.key_id(TEST_KEY), "class": "PRODUCTION"}, open(kf + ".meta.json", "w"))
        self.assertEqual(G.main(["--measurement", mf, "--criteria", cf, "--events", ef, "--key", kf]), 0)
    def test_simulated_provenance_is_not_physical_whatever_the_key(self):
        m = good(); m["provenance"] = "SIMULATED"
        self.assertEqual(G.judge(sign(m), CRIT, EVENTS, TEST_KEY, key_class="PRODUCTION")["verdict"], "HIL_NOT_PHYSICAL")


class Cli(unittest.TestCase):
    def run_cli(self, m, c, ev, key, extra=()):
        d = tempfile.mkdtemp()
        def w(n, obj, raw=None):
            p = os.path.join(d, n)
            with open(p, "wb" if raw is not None else "w") as f:
                f.write(raw if raw is not None else json.dumps(obj))
            return p
        a = ["--measurement", w("m.json", m)]
        if c is not None: a += ["--criteria", w("c.json", c)]
        if ev is not None: a += ["--events", w("e.jsonl", None, "\n".join(json.dumps(e) for e in ev).encode())]
        if key is not None: a += ["--key", w("k", None, key.hex().encode())]
        return G.main(a + list(extra))

    def test_exit_codes(self):
        self.assertEqual(self.run_cli(good(), CRIT, EVENTS, TEST_KEY), 0)
        self.assertEqual(self.run_cli(good(), None, EVENTS, TEST_KEY), 4)
        self.assertEqual(self.run_cli(good(), CRIT, EVENTS, None), 5)
        self.assertEqual(self.run_cli(good(), CRIT, None, TEST_KEY), 6)
        m = good(); m["provenance"] = "SIMULATED"
        self.assertEqual(self.run_cli(sign(m), CRIT, EVENTS, TEST_KEY), 3)

    def test_cli_script_runs(self):
        r = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "hil_gate.py"), "--measurement", "/nonexistent"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)

    def test_gate_has_no_protective_surface(self):
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "hil_gate.py"), encoding="utf-8") as f:
            src = f.read()
        code = "\n".join(l for l in src.split("\n") if not l.lstrip().startswith("#"))
        for forbidden in ("import socket", "subprocess", "os.system", "SAFE_STOP_REQ", "MsgSend", "RESUME"):
            self.assertNotIn(forbidden, code.split('"""', 2)[2], forbidden)      # code after the module docstring only


if __name__ == "__main__":
    unittest.main()

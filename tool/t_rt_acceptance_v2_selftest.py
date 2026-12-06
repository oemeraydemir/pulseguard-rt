#!/usr/bin/env python3
"""Extra tests for tool/rt_acceptance.py (component 4): rt_bench v2 validity, scheduling state, load profile, JSON input.
The pre-existing tests stay in test_pgrt.py (TestRtAcceptanceAndHypervisorModel).  No QNX, no guest; every case is in-memory."""
import json, os, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rt_acceptance as ra  # noqa: E402

V2 = ("=== rt_bench: 100 Hz x 10 s, 0 busy thread(s), SCHED_FIFO=%(fifo)s ===\n"
      "scheduling: requested=%(req)s state=%(state)s policy=SCHED_FIFO prio=56 set_errno=0 mlock=active uid=0 euid=0\n"
      "clock: CLOCK_MONOTONIC res_ns=1 timer_tick_ns=1000000 valid=%(clk)s backwards=0 invalid_reads=0 discontinuities=0\n"
      "load: profile=%(prof)s threads=0 duty_pct=0\n"
      "wake-up latency (us): min 10.0  mean 50.0  p50 40.0  p99 120.0  p99.9 150.0  MAX 200.0\n"
      "p95 90.0 us | stddev (jitter) 5.0 us | max-min 190.0 us\n"
      "samples 1000 | > 500 us: 0 | > 100 us: 3\n"
      "samples_total 1000 invalid %(inv)s (early 0, sleep_errors 0) | status=%(status)s\n")
def txt(**o):
    d = dict(fifo="yes", req="yes", state="ACTIVE", clk="yes", prof="UNLOADED", inv="0", status="COMPLETE"); d.update(o); return V2 % d
CRIT = {"approved": {"approved_by": "TEST-ONLY", "require_sched_fifo": True, "min_samples": 1000, "p99_us_max": 150, "max_us_max": 300, "require_load_profile": "UNLOADED"},
        "proposed": {}}
UNDECIDED = {"approved": None, "proposed": {"require_sched_fifo": True}}

class V2Text(unittest.TestCase):
    def test_extras_are_parsed(self):
        m = ra.parse_rt_bench(txt())
        self.assertEqual((m["invalid_samples"], m["status"], m["sched_state"], m["sched_requested"], m["clock_valid"], m["load_profile"]),
                         (0, "COMPLETE", "ACTIVE", "yes", True, "UNLOADED"))
        self.assertEqual((m["n"], m["sched_fifo"]), (1000, "yes"))
    def test_good_run_passes_only_under_an_approved_criterion(self):
        m = ra.parse_rt_bench(txt())
        self.assertEqual(ra.evaluate(m, CRIT)["verdict"], "PASS")
        self.assertEqual(ra.evaluate(m, UNDECIDED)["verdict"], "ACCEPTANCE_CRITERION_MISSING")
    def test_invalid_samples_void_the_run(self):
        self.assertEqual(ra.evaluate(ra.parse_rt_bench(txt(inv="1")), CRIT)["verdict"], "INVALID_MEASUREMENT")
    def test_non_complete_status_is_invalid(self):
        for st in ("ABORTED", "INVALID"):
            self.assertEqual(ra.evaluate(ra.parse_rt_bench(txt(status=st)), CRIT)["verdict"], "INVALID_MEASUREMENT", st)
    def test_invalid_clock_is_invalid(self):
        self.assertEqual(ra.evaluate(ra.parse_rt_bench(txt(clk="NO")), CRIT)["verdict"], "INVALID_MEASUREMENT")
    def test_refused_or_unrequested_scheduling_fails_and_names_the_state(self):
        for fifo, req, state in (("no", "yes", "REFUSED_EPERM"), ("no", "no", "NOT_REQUESTED"), ("no", "yes", "READBACK_MISMATCH")):
            r = ra.evaluate(ra.parse_rt_bench(txt(fifo=fifo, req=req, state=state)), CRIT)
            self.assertEqual(r["verdict"], "FAIL", state)
            self.assertTrue(any(state in v for v in r["violations"]), state)
    def test_load_profile_mismatch_fails(self):
        r = ra.evaluate(ra.parse_rt_bench(txt(prof="LOADED_BOUNDED_DUTY")), CRIT)
        self.assertEqual(r["verdict"], "FAIL"); self.assertTrue(any("load profile" in v for v in r["violations"]))
    def test_old_output_without_extras_is_still_evaluated(self):
        old = ("=== rt_bench: 100 Hz x 10 s, 0 busy thread(s), SCHED_FIFO=yes ===\nwake-up latency (us): min 1.0  mean 2.0  p50 3.0  p99 4.0  p99.9 5.0  MAX 6.0\n"
               "samples 1000 | > 500 us: 0 | > 100 us: 0\n")
        m = ra.parse_rt_bench(old)
        self.assertIsNone(m["invalid_samples"]); self.assertEqual(ra.validate(m), [])
        c = json.loads(json.dumps(CRIT)); del c["approved"]["require_load_profile"]
        self.assertEqual(ra.evaluate(m, c)["verdict"], "PASS")

class V2Json(unittest.TestCase):
    D = {"schema": "prt_rt_bench/2", "platform": "qnx", "status": "COMPLETE", "busy_threads": 0, "samples_valid": 1000, "samples_invalid": 0,
         "latency_us": {"min": 10.0, "mean": 50.0, "p50": 40.0, "p99": 120.0, "p999": 150.0, "max": 200.0},
         "sched": {"requested": True, "state": "ACTIVE", "fifo_active": True}, "clock": {"valid": True}, "load": {"profile": "UNLOADED"}}
    def test_flatten_and_evaluate(self):
        m = ra.from_v2_json(self.D)
        self.assertEqual((m["n"], m["sched_fifo"], m["load_profile"], m["platform"]), (1000, "yes", "UNLOADED", "qnx"))
        self.assertEqual(ra.evaluate(m, CRIT)["verdict"], "PASS")
    def test_missing_keys_are_not_invented(self):
        m = ra.from_v2_json({"schema": "prt_rt_bench/2"})
        self.assertNotIn("p99_us", m); self.assertEqual(ra.evaluate(m, CRIT)["verdict"], "INVALID_MEASUREMENT")
    def test_cli_json_path_and_exit_codes(self):
        with tempfile.TemporaryDirectory() as td:
            mp, cp = os.path.join(td, "m.json"), os.path.join(td, "c.json")
            json.dump(self.D, open(mp, "w")); json.dump(CRIT, open(cp, "w"))
            self.assertEqual(ra.main([mp, "--criterion", cp]), 0)
            json.dump(UNDECIDED, open(cp, "w"))
            self.assertEqual(ra.main([mp, "--criterion", cp]), 2)
            bad = dict(self.D, samples_invalid=2); json.dump(bad, open(mp, "w"))
            self.assertEqual(ra.main([mp, "--criterion", cp]), 3)

if __name__ == "__main__":
    unittest.main(verbosity=1)

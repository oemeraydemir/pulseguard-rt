import json, os, sys, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lane_acceptance as la

Z = lambda zone, now, mx: {"zone": zone, "lane_now": now, "lane_max": mx}
AP = {"approved": {"approved_by": "owner", "model": "bounded_queue", "capacity": 4}}


class TestLaneAcceptance(unittest.TestCase):
    def test_shipped_criterion_is_the_owner_approved_bounded_queue(self):
        # The owner decision of 2026-12-01 replaced the previous "undecided" state: the shipped file must now carry a usable
        # approved block, and its capacity must equal the CONFIGURED lane depth in the cell model rather than an invented number.
        c = json.load(open(la.DEFAULT))
        self.assertIsNotNone(c["approved"])
        self.assertEqual(la._approved_problems(c["approved"]), [])
        self.assertEqual(c["approved"]["model"], "bounded_queue")
        src = open(os.path.join(os.path.dirname(la.DEFAULT), "..", "..", "src", "sorting_pipeline.h"), encoding="utf-8", errors="replace").read()
        import re
        self.assertEqual(int(re.search(r"#define\s+SP_LANE_CAP\s+(\d+)", src).group(1)), c["approved"]["capacity"],
                         "approved capacity must be the configured SP_LANE_CAP, not an invented value")
        self.assertEqual(la.evaluate([Z(1, c["approved"]["capacity"], c["approved"]["capacity"])], c)["verdict"], "PASS")
        self.assertEqual(la.evaluate([Z(1, 0, c["approved"]["capacity"] + 1)], c)["verdict"], "FAIL")

    def test_parse_diag_lines(self):
        t = "Z0 zone=1 lane_now=0 lane_max=2 amr_state=0 cargo=0\nnoise\nZ1 zone=2 lane_now=1 lane_max=1 amr_state=0"
        self.assertEqual([z["zone"] for z in la.parse(t)], [1, 2])

    def test_invalid_measurements(self):
        for z in ([], [Z(1, 2, 1)], [Z(1, -1, 1)], [Z(1, 0, 1), Z(1, 0, 1)], [{"zone": 1}], [Z(1, True, 1)]):
            self.assertEqual(la.evaluate(z, AP)["verdict"], "INVALID_MEASUREMENT", z)

    def test_pass_fail_with_approved_model(self):
        self.assertEqual(la.evaluate([Z(1, 0, 4)], AP)["verdict"], "PASS")
        r = la.evaluate([Z(1, 0, 5)], AP); self.assertEqual(r["verdict"], "FAIL"); self.assertTrue(r["violations"])

    def test_unusable_approved_blocks(self):
        for ap in ({"approved_by": "", "model": "bounded_queue", "capacity": 4}, {"approved_by": "o", "model": "x", "capacity": 4},
                   {"approved_by": "o", "model": "bounded_queue", "capacity": 0}, {"approved_by": "o", "model": "handoff_register", "capacity": 3}):
            self.assertEqual(la.evaluate([Z(1, 0, 1)], {"approved": ap})["verdict"], "ACCEPTANCE_MODEL_MISSING")

class TestLaneAcceptanceStaleAndBounds(unittest.TestCase):
    def test_stale_measurement_is_never_acceptance_even_with_an_approved_model(self):
        for st in (True, 1, "yes"):
            z = dict(Z(1, 0, 1), stale=st)
            r = la.evaluate([z], AP)
            self.assertEqual(r["verdict"], "INVALID_MEASUREMENT"); self.assertTrue(any("stale" in p for p in r["problems"]))
        self.assertEqual(la.evaluate([dict(Z(1, 0, 1), stale=False)], AP)["verdict"], "PASS")     # explicit fresh is fine
        self.assertEqual(la.evaluate([dict(Z(1, 0, 1), stale=None)], AP)["verdict"], "PASS")

    def test_one_stale_zone_poisons_the_whole_measurement(self):
        r = la.evaluate([Z(1, 0, 1), dict(Z(2, 0, 1), stale=True), Z(3, 0, 1)], AP)
        self.assertEqual(r["verdict"], "INVALID_MEASUREMENT")

    def test_capacity_boundary_is_exact(self):
        self.assertEqual(la.evaluate([Z(1, 4, 4)], AP)["verdict"], "PASS")                  # == capacity passes
        self.assertEqual(la.evaluate([Z(1, 4, 5)], AP)["verdict"], "FAIL")                  # capacity + 1 fails
        self.assertEqual(la.evaluate([Z(1, 0, 4), Z(2, 0, 5)], AP)["verdict"], "FAIL")      # ONE violating zone fails the lot

    def test_handoff_register_capacity_one(self):
        reg = {"approved": {"approved_by": "owner", "model": "handoff_register", "capacity": 1}}
        self.assertEqual(la.evaluate([Z(1, 1, 1)], reg)["verdict"], "PASS")
        self.assertEqual(la.evaluate([Z(1, 1, 2)], reg)["verdict"], "FAIL")

    def test_result_is_always_labelled_model_data_and_never_invents_a_model(self):
        for crit in ({}, {"approved": None}, {"approved": {}}, {"approved": "yes"}):
            r = la.evaluate([Z(1, 0, 1)], crit)
            self.assertEqual(r["verdict"], "ACCEPTANCE_MODEL_MISSING"); self.assertIn("not plant evidence", r["scope"])

    def test_malformed_json_measurement_types(self):
        for z in ([{"zone": "1", "lane_now": 0, "lane_max": 1}], [{"zone": 1, "lane_now": 0.5, "lane_max": 1}], [None], ["x"], "notalist"):
            self.assertEqual(la.evaluate(z, AP)["verdict"], "INVALID_MEASUREMENT")


if __name__ == "__main__":
    unittest.main()

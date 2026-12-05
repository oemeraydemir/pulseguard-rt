#!/usr/bin/env python3
"""Tests for tool/check_submission_claims.py (self-contained: builds small document trees in a temp dir)."""
import json, os, shutil, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_submission_claims as cc  # noqa: E402

COUNTS = {"COMPLETE": [3, 5, 6, 7, 12, 13, 15], "INCOMPLETE": [1, 2, 4, 8, 9, 10, 11], "BLOCKED": [14], "FAILED": [], "NOT_VERIFIED": []}
STAGES = [("S%02d_x" % i, "PASS") for i in range(25)] + [("S90_a", "BLOCKED"), ("S91_b", "BLOCKED"), ("S92_c", "BLOCKED"), ("S93_d", "SKIPPED")]


def devpost(master="master_X", complete="3 a, 5 b, 6 c, 7 d, 12 e, 13 f, 15 g", extra="", stage="29 stage records, 0 FAILED (25 PASS, 3 BLOCKED, 1 SKIPPED)", qnx="not on QNX"):
    return ("## Status of the 15 planned components\n\nSource: `CIKAN/%s`: %s.\n\n| Status | Components | Meaning |\n|---|---|---|\n"
            "| COMPLETE (%d) | %s | m |\n| Software verified, held open (7) | 1, 2, 4, 8, 9, 10, 11 | m |\n| BLOCKED (1) | 14 QNX Hypervisor | m |\n\n"
            "Component 14 is BLOCKED. SIMULATION scope runs on the host, %s. The PKI is DEMO class.\n\n"
            "## What is intentionally *not* claimed\n\n- no physical hardware\n%s\n") % (master, stage, len(cc.ids(complete.replace(" a", "").replace(" b", "").replace(" c", "").replace(" d", "").replace(" e", "").replace(" f", "").replace(" g", ""))), complete, qnx, extra)


class T(unittest.TestCase):
    def tree(self, dev=None, counts=COUNTS, stages=STAGES, master="master_X", extra_docs=None):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        os.makedirs(os.path.join(d, "submission")); os.makedirs(os.path.join(d, "CIKAN", master))
        with open(os.path.join(d, "submission", "DEVPOST.md"), "w") as f:
            f.write(dev if dev is not None else devpost())
        with open(os.path.join(d, "CIKAN", master, "SUMMARY.md"), "w") as f:
            f.write("Counts (denominator 15): %s\n\n| Stage | Status |\n|---|---|\n" % json.dumps(counts) + "\n".join("| %s | %s | 0 |" % s for s in stages) + "\n")
        for k, v in (extra_docs or {}).items():
            os.makedirs(os.path.dirname(os.path.join(d, k)), exist_ok=True)
            with open(os.path.join(d, k), "w") as f:
                f.write(v)
        return d

    def test_consistent_documents_pass(self):
        self.assertEqual(cc.check(self.tree()), [])

    def test_wrong_complete_count_is_caught(self):
        c = dict(COUNTS); c["COMPLETE"] = [3, 5, 6, 7, 12, 13]; c["INCOMPLETE"] = COUNTS["INCOMPLETE"] + [15]
        p = cc.check(self.tree(counts=c))
        self.assertTrue(any("COMPLETE" in x for x in p) and any("held open" in x for x in p), p)

    def test_same_count_but_different_components_is_caught(self):
        p = cc.check(self.tree(dev=devpost(complete="3 a, 5 b, 6 c, 7 d, 12 e, 13 f, 14 g")))
        self.assertTrue(any("COMPLETE" in x for x in p), p)

    def test_stale_master_citation_is_caught(self):
        p = cc.check(self.tree(dev=devpost(master="master_OLD"), master="master_NEW"))
        self.assertTrue(any("master_OLD" in x and "master_NEW" in x for x in p), p)

    def test_stage_counts_must_match(self):
        p = cc.check(self.tree(dev=devpost(stage="29 stage records, 0 FAILED (26 PASS, 2 BLOCKED, 1 SKIPPED)")))
        self.assertTrue(any("stage counts" in x for x in p), p)

    def test_failed_component_in_master_is_caught(self):
        c = dict(COUNTS); c["FAILED"] = [8]
        self.assertTrue(any("FAILED components" in x for x in cc.check(self.tree(counts=c))))

    def test_overclaims_are_caught(self):
        for bad in ("All of it works: 15/15.", "We reached all 15 components complete.", "Hard-real-time guarantee on target.",
                    "The cell was physically verified.", "The design is IEC 61508 certified."):
            p = cc.check(self.tree(dev=devpost(extra=bad)))
            self.assertTrue(any("over-claim" in x for x in p), (bad, p))

    def test_negated_statements_are_allowed(self):
        ok = "There is no hard-real-time guarantee, and nothing was physically verified; the design is not IEC 61508 certified."
        self.assertEqual(cc.check(self.tree(dev=devpost(extra=ok))), [])

    def test_missing_disclaimers_are_caught(self):
        p = cc.check(self.tree(dev=devpost(qnx="on the host")))
        self.assertTrue(any("not on QNX" in x for x in p), p)

    def test_overclaim_in_other_documents_is_caught(self):
        p = cc.check(self.tree(extra_docs={"README.md": "PulseGuard: 15/15 done.\n"}))
        self.assertTrue(any("README.md" in x and "over-claim" in x for x in p), p)

    def test_claim_that_the_virtual_plc_runs_on_qnx_needs_a_guest_result(self):
        claim = "The virtual PLC runs on QNX 8.0."
        self.assertTrue(any("runs on QNX" in x or "QNX_GUEST_OBSERVED" in x for x in cc.check(self.tree(dev=devpost(extra=claim)))))
        d = self.tree(dev=devpost(extra=claim))
        good = {"schema": "pulseguard.vplc_probe/1", "evidence_class": "VIRTUAL_PLC_SYNTHETIC", "result": "PASS", "checks": 12, "failed": 0,
                "uname": {"sysname": "QNX", "release": "8.0.0", "machine": "x86_64"}, "log": [{"pass": True, "text": "c"}] * 12}
        os.makedirs(os.path.join(d, "evidence", "vplc_guest", "r1"))
        guest_result = os.path.join(d, "evidence", "vplc_guest", "r1", "vplc_guest_check.json")
        with open(guest_result, "w") as f:
            json.dump(good, f)
        self.assertEqual(cc.check(d), [])                                   # QNX result present -> the claim is allowed
        host = dict(good); host["uname"] = {"sysname": "Linux", "release": "6", "machine": "x86_64"}
        with open(guest_result, "w") as f:
            json.dump(host, f)
        self.assertTrue(cc.check(d))                                        # a Linux result is not QNX evidence
        self.assertEqual(cc.check(self.tree(dev=devpost(extra="The virtual PLC does not run on QNX; it is a host simulation."))), [])

    def test_missing_devpost_is_reported(self):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        self.assertEqual(cc.check(d), ["submission/DEVPOST.md is missing"])


if __name__ == "__main__":
    unittest.main(verbosity=1)

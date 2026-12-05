#!/usr/bin/env python3
"""Stage-separation tests for the orchestrator (tool/pg_master.py).

What is asserted here is the structure of the *claims*, not a QNX run:

  * every stage has a handler, and no two stages share one (S09/S10 used to);
  * S09 (deployment preparation) and S10 (process startup) are different functions with different
    evidence, so a prepared file set can never make startup pass;
  * S09 records a deploy manifest even when the target is down, and reports BLOCKED — never PASS —
    because nothing was transferred;
  * S17_hypervisor derives its verdict from its sub-stages and cannot return PASS while any of them
    is missing (it had no handler at all before 2026-12-02).

No target is contacted.  These are host-side checks of the orchestrator's own logic.
"""
import json
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import pg_master as P  # noqa: E402


class TestStageWiring(unittest.TestCase):
    def test_every_stage_has_a_handler(self):
        missing = [s for s in P.STAGES if s not in P.STAGE_FUNCS]
        self.assertEqual(missing, [], "stages without a handler can only ever be BLOCKED by a capability gate")

    def test_no_two_stages_share_a_handler(self):
        seen = {}
        for stage, fn in P.STAGE_FUNCS.items():
            seen.setdefault(fn.__name__, []).append(stage)
        shared = {f: s for f, s in seen.items() if len(s) > 1}
        self.assertEqual(shared, {}, "stages sharing one handler cannot have independent evidence")

    def test_s09_and_s10_are_independent(self):
        self.assertIsNot(P.STAGE_FUNCS["S09_deploy"], P.STAGE_FUNCS["S10_process_startup"])
        self.assertEqual(P.STAGE_FUNCS["S09_deploy"].__name__, "stage_deploy_prepare")
        self.assertEqual(P.STAGE_FUNCS["S10_process_startup"].__name__, "stage_process_startup")

    def test_s10_still_depends_on_s09(self):
        """Separation must not remove the safety-critical dependency gate."""
        self.assertIn("S09_deploy", P.STAGES["S10_process_startup"][1])


class TestS09Preparation(unittest.TestCase):
    def test_s09_records_a_manifest_and_blocks_without_a_guest(self):
        ctx = {"caps": {"python": True, "guest": False}, "why": {"guest": "test: no target"}}
        status, detail = P.STAGE_FUNCS["S09_deploy"](ctx)
        self.assertEqual(status, "BLOCKED", "preparation must never PASS when nothing was transferred")
        self.assertFalse(detail["transfer_ok"])
        self.assertTrue(detail["host_preparation_verified"])
        self.assertTrue(os.path.isfile(detail["manifest"]), detail["manifest"])
        man = json.load(open(detail["manifest"], encoding="utf-8"))
        self.assertEqual(sorted(man["binaries"]), sorted(["sensor_sim", "rt_controller", "safe_state_manager",
                                                          "virtual_cell", "telemetry_bridge"]))
        for p, b in man["binaries"].items():
            self.assertTrue(os.path.isfile(b["path"]), b["path"])
            self.assertEqual(b["sha256"], P._deploy_artifacts().sha256_file(b["path"]))
        self.assertFalse(man["stale_src_artifact"]["used"])

    def test_s09_manifest_never_points_into_src(self):
        ctx = {"caps": {"python": True, "guest": False}, "why": {"guest": "test: no target"}}
        _status, detail = P.STAGE_FUNCS["S09_deploy"](ctx)
        for p, b in detail["manifest_binaries"].items():
            self.assertNotIn(os.sep + "src" + os.sep, os.path.abspath(b["path"]), p)


class TestS17Aggregate(unittest.TestCase):
    def test_hypervisor_stage_has_a_handler_and_cannot_pass_without_a_product(self):
        self.assertIn("S17_hypervisor", P.STAGE_FUNCS)
        ctx = {"caps": {"python": True}, "why": {}}
        status, detail = P.STAGE_FUNCS["S17_hypervisor"](ctx)
        self.assertIn(status, ("BLOCKED", "FAIL"), "no hypervisor product is installed; PASS is impossible")
        self.assertEqual(detail["aggregate"], status)
        self.assertIn("sub_stages", detail)
        self.assertTrue(detail["prerequisites_missing"], "a truthful BLOCKED must name what is missing")
        self.assertFalse(detail["claims"]["physical_isolation_proven"])
        self.assertFalse(detail["claims"]["guest_service_ready"])


class TestVerifiedBuildSelection(unittest.TestCase):
    def test_verified_build_is_a_recorded_build_of_this_tree(self):
        bdir, info = P._verified_build("x86_64")
        self.assertTrue(bdir, "no verified build found for the current tree: %r" % info)
        self.assertTrue(os.path.isfile(os.path.join(bdir, "BUILD_IDENTITY.json")))
        self.assertEqual(info["sources_verified"], len(P._deploy_artifacts().src_inputs(os.path.join(P.REPO, "src"))))
        self.assertTrue(os.path.basename(bdir)[:8].isdigit(), "stamp must look like a timestamp, not a literal name")

    def test_no_stage_uses_the_old_mtime_selector(self):
        """Parsed, not grepped: prose/docstrings may mention the old name, code may not use it."""
        import ast
        with open(os.path.join(HERE, "pg_master.py"), encoding="utf-8") as f:
            tree = ast.parse(f.read())
        used = [n for n in ast.walk(tree) if isinstance(n, ast.Name) and n.id == "_latest_build"]
        self.assertEqual(used, [], "the mtime-based selector must not come back")
        self.assertTrue(any(isinstance(n, ast.Name) and n.id == "_verified_build" for n in ast.walk(tree)))


if __name__ == "__main__":
    unittest.main(verbosity=2)

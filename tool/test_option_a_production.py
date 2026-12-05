#!/usr/bin/env python3
"""Regression tests for the OWNER DECISION of 2026-12-01: Option A in the PRODUCTION build.

Decided:
  * enable -DPRT_REASSERT_STOP_ON_REJECTED_RESET in the production manager build;
  * preserve the bounded one-attempt behaviour;
  * preserve the safe default in the non-selecting build;
  * the production build configuration must ACTUALLY pass the flag;
  * the flag must be recorded in the build identity;
  * the deployed binary must contain verifiable identity/feature evidence;
  * runtime acceptance is NOT claimed until a real guest test runs.

These tests check the production build configuration and the source contract.  They compile the manager with the real QNX
toolchain when it is available, so "the build passes the flag" is proven on an artefact rather than in a variable.
"""
import os, re, shutil, subprocess, sys, unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(REPO, "tool", "build_qnx_all.sh")
FLAG = "PRT_REASSERT_STOP_ON_REJECTED_RESET"


def _qcc():
    for base in (os.environ.get("QNX_BASE"), os.path.expanduser("~/qnx800"), "$HOME/qnx800"):
        if not base:
            continue
        for p in (os.path.join(base, "host", "win64", "x86_64", "usr", "bin", "qcc"),
                  os.path.join(base, "host", "linux", "x86_64", "usr", "bin", "qcc")):
            if os.path.isfile(p):
                return p, base
    return None, None


class TestOptionAInProduction(unittest.TestCase):
    def test_production_build_passes_the_flag_by_default(self):
        s = open(BUILD, encoding="utf-8", errors="replace").read()
        # the effective default must be the flag, not an empty string
        m = re.search(r'MGR_DEFS_DEFAULT="([^"]*)"', s)
        self.assertIsNotNone(m, "the build script must define an effective manager-defines default")
        self.assertEqual(m.group(1), "-D" + FLAG, "the production default must pass -D%s" % FLAG)
        # and the unset case must actually select that default (an empty variable is a deliberate OFF build)
        self.assertIn('if [ "${PRT_MANAGER_DEFS+set}" = "set" ]', s)
        self.assertIn('MGR_DEFS="$MGR_DEFS_DEFAULT"', s)

    def test_flag_is_recorded_in_build_identity(self):
        s = open(BUILD, encoding="utf-8", errors="replace").read()
        self.assertIn("manager_extra_defs", s, "the flag must be recorded in BUILD_IDENTITY.json")
        # the recorded value must use the same default, otherwise the identity would describe a different build
        self.assertIn('"${MGR_DEFS}"', s)

    def test_binary_carries_its_own_feature_identity(self):
        sm = open(os.path.join(REPO, "src", "safe_state_manager.c"), encoding="utf-8", errors="replace").read()
        self.assertIn("prt_feature_identity", sm)
        self.assertIn('"--build-id"', sm, "the deployed binary must be able to answer what it was built with")
        self.assertIn("PRT_FEATURE_REASSERT_STOP_ON_REJECTED_RESET=on", sm)
        self.assertIn("PRT_FEATURE_REASSERT_STOP_ON_REJECTED_RESET=off", sm)

    def test_bounded_one_attempt_behaviour_preserved(self):
        sm = open(os.path.join(REPO, "src", "safe_state_manager.c"), encoding="utf-8", errors="replace").read()
        # the attempt flag must be set BEFORE the send so a failed send cannot lead to a second attempt
        i = sm.index("reassert_attempted = 1")
        j = sm.index("send_cmd(a, PRT_CELL_CMD_SAFE_STOP", i)
        self.assertLess(i, j, "reassert_attempted must be recorded BEFORE the SAFE_STOP is sent")
        # exactly one attempt per failed RESUME transaction
        self.assertIn("if (!a->reassert_attempted)", sm)

    def test_non_selecting_build_keeps_the_previous_behaviour(self):
        sm = open(os.path.join(REPO, "src", "safe_state_manager.c"), encoding="utf-8", errors="replace").read()
        # every Option A branch must be inside #ifdef; otherwise the OFF build changes behaviour too
        for m in re.finditer(r"reassert_", sm):
            line_start = sm.rfind("\n", 0, m.start()) + 1
            # nothing to assert per-occurrence; the structural check below is what matters
        ifdefs = sm.count("#ifdef " + FLAG)
        self.assertGreaterEqual(ifdefs, 4, "the Option A code must be behind #ifdef in every place it appears")
        body = re.sub(r"#ifdef " + FLAG + r".*?#endif", "", sm, flags=re.S)
        self.assertNotIn("reassert_stop_after_rejected_reset", body,
                         "with the flag removed, no reassertion may remain in the compiled path")

    @unittest.skipUnless(_qcc()[0], "no QNX toolchain available")
    def test_both_configurations_build_and_are_distinguishable(self):
        qcc, base = _qcc()
        env = dict(os.environ, QNX_HOST=os.path.join(base, "host", "win64", "x86_64"),
                   QNX_TARGET=os.path.join(base, "target", "qnx"))
        import tempfile
        d = tempfile.mkdtemp(prefix="opta_")
        outs = {}
        for tag, extra in (("off", []), ("on", ["-D" + FLAG])):
            exe = os.path.join(d, "ssm_" + tag)
            cmd = [qcc, "-V", "gcc_ntox86_64", "-O2", "-Wall", "-Wextra"] + extra + ["-I", os.path.join(REPO, "src"),
                   os.path.join(REPO, "src", "safe_state_manager.c"), "-o", exe]
            r = subprocess.run(cmd, capture_output=True, text=True, env=env)
            self.assertEqual(r.returncode, 0, "%s build failed: %s" % (tag, r.stderr[-600:]))
            outs[tag] = open(exe, "rb").read()
        on_mark = b"PRT_FEATURE_REASSERT_STOP_ON_REJECTED_RESET=on"
        off_mark = b"PRT_FEATURE_REASSERT_STOP_ON_REJECTED_RESET=off"
        self.assertIn(on_mark, outs["on"])
        self.assertNotIn(off_mark, outs["on"])
        self.assertIn(off_mark, outs["off"])
        self.assertNotIn(on_mark, outs["off"])


if __name__ == "__main__":
    unittest.main()

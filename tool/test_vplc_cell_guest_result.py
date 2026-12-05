"""Tests for the virtual_cell <-> Virtual PLC guest-result classifier and binary binding."""
import json, os, shutil, subprocess, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import check_vplc_cell_guest_result as cg

H1, H2 = "a" * 64, "b" * 64


def good(sysname="QNX"):
    return {"schema": cg.SCHEMA, "result": "PASS", "checks": 13, "failed": 0,
            "uname": {"sysname": sysname, "release": "8.0.0", "machine": "x86pc"},
            "evidence_class": cg.EVIDENCE, "log": [{"pass": True, "check": "c%d" % i, "detail": ""} for i in range(13)]}


class Classify(unittest.TestCase):
    def test_qnx_guest_only_for_qnx_pass(self):
        self.assertEqual(cg.classify(good())[0], "QNX_GUEST_OBSERVED")
        self.assertEqual(cg.classify(good("Linux"))[0], "HOST_ONLY")
        self.assertEqual(cg.classify(good("qnx"))[0], "HOST_ONLY")

    def test_failed_and_ill_formed_never_count(self):
        d = good(); d["result"] = "FAIL"; d["failed"] = 1
        self.assertEqual(cg.classify(d)[0], "FAILED")
        d = good(); d["log"][4]["pass"] = False
        self.assertEqual(cg.classify(d)[0], "INVALID")
        d = good(); d["checks"] = 5; d["log"] = d["log"][:5]
        self.assertEqual(cg.classify(d)[0], "INVALID")
        d = good(); d["evidence_class"] = "PHYSICAL"
        self.assertEqual(cg.classify(d)[0], "INVALID")
        d = good(); d["schema"] = "x"
        self.assertEqual(cg.classify(d)[0], "INVALID")


class Binding(unittest.TestCase):
    def mk(self, guest, build=None, sums=None):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        with open(os.path.join(d, "vplc_cell_guest_hashes.txt"), "w") as f:
            f.write(guest)
        if build is not None:
            with open(os.path.join(d, "BUILD_IDENTITY.json"), "w") as f:
                json.dump({"binaries": {"virtual_cell": H1}}, f)
        if sums is not None:
            with open(os.path.join(d, "vplc_SHA256SUMS.txt"), "w") as f:
                f.write("%s  virtual_plc\n" % H2)
        return d

    def test_bound_when_guest_hashes_match_build(self):
        d = self.mk("%s  virtual_cell\n%s  virtual_plc\n" % (H1, H2), H1, True)
        self.assertEqual(cg.binding(os.path.join(d, "r.json"), os.path.join(d, "BUILD_IDENTITY.json"),
                                    os.path.join(d, "vplc_SHA256SUMS.txt"))[0], "BOUND")

    def test_mismatch_when_guest_ran_another_binary(self):
        d = self.mk("%s  virtual_cell\n%s  virtual_plc\n" % ("c" * 64, H2), H1, True)
        v, why = cg.binding(os.path.join(d, "r.json"), os.path.join(d, "BUILD_IDENTITY.json"),
                            os.path.join(d, "vplc_SHA256SUMS.txt"))
        self.assertEqual(v, "MISMATCH"); self.assertIn("virtual_cell", why)

    def test_unbound_when_guest_hashes_missing(self):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        self.assertEqual(cg.binding(os.path.join(d, "r.json"))[0], "UNBOUND")

    def test_cli_require_bound(self):
        d = self.mk("%s  virtual_cell\n%s  virtual_plc\n" % (H1, H2), H1, True)
        p = os.path.join(d, "r.json")
        with open(p, "w") as f:
            json.dump(good(), f)
        exe = [sys.executable, os.path.join(HERE, "check_vplc_cell_guest_result.py"), p]
        r = subprocess.run(exe + ["--require-bound"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0); self.assertIn("binding BOUND", r.stdout)
        os.remove(os.path.join(d, "vplc_cell_guest_hashes.txt"))
        r = subprocess.run(exe + ["--require-bound"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 3); self.assertIn("binding UNBOUND", r.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=1)

#!/usr/bin/env python3
"""Tests for tool/source_manifest.py (host only)."""
import os, shutil, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import source_manifest as SM


def mk(root, files):
    for rel, data in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(data)


BASE = {"src/a.c": b"int a;\n", "tool/t.py": b"print(1)\n", "config/c.json": b"{}\n", "README.md": b"hi\n"}


class T(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.e = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.d, ignore_errors=True)
        shutil.rmtree(self.e, ignore_errors=True)

    def test_same_tree_same_hash(self):
        mk(self.d, BASE); mk(self.e, BASE)
        self.assertEqual(SM.compute(self.d)["tree_sha256"], SM.compute(self.e)["tree_sha256"])

    def test_crlf_and_lf_agree(self):
        mk(self.d, BASE)
        mk(self.e, {k: v.replace(b"\n", b"\r\n") for k, v in BASE.items()})
        self.assertEqual(SM.compute(self.d)["tree_sha256"], SM.compute(self.e)["tree_sha256"])

    def test_one_byte_change_detected(self):
        mk(self.d, BASE)
        mk(self.e, dict(BASE, **{"src/a.c": b"int b;\n"}))
        a, b = SM.compute(self.d), SM.compute(self.e)
        self.assertNotEqual(a["tree_sha256"], b["tree_sha256"])
        self.assertEqual(SM.diff(a, b)["changed"], ["src/a.c"])

    def test_added_and_removed_file_detected(self):
        mk(self.d, BASE)
        mk(self.e, dict(BASE, **{"src/new.h": b"x\n"}))
        self.assertEqual(SM.diff(SM.compute(self.d), SM.compute(self.e))["only_in_b"], ["src/new.h"])

    def test_build_output_and_evidence_are_excluded(self):
        mk(self.d, BASE)
        mk(self.e, dict(BASE, **{"build/x.c": b"junk", "evidence/r.json": b"{}", "src/a.o": b"\0\1"}))
        self.assertEqual(SM.compute(self.d)["tree_sha256"], SM.compute(self.e)["tree_sha256"])

    def test_verify_roundtrip(self):
        mk(self.d, BASE)
        out = os.path.join(self.e, "m.json")
        self.assertEqual(SM.main(["--root", self.d, "--write", out]), 0)
        self.assertEqual(SM.main(["--root", self.d, "--verify", out]), 0)
        mk(self.d, {"src/a.c": b"int tampered;\n"})
        self.assertEqual(SM.main(["--root", self.d, "--verify", out]), 1)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for deploy-artifact selection (tool/deploy_artifacts.py).

These tests use REAL files and REAL hashes in a temporary tree.  Nothing about the selection logic
is mocked: the module is asked to choose between directories that actually exist and to hash bytes
that are actually on disk, which is the only way a "stale artifact cannot be selected" claim means
anything.

Scope: host-side selection.  A PASS here proves which bytes *would* be deployed; it proves nothing
about a QNX target, and no test in this file connects to one.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import deploy_artifacts as D  # noqa: E402

REPO = os.path.abspath(os.path.join(HERE, ".."))
STAMP_NEW = "20261202T0001"
STAMP_OLD = "20261201T0001"


def fake_elf(e_machine=62, filler=b"QNX-ELF-BODY"):
    """A 64-bit little-endian ELF header with the given e_machine, plus filler bytes.
    Layout: e_ident[16] | e_type[2] | e_machine[2] | zero padding | filler."""
    e_ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8        # 16 bytes exactly
    head = bytearray(e_ident + bytes([2, 0]))                      # e_type = ET_EXEC
    head += bytes([e_machine & 0xFF, (e_machine >> 8) & 0xFF])     # e_machine at offset 18
    return bytes(head) + b"\x00" * 42 + filler


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    return path


def make_build(root, stamp, src_files, *, all_built=True, binary_bodies=None, source_hashes=None,
               e_machine=62):
    """Create build/qnx-cross/x86_64/<stamp>/ with five binaries + BUILD_IDENTITY.json."""
    bdir = os.path.join(root, "build", "qnx-cross", "x86_64", stamp)
    bodies = binary_bodies or {}
    binaries = {}
    for p in D.PROCS:
        body = bodies.get(p, fake_elf(e_machine, filler=("%s-%s" % (stamp, p)).encode()))
        write(os.path.join(bdir, p), body)
        binaries[p] = D.sha256_file(os.path.join(bdir, p))
    ident = {
        "schema": D.SCHEMA_IDENTITY,
        "arch": "x86_64",
        "qcc_variant": "-Vgcc_ntox86_64",
        "stamp": stamp,
        "git_commit": "UNAVAILABLE",
        "toolchain": {"qcc_version_line": "test"},
        "sources": source_hashes if source_hashes is not None else dict(src_files),
        "binaries": binaries,
        "all_processes_built": all_built,
    }
    write(os.path.join(bdir, "BUILD_IDENTITY.json"), json.dumps(ident, indent=1).encode())
    return bdir, ident


class Base(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="deployart_")
        self.addCleanup(shutil.rmtree, self.root, True)
        self.src = os.path.join(self.root, "src")
        write(os.path.join(self.src, "safe_state_manager.c"), b"/* manager */\n")
        write(os.path.join(self.src, "prt_proto.h"), b"/* proto */\n")
        self.src_hashes = D.src_inputs(self.src)

    def tree_with_current_build(self, stamp=STAMP_NEW, **kw):
        return make_build(self.root, stamp, self.src_hashes, **kw)


class TestSelection(Base):
    def test_selects_current_build_and_records_manifest(self):
        bdir, ident = self.tree_with_current_build()
        res = D.select(self.root)
        self.assertTrue(res["ok"], res["rejected"])
        self.assertEqual(os.path.abspath(bdir), os.path.abspath(res["selected"]["build_dir"]))
        man = D.build_manifest(self.root, res)
        self.assertEqual(man["schema"], D.SCHEMA_MANIFEST)
        self.assertEqual(man["stamp"], STAMP_NEW)
        self.assertEqual(man["identity_sha256"], D.sha256_file(os.path.join(bdir, "BUILD_IDENTITY.json")))
        self.assertTrue(man["sources_verified"]["all_match"])
        self.assertEqual(sorted(man["binaries"]), sorted(D.PROCS))
        for p, b in man["binaries"].items():
            self.assertEqual(b["sha256"], ident["binaries"][p])
            self.assertEqual(b["e_machine"], 62)
            self.assertGreater(b["bytes"], 0)
            self.assertTrue(b["path"].endswith(p))
            self.assertNotIn(os.sep + "src" + os.sep, os.path.abspath(b["path"]))
        self.assertEqual(man["selection_rule"], res["selected"]["selection_rule"])

    def test_newer_drifted_build_does_not_win_over_older_matching_build(self):
        """The newest directory must not win by mtime if its sources no longer match the tree."""
        drifted = dict(self.src_hashes)
        drifted["safe_state_manager.c"] = "0" * 64          # build made from different sources
        make_build(self.root, STAMP_NEW, self.src_hashes, source_hashes=drifted)
        good, _ = make_build(self.root, STAMP_OLD, self.src_hashes)
        res = D.select(self.root)
        self.assertTrue(res["ok"], res["rejected"])
        self.assertEqual(os.path.abspath(good), os.path.abspath(res["selected"]["build_dir"]))
        self.assertEqual(res["selected"]["stamp"], STAMP_OLD)
        self.assertEqual(len(res["rejected"]), 1)
        self.assertTrue(any("source drift" in r for r in res["rejected"][0]["reasons"]))

    def test_literal_stamp_dir_never_outranks_a_timestamp(self):
        make_build(self.root, "LIVE_FIX_20261128", self.src_hashes)
        good, _ = make_build(self.root, STAMP_NEW, self.src_hashes)
        res = D.select(self.root)
        self.assertTrue(res["ok"], res["rejected"])
        self.assertEqual(os.path.abspath(good), os.path.abspath(res["selected"]["build_dir"]))


class TestStaleSrcArtifactCannotBeUsed(Base):
    def test_stale_src_elf_is_never_selected(self):
        """A prebuilt ELF in src/ must not become the deploy source, even when it exists and is a
        valid ELF for the target."""
        stale = write(os.path.join(self.src, "safe_state_manager"), fake_elf(filler=b"STALE-2026-11-29"))
        bdir, _ = self.tree_with_current_build()
        res = D.select(self.root)
        self.assertTrue(res["ok"])
        man = D.build_manifest(self.root, res)
        deployed = os.path.abspath(man["binaries"]["safe_state_manager"]["path"])
        self.assertEqual(os.path.abspath(os.path.join(bdir, "safe_state_manager")), deployed)
        self.assertNotEqual(os.path.abspath(stale), deployed)
        self.assertNotEqual(man["binaries"]["safe_state_manager"]["sha256"], D.sha256_file(stale))
        self.assertTrue(man["stale_src_artifact"]["present"])
        self.assertFalse(man["stale_src_artifact"]["used"])
        self.assertEqual(man["stale_src_artifact"]["sha256"], D.sha256_file(stale))

    def test_src_elf_is_not_part_of_the_source_input_set(self):
        """The extension-less ELF in src/ must not be treated as a build input either, otherwise
        every build would look 'drifted' and the check would be useless."""
        write(os.path.join(self.src, "safe_state_manager"), fake_elf())
        self.assertEqual(sorted(D.src_inputs(self.src)), ["prt_proto.h", "safe_state_manager.c"])


class TestFailClosed(Base):
    def test_missing_build_output_fails_closed(self):
        res = D.select(self.root)
        self.assertFalse(res["ok"])
        self.assertIsNone(res["selected"])
        out = os.path.join(self.root, "man.json")
        rc = D.main(["select", "--root", self.root, "--manifest", out])
        self.assertEqual(rc, D.EXIT_NO_VALID_BUILD)
        self.assertFalse(os.path.exists(out), "a failed selection must not leave a manifest behind")

    def test_identity_source_drift_fails_closed(self):
        drifted = dict(self.src_hashes)
        drifted["prt_proto.h"] = "f" * 64
        make_build(self.root, STAMP_NEW, self.src_hashes, source_hashes=drifted)
        res = D.select(self.root)
        self.assertFalse(res["ok"])
        self.assertTrue(any("source drift since this build: prt_proto.h" in r
                            for r in res["rejected"][0]["reasons"]))

    def test_source_added_after_build_fails_closed(self):
        make_build(self.root, STAMP_NEW, self.src_hashes)
        write(os.path.join(self.src, "new_module.c"), b"/* added later */\n")
        res = D.select(self.root)
        self.assertFalse(res["ok"])
        self.assertTrue(any("not covered by this build: new_module.c" in r
                            for r in res["rejected"][0]["reasons"]))

    def test_binary_hash_mismatch_fails_closed(self):
        bdir, _ = self.tree_with_current_build()
        write(os.path.join(bdir, "safe_state_manager"), fake_elf(filler=b"TAMPERED-AFTER-BUILD"))
        res = D.select(self.root)
        self.assertFalse(res["ok"])
        self.assertTrue(any("does not match BUILD_IDENTITY" in r for r in res["rejected"][0]["reasons"]))

    def test_missing_binary_fails_closed(self):
        bdir, _ = self.tree_with_current_build()
        os.remove(os.path.join(bdir, "virtual_cell"))
        res = D.select(self.root)
        self.assertFalse(res["ok"])
        self.assertTrue(any("virtual_cell missing" in r for r in res["rejected"][0]["reasons"]))

    def test_non_elf_binary_fails_closed(self):
        bodies = {p: fake_elf() for p in D.PROCS}
        bodies["telemetry_bridge"] = b"#!/bin/sh\necho not an elf\n"
        make_build(self.root, STAMP_NEW, self.src_hashes, binary_bodies=bodies)
        res = D.select(self.root)
        self.assertFalse(res["ok"])
        self.assertTrue(any("telemetry_bridge is not a x86_64 ELF" in r for r in res["rejected"][0]["reasons"]))

    def test_wrong_architecture_fails_closed(self):
        bodies = {p: fake_elf(e_machine=183) for p in D.PROCS}   # aarch64le bytes in an x86_64 build
        make_build(self.root, STAMP_NEW, self.src_hashes, binary_bodies=bodies)
        res = D.select(self.root)
        self.assertFalse(res["ok"])

    def test_incomplete_build_fails_closed(self):
        self.tree_with_current_build(all_built=False)
        res = D.select(self.root)
        self.assertFalse(res["ok"])
        self.assertTrue(any("all_processes_built" in r for r in res["rejected"][0]["reasons"]))

    def test_invalid_identity_json_fails_closed(self):
        bdir, _ = self.tree_with_current_build()
        write(os.path.join(bdir, "BUILD_IDENTITY.json"), b'{"schema": "pulseguard.build_identity/1", "qcc": "\tTAB"}')
        res = D.select(self.root)
        self.assertFalse(res["ok"])
        self.assertTrue(any("invalid JSON" in r for r in res["rejected"][0]["reasons"]))

    def test_explicit_build_dir_is_still_verified(self):
        """--build-dir must not become a way to bypass verification."""
        bdir, _ = self.tree_with_current_build()
        write(os.path.join(bdir, "rt_controller"), fake_elf(filler=b"SWAPPED"))
        res = D.select(self.root, build_dir=bdir)
        self.assertFalse(res["ok"])


class TestStaging(Base):
    def test_staging_copies_are_hash_verified_and_manifest_is_written(self):
        bdir, _ = self.tree_with_current_build()
        res = D.select(self.root)
        stage_dir = os.path.join(self.root, "stage")
        man, mpath = D.stage(self.root, res, stage_dir)
        self.assertTrue(os.path.isfile(mpath))
        on_disk = json.load(open(mpath, encoding="utf-8"))
        for p in D.PROCS:
            staged = os.path.join(stage_dir, p)
            self.assertTrue(os.path.isfile(staged))
            self.assertEqual(D.sha256_file(staged), on_disk["binaries"][p]["sha256"])
            self.assertEqual(on_disk["binaries"][p]["staged_sha256"], on_disk["binaries"][p]["sha256"])
            self.assertEqual(D.sha256_file(staged), D.sha256_file(os.path.join(bdir, p)))
        self.assertEqual(on_disk["staging_dir"], os.path.abspath(stage_dir))

    def test_cli_stage_and_manifest_exit_zero(self):
        self.tree_with_current_build()
        stage_dir = os.path.join(self.root, "stage")
        man_path = os.path.join(self.root, "man.json")
        rc = D.main(["select", "--root", self.root, "--stage", stage_dir, "--manifest", man_path])
        self.assertEqual(rc, D.EXIT_OK)
        self.assertTrue(os.path.isfile(man_path))
        man = json.load(open(man_path, encoding="utf-8"))
        self.assertEqual(len(man["binaries"]), 5)


class TestDeployScriptsUseTheSelector(unittest.TestCase):
    """Static regression for the actual defect: no deploy path may name the in-tree ELF."""

    LEGACY = ["tool/run_task2_tests.sh", "tool/run_task3_tests.sh", "tool/run_task4_tests.sh",
              "tool/run_test_state_machine.sh", "tool/run_sprint1_demo.sh", "tool/qnx_deploy_run.sh",
              "README.md"]

    def test_no_deploy_path_references_the_src_elf(self):
        offenders = []
        for rel in self.LEGACY:
            path = os.path.join(REPO, rel)
            with open(path, encoding="utf-8", errors="replace") as f:
                for n, line in enumerate(f, 1):
                    s = line.strip()
                    if s.startswith("#"):          # prose about the old defect is allowed
                        continue
                    if "src/safe_state_manager" in s or "src/virtual_cell" in s:
                        offenders.append("%s:%d: %s" % (rel, n, s))
        self.assertEqual(offenders, [], "deploy paths still name the in-tree binaries:\n" + "\n".join(offenders))

    def test_deploy_scripts_call_the_artifact_selector(self):
        """Each wrapper must obtain binaries through the verified selector, directly or via the
        shared preflight that calls it."""
        for rel in self.LEGACY[:6]:
            with open(os.path.join(REPO, rel), encoding="utf-8", errors="replace") as f:
                text = f.read()
            self.assertTrue("deploy_artifacts" in text or "deploy_env.sh" in text,
                            "%s does not use the verified artifact selector" % rel)

    def test_no_deploy_script_builds_into_the_source_tree(self):
        offenders = []
        for rel in self.LEGACY[:6]:
            with open(os.path.join(REPO, rel), encoding="utf-8", errors="replace") as f:
                for n, line in enumerate(f, 1):
                    s = line.strip()
                    if s.startswith("#"):
                        continue
                    if "qcc" in s and "-o" in s and ("/src/" in s or " src/" in s):
                        offenders.append("%s:%d: %s" % (rel, n, s))
        self.assertEqual(offenders, [], "scripts still compile into src/:\n" + "\n".join(offenders))


if __name__ == "__main__":
    unittest.main(verbosity=2)

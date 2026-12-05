#!/usr/bin/env python3
"""Regression tests for the BUILD_IDENTITY.json defect found on 2026-12-01.

THE DEFECT
    tool/build_qnx_all.sh recorded every source/binary hash with

        hash_of() { sha256sum "$1" | cut -d' ' -f1; }

    GNU coreutils prefixes the output line with a backslash when the file name it is about to print contains a
    backslash or a newline.  pg_master.py runs the script with an absolute Windows argv0, so "$0" is
    "<home>\\build_qnx_all.sh" - exactly such a name - and the recorded value became

        "build_script_sha256": "\6d587093737cf5a9d6d54a6852aab1cdfd4d8effbf0969d086f35c86fd0e6555"

    "\\6" is not a legal JSON escape, so the whole identity file was unparseable and every consumer died:

        pgrt.build_identity.check_build_identity(...)  -> json.JSONDecodeError: Invalid \\escape

    That silently disabled the binary-to-source identity check the cross-build evidence depends on.  It was present in
    every historical build (checked back to 20261129T2323), so it was NOT introduced by this run.

THE FIX (in tool/build_qnx_all.sh, hash_of)
    Strip the escape marker and refuse to emit anything that is not exactly 64 hex digits.  A SHA-256 digest can never
    legitimately start with a backslash, so the strip is lossless; a non-hash becomes "UNAVAILABLE" instead of a lie.

These tests pin the fix functionally (by executing the shipped hash_of against a backslash path) and structurally (by
requiring the identity file to be consumed by its real reader), and they assert that the preserved evidence of the
original defect is still preserved and still invalid.
"""
import glob
import json
import os
import re
import subprocess
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(REPO, "tool", "build_qnx_all.sh")
EVIDENCE = os.path.join(REPO, "CIKAN", "DEFECT_EVIDENCE_invalid_build_identity_20261201T1206.json")

# every identity produced after this stamp must parse; anything older is historical evidence and is left untouched
FIX_STAMP = "20261201T1230"


def _sha256_of(path):
    import hashlib
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _bash():
    for c in (r"C:/Program Files/Git/bin/bash.exe", r"C:/Program Files/Git/usr/bin/bash.exe"):
        if os.path.isfile(c):
            return c
    return "bash"


def _hash_of_source():
    """Return the actual hash_of() body shipped in build_qnx_all.sh (never a copy kept in this test).

    Matches both the current multi-line form and the original single-line form, so a revert to the defective one-liner
    is caught by the FUNCTIONAL tests (wrong hash value) rather than merely by a "definition missing" error.
    """
    with open(BUILD, encoding="utf-8", errors="replace") as f:
        s = f.read()
    m = re.search(r"^  hash_of\(\) \{.*?^  \}\n", s, re.S | re.M)
    if not m:
        m = re.search(r"^  hash_of\(\) \{.*\}$", s, re.M)
    if not m:
        raise AssertionError("hash_of() is no longer defined in tool/build_qnx_all.sh")
    return m.group(0)


def _run_hash_of(path_arg):
    """Execute the shipped hash_of() body against path_arg and return its stdout verbatim.

    The body is written to a temporary script and the path is passed as $1 - the same thing the identity block does
    with "$0", "$f" and "$OUT/$p".  Executing the real body (rather than re-deriving the hash in Python) is the point:
    the defect lives inside coreutils' output, not in the hashing.
    """
    import tempfile
    body = _hash_of_source()
    d = tempfile.mkdtemp(prefix="hashof_")
    sp = os.path.join(d, "h.sh")
    with open(sp, "w", newline="\n") as f:
        f.write("#!/usr/bin/env bash\n" + body + '\nhash_of "$1"\n')
    r = subprocess.run([_bash(), sp, path_arg], capture_output=True, text=True, errors="replace")
    if r.returncode != 0:
        raise AssertionError("hash_of exited %d: %s" % (r.returncode, r.stderr[-500:]))
    return r.stdout.strip()


@unittest.skipUnless(os.name == "nt", "backslash paths are Windows-host semantics (MSYS bash); not meaningful on POSIX")
class TestHashOfSurvivesGnuEscapeMarker(unittest.TestCase):
    def test_backslash_path_yields_exactly_64_hex_digits(self):
        """The precise regression: a path with backslashes must still hash to a bare digest.

        With the original one-liner this returns '\\6bbcb0...' (65 chars, leading backslash) and fails.
        """
        target = os.path.join(REPO, "tool", "build_qnx_all.sh").replace("/", "\\")
        self.assertIn("\\", target, "this test is meaningless unless the path really contains backslashes")
        got = _run_hash_of(target)
        self.assertRegex(got, r"^[0-9a-f]{64}$",
                         "hash_of must emit a bare 64-digit hex digest, got %r" % (got,))

    def test_backslash_and_forward_slash_paths_hash_identically(self):
        """The two spellings are the same file, so they must produce the same digest."""
        fwd = _run_hash_of(os.path.join(REPO, "tool", "build_qnx_all.sh"))
        bwd = _run_hash_of(os.path.join(REPO, "tool", "build_qnx_all.sh").replace("/", "\\"))
        self.assertRegex(fwd, r"^[0-9a-f]{64}$")
        self.assertEqual(fwd, bwd, "the path spelling must not change the recorded identity")

    def test_forward_slash_path_still_hashes(self):
        """The normal POSIX path must keep working: the fix must not disable hashing."""
        got = _run_hash_of(os.path.join(REPO, "tool", "build_qnx_all.sh"))
        self.assertRegex(got, r"^[0-9a-f]{64}$")

    def test_missing_file_is_unavailable_not_a_fake_hash(self):
        """A file that cannot be hashed must be reported as UNAVAILABLE rather than as a plausible digest."""
        got = _run_hash_of(os.path.join(REPO, "no_such_file_xyz").replace("/", "\\"))
        self.assertEqual(got, "UNAVAILABLE")

    def test_hash_of_validates_the_digest_shape(self):
        """Structural: the shape check must exist, otherwise a future coreutils quirk returns silently."""
        with open(BUILD, encoding="utf-8", errors="replace") as f:
            s = f.read()
        self.assertIn("*[!0-9a-f]*", s, "non-hex output must be rejected")
        self.assertIn("[ ${#_h} -eq 64 ]", s, "the digest length must be enforced")
        self.assertIn("UNAVAILABLE", s)


class TestIdentityFileMustParse(unittest.TestCase):
    """End-to-end: run the REAL build script with a REAL Windows argv0 and parse what it wrote.

    This is the only formulation that cannot pass by accident.  It was originally written to inspect whatever identity
    files happened to be in build/qnx-cross, which made the suite order-dependent (it failed whenever the tree had been
    cleaned, and would have passed on a stale artefact).  It now generates its own build, so it proves the generator
    rather than the leftovers.  The build is paid for once per class and its scratch stamp is removed afterwards, so a
    test run leaves the tree exactly as it found it - it must not look like build evidence.
    """

    stamp = None
    ident = None

    @classmethod
    def _qcc_present(cls):
        for base in (os.environ.get("QNX_BASE"), os.path.expanduser("~/qnx800"), "$HOME/qnx800"):
            if base and os.path.isfile(os.path.join(base, "host", "win64", "x86_64", "usr", "bin", "qcc.exe")):
                return True
        return False

    @classmethod
    def setUpClass(cls):
        if not cls._qcc_present():
            raise unittest.SkipTest("BLOCKED: no QNX SDP on this host, so the identity generator cannot be exercised")
        import datetime
        cls.stamp = "T" + datetime.datetime.now().strftime("%Y%m%dT%H%M%S")
        env = dict(os.environ, ARCHS="x86_64", STAMP=cls.stamp)
        cls.proc = subprocess.run([_bash(), BUILD], capture_output=True, text=True, errors="replace", env=env, cwd=REPO)
        cls.ident = os.path.join(REPO, "build", "qnx-cross", "x86_64", cls.stamp, "BUILD_IDENTITY.json")

    @classmethod
    def tearDownClass(cls):
        # The stamp is a scratch artefact of this test, not a build of record: remove it together with its log.
        d = os.path.join(REPO, "build", "qnx-cross", "x86_64", cls.stamp or "_none_")
        if cls.stamp and os.path.isdir(d):
            for name in os.listdir(d):
                os.remove(os.path.join(d, name))
            os.rmdir(d)

    def test_real_build_emits_parseable_identity(self):
        self.assertEqual(self.proc.returncode, 0,
                         "the build itself must succeed: %s" % (self.proc.stdout + self.proc.stderr)[-900:])
        self.assertTrue(os.path.isfile(self.ident), "the build must write %s" % self.ident)
        with open(self.ident, encoding="utf-8") as f:
            raw = f.read()
        # the exact defect: an illegal JSON escape in build_script_sha256
        self.assertNotRegex(raw, r'"build_script_sha256": "\\\\',
                            "build_script_sha256 must not be written with a coreutils escape marker")
        d = json.loads(raw)                       # raises on the original defect
        self.assertEqual(d.get("schema"), "pulseguard.build_identity/1")
        self.assertRegex(d["toolchain"]["build_script_sha256"], r"^[0-9a-f]{64}$")
        self.assertEqual(d["toolchain"]["build_script_sha256"], _sha256_of(BUILD),
                         "the recorded script hash must equal the script's real hash")
        self.assertEqual(d["toolchain"]["manager_extra_defs"], "-DPRT_REASSERT_STOP_ON_REJECTED_RESET")
        self.assertEqual(d["toolchain"]["elftarget_probe_e_machine"], "00062")
        self.assertIs(d["all_processes_built"], True)
        for name, h in d["sources"].items():
            self.assertRegex(h, r"^[0-9a-f]{64}$", "source %s recorded an impossible hash %r" % (name, h))
        for name, h in d["binaries"].items():
            self.assertRegex(h, r"^[0-9a-f]{64}$", "binary %s recorded an impossible hash %r" % (name, h))

    def test_real_consumer_reads_a_real_build(self):
        """The shipped reader - not this test - must accept the identity.  This is the failing call path."""
        self.assertTrue(os.path.isfile(self.ident), "no identity was produced to feed the consumer")
        import sys
        sys.path.insert(0, os.path.join(REPO, "tool"))
        from pgrt.build_identity import check_build_identity
        r = check_build_identity(self.ident, os.path.join(REPO, "src"))
        self.assertEqual(r["source_identity"], "MATCH",
                         "the build must be evidence for the tree it was just made from")
        self.assertEqual(r["unverifiable"], [], "no recorded hash may be UNAVAILABLE")
        self.assertTrue(all(v == "MATCH" for v in r["binaries"].values()), r["binaries"])


class TestDefectEvidenceIsPreserved(unittest.TestCase):
    def test_original_invalid_identity_is_kept_and_still_invalid(self):
        """The failed artefact must survive unaltered: this run's evidence depends on it."""
        self.assertTrue(os.path.isfile(EVIDENCE), "the defect evidence file must not be deleted")
        with self.assertRaises(json.JSONDecodeError):
            with open(EVIDENCE, encoding="utf-8") as f:
                json.load(f)
        with open(EVIDENCE, "rb") as f:
            raw = f.read()
        self.assertIn(b'"build_script_sha256": "\\6d58', raw,
                      "the evidence must still contain the illegal escape that caused the failure")


if __name__ == "__main__":
    unittest.main()

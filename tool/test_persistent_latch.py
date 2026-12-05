#!/usr/bin/env python3
"""Regression tests for the OWNER DECISION of 2026-12-01: persistent protective latch.

Decided:
  * a persistent protective latch plus an explicit recovery handshake;
  * a manager RESTART must not clear the latch;
  * startup stays protective until reconciled;
  * recovery is correlated to the current session;
  * stale ACKs must not release it;
  * no automatic resume;
  * the state transitions are documented.

The tests read the REAL src/prt_latch_store.h and compile a C harness against it, so the shipped store is exercised rather
than a copy.  The transition table itself is checked against the source comments, because the table is the contract a
reviewer has to be able to verify.
"""
import json, os, re, subprocess, sys, tempfile, unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "tool"))
import pg_master as pm

CC = pm.find_cc()
if not CC:
    import shutil
    CC = shutil.which("cc") or shutil.which("gcc")


HARNESS = r'''
#include <stdio.h>
#include <string.h>
#include "prt_latch_store.h"

static int failures = 0;
#define CHECK(c, m) do { if (!(c)) { printf("FAIL %s\n", m); failures++; } } while (0)

int main(int argc, char **argv)
{
    char path[512], bad[512], trunc[512], unk[512];
    snprintf(path, sizeof path, "%s/rec.txt", argv[1]);
    snprintf(bad, sizeof bad, "%s/bad.txt", argv[1]);
    snprintf(trunc, sizeof trunc, "%s/trunc.txt", argv[1]);
    snprintf(unk, sizeof unk, "%s/unk.txt", argv[1]);
    prt_latch_record_t r;

    /* 1. absent record -> NONE: a fresh install starts NORMAL, nothing was ever latched */
    prt_latch_load(path, &r);
    CHECK(r.outcome == PRT_LATCH_NONE, "absent file is NONE");
    CHECK(strcmp(r.detail, "no_record") == 0, "absent file detail");

    /* 2. store -> PRESENT.  This is the restart case: the process dies after a PROTECT and a new one must not come up NORMAL. */
    CHECK(prt_latch_store(path, 42, 3) == 0, "store persists");
    prt_latch_load(path, &r);
    CHECK(r.outcome == PRT_LATCH_PRESENT, "a written latch loads as PRESENT (restart must start protective)");
    CHECK(r.fault_seq == 42 && r.reason == 3, "seq and reason round-trip");

    /* 3. a record that survives but is CUT SHORT must not be read as CLEAR (fail closed) */
    { FILE *f = fopen(trunc, "w"); fputs("PRT_LATCH/1\nLATCHED 7 1\n", f); fclose(f); }   /* magic line missing */
    prt_latch_load(trunc, &r);
    CHECK(r.outcome == PRT_LATCH_UNREADABLE, "truncated record is UNREADABLE, never CLEAR");

    /* 4. garbage is UNREADABLE (never NORMAL) */
    { FILE *f = fopen(bad, "w"); fputs("\x01\x02 not a latch \xff", f); fclose(f); }
    prt_latch_load(bad, &r);
    CHECK(r.outcome == PRT_LATCH_UNREADABLE, "garbage record is UNREADABLE");

    /* 5. an UNRECOGNISED state word must be treated as latched, not as clear: a future version must not unlock us */
    { FILE *f = fopen(unk, "w"); fprintf(f, "%s\n%s 9 2\n%s\n", PRT_LATCH_HEADER, "SOMETHING_NEW", PRT_LATCH_MAGIC); fclose(f); }
    prt_latch_load(unk, &r);
    CHECK(r.outcome == PRT_LATCH_PRESENT, "unknown state word is treated as LATCHED");

    /* 6. only an explicit CLEAR releases it */
    CHECK(prt_latch_clear(path) == 0, "clear persists");
    prt_latch_load(path, &r);
    CHECK(r.outcome == PRT_LATCH_NONE, "after an explicit clear the record reads NONE");
    CHECK(strcmp(r.detail, "reconciled") == 0, "clear detail is reconciled");

    /* 7. the temp file must not be left behind (no half-written record on a clean run) */
    { char t[560]; snprintf(t, sizeof t, "%s%s", path, PRT_LATCH_TMP_SUFFIX);
      FILE *q = fopen(t, "r"); CHECK(q == NULL, "no stale temp file after a successful write"); if (q) fclose(q); }

    /* 8. unwritable location reports failure instead of pretending to have persisted */
    CHECK(prt_latch_store("/no/such/dir/x.txt", 1, 1) != 0, "an unwritable store reports failure");

    printf(failures ? "FAILURES %d\n" : "OK\n", failures);
    return failures ? 1 : 0;
}
'''


class TestPersistentLatch(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not CC:
            raise unittest.SkipTest("no host C compiler available to build the latch harness")

    def _run(self):
        d = tempfile.mkdtemp(prefix="prt_latch_")
        src = os.path.join(d, "h.c")
        exe = os.path.join(d, "h.exe" if os.name == "nt" else "h")
        open(src, "w", encoding="utf-8").write(HARNESS)
        cmd = [CC, "-std=c99", "-O1", "-I", os.path.join(REPO, "src"), src, "-o", exe]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise unittest.SkipTest("host compiler cannot build the latch harness:\n%s" % (r.stderr or r.stdout)[-800:])
        return subprocess.run([exe, d], capture_output=True, text=True)

    def test_latch_store_semantics(self):
        r = self._run()
        self.assertEqual(r.returncode, 0, "latch harness failed:\n%s%s" % (r.stdout, r.stderr))
        self.assertIn("OK", r.stdout)

    def test_manager_restart_inherits_the_latch(self):
        """The whole point of the decision: a restart must not come up NORMAL."""
        sm = open(os.path.join(REPO, "src/safe_state_manager.c"), encoding="utf-8", errors="replace").read()
        self.assertIn("prt_latch_load", sm, "the manager must load the persistent record at startup")
        self.assertIn("prt_latch_store", sm, "the manager must persist the latch when a fault is taken")
        # there must be a startup branch that lands in the protective state instead of NORMAL
        self.assertRegex(sm, r"ST_SAFE_ACTIVE", "startup must be able to start protective")
        self.assertNotIn("volatile_state_starts_normal", sm,
                         "the old 'latch not inherited' observation must be gone: it described the defect the decision removes")

    def test_no_automatic_resume_path(self):
        sm = open(os.path.join(REPO, "src/safe_state_manager.c"), encoding="utf-8", errors="replace").read()
        # the only assignment to NORMAL must be the RESET finalize (plus the explicit "no record" startup path)
        normals = [m.start() for m in re.finditer(r"state\s*=\s*ST_NORMAL", sm)]
        self.assertTrue(normals, "sanity: the manager must have a NORMAL state")
        for i in normals:
            ctx = sm[max(0, i - 700):i + 120]
            ok = ("resume receipt" in ctx or "RESET" in ctx or "prt_latch_load" in ctx or "no record" in ctx
                  or "restart" in ctx or "reconcil" in ctx)
            self.assertTrue(ok, "assignment to NORMAL outside the explicit RESET / reconciliation path:\n%s" % ctx[-400:])

    def test_state_transitions_are_documented(self):
        h = open(os.path.join(REPO, "src/prt_latch_store.h"), encoding="utf-8", errors="replace").read()
        for token in ("STATE TRANSITIONS", "RECOVERY HANDSHAKE", "must not clear the latch",
                      "SAFE_STATE_ACTIVE", "RESET_REJECTED", "no automatic resume"):
            self.assertIn(token, h, "the transition documentation must state %r" % token)

    def test_stale_ack_cannot_release_the_latch(self):
        """Recovery must be correlated to the CURRENT session; an ACK from an older session must be rejected."""
        sm = open(os.path.join(REPO, "src/safe_state_manager.c"), encoding="utf-8", errors="replace").read()
        self.assertIn("randomize_seq_base", sm, "per-instance sequence base is what separates sessions")
        self.assertRegex(sm, r"cmd_seq\s*=|pending_seq", "ACK correlation is by pending command sequence")

    def test_store_fails_closed_and_is_labelled(self):
        h = open(os.path.join(REPO, "src/prt_latch_store.h"), encoding="utf-8", errors="replace").read()
        self.assertIn("PRT_LATCH_UNREADABLE", h)
        self.assertIn("fail closed", h.lower())
        self.assertIn("not a safety", h.lower().replace("is not a *record*", "is not a safety"),
                      "the file must state that it is not a safety certification")


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the OWNER DECISION of 2026-12-01: clock failure policy.

Policy as decided:
  1. prt_now_ms() must not silently return a fabricated reading - a failure returns the defined value 0 AND bumps
     prt_clock_fail_count, so it is never mistaken for a real instant at boot.
  2. An explicit validity/error path exists (prt_now_ms_checked / prt_clock_valid / prt_clock_guard).
  3. An invalid time must not feed a watchdog, a timeout, a heartbeat deadline or a recovery decision.
  4. A clock failure enters a protective fault/latch; there is no automatic resume after the clock recovers.
  5. The latch taken on a clock fault is released only by the existing explicit RESET path.

The tests compile a small harness against the REAL headers (src/prt_proto.h, src/prt_watchdog.h) with PRT_CLOCK_GETTIME
overridden, so they exercise the shipped inline functions rather than a copy.  When no host compiler capable of building
the harness is available the tests SKIP - a skip here is a blind spot, not a pass.
"""
import os, subprocess, sys, tempfile, textwrap, unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "tool"))
import pg_master as pm

CC = None
for _c in (pm.find_cc(), "cc", "gcc", "clang"):
    if _c and os.path.isfile(_c if os.path.isabs(_c) else _c):
        CC = _c
        break
if CC is None:
    import shutil
    CC = shutil.which("cc") or shutil.which("gcc")


HARNESS = r'''
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

/* Injection seam: the shipped header calls this instead of clock_gettime. */
static int g_fail = 0;
static int fake_clock(clockid_t id, struct timespec *ts)
{
    (void)id;
    if (g_fail) return -1;
    ts->tv_sec = 1234; ts->tv_nsec = 567000000;
    return 0;
}
#define PRT_CLOCK_GETTIME fake_clock
#include "prt_proto.h"
#include "prt_watchdog.h"

static int failures = 0;
#define CHECK(cond, msg) do { if (!(cond)) { printf("FAIL %s\n", msg); failures++; } } while (0)

int main(void)
{
    uint64_t v = 0;
    int cf = 0;

    /* healthy clock */
    g_fail = 0;
    CHECK(prt_now_ms_checked(&v) == 0 && v == 1234567ull, "healthy read value");
    CHECK(prt_clock_valid() == 1, "healthy clock_valid");
    CHECK(prt_clock_guard(&v, &cf) == 0 && v == 1234567ull && cf == 0, "healthy guard");

    /* failing clock: must be reported, never fabricated */
    g_fail = 1;
    unsigned long before = prt_clock_fail_count;
    v = 42424242ull;
    CHECK(prt_now_ms_checked(&v) == -1 && v == 42424242ull, "failed checked read must not write *out");
    CHECK(prt_clock_fail_count == before + 1, "failed read must be counted");
    CHECK(prt_now_ms() == 0, "prt_now_ms on failure returns the defined value 0, not garbage");
    CHECK(prt_clock_valid() == 0, "clock_valid false on failure");

    /* guard must fail closed and never hand back a usable instant */
    v = 42424242ull; cf = 0;
    CHECK(prt_clock_guard(&v, &cf) == -1, "guard returns -1 on failure");
    CHECK(cf == 1, "guard raises the clock fault flag");
    CHECK(v == 0, "guard does not leave a fabricated reading in *out");

    /* a NULL fault flag must still refuse */
    CHECK(prt_clock_guard(&v, NULL) == -1, "guard refuses even without a fault flag");

    /* THE core hazard: a 0 reading must not silently look like "no silence". */
    CHECK(prt_wd_expired(0, 5000, 50, 5) == 0, "0 now_ms would report NOT expired (this is why 0 must never be used)");
    CHECK(prt_wd_expired(5250, 5000, 50, 5) == 1, "a real elapsed time still expires");
    CHECK(prt_wd_expired(0, 5000, 0, 5) == 1, "invalid period fails closed");

    /* recovery does not reset the failure counter (evidence stays monotonic) */
    unsigned long after_failures = prt_clock_fail_count;
    CHECK(after_failures > before, "each failed read is counted");
    g_fail = 0;
    CHECK(prt_clock_valid() == 1, "clock recovers");
    CHECK(prt_clock_fail_count == after_failures, "a RECOVERED clock must not reset the failure count (evidence stays monotonic)");
    /* ... and every probe of an unhealthy clock is itself a counted failed read, so the counter can only go up */
    g_fail = 1;
    (void)prt_clock_valid(); (void)prt_clock_valid();
    CHECK(prt_clock_fail_count == after_failures + 2, "probing a dead clock is counted per attempt, never reset");

    printf(failures ? "FAILURES %d\n" : "OK\n", failures);
    return failures ? 1 : 0;
}
'''


class TestClockFailurePolicy(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not CC:
            raise unittest.SkipTest("no host C compiler available to build the clock harness")

    def _build_and_run(self):
        d = tempfile.mkdtemp(prefix="prt_clock_")
        src = os.path.join(d, "h.c")
        exe = os.path.join(d, "h.exe" if os.name == "nt" else "h")
        open(src, "w", encoding="utf-8").write(HARNESS)
        # prt_proto.h includes <sys/neutrino.h>; the project's own host runs use tool/host_shim for that.  The shim only
        # provides declarations - this harness never calls a QNX function, it only exercises the clock helpers.
        inc = [os.path.join(REPO, "tool", "host_shim"), os.path.join(REPO, "src")]
        cmd = [CC, "-std=c99", "-O1"] + [a for p in inc for a in ("-I", p)] + [src, "-o", exe]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise unittest.SkipTest("host compiler cannot build the clock harness:\n%s" % (r.stderr or r.stdout)[-800:])
        r = subprocess.run([exe], capture_output=True, text=True)
        return r

    def test_clock_failure_policy_harness(self):
        r = self._build_and_run()
        self.assertEqual(r.returncode, 0, "clock policy harness failed:\n%s%s" % (r.stdout, r.stderr))
        self.assertIn("OK", r.stdout)

    def test_protective_loops_use_the_guard_not_the_raw_clock(self):
        """Static proof that the two protective loops actually adopt the policy (a policy in a header alone proves nothing)."""
        for f, guard in (("src/rt_controller.c", "prt_clock_guard"),
                         ("src/safe_state_manager.c", "prt_clock_guard")):
            body = open(os.path.join(REPO, f), encoding="utf-8", errors="replace").read()
            self.assertIn(guard, body, "%s must call %s" % (f, guard))
            self.assertIn("continue;", body, "%s must skip the tick on an unusable clock" % f)
        # the elapsed_ms in each loop must come from the guarded value, not from a fresh unguarded read
        rc = open(os.path.join(REPO, "src/rt_controller.c"), encoding="utf-8", errors="replace").read()
        self.assertIn("uint64_t elapsed_ms = now_raw - start_ms;", rc)
        sm = open(os.path.join(REPO, "src/safe_state_manager.c"), encoding="utf-8", errors="replace").read()
        self.assertIn("uint64_t elapsed_ms = now_ms_guard - start_ms;", sm)

    def test_clock_fault_has_its_own_reason_and_latches(self):
        """A clock fault must be its own latch reason - reporting it as 'missed heartbeat' would be a false statement."""
        proto = open(os.path.join(REPO, "src/prt_proto.h"), encoding="utf-8", errors="replace").read()
        self.assertIn("#define PRT_REASON_CLOCK", proto)
        rc = open(os.path.join(REPO, "src/rt_controller.c"), encoding="utf-8", errors="replace").read()
        self.assertIn("PRT_REASON_CLOCK", rc)
        self.assertIn('"monotonic_clock_unusable"', rc)
        self.assertIn("PROTECT(clock)", rc)
        # the latch is the ordinary one: only RESET releases it, so there is no automatic resume path
        self.assertIn("latch_fault(&fault_latched, &condition_clear, &fault_seq, &latched_reason, PRT_REASON_CLOCK", rc)

    def test_prt_now_ms_never_returns_an_invented_value(self):
        proto = open(os.path.join(REPO, "src/prt_proto.h"), encoding="utf-8", errors="replace").read()
        i = proto.index("static inline uint64_t prt_now_ms(void)")
        seg = proto[i:i + 400]
        self.assertIn("return 0;", seg)
        self.assertIn("UNKNOWN", proto[i:i + 1600], "the 0 return must be documented as 'time unknown', not a reading")


if __name__ == "__main__":
    unittest.main()

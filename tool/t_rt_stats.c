/* t_rt_stats — host unit test for component 4 (RT measurement validity, statistics, scheduling status, clock failure).
 * Pure host test: no QNX, no guest, no timing claim.  It proves the RULES of the measurement code, not any latency value.
 * Build: gcc -O2 -I tool/host_shim -I src -o t_rt_stats tool/t_rt_stats.c -lm -lpthread     Exit 0 = all checks pass. */
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <time.h>

static int g_fake_mode = 0;   /* 0 = real clock, 1 = clock_gettime fails, 2 = invalid timespec, 3 = negative sec */
static int fake_gettime(clockid_t id, struct timespec *ts)
{
    if (g_fake_mode == 1) { errno = EINVAL; return -1; }
    int rc = clock_gettime(id, ts);
    if (g_fake_mode == 2) ts->tv_nsec = 1000000000L;
    if (g_fake_mode == 3) ts->tv_sec = -1;
    return rc;
}
#define PRT_CLOCK_GETTIME fake_gettime
#include "prt_proto.h"
#include "prt_rt.h"
#include "prt_rt_stats.h"

static int g_fail = 0, g_n = 0;
#define CHECK(c, msg) do { g_n++; if (c) printf("PASS: %s\n", msg); else { g_fail++; printf("FAIL: %s  (%s:%d)\n", msg, __FILE__, __LINE__); } } while (0)
static int near(double a, double b) { return a > b - 1e-9 && a < b + 1e-9; }

int main(void)
{
    /* ---- percentile: nearest-rank ---- */
    uint64_t v[1000];
    for (int i = 0; i < 100; i++) v[i] = (uint64_t)(i + 1) * 1000;            /* 1..100 us */
    CHECK(prt_lat_percentile_ns(v, 100, 50.0)  == 50000,  "percentile p50 of 1..100us = 50us (nearest-rank)");
    CHECK(prt_lat_percentile_ns(v, 100, 95.0)  == 95000,  "percentile p95 of 1..100us = 95us");
    CHECK(prt_lat_percentile_ns(v, 100, 99.0)  == 99000,  "percentile p99 of 1..100us = 99us");
    CHECK(prt_lat_percentile_ns(v, 100, 100.0) == 100000, "percentile p100 = max");
    CHECK(prt_lat_percentile_ns(v, 100, 0.0)   == 1000,   "percentile p0 = min");
    CHECK(prt_lat_percentile_ns(v, 1, 99.0)    == 1000,   "percentile with n=1 returns that sample");
    CHECK(prt_lat_percentile_ns(v, 0, 99.0)    == 0,      "percentile with n=0 returns 0 (caller must check n_valid)");
    for (int i = 0; i < 1000; i++) v[i] = (uint64_t)(i + 1) * 1000;
    CHECK(prt_lat_percentile_ns(v, 1000, 99.0)  == 990000,  "n=1000: p99 = 990th value (not the 991st)");
    CHECK(prt_lat_percentile_ns(v, 1000, 99.9)  == 999000,  "n=1000: p99.9 = 999th value");

    /* ---- summarize: sample counts, order independence, units ---- */
    uint64_t a[5] = { 5000, 1000, 3000, 2000, 4000 };                          /* unsorted on purpose */
    prt_lat_stats_t s;
    CHECK(prt_lat_summarize(a, 5, 0, &s) == 0 && s.n_total == 5 && s.n_valid == 5 && s.n_invalid == 0 && s.usable, "summarize: counts n_total=n_valid=5, usable");
    CHECK(near(s.min_us, 1.0) && near(s.max_us, 5.0) && near(s.mean_us, 3.0) && near(s.p50_us, 3.0), "summarize: units are microseconds (min 1, mean 3, p50 3, max 5)");
    CHECK(near(s.stddev_us, 1.41421356237), "summarize: population stddev (jitter) = sqrt(2) us");
    CHECK(s.misses == 0 && s.deadline_ns == 0, "summarize: no deadline configured -> misses = 0");

    /* ---- deadline misses ---- */
    uint64_t d[4] = { 100000, 600000, 500000, 500001 };
    prt_lat_summarize(d, 4, 500000, &s);
    CHECK(s.misses == 2, "deadline misses: strictly greater than the deadline (600000, 500001); 500000 is not a miss");

    /* ---- missing / invalid samples are excluded, counted, and make the run NOT usable ---- */
    uint64_t m[6] = { 1000, PRT_LAT_INVALID, 3000, PRT_LAT_INVALID, 2000, PRT_LAT_INVALID };
    prt_lat_summarize(m, 6, 0, &s);
    CHECK(s.n_total == 6 && s.n_valid == 3 && s.n_invalid == 3, "invalid samples: 3 valid / 3 invalid counted");
    CHECK(!s.usable, "invalid samples: a partly invalid run is NOT usable evidence");
    CHECK(near(s.max_us, 3.0) && near(s.min_us, 1.0), "invalid samples never leak into min/max (no 0, no sentinel)");
    uint64_t allbad[3] = { PRT_LAT_INVALID, PRT_LAT_INVALID, PRT_LAT_INVALID };
    prt_lat_summarize(allbad, 3, 0, &s);
    CHECK(s.n_valid == 0 && !s.usable && s.p99_us == 0.0, "all-invalid run: n_valid=0, not usable");
    prt_lat_summarize(NULL, 0, 0, &s);
    CHECK(s.n_total == 0 && s.n_valid == 0 && !s.usable, "empty run: not usable");
    CHECK(prt_lat_summarize(NULL, 3, 0, &s) == -1, "NULL buffer with n>0 is rejected");
    CHECK(prt_lat_summarize(a, 5, 0, NULL) == -1, "NULL output is rejected");

    /* ---- one wake-up sample ---- */
    CHECK(prt_lat_sample_ns(1000, 1500) == 500, "sample: after - target");
    CHECK(prt_lat_sample_ns(1000, 1000) == 0, "sample: exactly on time = 0 (valid)");
    CHECK(prt_lat_sample_ns(2000, 1999) == PRT_LAT_INVALID, "sample: EARLY wake-up is invalid, never clamped to 0");
    CHECK(prt_lat_sample_ns(0, 500) == PRT_LAT_INVALID && prt_lat_sample_ns(500, 0) == PRT_LAT_INVALID, "sample: missing (0) timestamp is invalid");
    CHECK(prt_lat_sample_ns(PRT_LAT_INVALID, 5) == PRT_LAT_INVALID, "sample: sentinel timestamp is invalid");

    /* ---- clock discontinuity / backwards / missing ---- */
    CHECK(prt_ts_check(0, 100, 1000) == PRT_TS_OK, "ts: first sample ok");
    CHECK(prt_ts_check(100, 200, 1000) == PRT_TS_OK, "ts: forward step within limit ok");
    CHECK(prt_ts_check(100, 99, 1000) == PRT_TS_BACKWARDS, "ts: backwards step detected");
    CHECK(prt_ts_check(100, 100, 1000) == PRT_TS_OK, "ts: equal timestamps are not backwards");
    CHECK(prt_ts_check(100, 5000, 1000) == PRT_TS_DISCONTINUITY, "ts: jump above max_step = discontinuity");
    CHECK(prt_ts_check(100, 0, 1000) == PRT_TS_INVALID, "ts: missing (0) timestamp invalid");
    CHECK(prt_ts_check(100, PRT_LAT_INVALID, 1000) == PRT_TS_INVALID, "ts: sentinel invalid");
    CHECK(prt_ts_check(100, 5000, 0) == PRT_TS_OK, "ts: max_step 0 disables the jump check only");

    /* ---- scheduling status classification (pure) ---- */
    CHECK(prt_rt_classify_fifo(0, 0, 1, SCHED_FIFO, 56, 56) == PRT_RT_FIFO_NOT_REQUESTED, "sched: not requested is NOT_REQUESTED (not a failure, not RT evidence)");
    CHECK(prt_rt_classify_fifo(1, 0, 1, SCHED_FIFO, 56, 56) == PRT_RT_FIFO_ACTIVE, "sched: ACTIVE only with read-back FIFO at the requested priority");
    CHECK(prt_rt_classify_fifo(1, EPERM, 0, -1, -1, 56) == PRT_RT_FIFO_REFUSED_EPERM, "sched: EPERM -> REFUSED_EPERM");
    CHECK(prt_rt_classify_fifo(1, EACCES, 0, -1, -1, 56) == PRT_RT_FIFO_REFUSED_EPERM, "sched: EACCES -> REFUSED_EPERM");
    CHECK(prt_rt_classify_fifo(1, EINVAL, 0, -1, -1, 56) == PRT_RT_FIFO_REFUSED_OTHER, "sched: EINVAL -> REFUSED_OTHER");
    CHECK(prt_rt_classify_fifo(1, 0, 0, -1, -1, 56) == PRT_RT_FIFO_READBACK_UNAVAILABLE, "sched: no read-back -> unverified, not ACTIVE");
    CHECK(prt_rt_classify_fifo(1, 0, 1, SCHED_OTHER, 10, 56) == PRT_RT_FIFO_READBACK_MISMATCH, "sched: read-back SCHED_OTHER -> MISMATCH");
    CHECK(prt_rt_classify_fifo(1, 0, 1, SCHED_FIFO, 40, 56) == PRT_RT_FIFO_READBACK_MISMATCH, "sched: read-back FIFO at the wrong priority -> MISMATCH");

    /* ---- real setup path through the environment ---- */
    prt_rt_status_t st;
    unsetenv("PRT_RT"); unsetenv("PRT_RT_PRIO");
    CHECK(prt_rt_setup_ex("t", 56, &st) == 0 && st.fifo_state == PRT_RT_FIFO_NOT_REQUESTED && !st.requested && !st.fifo_active,
          "setup_ex: PRT_RT unset -> NOT_REQUESTED, mask 0");
    setenv("PRT_RT", "1", 1); setenv("PRT_RT_PRIO", "9999", 1);
    int mask = prt_rt_setup_ex("t", 56, &st);
    CHECK(st.requested && !st.fifo_active && st.fifo_state == PRT_RT_FIFO_REFUSED_OTHER && st.set_errno == EINVAL && !(mask & PRT_RT_FEATURE_FIFO),
          "setup_ex: out-of-range priority is refused (EINVAL), never clamped, never ACTIVE");
    setenv("PRT_RT_PRIO", "1", 1);
    mask = prt_rt_setup_ex("t", 56, &st);
    CHECK(st.fifo_active == ((mask & PRT_RT_FEATURE_FIFO) != 0) && st.fifo_active == (st.fifo_state == PRT_RT_FIFO_ACTIVE),
          "setup_ex: fifo_active, state and mask agree whatever this host allows");
    CHECK(st.fifo_active ? (st.policy_observed == SCHED_FIFO && st.prio_observed == 1) : (st.fifo_state == PRT_RT_FIFO_REFUSED_EPERM || st.fifo_state == PRT_RT_FIFO_REFUSED_OTHER || st.fifo_state == PRT_RT_FIFO_READBACK_MISMATCH),
          "setup_ex: ACTIVE implies read-back FIFO/prio; otherwise a refusal/mismatch state is reported");
    unsetenv("PRT_RT"); unsetenv("PRT_RT_PRIO");

    /* ---- clock read failure is observable, never hidden by a wall-clock value ---- */
    uint64_t t1 = 0;
    g_fake_mode = 0; unsigned long f0 = prt_clock_fail_count;
    CHECK(prt_now_ms_checked(&t1) == 0 && t1 > 0 && prt_clock_fail_count == f0, "clock: healthy read returns 0 and a nonzero monotonic ms value");
    uint64_t t2 = 0; prt_now_ms_checked(&t2);
    CHECK(t2 >= t1, "clock: consecutive reads never go backwards");
    uint64_t sentinel = 123456789;
    for (int mode = 1; mode <= 3; mode++) {
        g_fake_mode = mode; sentinel = 123456789;
        unsigned long before = prt_clock_fail_count;
        int rc = prt_now_ms_checked(&sentinel);
        CHECK(rc == -1 && sentinel == 123456789 && prt_clock_fail_count == before + 1,
              mode == 1 ? "clock: failing clock_gettime -> -1, output untouched, failure counted" :
              mode == 2 ? "clock: invalid timespec (nsec >= 1e9) -> -1, output untouched, failure counted" :
                          "clock: negative seconds -> -1, output untouched, failure counted");
        CHECK(prt_now_ms() == 0, "clock: legacy prt_now_ms returns the DEFINED value 0 on failure (was: uninitialised)");
    }
    g_fake_mode = 0;
    CHECK(prt_now_ms() > 0, "clock: recovers after the injected failure");

    printf("%s: %d checks, %d failed\n", g_fail ? "FAIL" : "PASS", g_n, g_fail);
    return g_fail ? 1 : 0;
}

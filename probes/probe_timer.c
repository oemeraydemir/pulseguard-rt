/*
 * probe_timer.c  —  Sprint 0 · D1
 * ============================================================================
 * PURPOSE
 *   Measure jitter of an ABSOLUTE periodic timer using the POSIX clock API.
 *
 *   A hard real-time control loop wants to wake at a fixed phase relative to
 *   a master schedule.  The robust way is absolute wake times (TIMER_ABSTIME
 *   + CLOCK_MONOTONIC): each wake target is computed as base + n*period, so
 *   errors do NOT accumulate (unlike relative sleeps like nanosleep(), where
 *   every late handler pushes the next wake later and later).
 *
 * METHOD
 *   1. Read CLOCK_MONOTONIC as base (constant rate, cannot be adjusted).
 *   2. For iterations i in [0,1000): add PERIOD_NS to `target`, sleep until
 *      that ABSOLUTE time, then read the clock again.
 *   3. delta[i] = actual_wake - intended_wake  (>= 0 when we wake late).
 *   4. Report min/avg/max jitter and the p95/p99 percentiles.
 *
 * BUILD / RUN (on QNX host or in QNX target shell)
 *   qcc -O2 -o probe_timer probe_timer.c
 *   ./probe_timer
 *
 * EXPECTED BEHAVIOR (to verify by execution)
 *   Most deltas near 0; occasional late wakes due to scheduling.  On a real
 *   RTOS preemptive scheduler most deltas are sub-millisecond; under QEMU
 *   they will be larger (QEMU is NOT a real-time guarantee, see report).
 *
 * STATUS: source authored against QNX 8.0 documented signatures. Output
 *   below is NOT real execution — label with VERIFIED-BY-EXECUTION once run.
 */

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <time.h>

#define ITER          1000        /* number of wake iterations             */
#define PERIOD_NS     10000000LL  /* 10 ms period in nanoseconds           */

/* Compare two uint64_t values (used by qsort for percentiles). */
static int cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a;
    uint64_t y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

/* Add ns nanoseconds to a timespec in place. */
static void ts_add_ns(struct timespec *t, int64_t ns)
{
    t->tv_nsec += ns;
    while (t->tv_nsec >= 1000000000L) {
        t->tv_nsec -= 1000000000L;
        t->tv_sec++;
    }
}

/* Return a - b, in nanoseconds (int64 so a negative delta is representable). */
static int64_t ts_diff_ns(const struct timespec *a, const struct timespec *b)
{
    return ((int64_t)a->tv_sec - (int64_t)b->tv_sec) * 1000000000LL
         + ((int64_t)a->tv_nsec - (int64_t)b->tv_nsec);
}

int main(void)
{
    struct timespec base, target, now;
    uint64_t deltas[ITER];
    uint64_t sum = 0, min = UINT64_MAX, max = 0;
    uint64_t p95, p99;
    int i;

    /* --- anchor the schedule now ----------------------------------------- */
    if (clock_gettime(CLOCK_MONOTONIC, &base) == -1) {
        perror("clock_gettime");
        return EXIT_FAILURE;
    }
    target = base;

    /* --- run the absolute periodic loop ----------------------------------- */
    for (i = 0; i < ITER; i++) {
        ts_add_ns(&target, PERIOD_NS);                 /* next intended wake */

        /* Sleep until *absolute* `target` time on the monotonic clock. */
        if (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME,
                            &target, NULL) != 0) {
            perror("clock_nanosleep");
            return EXIT_FAILURE;
        }
        /* After waking, read the actual clock. */
        if (clock_gettime(CLOCK_MONOTONIC, &now) == -1) {
            perror("clock_gettime");
            return EXIT_FAILURE;
        }
        deltas[i] = (uint64_t)ts_diff_ns(&now, &target); /* actual-intended */

        sum += deltas[i];
        if (deltas[i] < min) min = deltas[i];
        if (deltas[i] > max) max = deltas[i];
    }

    /* --- percentiles: sort a copy, pick the 0.95/0.99 quantiles ---------- */
    qsort(deltas, ITER, sizeof(deltas[0]), cmp_u64);
    p95 = deltas[(int)(0.95 * (ITER - 1))];
    p99 = deltas[(int)(0.99 * (ITER - 1))];

    /* --- report ------------------------------------------------------------ */
    printf("probe_timer: iterations=%d period_ns=%lld\n",
           ITER, (long long)PERIOD_NS);
    printf("  jitter min        : %llu ns\n", (unsigned long long)min);
    printf("  jitter avg        : %llu ns\n",
           (unsigned long long)(sum / ITER));
    printf("  jitter max        : %llu ns\n", (unsigned long long)max);
    printf("  jitter p95        : %llu ns\n", (unsigned long long)p95);
    printf("  jitter p99        : %llu ns\n", (unsigned long long)p99);
    return EXIT_SUCCESS;
}

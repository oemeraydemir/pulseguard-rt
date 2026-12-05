/* t_watchdog — target-side proof of the heartbeat-watchdog decision function.
 *
 * Covers src/prt_watchdog.h, the pure decision used by rt_controller's
 * missed-heartbeat detector after the 2026-11-29 rework from tick counting to
 * monotonic silence measurement.
 *
 * Runs on the QNX target (no host gcc on the build machine).  It exercises only
 * the pure inline functions, so it proves the DECISION, not the loop: the
 * end-to-end bound is proven separately by killing sensor_sim and observing the
 * controller latch + PROTECT.
 *
 * Exit 0 = all checks pass.
 */
#include <stdio.h>
#include <stdint.h>
#include "../src/prt_watchdog.h"

static int g_pass = 0, g_fail = 0;

static void check(int cond, const char *what)
{
    if (cond) { printf("PASS: %s\n", what); g_pass++; }
    else      { printf("FAIL: %s\n", what); g_fail++; }
}

int main(void)
{
    const long P = 50;   /* rt_controller default period_ms  */
    const long M = 5;    /* PRT_DEFAULT_WATCHDOG_MISS       */
    const uint64_t BOUND = (uint64_t)P * (uint64_t)M;   /* 250 ms */

    printf("== prt_watchdog decision (period=%ld ms, miss=%ld -> bound=%llu ms) ==\n",
           P, M, (unsigned long long)BOUND);

    /* 1. Detection bound is unchanged from the tick counter it replaced:
     *    5 missed 50 ms periods = 250 ms of silence. */
    check(prt_wd_expired(0 + BOUND, 0, P, M) == 1,
          "expires at exactly miss*period (250 ms of silence)");
    check(prt_wd_expired(0 + BOUND - 1, 0, P, M) == 0,
          "does NOT expire 1 ms before the bound");
    check(prt_wd_expired(0 + 1, 0, P, M) == 0,
          "does not expire after 1 ms of silence");

    /* 2. Silence is measured in TIME, not in the number of loop iterations.
     *    THIS is the defect the rework fixes: after a controller stall the
     *    absolute schedule replays the missed ticks back-to-back with no time
     *    passing.  A tick counter reaches `miss` after 5 loop iterations and
     *    falsely declares a missed heartbeat even though the producer never
     *    stopped beating. */
    {
        uint64_t now = 1000;
        uint64_t last = 1000;          /* valid heartbeat just accepted */
        int expired_early = 0;
        for (int tick = 1; tick <= 5; tick++) {
            /* catch-up: the loop iterates but the clock has NOT advanced */
            if (prt_wd_expired(now, last, P, M)) expired_early = 1;
        }
        check(expired_early == 0,
              "stall catch-up: 5 back-to-back ticks with no time passing do NOT trip");
        check(prt_wd_missed_periods(now, last, P) == 0,
              "stall catch-up: reported silence is 0 periods, not 5");
    }

    /* 3. Real silence still trips, even if the loop is running normally. */
    check(prt_wd_expired(1000 + BOUND, 1000, P, M) == 1,
          "real silence of 250 ms trips the watchdog");
    check(prt_wd_missed_periods(1000 + 300, 1000, P) == 6,
          "300 ms of silence reports 6 whole periods");

    /* 4. A stall that ALSO hides real silence must still trip once the clock
     *    actually advances: the watchdog is never disarmed by bunched ticks. */
    check(prt_wd_expired(1000 + BOUND + 5000, 1000, P, M) == 1,
          "silence continues to trip after a long stall once time advances");

    /* 5. Invalid configuration fails CLOSED (a watchdog that cannot decide
     *    must report expired, not healthy). */
    check(prt_wd_expired(0, 0, 0, M) == 1, "period_ms=0 fails closed");
    check(prt_wd_expired(0, 0, -1, M) == 1, "negative period fails closed");
    check(prt_wd_expired(0, 0, P, 0) == 1, "miss=0 fails closed");
    check(prt_wd_expired(0, 0, P, -3) == 1, "negative miss fails closed");

    /* 6. A clock that appears to run backwards must not report expired on that
     *    evaluation (it must not manufacture a fault either). */
    check(prt_wd_expired(500, 1000, P, M) == 0,
          "backwards clock yields not-expired for that evaluation");
    check(prt_wd_missed_periods(500, 1000, P) == 0,
          "backwards clock reports 0 periods");

    /* 7. Boundary precision: the comparison is >=, so the bound itself trips. */
    check(prt_wd_expired((uint64_t)P * 1, 0, P, 1) == 1,
          "miss=1 trips at exactly one period");
    check(prt_wd_expired((uint64_t)P * 1 - 1, 0, P, 1) == 0,
          "miss=1 does not trip 1 ms early");

    /* 8. Large, non-overflowing arithmetic (32-bit multiply would wrap here). */
    check(prt_wd_expired((uint64_t)3600000, 0, 60000, 60) == 1,
          "60 x 60000 ms = 1 h bound evaluated without overflow");
    check(prt_wd_expired((uint64_t)3600000 - 1, 0, 60000, 60) == 0,
          "1 ms before the 1 h bound does not trip");

    printf("\nSUMMARY: %d passed, %d failed\n", g_pass, g_fail);
    return (g_fail == 0) ? 0 : 1;
}

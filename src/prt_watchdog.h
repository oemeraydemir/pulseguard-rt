/*
 * prt_watchdog.h - heartbeat watchdog decision (pure, no I/O, no clock access).
 *
 * WHY TIME, NOT TICKS.  The controller loop uses an ABSOLUTE schedule.  If the controller itself is stalled for several periods
 * (VM scheduling, SCHED_FIFO neighbours, slow I/O), the loop then runs the missed ticks back-to-back with no time passing.  A
 * counter of "consecutive ticks without a valid heartbeat" therefore rises by several within microseconds although the
 * producer kept beating - the heartbeat that arrived during the stall (single pending slot, coalesced) is consumed by the first
 * catch-up tick only.  The watchdog must measure how long the heartbeat stream has really been SILENT.
 *
 * Contract (unchanged detection bound): the watchdog expires when no valid heartbeat has been accepted for at least
 * `miss * period_ms` of monotonic time - the same nominal 250 ms as 5 missed 50 ms ticks (defaults) - and is evaluated at every tick,
 * so true silence is still detected within one period after the bound.  It can only be LATER than the old tick counter when
 * ticks were bunched by a stall AND a heartbeat was in fact pending; it is never earlier than the bound, and a stall never
 * disarms it.  Invalid parameters fail CLOSED (expired).  A clock that appears to run backwards yields "not expired" for that
 * evaluation only (CLOCK_MONOTONIC does not do this; the next evaluation uses the real value).
 */
#ifndef PRT_WATCHDOG_H
#define PRT_WATCHDOG_H

#include <stdint.h>

/* now_ms / last_valid_ms: monotonic ms; period_ms: watchdog loop period; miss: allowed consecutive periods.  1 = expired. */
static inline int prt_wd_expired(uint64_t now_ms, uint64_t last_valid_ms, long period_ms, long miss)
{
    if (period_ms <= 0 || miss <= 0) return 1;                       /* fail closed */
    if (now_ms < last_valid_ms) return 0;
    return (now_ms - last_valid_ms) >= (uint64_t)period_ms * (uint64_t)miss;
}

/* silent time expressed in whole periods (for the log line / compatibility with the old "missed N" wording) */
static inline long prt_wd_missed_periods(uint64_t now_ms, uint64_t last_valid_ms, long period_ms)
{
    if (period_ms <= 0 || now_ms < last_valid_ms) return 0;
    return (long)((now_ms - last_valid_ms) / (uint64_t)period_ms);
}

#endif

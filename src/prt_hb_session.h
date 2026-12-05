/*
 * prt_hb_session.h  —  PulseGuard RT · Phase 2.0 Task 0
 * ============================================================================
 * Heartbeat SESSION tracking for the watchdog (rt_controller).
 *
 * Purpose
 * -------
 * A producer (sensor_sim) is identified by a 5-bit SESSION EPOCH carried in
 * the heartbeat wire format (bits 26..30).  The producer advances the epoch
 * (mod 32) each time it starts.  This module decides, for each received
 * sample (epoch, seq), whether it belongs to the CURRENT producer session and
 * whether its sequence is acceptable — so the controller can:
 *
 *   - accept a legitimate sensor RESTART (newer epoch) as a fresh session,
 *     without permanent sequence lockout;
 *   - reject stale packets from an OLD session (older epoch) after a restart;
 *   - preserve duplicate / backward-stale rejection within one session;
 *   - preserve forward-gap resync (single-slot receiver coalescing).
 *
 * This module is PURE (no QNX, no I/O).  It is unit-tested directly by
 * tool/t_hb_session.c.  It does NOT decide watchdog faulting (empty poll
 * counting) — that stays in the controller and is intentionally unchanged
 * (fail-closed kept).
 *
 * The value/status of a sample is intentionally NOT examined here: OOB
 * detection belongs to the caller, and only runs after a sample has been
 * accepted as belonging to a valid, current session.
 * ------------------------------------------------------------------------ */

#ifndef PRT_HB_SESSION_H
#define PRT_HB_SESSION_H

#include <stdint.h>

/* Decision codes returned by prt_hb_session_decide(). */
#define PRT_SESS_NOT_ANCHORED 0   /* first-ever sample; caller must anchor    */
#define PRT_SESS_ACCEPT       1   /* valid current-session sample            */
#define PRT_SESS_ACCEPT_NEW   2   /* new producer session (newer epoch)      */
#define PRT_SESS_REJECT_DUP   3   /* duplicate / backward-stale within epoch  */
#define PRT_SESS_REJECT_STALE 4   /* stale packet from an older session       */

/* Last representable 15-bit heartbeat sequence (prt_proto.h PRT_HB_SEQ_MASK). */
#define PRT_HB_SEQ_LAST 0x7FFFu

#define PRT_HB_EPOCH_BITS 5u
#define PRT_HB_EPOCH_MOD  (1u << PRT_HB_EPOCH_BITS)   /* 32 */

typedef struct {
    uint8_t  anchored;          /* 1 once the first sample established a session */
    uint8_t  current_epoch;     /* epoch of the anchored session */
    uint16_t expected_seq;      /* next accepted seq in the current session */
} prt_hb_session_t;

/* Wrap-aware "newer" ordering on the 5-bit epoch field.  Returns 1 when
 * `epoch` is strictly newer than `cur` (i.e. an advance of 1..15 steps),
 * 0 when it is the same or older.  This is safe for any epoch delta that a
 * sequence of producer restarts can produce, and lets an old-session packet
 * (which lags the current epoch) be recognized and rejected. */
static inline int prt_epoch_is_newer(uint8_t epoch, uint8_t cur)
{
    uint8_t d = (uint8_t)((epoch & (PRT_HB_EPOCH_MOD - 1u)) -
                          (cur   & (PRT_HB_EPOCH_MOD - 1u)));
    d &= (uint8_t)(PRT_HB_EPOCH_MOD - 1u);
    return (d != 0u) && ((d & (PRT_HB_EPOCH_MOD >> 1u)) == 0u);
}

/* Anchor (or re-anchor) the session to `epoch`/`seq`.  Call after the first
 * sample ever, or when a newer epoch is observed.  Returns ACCEPT_NEW. */
static inline int prt_hb_session_reanchor(prt_hb_session_t *s,
                                         uint8_t epoch, uint16_t seq)
{
    s->anchored = 1;
    s->current_epoch = epoch & (uint8_t)(PRT_HB_EPOCH_MOD - 1u);
    s->expected_seq = (uint16_t)(seq + 1u);
    return PRT_SESS_ACCEPT_NEW;
}

/* Decide how a received sample (epoch, seq) should be treated.  Does NOT
 * modify the session state for the accepted cases; the caller applies the
 * result (advancing expected_seq on ACCEPT, re-anchoring on ACCEPT_NEW). */
static inline int prt_hb_session_decide(prt_hb_session_t *s,
                                       uint8_t epoch, uint16_t seq)
{
    uint8_t e = epoch & (uint8_t)(PRT_HB_EPOCH_MOD - 1u);

    if (!s->anchored)
        return PRT_SESS_NOT_ANCHORED;   /* first sample establishes the session */

    if (e != s->current_epoch) {
        if (prt_epoch_is_newer(e, s->current_epoch))
            return PRT_SESS_ACCEPT_NEW; /* producer restart -> fresh session */
        return PRT_SESS_REJECT_STALE;   /* old-session packet after restart */
    }

    if (seq < s->expected_seq)
        return PRT_SESS_REJECT_DUP;     /* duplicate / backward stale */
    return PRT_SESS_ACCEPT;             /* exact match or forward gap */
}

/* PRODUCER-side advance (Phase 2.0 Task 0.1 — seq-exhaustion fix).
 * Advance (epoch, seq) for the next heartbeat.  While seq < PRT_HB_SEQ_LAST it
 * simply increments.  At exhaustion the producer opens a NEW session: epoch
 * advances (mod 32) and seq restarts at 0.  The consumer already treats a
 * newer epoch as ACCEPT_NEW, so no wire-format, watchdog or policy change is
 * needed.  Previously the producer froze at 0x7FFF and re-sent it; the
 * consumer rejected those as duplicates, starving the watchdog after
 * 32768 beats (~54.6 min @100 ms) -> spurious MISSED_HEARTBEAT.  */
static inline void prt_hb_producer_advance(uint8_t *epoch, uint16_t *seq)
{
    if (*seq >= PRT_HB_SEQ_LAST) {
        *epoch = (uint8_t)((*epoch + 1u) & (PRT_HB_EPOCH_MOD - 1u));
        *seq = 0u;
    } else {
        (*seq)++;
    }
}

#endif /* PRT_HB_SESSION_H */

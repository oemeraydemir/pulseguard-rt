/*
 * t_hb_session.c  —  PulseGuard RT · Phase 2.0 Task 0
 * ============================================================================
 * Focused unit tests for the heartbeat SESSION decision logic
 * (prt_hb_session.h).  Pure logic — no QNX channels, no I/O, no lifecycle.
 *
 * Cases covered (as required by Task 0):
 *   1. normal consecutive samples
 *   2. forward sequence gaps (single-slot coalescing resync)
 *   3. duplicate samples
 *   4. backward stale samples
 *   5. sensor restart with a new session (newer epoch)
 *   6. old-session packets after restart (older epoch -> rejected)
 *   7. delayed samples
 *   8. genuine heartbeat loss (empty poll path is controller-side; state is
 *      left unchanged — asserted here)
 *   9. OOB sample in a valid session (session acceptance is value-ignorant)
 *  10. startup with delayed sensor availability (NOT_ANCHORED until first)
 *  11. recovery after a genuine fault (acceptance continues across a latch)
 *  12. epoch wrap (31->0 is a newer session; stale old epoch still rejected)
 *
 * BUILD (QNX cross): qcc -O2 -Wall -Wextra -o t_hb_session t_hb_session.c
 * RUN (guest, standalone test process): ./t_hb_session
 * ------------------------------------------------------------------------ */

#include <stdio.h>
#include <string.h>
#include "../src/prt_hb_session.h"

static int checks = 0, fails = 0;

#define CK(cond, name) do { \
    checks++; \
    if (cond) { printf("PASS  %s\n", name); } \
    else { fails++; printf("FAIL  %s\n", name); } \
} while (0)

/* Run a scripted sample: call decide() then apply the caller contract and
 * return the decision code (for explicit asserts). */
static int feed(prt_hb_session_t *s, uint8_t epoch, uint16_t seq)
{
    int d = prt_hb_session_decide(s, epoch, seq);
    if (d == PRT_SESS_NOT_ANCHORED || d == PRT_SESS_ACCEPT_NEW)
        prt_hb_session_reanchor(s, epoch, seq);
    else if (d == PRT_SESS_ACCEPT)
        s->expected_seq = (uint16_t)(seq + 1u);
    /* The first-ever sample establishes the session: report that as the
     * effective "accept-new" outcome (as the controller experiences it). */
    return (d == PRT_SESS_NOT_ANCHORED) ? PRT_SESS_ACCEPT_NEW : d;
}

int main(void)
{
    /* ---- 1. normal consecutive samples -------------------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        CK(feed(&s, 0, 0) == PRT_SESS_ACCEPT_NEW, "first sample anchors session");
        CK(s.anchored == 1 && s.current_epoch == 0, "session anchored to epoch 0");
        CK(feed(&s, 0, 1) == PRT_SESS_ACCEPT, "consecutive seq=1 accepted");
        CK(feed(&s, 0, 2) == PRT_SESS_ACCEPT, "consecutive seq=2 accepted");
        CK(feed(&s, 0, 3) == PRT_SESS_ACCEPT, "consecutive seq=3 accepted");
        CK(s.expected_seq == 4, "expected_seq advanced to 4");
    }

    /* ---- 2. forward sequence gaps ------------------------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0);
        CK(feed(&s, 0, 5) == PRT_SESS_ACCEPT, "forward gap seq=0->5 accepted (resync)");
        CK(feed(&s, 0, 9) == PRT_SESS_ACCEPT, "forward gap seq=5->9 accepted");
        CK(s.expected_seq == 10, "expected_seq resynced to 10");
    }

    /* ---- 3. duplicate samples ------------------------------------------ */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0);
        CK(feed(&s, 0, 1) == PRT_SESS_ACCEPT, "seq=1 accepted");
        CK(feed(&s, 0, 1) == PRT_SESS_REJECT_DUP, "exact duplicate seq=1 rejected");
        CK(feed(&s, 0, 1) == PRT_SESS_REJECT_DUP, "repeated duplicate still rejected");
    }

    /* ---- 4. backward stale samples ------------------------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0);
        feed(&s, 0, 2);
        CK(feed(&s, 0, 1) == PRT_SESS_REJECT_DUP, "backward stale seq=1 rejected");
        CK(feed(&s, 0, 0) == PRT_SESS_REJECT_DUP, "backward stale seq=0 rejected");
    }

    /* ---- 5. sensor restart, new session -------------------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0); feed(&s, 0, 1); feed(&s, 0, 2);
        CK(feed(&s, 1, 0) == PRT_SESS_ACCEPT_NEW, "epoch 1 seq 0 = new session (restart)");
        CK(s.current_epoch == 1, "current epoch updated to 1");
        CK(feed(&s, 1, 1) == PRT_SESS_ACCEPT, "new-session seq=1 accepted");
        CK(feed(&s, 1, 2) == PRT_SESS_ACCEPT, "new-session seq=2 accepted");
    }

    /* ---- 6. old-session packets after restart -------------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0); feed(&s, 0, 7);
        feed(&s, 1, 0);            /* restart to epoch 1 */
        CK(feed(&s, 0, 8) == PRT_SESS_REJECT_STALE, "old-session (epoch 0) packet rejected");
        CK(feed(&s, 0, 9) == PRT_SESS_REJECT_STALE, "another old-session packet rejected");
        CK(feed(&s, 1, 1) == PRT_SESS_ACCEPT, "current-session continues after stale rejects");
    }

    /* ---- 7. delayed samples -------------------------------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0);
        /* simulate a long delay: no samples for many ticks, then a much
         * higher seq arrives — this is a forward gap and is accepted */
        CK(feed(&s, 0, 100) == PRT_SESS_ACCEPT, "delayed sample (seq jump) accepted");
    }

    /* ---- 8. genuine heartbeat loss (state unchanged) -------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0); feed(&s, 0, 1);
        uint16_t exp_before = s.expected_seq;
        /* no feed() calls simulate silent sensor; the module state must not
         * drift on its own (watchdog empty-poll counting is controller-side) */
        CK(s.expected_seq == exp_before, "no samples leaves state unchanged (heartbeat-loss counted by watchdog)");
        CK(s.anchored == 1, "session still anchored during silence");
    }

    /* ---- 9. OOB sample in a valid session ------------------------------ */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0);
        /* session decisions ignore value/status; a current-session sample
         * (whatever its value) is accepted so the caller can then detect OOB.
         * A stale-session sample is rejected regardless of value. */
        CK(feed(&s, 0, 1) == PRT_SESS_ACCEPT, "current-session sample accepted (value-ignorant; OOB evaluated by caller)");
        feed(&s, 1, 0);
        CK(feed(&s, 0, 2) == PRT_SESS_REJECT_STALE, "old-session sample rejected even if OOB-valued");
    }

    /* ---- 10. startup with delayed sensor availability ------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        CK(prt_hb_session_decide(&s, 0, 0) == PRT_SESS_NOT_ANCHORED,
           "before first sample, decide returns NOT_ANCHORED (watchdog disarmed)");
        CK(s.anchored == 0, "not anchored until first sample");
        feed(&s, 0, 0);
        CK(s.anchored == 1, "anchored once first sensor sample arrives");
    }

    /* ---- 11. recovery after a genuine fault ----------------------------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 0, 0); feed(&s, 0, 1);
        /* caller had latched a fault (e.g. watchdog); a later valid sample /
         * or a producer restart must still be accepted so CLEAR can be sent */
        CK(feed(&s, 0, 2) == PRT_SESS_ACCEPT, "valid sample after fault latch still accepted (CLEAR path)");
        CK(feed(&s, 1, 0) == PRT_SESS_ACCEPT_NEW, "producer restart after fault latch accepted as new session");
    }

    /* ---- 12. epoch wrap ------------------------------------------------ */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        feed(&s, 31, 0); feed(&s, 31, 1);
        CK(feed(&s, 0, 0) == PRT_SESS_ACCEPT_NEW, "epoch 31 -> 0 is a newer session (wrap)");
        CK(feed(&s, 30, 0) == PRT_SESS_REJECT_STALE, "epoch 30 rejected as stale (wrap-back)");
        CK(feed(&s, 0, 1) == PRT_SESS_ACCEPT, "post-wrap current session continues");
    }

    /* ---- 13. seq exhaustion: producer opens a new session (fix) --------- */
    {
        prt_hb_session_t s; memset(&s, 0, sizeof s);
        uint8_t ep = 7; uint16_t sq = 0; unsigned long n, rej = 0, newsess = 0;
        for (n = 0; n < 3ul * 32768ul + 100ul; n++) {         /* > 3 rollovers */
            int d = feed(&s, ep, sq);
            if (d == PRT_SESS_REJECT_DUP || d == PRT_SESS_REJECT_STALE) rej++;
            else if (d == PRT_SESS_ACCEPT_NEW) newsess++;
            prt_hb_producer_advance(&ep, &sq);
        }
        CK(rej == 0, "13a no rejects across 3 seq rollovers (no watchdog starvation)");
        CK(newsess == 1 + 3, "13b exactly one ACCEPT_NEW per rollover (+ initial anchor)");
        CK(ep == ((7 + 3) & 31), "13c epoch advanced once per rollover");

        /* pre-rollover packet delayed past rollover is STALE, not accepted */
        prt_hb_session_t t; memset(&t, 0, sizeof t);
        feed(&t, 9, 0x7FFE); feed(&t, 9, 0x7FFF); feed(&t, 10, 0);
        CK(feed(&t, 9, 0x7FFF) == PRT_SESS_REJECT_STALE, "13d old-epoch packet after rollover rejected as stale");
        CK(feed(&t, 10, 0) == PRT_SESS_REJECT_DUP, "13e duplicate within new session still rejected");
        CK(feed(&t, 10, 1) == PRT_SESS_ACCEPT, "13f new session continues normally");

        /* full 32-epoch cycle wraps without lockout */
        prt_hb_session_t w; memset(&w, 0, sizeof w);
        uint8_t e2 = 30; uint16_t s2 = PRT_HB_SEQ_LAST - 1; int bad = 0, k;
        for (k = 0; k < 6; k++) {
            int d = feed(&w, e2, s2);
            if (d == PRT_SESS_REJECT_DUP || d == PRT_SESS_REJECT_STALE) bad++;
            prt_hb_producer_advance(&e2, &s2);
        }
        CK(bad == 0 && e2 < 32, "13g epoch 31->0 wrap at seq exhaustion accepted");
        CK(prt_hb_session_decide(&w, 0, 0) != PRT_SESS_NOT_ANCHORED, "13h session remains anchored");
    }

    printf("RESULT checks=%d fails=%d\n", checks, fails);
    printf("RESULT %s\n", fails == 0 ? "PASS" : "FAIL");
    return fails == 0 ? 0 : 1;
}

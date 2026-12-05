/*
 * t_cell_ack.c — Task 2 integration harness (process-boundary observation).
 * ============================================================================
 * Drives the safe_state_manager + virtual_cell actuator handshake and asserts
 * on the manager's IPC state-snapshot replies (NEVER on log lines).  It is
 * the only legitimate way a separate process can observe internal manager
 * state.
 *
 * Usage: t_cell_ack <scenario> <manager_pid>
 *
 * Scenarios:
 *   happy                       — real virtual_cell (normal) is running.  PROTECT ->
 *                                 SAFE_STOP -> SAFE_STOPPED confirmed via snapshot.
 *   resume_timeout              — virtual_cell is running with -d R (drops RESUME ACKs).
 *                                 PROTECT -> SAFE_STOPPED confirmed; then CLEAR+RESET ->
 *                                 RESUME issued; RESUME ACK is dropped -> manager times out
 *                                 -> stays SAFE_STATE_ACTIVE with actuator_result=UNKNOWN
 *                                 (fail-closed: recovery blocked by missing ACK).
 *   actuator                    — the harness ITSELF occupies 'prt_cell' and acts as the
 *                                 actuator, giving deterministic control to verify that a
 *                                 superseded (stale-seq) ACK is rejected and a late ACK
 *                                 with no pending command is ignored.
 *   absent                      — NO virtual_cell running.  SAFE_STOP -> UNKNOWN +
 *                                 SAFE_STATE_ACTIVE; RESUME send fail -> RESET REJECTED,
 *                                 stays latched + UNKNOWN.
 *   failed_preserves_unknown    — cell present for stop (SAFE_STOPPED confirmed), then cell
 *                                 disappears; a failed RESUME yields UNKNOWN and does NOT
 *                                 preserve the prior SAFE_STOPPED; state stays latched.
 *   recovery_blocked_until_cell_returns
 *                               — no cell -> RESET rejected (RESUME delivery fail), latch
 *                                 preserved; after a mock cell appears, a second RESET
 *                                 succeeds (RESUME delivered + RESUME_ACK -> NORMAL).
 *   resume_ack_happy            — normal cycle; RESUME_ACK received within deadline ->
 *                                 deferred RESET finalizes to NORMAL; reset_pending_finalize
 *                                 observed TRUE transiently.
 *   resume_ack_timeout          — mock cell receives RESUME but sends NO ACK; manager times
 *                                 out -> stays SAFE_STATE_ACTIVE + UNKNOWN, fault-clear
 *                                 preserved (fault_active=1, condition_cleared=1).
 *   resume_ack_wrong_seq        — mock cell ACKs with seq N-1 (stale); rejected; state stays
 *                                 active; UNKNOWN after deadline.
 *   resume_ack_late             — mock cell sends ACK after the deadline; late ACK rejected;
 *                                 state stays active.
 *   protect_during_pending_reset — new PROTECT with higher fault_seq while a RESET is pending
 *                                 cancels the pending reset, invalidates the ACK episode;
 *                                 old RESUME_ACK rejected as stale.
 *   duplicate_reset_during_pending — second RESET while a RESET is awaiting RESUME_ACK is
 *                                 ignored (one RESUME sent, deadline not reset).
 *
 *   --- RESUME-ACK convergence (owner decision A, 2026-11-29; mock cell = the harness, so BOTH views are asserted) ---
 *   reassert_*                  — need a manager built WITH -DPRT_REASSERT_STOP_ON_REJECTED_RESET:
 *     reassert_lost_resume_ack, reassert_unacked, reassert_stale_duplicate_acks, reassert_blocks_reset,
 *     reassert_new_protect_during_resume, reassert_cell_vanishes, reassert_controller_restart,
 *     reassert_manager_restart_phase1/phase2 (the runner kills + restarts the manager between them)
 *   real_cell_reassert          — REAL virtual_cell -d R + flag manager (manager view; cell view asserted by the runner from the cell log)
 *   no_reassert_default         — manager built WITHOUT the flag: behaviour exactly as before the decision.
 *   The REAL-cell variant (virtual_cell -d R) is driven by tool/guest_run_resume_ack_convergence.sh.
 *
 * BUILD (host cross-compile):  qcc -O2 -o t_cell_ack t_cell_ack.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "../src/prt_proto.h"

/* Mirror of the manager's internal state_t enum values (they live in
 * safe_state_manager.c, not in the shared header). */
#define ST_NORMAL          0u
#define ST_SAFE_ACTIVE     1u
#define ST_RESET_REJECTED  2u

static int g_pass = 0, g_fail = 0;
static void check(int cond, const char *name)
{
    if (cond) { printf("PASS: %s\n", name); g_pass += 1; }
    else      { printf("FAIL: %s\n", name); g_fail += 1; }
}

/* Connection to the manager's dedicated ACK channel (prt_ack).  ACK pulses
 * MUST NOT be sent on the prt_safe connection: the manager rejects ACKs
 * arriving there.  Queries and PROTECT/CLEAR stay on the prt_safe coid. */
static int g_ack_coid = -1;

static int open_ack_with_retry(void)
{
    int i;
    for (i = 0; i < 50; i++) {
        int c = name_open(PRT_ACK_NAME, 0);
        if (c != -1) return c;
        usleep(100 * 1000);
    }
    return -1;
}

static int open_safe_with_retry(void)
{
    int i;
    for (i = 0; i < 50; i++) {
        int c = name_open(PRT_SAFE_NAME, 0);
        if (c != -1) return c;
        usleep(100 * 1000);
    }
    return -1;
}

/* Send a state-snapshot query and read the reply.  Returns 0 on success. */
static int query_snapshot(int coid, prt_state_snapshot_t *out)
{
    prt_state_query_t q;
    memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC;
    q.request_id = 0xABu;
    q.query_type = PRT_QUERY_MANAGER_STATE;
    return MsgSend(coid, &q, sizeof q, out, sizeof *out);
}

/* Poll the snapshot until pred() is true or timeout_ms elapses. */
static int wait_snap(int coid, int (*pred)(const prt_state_snapshot_t *),
                     long timeout_ms)
{
    long waited = 0;
    const long step = 20;
    while (waited <= timeout_ms) {
        prt_state_snapshot_t s;
        if (query_snapshot(coid, &s) == 0 && pred(&s)) return 1;
        usleep((useconds_t)(step * 1000));
        waited += step;
    }
    return 0;
}

static int is_initial(const prt_state_snapshot_t *s)
{
    return s->state == ST_NORMAL && !s->fault_active && !s->pending_active &&
           s->actuator_result == 0;
}
static int is_stopped(const prt_state_snapshot_t *s)
{
    return s->state == ST_SAFE_ACTIVE && s->fault_active && !s->pending_active &&
           s->actuator_result == PRT_ACK_STATE_SAFE_STOPPED;
}
static int is_cleared(const prt_state_snapshot_t *s)
{
    return s->condition_cleared == 1 && s->state == ST_SAFE_ACTIVE;
}
static int is_pending_seq2(const prt_state_snapshot_t *s)
{
    return s->pending_active && s->pending_seq == 2 && s->actuator_result == 0;
}
static int is_seq2_done(const prt_state_snapshot_t *s)
{
    return !s->pending_active &&
           s->actuator_result == PRT_ACK_STATE_SAFE_STOPPED;
}
/* state==SAFE_STATE_ACTIVE, fault active, no pending, result==UNKNOWN */
static int is_active_unknown(const prt_state_snapshot_t *s)
{
    return s->state == ST_SAFE_ACTIVE && s->fault_active && !s->pending_active &&
           s->actuator_result == 0;
}
/* state==NORMAL, no pending, result==RESUME_RECEIVED (full happy resume) */
static int is_resumed(const prt_state_snapshot_t *s)
{
    return s->state == ST_NORMAL && !s->pending_active &&
           s->actuator_result == PRT_ACK_STATE_RESUME_RECEIVED;
}
/* Deferred RESET pending: SAFE_STATE_ACTIVE with a pending RESUME episode and
 * UNKNOWN result — this is how reset_pending_finalize is observed (the manager
 * has NOT yet released the latch). */
static int is_reset_pending(const prt_state_snapshot_t *s)
{
    return s->state == ST_SAFE_ACTIVE && s->pending_active &&
           s->pending_type == PRT_CELL_CMD_RESUME && s->actuator_result == 0;
}
/* Same, plus a specific pending cmd_seq (proves no second RESUME was sent).
 * Explicitly polled via wait_reset_pending_seq() below (predicates passed to
 * wait_snap must be single-argument). */
static int is_reset_pending_seq(const prt_state_snapshot_t *s, uint32_t seq)
{
    return is_reset_pending(s) && s->pending_seq == seq;
}
/* After a RESUME ACK timeout: SAFE_STATE_ACTIVE, fault still latched, clear
 * preserved, no pending, UNKNOWN result. */
static int is_latched_cleared(const prt_state_snapshot_t *s)
{
    return s->state == ST_SAFE_ACTIVE && s->fault_active &&
           s->condition_cleared == 1 && !s->pending_active &&
           s->actuator_result == 0;
}

/* Poll until the snapshot shows a pending RESUME episode with the given cmd_seq
 * (or timeout).  This is a two-argument predicate variant of wait_snap. */
static int wait_reset_pending_seq(int coid, uint32_t seq, long timeout_ms)
{
    long waited = 0;
    const long step = 10;
    while (waited <= timeout_ms) {
        prt_state_snapshot_t s;
        if (query_snapshot(coid, &s) == 0 && is_reset_pending_seq(&s, seq))
            return 1;
        usleep((useconds_t)(step * 1000));
        waited += step;
    }
    return 0;
}

/* Poll until active_fault_seq equals the given seq (a PROTECT superseded the
 * pending RESET).  Two-argument predicate variant of wait_snap. */
static int wait_fault_seq(int coid, uint32_t seq, long timeout_ms)
{
    long waited = 0;
    const long step = 10;
    while (waited <= timeout_ms) {
        prt_state_snapshot_t s;
        if (query_snapshot(coid, &s) == 0 &&
            s.state == ST_SAFE_ACTIVE && s.active_fault_seq == seq)
            return 1;
        usleep((useconds_t)(step * 1000));
        waited += step;
    }
    return 0;
}

/* Poll until the snapshot shows a pending command episode of the given type and
 * cmd_seq (or timeout).  Two-argument predicate variant of wait_snap. */
static int wait_pending_type_seq(int coid, uint8_t type, uint32_t seq,
                                 long timeout_ms)
{
    long waited = 0;
    const long step = 10;
    while (waited <= timeout_ms) {
        prt_state_snapshot_t s;
        if (query_snapshot(coid, &s) == 0 && s.pending_active &&
            s.pending_type == type && s.pending_seq == seq && s.state == ST_SAFE_ACTIVE)
            return 1;
        usleep((useconds_t)(step * 1000));
        waited += step;
    }
    return 0;
}

/* Wait on the harness's 'prt_cell' channel for a SAFE_STOP command carrying the
 * given cmd_seq.  Returns 1 on receipt. */
static int recv_cmd_seq(name_attach_t *at, uint32_t expect_seq)
{
    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t zero = 0;
    long waited = 0;
    while (waited <= 1000) {
        TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                     &ublk, &zero, NULL);
        struct _pulse p;
        int rv = MsgReceive(at->chid, &p, sizeof(p), NULL);
        if (rv == 0) {
            if (p.code == PRT_PULSE_CMD) {
                uint8_t c; uint32_t cs;
                if (prt_cell_unpack((uint32_t)p.value.sival_int, &c, &cs) == 0 &&
                    c == PRT_CELL_CMD_SAFE_STOP && cs == expect_seq) return 1;
            } else if (p.code == _PULSE_CODE_DISCONNECT) {
                ConnectDetach(p.scoid);
            }
        }
        usleep(20 * 1000); waited += 20;
    }
    return 0;
}

/* Wait on the harness's 'prt_cell' channel for a RESUME command; returns 1 on
 * receipt and stores its cmd_seq in *seq_out. */
static int recv_cmd_resume(name_attach_t *at, uint32_t *seq_out)
{
    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t zero = 0;
    long waited = 0;
    while (waited <= 1200) {
        TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                     &ublk, &zero, NULL);
        struct _pulse p;
        int rv = MsgReceive(at->chid, &p, sizeof(p), NULL);
        if (rv == 0) {
            if (p.code == PRT_PULSE_CMD) {
                uint8_t c; uint32_t cs;
                if (prt_cell_unpack((uint32_t)p.value.sival_int, &c, &cs) == 0 &&
                    c == PRT_CELL_CMD_RESUME) { *seq_out = cs; return 1; }
            } else if (p.code == _PULSE_CODE_DISCONNECT) {
                ConnectDetach(p.scoid);
            }
        }
        usleep(20 * 1000); waited += 20;
    }
    return 0;
}

static int send_fault(int coid, uint32_t seq, uint8_t reason, int code)
{
    uint32_t pk = prt_fault_pack(seq, reason);
    if (pk == PRT_FAULT_PACK_INVALID) return -1;
    if (MsgSendPulse(coid, -1, code, (int)pk) == -1) return -1;
    return 0;
}

/* ---- scenario: happy (real cell running) ---- */
static int scenario_happy(int coid)
{
    int rc = 0;
    check(wait_snap(coid, is_initial, 1000),
          "HAPPY: initial NORMAL/idle snapshot");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_stopped, 1500),
          "HAPPY: SAFE_STOP -> SAFE_STOPPED (real cell, simulated motion)");
    return rc;
}

/* ---- scenario: resume_timeout (cell -d R running) ---- */
static int scenario_resume_timeout(int coid, pid_t mgr)
{
    int rc = 0;
    check(wait_snap(coid, is_initial, 1000),
          "RT: initial NORMAL/idle snapshot");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_stopped, 1500),
          "RT: SAFE_STOP -> SAFE_STOPPED (cell -d R still ACKs SAFE_STOP)");
    /* CLEAR same fault seq, then RESET -> RESUME sent; cell drops its ACK. */
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_cleared, 1000),
          "RT: CLEAR observed (condition_cleared=true) before RESET");
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_reset_pending, 800),
          "RT: RESUME sent, deferred RESET pending (SAFE_STATE_ACTIVE)");
    check(wait_snap(coid, is_latched_cleared, 1200),
          "RT: RESUME ACK timeout -> stays SAFE_STATE_ACTIVE + UNKNOWN; clear preserved");
    return rc;
}

/* ---- scenario: actuator (harness occupies prt_cell) ---- */
static int scenario_actuator(int coid)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    int rc = 0;

    check(wait_snap(coid, is_initial, 1000),
          "ACT: initial NORMAL/idle snapshot");

    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t zero = 0;

    /* Send PROTECT(1) -> manager sends SAFE_STOP seq=1; do NOT ACK yet. */
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT(1) send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    {
        int got = 0; long waited = 0;
        while (waited <= 1000) {
            TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                         &ublk, &zero, NULL);
            struct _pulse p;
            int rv = MsgReceive(at->chid, &p, sizeof(p), NULL);
            if (rv == 0) {
                if (p.code == PRT_PULSE_CMD) {
                    uint8_t c; uint32_t cs;
                    if (prt_cell_unpack((uint32_t)p.value.sival_int, &c, &cs) == 0 &&
                        c == PRT_CELL_CMD_SAFE_STOP && cs == 1) { got = 1; break; }
                } else if (p.code == _PULSE_CODE_DISCONNECT) {
                    ConnectDetach(p.scoid);
                }
            }
            usleep(20 * 1000); waited += 20;
        }
        check(got, "ACT: received SAFE_STOP seq=1 (deliberately not ACKed)");
        if (!got) { name_detach(at, 0); return 1; }
    }

    /* Send PROTECT(2) (newer fault) -> manager arms SAFE_STOP seq=2, which
     * invalidates the still-pending seq=1 episode. */
    if (send_fault(coid, 2, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT(2) send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    {
        int got = 0; long waited = 0;
        while (waited <= 1000) {
            TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                         &ublk, &zero, NULL);
            struct _pulse p;
            int rv = MsgReceive(at->chid, &p, sizeof(p), NULL);
            if (rv == 0) {
                if (p.code == PRT_PULSE_CMD) {
                    uint8_t c; uint32_t cs;
                    if (prt_cell_unpack((uint32_t)p.value.sival_int, &c, &cs) == 0 &&
                        c == PRT_CELL_CMD_SAFE_STOP && cs == 2) { got = 1; break; }
                } else if (p.code == _PULSE_CODE_DISCONNECT) {
                    ConnectDetach(p.scoid);
                }
            }
            usleep(20 * 1000); waited += 20;
        }
        check(got, "ACT: received SAFE_STOP seq=2 (invalidates seq=1)");
        if (!got) { name_detach(at, 0); return 1; }
    }

    /* We must finish the whole seq=2 handshake within the manager's 200 ms
     * deadline, so send ACKs immediately (no sleeps) and only poll the
     * snapshot (20 ms steps) — the manager's own 200 ms timeout must NOT fire
     * before we deliver the matching ACK. */

    /* Late ACK for the superseded seq=1 -> must be REJECTED. */
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_pending_seq2, 800),
          "ACT: late seq=1 ACK REJECTED (superseded); still pending seq=2, result UNKNOWN");

    /* Matching ACK for seq=2 -> accepted. */
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 2);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_seq2_done, 800),
          "ACT: matching seq=2 ACK accepted -> SAFE_STOPPED");

    /* Late ACK with NO pending command -> ignored, result unchanged. */
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_seq2_done, 500),
          "ACT: late ACK with no pending command ignored; result unchanged");

    name_detach(at, 0);
    return rc;
}

/* ---- scenario: absent (NO virtual_cell running) ---- */
static int scenario_absent(int coid, pid_t mgr)
{
    int rc = 0;
    check(wait_snap(coid, is_initial, 1000),
          "ABSENT: initial NORMAL/idle snapshot");
    /* SAFE_STOP with the cell absent: name_open fails -> UNKNOWN. */
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_active_unknown, 1200),
          "ABSENT: SAFE_STOP with virtual_cell absent -> UNKNOWN (still SAFE_STATE_ACTIVE)");
    /* RESUME with the cell absent: CLEAR + RESET -> name_open fails -> UNKNOWN. */
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_cleared, 1000),
          "ABSENT: CLEAR observed before RESET");
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_active_unknown, 1200),
          "ABSENT: RESUME delivery fail -> RESET REJECTED; stays SAFE_STATE_ACTIVE + UNKNOWN");
    return rc;
}

/* ---- scenario: failed_preserves_unknown (cell present for stop, then
 *  disappears before RESUME) ---- */
static int scenario_failed_preserves_unknown(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    int rc = 0;

    check(wait_snap(coid, is_initial, 1000),
          "FPU: initial NORMAL/idle snapshot");

    /* Establish a REAL SAFE_STOPPED first (harness acts as the cell). */
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(recv_cmd_seq(at, 1),
          "FPU: received SAFE_STOP seq=1");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_stopped, 1500),
          "FPU: SAFE_STOPPED established first");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(wait_snap(coid, is_cleared, 1000),
          "FPU: CLEAR observed before RESET");

    /* Detach: the cell is now absent -> the manager's cached coid goes stale,
     * so the subsequent RESUME send fails. */
    name_detach(at, 0);
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_active_unknown, 1500),
          "FPU: failed RESUME -> UNKNOWN AND still SAFE_STATE_ACTIVE; prior SAFE_STOPPED did NOT survive");
    return rc;
}

/* ---- scenario: recovery_blocked_until_cell_returns ----
 * Proves the fail-closed reorder: with no cell running, RESUME delivery fails
 * -> RESET is REJECTED and the manager STAYS in SAFE_STATE_ACTIVE.  Only once
 * a cell is present does a second RESET succeed (RESUME delivered + ACK) and
 * the manager move to NORMAL. */
static int scenario_recovery_blocked(int coid, pid_t mgr)
{
    int rc = 0;
    check(wait_snap(coid, is_initial, 1000),
          "RECOVERY: initial NORMAL/idle snapshot");

    /* PROTECT with no cell running -> SAFE_STOP send fails -> UNKNOWN, active. */
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_active_unknown, 1200),
          "RECOVERY: SAFE_STOP absent -> UNKNOWN (SAFE_STATE_ACTIVE)");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_cleared, 1000),
          "RECOVERY: CLEAR observed");

    /* RESET #1: still no cell -> RESUME delivery fails -> REJECTED, latched. */
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) #1 failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_active_unknown, 1200),
          "RECOVERY: RESUME delivery fail -> RESET REJECTED; still SAFE_STATE_ACTIVE + UNKNOWN");

    /* Bring up a mock cell now (harness occupies prt_cell). */
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }

    /* RESET #2: cell present -> delivery succeeds -> ACCEPTED -> NORMAL. */
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) #2 failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    uint32_t rseq = 0;
    check(recv_cmd_resume(at, &rseq),
          "RECOVERY: RESUME command delivered to cell");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rseq);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_resumed, 1500),
          "RECOVERY: RESUME ACK accepted -> NORMAL + RESUME_RECEIVED");

    name_detach(at, 0);
    return rc;
}

/* ---- scenario: resume_ack_happy ----
 * Normal cycle: PROTECT -> SAFE_STOPPED -> CLEAR -> RESET.  The cell responds
 * with a valid RESUME_ACK within the deadline.  Assert the deferred finalize:
 * reset_pending_finalize (observed as a pending RESUME in SAFE_STATE_ACTIVE)
 * is TRUE transiently, then the manager transitions to NORMAL. */
static int scenario_resume_ack_happy(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    int rc = 0;

    check(wait_snap(coid, is_initial, 1000),
          "RAH: initial NORMAL/idle snapshot");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(recv_cmd_seq(at, 1), "RAH: received SAFE_STOP seq=1");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_stopped, 1500),
          "RAH: SAFE_STOPPED established");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(wait_snap(coid, is_cleared, 1000),
          "RAH: CLEAR observed before RESET");

    uint64_t t0 = prt_now_ms();
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    /* The deferred finalize must be observed transiently: RESUME pending while
     * still SAFE_STATE_ACTIVE (manager has NOT released the latch yet). */
    check(wait_snap(coid, is_reset_pending, 800),
          "RAH: reset_pending_finalize observed TRUE transiently (pending RESUME in SAFE_STATE_ACTIVE)");

    uint32_t rseq = 0;
    check(recv_cmd_resume(at, &rseq), "RAH: received RESUME command");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rseq);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_resumed, 1200),
          "RAH: RESUME_ACK accepted -> NORMAL + RESUME_RECEIVED");
    {
        uint64_t elapsed = prt_now_ms() - t0;
        check(elapsed <= 2000, "RAH: transition completes promptly after RESET request");
    }

    name_detach(at, 0);
    return rc;
}

/* ---- scenario: resume_ack_timeout ----
 * Mock cell receives RESUME but sends NO ACK.  RESET requested, RESUME sent
 * successfully, but no RESUME_ACK -> the manager times out: stays in
 * SAFE_STATE_ACTIVE with actuator_result=UNKNOWN, and the fault-clear
 * observation is preserved (fault_active=1, condition_cleared=1). */
static int scenario_resume_ack_timeout(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    int rc = 0;

    check(wait_snap(coid, is_initial, 1000),
          "RAT: initial NORMAL/idle snapshot");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(recv_cmd_seq(at, 1), "RAT: received SAFE_STOP seq=1");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_stopped, 1500),
          "RAT: SAFE_STOPPED established");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(wait_snap(coid, is_cleared, 1000),
          "RAT: CLEAR observed before RESET");

    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    uint32_t rseq = 0;
    check(recv_cmd_resume(at, &rseq), "RAT: RESUME command delivered (no ACK sent)");

    /* Within the deadline the manager must still be SAFE_STATE_ACTIVE (pending),
     * then time out to latched-cleared + UNKNOWN. */
    check(wait_snap(coid, is_reset_pending, 600),
          "RAT: RESUME pending (SAFE_STATE_ACTIVE) before timeout");
    check(wait_snap(coid, is_latched_cleared, 1200),
          "RAT: RESUME ACK timeout -> stays SAFE_STATE_ACTIVE + UNKNOWN; fault_active & condition_cleared preserved");

    name_detach(at, 0);
    return rc;
}

/* ---- scenario: resume_ack_wrong_seq ----
 * Mock cell receives RESUME (seq N) but ACKs with seq N-1 (stale).  The manager
 * rejects it as stale; state stays SAFE_STATE_ACTIVE; actuator_result becomes
 * UNKNOWN after the deadline. */
static int scenario_resume_ack_wrong_seq(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    int rc = 0;

    check(wait_snap(coid, is_initial, 1000),
          "RAW: initial NORMAL/idle snapshot");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(recv_cmd_seq(at, 1), "RAW: received SAFE_STOP seq=1");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_stopped, 1500), "RAW: SAFE_STOPPED established");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(wait_snap(coid, is_cleared, 1000), "RAW: CLEAR observed before RESET");

    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    uint32_t rseq = 0;
    check(recv_cmd_resume(at, &rseq), "RAW: received RESUME command");
    /* Send ACK with WRONG (stale) seq: rseq-1. */
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rseq - 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_reset_pending_seq(coid, rseq, 800),
          "RAW: stale (wrong-seq) ACK rejected; still pending same seq + SAFE_STATE_ACTIVE");
    check(wait_snap(coid, is_latched_cleared, 1200),
          "RAW: after deadline -> SAFE_STATE_ACTIVE + UNKNOWN; clear preserved");

    name_detach(at, 0);
    return rc;
}

/* ---- scenario: resume_ack_late ----
 * Mock cell sends ACK AFTER the deadline (>200 ms).  The manager has already
 * timed out (rejected the RESET) and the late ACK is ignored; state stays
 * SAFE_STATE_ACTIVE. */
static int scenario_resume_ack_late(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    int rc = 0;

    check(wait_snap(coid, is_initial, 1000),
          "RAL: initial NORMAL/idle snapshot");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(recv_cmd_seq(at, 1), "RAL: received SAFE_STOP seq=1");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_stopped, 1500), "RAL: SAFE_STOPPED established");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(wait_snap(coid, is_cleared, 1000), "RAL: CLEAR observed before RESET");

    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    uint32_t rseq = 0;
    check(recv_cmd_resume(at, &rseq), "RAL: received RESUME command");
    /* Wait for the manager to TIME OUT first (reject the RESET), THEN send the
     * late ACK. */
    check(wait_snap(coid, is_latched_cleared, 1200),
          "RAL: manager timed out (RESET rejected; SAFE_STATE_ACTIVE + UNKNOWN)");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rseq);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_latched_cleared, 800),
          "RAL: late ACK rejected (no pending command); still SAFE_STATE_ACTIVE + UNKNOWN");

    name_detach(at, 0);
    return rc;
}

/* ---- scenario: protect_during_pending_reset ----
 * Normal cycle up to SAFE_STATE_ACTIVE -> CLEAR -> RESET (RESUME sent).  Before
 * the RESUME_ACK arrives, inject a NEW PROTECT with a higher fault_seq.  The
 * pending RESET must be CANCELLED, the ACK episode invalidated, and
 * active_fault_seq updated to the new fault.  A later RESUME_ACK for the old
 * seq is rejected as stale. */
static int scenario_protect_during_pending_reset(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    int rc = 0;

    check(wait_snap(coid, is_initial, 1000),
          "PDP: initial NORMAL/idle snapshot");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT(1) send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(recv_cmd_seq(at, 1), "PDP: received SAFE_STOP seq=1");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_stopped, 1500), "PDP: SAFE_STOPPED established (fault 1)");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(wait_snap(coid, is_cleared, 1000), "PDP: CLEAR observed before RESET");

    /* RESET -> RESUME sent; verify pending finalize. */
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    uint32_t rseq = 0;
    check(recv_cmd_resume(at, &rseq), "PDP: received RESUME (old fault 1)");

    /* Before ACK, inject NEW PROTECT(2).  The manager must cancel the pending
     * RESET and send a fresh SAFE_STOP with the NEXT command seq (rseq+1). */
    if (send_fault(coid, 2, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT(2) send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    uint32_t stop_seq = rseq + 1;
    check(recv_cmd_seq(at, stop_seq), "PDP: new SAFE_STOP after PROTECT(2)");
    check(wait_fault_seq(coid, 2, 800),
          "PDP: active_fault_seq updated to 2; RESET pending cancelled");

    /* Old RESUME_ACK (for seq rseq) must now be rejected as stale. */
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rseq);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_pending_type_seq(coid, PRT_CELL_CMD_SAFE_STOP, stop_seq, 800),
          "PDP: stale RESUME_ACK rejected; still pending new SAFE_STOP");

    /* Complete the new handshake correctly. */
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, stop_seq);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_stopped, 800),
          "PDP: SAFE_STOP ACK accepted -> SAFE_STOPPED (fault 2)");

    name_detach(at, 0);
    return rc;
}

/* ---- scenario: duplicate_reset_during_pending ----
 * After a RESET (RESUME sent), before the RESUME_ACK arrives, send a SECOND
 * RESET.  The second RESET must be ignored: only ONE RESUME pulse is sent
 * (cmd_seq unchanged), and the pending deadline is not reset. */
static int scenario_duplicate_reset_during_pending(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    int rc = 0;

    check(wait_snap(coid, is_initial, 1000),
          "DRD: initial NORMAL/idle snapshot");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(recv_cmd_seq(at, 1), "DRD: received SAFE_STOP seq=1");
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_stopped, 1500), "DRD: SAFE_STOPPED established");

    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    check(wait_snap(coid, is_cleared, 1000), "DRD: CLEAR observed before RESET");

    /* First RESET -> RESUME sent. */
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) #1 failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    uint32_t rseq = 0;
    check(recv_cmd_resume(at, &rseq), "DRD: first RESUME command received");
    check(wait_reset_pending_seq(coid, rseq, 300),
          "DRD: pending RESUME (seq captured) after first RESET");

    /* Second RESET while pending must be ignored: no second RESUME (seq stays
     * the same), deadline not reset.  The duplicate-ignore is verified by the
     * manager log grep ("RESET IGNORED") in the guest runner, and by the fact
     * that the RESUME_ACK with the ORIGINAL seq=rseq is accepted below (had a
     * second RESUME been sent, its seq would differ and this ACK would be
     * rejected as stale). */
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) #2 failed errno=%d\n", errno);
        name_detach(at, 0); return 1;
    }
    /* Let the manager pick up the duplicate RESET at the next top-of-loop, then
     * finalize promptly — the ACK must arrive within the 200 ms deadline. */
    usleep(20 * 1000);
    {
        uint32_t ack = prt_ack_pack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rseq);
        MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
    }
    check(wait_snap(coid, is_resumed, 1200),
          "DRD: RESUME_ACK accepted -> NORMAL + RESUME_RECEIVED (only ONE RESUME sent)");

    name_detach(at, 0);
    return rc;
}

/* ---- Task 3: fine-grain PLC-state detection from the cell log file ----
 * Each active production state lasts ~500 ms, so the runner cannot reliably
 * detect a state entry with coarse shell polling.  The harness polls the cell's
 * log (usleep 10 ms) for the "-> STATE" transition token, then performs the
 * stop.  This runs on the same guest as the cell, so the path is local. */
static int file_has_state(const char *path, const char *state)
{
    FILE *fp = fopen(path, "r");
    if (!fp) return 0;
    char buf[8192];
    size_t n = fread(buf, 1, sizeof buf - 1, fp);
    fclose(fp);
    if (n == 0) return 0;
    buf[n] = '\0';
    char pat[64];
    snprintf(pat, sizeof pat, "-> %s", state);
    return strstr(buf, pat) != NULL;
}

static int wait_log_state(const char *path, const char *state, long timeout_ms)
{
    long waited = 0;
    const long step = 10;
    while (waited <= timeout_ms) {
        if (file_has_state(path, state)) return 1;
        usleep((useconds_t)(step * 1000));
        waited += step;
    }
    return 0;
}

/* ---- Task 3 scenario: normal_cycle ----
 * The Virtual PLC production-cycle assertions are made by the guest runner from
 * the cell's log (state sequence + cycle_count increment).  The harness here
 * verifies the protective manager stays healthy/NORMAL while a cycle runs. */
static int scenario_normal_cycle(int coid)
{
    int rc = 0;
    check(wait_snap(coid, is_initial, 1000),
          "NORMALCYCLE: manager healthy/NORMAL idle while PLC runs a cycle");
    return rc;
}

/* ---- Task 3 scenario: stop_mid_cycle ----
 * Real cell is producing; wait (via log) until it enters GRIP, then PROTECT(1)
 * -> manager sends SAFE_STOP -> real cell preempts into STOPPED and sends
 * SAFE_STOPPED after zero-velocity verification.  The runner asserts (from the
 * cell log) GRIP was interrupted and that production is frozen. */
static int scenario_stop_mid_cycle(int coid, const char *logpath)
{
    int rc = 0;
    check(wait_snap(coid, is_initial, 1000),
          "STOPMID: initial NORMAL/idle snapshot");
    /* 15 s: under the pipelined model GRIP (DWS weigh/classify/route) appears
     * only after spawn + belt travel + earlier DWS dwells, later than the old
     * 500 ms serial states. */
    check(wait_log_state(logpath, "GRIP", 15000),
          "STOPMID: cell reached GRIP (observed from log)");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_stopped, 1500),
          "STOPMID: SAFE_STOP -> SAFE_STOPPED (real cell, zero-velocity verified)");
    return rc;
}

/* ---- Task 3 scenario: resume_after_stop ----
 * Full manager/cell recovery round trip on the REAL cell: PROTECT ->
 * SAFE_STOPPED -> CLEAR -> RESET -> RESUME.  The cell's RESUME_ACK is receipt
 * only; the manager returns to NORMAL.  The runner asserts (cell log) that the
 * PLC went STOPPED->IDLE on resume and restarted production SEPARATELY via
 * IDLE->APPROACH, with cycle_count preserved. */
static int scenario_resume_after_stop(int coid, pid_t mgr)
{
    int rc = 0;
    check(wait_snap(coid, is_initial, 1000),
          "RESUMEAFTER: initial NORMAL/idle snapshot");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_stopped, 1500),
          "RESUMEAFTER: SAFE_STOPPED established (real cell)");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) {
        fprintf(stderr, "[t] CLEAR send failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_cleared, 1000),
          "RESUMEAFTER: CLEAR observed before RESET");
    if (kill(mgr, SIGUSR1) == -1) {
        fprintf(stderr, "[t] kill(SIGUSR1) failed errno=%d\n", errno);
        return 1;
    }
    check(wait_snap(coid, is_resumed, 1500),
          "RESUMEAFTER: RESUME accepted -> NORMAL (RESUME_ACK receipt only)");
    return rc;
}

/* ---- Task 3 scenario: stop_during_every_state ----
 * Invoked once per active state by the guest runner.  The harness waits (via
 * the cell log) for entry into the target state, then PROTECT(1) -> manager
 * sends SAFE_STOP -> real cell must preempt THAT state into STOPPED and reach
 * SAFE_STOPPED within the deadline.  The runner confirms from the cell log that
 * the interrupted state matches and that zero-velocity verification preceded the
 * ACK. */
static int scenario_stop_during_every_state(int coid, const char *state_label,
                                            const char *logpath)
{
    int rc = 0;
    char nm[128];
    snprintf(nm, sizeof nm, "STOPEVERY(%s): initial NORMAL/idle snapshot",
             state_label[0] ? state_label : "?");
    check(wait_snap(coid, is_initial, 1000), nm);
    /* 45 s: under the pipelined model the robot-phase wire states (LIFT,
     * CARRY, PLACE — mapped from the robot APPROACH/GRIP/LIFT/TRANSFER/PLACE/
     * VERIFY steps) become reachable only after spawn + DWS + AMR-dock + robot
     * pick, i.e. several seconds after the 500 ms serial-era states.
     * APPROACH/GRIP are seen much earlier. */
    check(wait_log_state(logpath, state_label, 45000),
          "STOPEVERY: cell reached target state (observed from log)");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) {
        fprintf(stderr, "[t] PROTECT send failed errno=%d\n", errno);
        return 1;
    }
    snprintf(nm, sizeof nm, "STOPEVERY(%s): SAFE_STOPPED reached (zero verified)",
             state_label[0] ? state_label : "?");
    check(wait_snap(coid, is_stopped, 1500), nm);
    return rc;
}

/* ======================================================================================================================
 * RESUME-ACK convergence (component 5, owner decision A of 2026-11-29)
 * ----------------------------------------------------------------------------------------------------------------------
 * The harness itself occupies 'prt_cell' (mock cell), so the CELL VIEW is asserted directly: exactly which commands the
 * cell received after the RESUME episode failed.  The MANAGER VIEW is asserted through the IPC snapshot.  Two builds:
 *   - manager built WITH -DPRT_REASSERT_STOP_ON_REJECTED_RESET : scenarios reassert_*
 *   - manager built WITHOUT the flag (default)                 : scenario  no_reassert_default
 * Sequence numbers are deterministic (manager default base 0): SAFE_STOP=1, RESUME=2, reasserted SAFE_STOP=3.
 * NOTHING here is a physical claim: the cell is a harness mock; a STOPPED/SAFE_STOPPED here is a protocol observation.
 * ==================================================================================================================== */

/* Receive the next command pulse on the mock cell.  1 = got one (type/seq returned), 0 = none within timeout_ms. */
static int recv_cmd_any(name_attach_t *at, uint8_t *type, uint32_t *seq, long timeout_ms)
{
    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t zero = 0;
    long waited = 0;
    while (waited <= timeout_ms) {
        TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE, &ublk, &zero, NULL);
        struct _pulse p;
        int rv = MsgReceive(at->chid, &p, sizeof(p), NULL);
        if (rv == 0) {
            if (p.code == PRT_PULSE_CMD) {
                uint8_t c; uint32_t cs;
                if (prt_cell_unpack((uint32_t)p.value.sival_int, &c, &cs) == 0) { *type = c; *seq = cs; return 1; }
            } else if (p.code == _PULSE_CODE_DISCONNECT) {
                ConnectDetach(p.scoid);
            }
        }
        usleep(10 * 1000); waited += 10;
    }
    return 0;
}

/* 1 if the cell receives NO command during the whole window (bounded-behaviour assertion). */
static int no_cmd_within(name_attach_t *at, long window_ms)
{
    uint8_t t; uint32_t s;
    if (recv_cmd_any(at, &t, &s, window_ms)) {
        printf("[t] UNEXPECTED command at the cell: %s seq=%u\n", t == PRT_CELL_CMD_SAFE_STOP ? "SAFE_STOP" : "RESUME", (unsigned)s);
        return 0;
    }
    return 1;
}

static void send_ack(uint8_t state, uint8_t zero, uint32_t seq)
{
    uint32_t ack = prt_ack_pack(state, zero, seq);
    MsgSendPulse(g_ack_coid, -1, PRT_PULSE_ACK, (int)ack);
}

/* Latch still intact and clear observation preserved (manager view); never any claim of NORMAL. */
static int latch_intact(const prt_state_snapshot_t *s)
{
    return s->state == ST_SAFE_ACTIVE && s->fault_active && s->condition_cleared == 1;
}
static int snap_pending_stop(const prt_state_snapshot_t *s, uint32_t seq)
{
    return latch_intact(s) && s->pending_active && s->pending_type == PRT_CELL_CMD_SAFE_STOP &&
           s->pending_seq == seq && s->actuator_result != PRT_ACK_STATE_SAFE_STOPPED;
}

/* Shared prelude: PROTECT(1) -> SAFE_STOP seq1 ACKed SAFE_STOPPED -> CLEAR -> RESET -> RESUME (seq2) delivered, NO ACK. */
static int drive_to_lost_resume_ack(int coid, name_attach_t *at, pid_t mgr, const char *tag, uint32_t *rseq)
{
    char nm[96];
    snprintf(nm, sizeof nm, "%s: initial NORMAL/idle snapshot", tag);
    check(wait_snap(coid, is_initial, 1000), nm);
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) return 1;
    snprintf(nm, sizeof nm, "%s: cell received SAFE_STOP seq=1", tag);
    check(recv_cmd_seq(at, 1), nm);
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
    snprintf(nm, sizeof nm, "%s: SAFE_STOPPED established (protocol observation)", tag);
    check(wait_snap(coid, is_stopped, 1500), nm);
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) return 1;
    snprintf(nm, sizeof nm, "%s: CLEAR observed before RESET", tag);
    check(wait_snap(coid, is_cleared, 1000), nm);
    if (kill(mgr, SIGUSR1) == -1) return 1;
    snprintf(nm, sizeof nm, "%s: cell received RESUME (its receipt-ACK is withheld = lost)", tag);
    check(recv_cmd_resume(at, rseq), nm);
    return 0;
}

/* ---- reassert_lost_resume_ack: lost RESUME ACK -> exactly one fresh SAFE_STOP; ACKed -> stopped; nothing further ---- */
static int scenario_reassert_lost_resume_ack(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0, ts = 0; uint8_t tt = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA1", &rseq)) { name_detach(at, 0); return 1; }
    /* CELL VIEW: after the RESUME timeout the cell must receive exactly one SAFE_STOP with a NEW sequence. */
    check(recv_cmd_any(at, &tt, &ts, 800) && tt == PRT_CELL_CMD_SAFE_STOP && ts == rseq + 1,
          "RA1: CELL got one fresh SAFE_STOP (seq = RESUME seq + 1) after the RESUME ACK timeout");
    /* MANAGER VIEW: still latched, clear preserved, new SAFE_STOP episode pending, NOT claimed stopped. */
    {
        prt_state_snapshot_t s;
        check(query_snapshot(coid, &s) == 0 && snap_pending_stop(&s, rseq + 1),
              "RA1: manager latched (fault_active, clear preserved), SAFE_STOP episode pending, no SAFE_STOPPED claimed");
    }
    send_ack(PRT_ACK_STATE_STOP_RECEIVED, 0, rseq + 1);
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rseq + 1);
    check(wait_snap(coid, is_stopped, 800), "RA1: correlated SAFE_STOPPED accepted -> SAFE_STOPPED (manager still latched)");
    check(no_cmd_within(at, 700), "RA1: CELL view: no further command (no RESUME, no second SAFE_STOP) - bounded, no automatic resume");
    {
        prt_state_snapshot_t s;
        check(query_snapshot(coid, &s) == 0 && s.state == ST_SAFE_ACTIVE && s.fault_active && !s.pending_active,
              "RA1: manager stays latched after convergence; no automatic return to NORMAL");
    }
    name_detach(at, 0);
    return 0;
}

/* ---- reassert_unacked: reasserted SAFE_STOP is not acknowledged -> UNKNOWN, never SAFE_STOPPED, no second reassertion ---- */
static int scenario_reassert_unacked(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0, ts = 0; uint8_t tt = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA2", &rseq)) { name_detach(at, 0); return 1; }
    check(recv_cmd_any(at, &tt, &ts, 800) && tt == PRT_CELL_CMD_SAFE_STOP && ts == rseq + 1,
          "RA2: CELL got the one reasserted SAFE_STOP (no ACK will be sent)");
    check(wait_snap(coid, is_latched_cleared, 1200),
          "RA2: reasserted SAFE_STOP timed out -> latched, clear preserved, actuator UNKNOWN (no SAFE_STOPPED claimed)");
    check(no_cmd_within(at, 900), "RA2: CELL view: NO second SAFE_STOP and NO RESUME after the second timeout (bounded: one attempt)");
    {
        prt_state_snapshot_t s;
        check(query_snapshot(coid, &s) == 0 && is_latched_cleared(&s), "RA2: manager still latched + UNKNOWN after the quiet window");
    }
    name_detach(at, 0);
    return 0;
}

/* ---- reassert_stale_duplicate_acks: stale / wrong-type / wrong-seq / duplicate ACKs never authorize or complete anything ---- */
static int scenario_reassert_stale_duplicate_acks(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0, ts = 0; uint8_t tt = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA3", &rseq)) { name_detach(at, 0); return 1; }
    check(recv_cmd_any(at, &tt, &ts, 800) && tt == PRT_CELL_CMD_SAFE_STOP && ts == rseq + 1, "RA3: reasserted SAFE_STOP delivered");
    const uint32_t rs = rseq + 1;
    prt_state_snapshot_t s;
    /* late RESUME receipt for the FAILED transaction: must not finalize anything */
    send_ack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rseq);
    usleep(60 * 1000);
    check(query_snapshot(coid, &s) == 0 && snap_pending_stop(&s, rs) && s.state == ST_SAFE_ACTIVE,
          "RA3: late RESUME ACK of the failed transaction rejected; still latched, reasserted episode untouched");
    /* right sequence, wrong answer type (RESUME_RECEIVED answering a SAFE_STOP) */
    send_ack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rs);
    usleep(60 * 1000);
    check(query_snapshot(coid, &s) == 0 && snap_pending_stop(&s, rs), "RA3: RESUME_RECEIVED with the reassert seq rejected (wrong type); latched");
    /* wrong sequence: SAFE_STOPPED of the ORIGINAL stop episode (seq1) */
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, 1);
    usleep(60 * 1000);
    check(query_snapshot(coid, &s) == 0 && snap_pending_stop(&s, rs), "RA3: SAFE_STOPPED with old seq=1 rejected (stale); no SAFE_STOPPED claimed");
    /* valid receipt, then duplicate receipt */
    send_ack(PRT_ACK_STATE_STOP_RECEIVED, 0, rs);
    send_ack(PRT_ACK_STATE_STOP_RECEIVED, 0, rs);
    usleep(60 * 1000);
    check(query_snapshot(coid, &s) == 0 && snap_pending_stop(&s, rs) && s.actuator_result == PRT_ACK_STATE_STOP_RECEIVED,
          "RA3: STOP_RECEIVED is a receipt only (episode still pending); duplicate receipt rejected");
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs);
    check(wait_snap(coid, is_stopped, 800), "RA3: correlated SAFE_STOPPED accepted");
    /* duplicate / late ACKs after completion */
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs);
    send_ack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rseq);
    send_ack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rs);
    usleep(100 * 1000);
    check(query_snapshot(coid, &s) == 0 && is_stopped(&s),
          "RA3: duplicate SAFE_STOPPED and late RESUME ACKs after completion ignored; manager stays latched and SAFE_STOPPED");
    check(no_cmd_within(at, 600), "RA3: CELL view: no further command");
    name_detach(at, 0);
    return 0;
}

/* ---- reassert_blocks_reset: a RESET cannot overtake the unconfirmed reassertion; recovery needs a NEW operator RESET ---- */
static int scenario_reassert_blocks_reset(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0, ts = 0; uint8_t tt = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA4", &rseq)) { name_detach(at, 0); return 1; }
    check(recv_cmd_any(at, &tt, &ts, 800) && tt == PRT_CELL_CMD_SAFE_STOP && ts == rseq + 1, "RA4: reasserted SAFE_STOP delivered");
    const uint32_t rs = rseq + 1;
    kill(mgr, SIGUSR1);   /* operator RESET while the reasserted stop is unconfirmed */
    check(no_cmd_within(at, 150), "RA4: CELL view: RESET during the pending reassertion produced NO RESUME");
    {
        prt_state_snapshot_t s;
        check(query_snapshot(coid, &s) == 0 && snap_pending_stop(&s, rs), "RA4: manager refused the RESET; reasserted episode still pending; latched");
    }
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs);
    check(wait_snap(coid, is_stopped, 800), "RA4: reasserted stop confirmed");
    check(no_cmd_within(at, 500), "RA4: CELL view: no automatic RESUME after confirmation (recovery needs a new operator RESET)");
    kill(mgr, SIGUSR1);   /* new, explicit operator sequence */
    uint32_t r2 = 0;
    check(recv_cmd_resume(at, &r2) && r2 > rs, "RA4: a NEW operator RESET sends a NEW RESUME (new sequence)");
    send_ack(PRT_ACK_STATE_RESUME_RECEIVED, 0, r2);
    check(wait_snap(coid, is_resumed, 1200), "RA4: valid RESUME ACK of the new transaction -> NORMAL");
    name_detach(at, 0);
    return 0;
}

/* ---- reassert_new_protect_during_resume: a newer PROTECT supersedes the RESUME; the old RESUME timeout adds nothing ---- */
static int scenario_reassert_new_protect_during_resume(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA5", &rseq)) { name_detach(at, 0); return 1; }
    if (send_fault(coid, 2, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) { name_detach(at, 0); return 1; }
    check(recv_cmd_seq(at, rseq + 1), "RA5: fault during RESUME -> SAFE_STOP (from the new PROTECT) delivered");
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rseq + 1);
    check(wait_snap(coid, is_stopped, 800), "RA5: SAFE_STOPPED for the new fault");
    check(no_cmd_within(at, 700), "RA5: CELL view: the superseded RESUME's timeout produced NO extra SAFE_STOP and no RESUME");
    name_detach(at, 0);
    return 0;
}

/* ---- reassert_cell_vanishes: the cell disappears before the reassertion -> not sent -> UNKNOWN, latched, never SAFE_STOPPED ---- */
static int scenario_reassert_cell_vanishes(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA6", &rseq)) { name_detach(at, 0); return 1; }
    name_detach(at, 0);    /* the actuator endpoint is gone before the RESUME deadline */
    check(wait_snap(coid, is_latched_cleared, 1500),
          "RA6: reassertion could not be delivered -> latched, clear preserved, actuator UNKNOWN (no SAFE_STOPPED claimed)");
    usleep(500 * 1000);
    {
        prt_state_snapshot_t s;
        check(query_snapshot(coid, &s) == 0 && is_latched_cleared(&s), "RA6: still latched + UNKNOWN after a quiet window (no retry loop)");
    }
    return 0;
}

/* ---- reassert_controller_restart: a restarted controller reconnects and replays a stale PROTECT; nothing is re-issued ---- */
static int scenario_reassert_controller_restart(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0, ts = 0; uint8_t tt = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA7", &rseq)) { name_detach(at, 0); return 1; }
    check(recv_cmd_any(at, &tt, &ts, 800) && tt == PRT_CELL_CMD_SAFE_STOP && ts == rseq + 1, "RA7: reasserted SAFE_STOP delivered");
    /* the controller process dies and a new one connects: new coid, stale PROTECT(1) replay */
    name_close(coid);
    int c2 = open_safe_with_retry();
    check(c2 != -1, "RA7: restarted controller reconnects to prt_safe");
    if (c2 == -1) { name_detach(at, 0); return 1; }
    send_fault(c2, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT);
    check(no_cmd_within(at, 300), "RA7: CELL view: replayed PROTECT(1) from the restarted controller caused no new command");
    {
        prt_state_snapshot_t s;
        check(query_snapshot(c2, &s) == 0 && s.state == ST_SAFE_ACTIVE && s.fault_active && s.condition_cleared == 1,
              "RA7: manager latch unchanged by the restarted controller");
    }
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rseq + 1);
    check(wait_snap(c2, is_stopped, 800), "RA7: reasserted stop still completes with its correlated ACK");
    name_close(c2);
    name_detach(at, 0);
    return 0;
}

/* ---- reassert_manager_restart_phase1/2: runner kills + restarts the manager between the phases ---- */
static int scenario_reassert_manager_restart_phase1(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0, ts = 0; uint8_t tt = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA8a", &rseq)) { name_detach(at, 0); return 1; }
    check(recv_cmd_any(at, &tt, &ts, 800) && tt == PRT_CELL_CMD_SAFE_STOP && ts == rseq + 1, "RA8a: reasserted SAFE_STOP delivered (episode now pending, not ACKed)");
    printf("[t] RA8a: the guest runner now kills and restarts safe_state_manager\n");
    name_detach(at, 0);
    return 0;
}
static int scenario_reassert_manager_restart_phase2(int coid)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    /* A restarted manager does not inherit the latch or any episode (documented: manager_started_latch_not_inherited).
     * It must therefore start NORMAL/idle and must neither send a command nor accept the old episode's ACK. */
    check(wait_snap(coid, is_initial, 1500), "RA8b: restarted manager starts NORMAL/idle (volatile state not inherited)");
    send_ack(PRT_ACK_STATE_SAFE_STOPPED, 1, 3);      /* ACK of the previous manager's reasserted episode */
    send_ack(PRT_ACK_STATE_RESUME_RECEIVED, 0, 2);   /* receipt of the previous manager's failed RESUME */
    usleep(150 * 1000);
    {
        prt_state_snapshot_t s;
        check(query_snapshot(coid, &s) == 0 && is_initial(&s), "RA8b: previous-instance ACKs ignored (no pending episode)");
    }
    check(no_cmd_within(at, 600), "RA8b: CELL view: the restarted manager sent no command by itself");
    name_detach(at, 0);
    return 0;
}

/* ---- real_cell_reassert: REAL virtual_cell -d R + manager built WITH the flag.  Manager view only here; the CELL view
 * (SAFE_STOP received after the RESUME, no production transition afterwards) is asserted from the cell log by
 * tool/guest_run_resume_ack_convergence.sh. ---- */
static int scenario_real_cell_reassert(int coid, pid_t mgr)
{
    check(wait_snap(coid, is_initial, 1000), "RR: initial NORMAL/idle snapshot");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_PROTECT) == -1) return 1;
    check(wait_snap(coid, is_stopped, 1500), "RR: SAFE_STOPPED (cell -d R still ACKs SAFE_STOP)");
    if (send_fault(coid, 1, PRT_REASON_OOB, PRT_PULSE_CLEAR) == -1) return 1;
    check(wait_snap(coid, is_cleared, 1000), "RR: CLEAR observed before RESET");
    if (kill(mgr, SIGUSR1) == -1) return 1;
    check(wait_snap(coid, is_reset_pending, 800), "RR: RESUME sent, deferred RESET pending");
    /* the cell resumed and dropped its receipt; after the timeout the manager reasserts; the real cell ACKs the stop again */
    check(wait_snap(coid, is_stopped, 1500), "RR: after the RESUME timeout the reasserted SAFE_STOP is ACKed -> SAFE_STOPPED again; latched; no NORMAL");
    usleep(700 * 1000);
    {
        prt_state_snapshot_t s;
        check(query_snapshot(coid, &s) == 0 && s.state == ST_SAFE_ACTIVE && s.fault_active && !s.pending_active,
              "RR: still latched after a quiet window (no automatic resume, no retry loop)");
    }
    return 0;
}

/* ---- no_reassert_default: manager built WITHOUT the flag - behaviour exactly as before the decision ---- */
static int scenario_no_reassert_default(int coid, pid_t mgr)
{
    name_attach_t *at = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!at) { perror("[t] name_attach(prt_cell)"); return 1; }
    uint32_t rseq = 0;
    if (drive_to_lost_resume_ack(coid, at, mgr, "RA0", &rseq)) { name_detach(at, 0); return 1; }
    check(wait_snap(coid, is_latched_cleared, 1200), "RA0: RESUME ACK timeout -> latched + UNKNOWN (unchanged default behaviour)");
    check(no_cmd_within(at, 700), "RA0: CELL view: default build sends NO reassertion (documented residual divergence)");
    name_detach(at, 0);
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);

    if (argc < 3) {
        fprintf(stderr, "usage: %s <scenario> <manager_pid> [arg] [arg2]\n",
                argv[0]);
        return 2;
    }
    const char *scenario = argv[1];
    pid_t mgr = (pid_t)atol(argv[2]);
    const char *arg3 = (argc >= 4) ? argv[3] : "";
    const char *arg4 = (argc >= 5) ? argv[4] : "";

    int coid = open_safe_with_retry();
    if (coid == -1) {
        fprintf(stderr, "[t] cannot connect to '%s': %s\n",
                PRT_SAFE_NAME, strerror(errno));
        return 2;
    }

    g_ack_coid = open_ack_with_retry();
    if (g_ack_coid == -1) {
        fprintf(stderr, "[t] cannot connect to '%s': %s\n",
                PRT_ACK_NAME, strerror(errno));
        return 2;
    }

    int rc = 0;
    if (strcmp(scenario, "happy") == 0) {
        rc = scenario_happy(coid);
    } else if (strcmp(scenario, "resume_timeout") == 0) {
        rc = scenario_resume_timeout(coid, mgr);
    } else if (strcmp(scenario, "actuator") == 0) {
        rc = scenario_actuator(coid);
    } else if (strcmp(scenario, "absent") == 0) {
        rc = scenario_absent(coid, mgr);
    } else if (strcmp(scenario, "failed_preserves_unknown") == 0) {
        rc = scenario_failed_preserves_unknown(coid, mgr);
    } else if (strcmp(scenario, "recovery_blocked_until_cell_returns") == 0) {
        rc = scenario_recovery_blocked(coid, mgr);
    } else if (strcmp(scenario, "resume_ack_happy") == 0) {
        rc = scenario_resume_ack_happy(coid, mgr);
    } else if (strcmp(scenario, "resume_ack_timeout") == 0) {
        rc = scenario_resume_ack_timeout(coid, mgr);
    } else if (strcmp(scenario, "resume_ack_wrong_seq") == 0) {
        rc = scenario_resume_ack_wrong_seq(coid, mgr);
    } else if (strcmp(scenario, "resume_ack_late") == 0) {
        rc = scenario_resume_ack_late(coid, mgr);
    } else if (strcmp(scenario, "protect_during_pending_reset") == 0) {
        rc = scenario_protect_during_pending_reset(coid, mgr);
    } else if (strcmp(scenario, "duplicate_reset_during_pending") == 0) {
        rc = scenario_duplicate_reset_during_pending(coid, mgr);
    } else if (strcmp(scenario, "reassert_lost_resume_ack") == 0) {
        rc = scenario_reassert_lost_resume_ack(coid, mgr);
    } else if (strcmp(scenario, "reassert_unacked") == 0) {
        rc = scenario_reassert_unacked(coid, mgr);
    } else if (strcmp(scenario, "reassert_stale_duplicate_acks") == 0) {
        rc = scenario_reassert_stale_duplicate_acks(coid, mgr);
    } else if (strcmp(scenario, "reassert_blocks_reset") == 0) {
        rc = scenario_reassert_blocks_reset(coid, mgr);
    } else if (strcmp(scenario, "reassert_new_protect_during_resume") == 0) {
        rc = scenario_reassert_new_protect_during_resume(coid, mgr);
    } else if (strcmp(scenario, "reassert_cell_vanishes") == 0) {
        rc = scenario_reassert_cell_vanishes(coid, mgr);
    } else if (strcmp(scenario, "reassert_controller_restart") == 0) {
        rc = scenario_reassert_controller_restart(coid, mgr);
    } else if (strcmp(scenario, "reassert_manager_restart_phase1") == 0) {
        rc = scenario_reassert_manager_restart_phase1(coid, mgr);
    } else if (strcmp(scenario, "reassert_manager_restart_phase2") == 0) {
        rc = scenario_reassert_manager_restart_phase2(coid);
    } else if (strcmp(scenario, "real_cell_reassert") == 0) {
        rc = scenario_real_cell_reassert(coid, mgr);
    } else if (strcmp(scenario, "no_reassert_default") == 0) {
        rc = scenario_no_reassert_default(coid, mgr);
    } else if (strcmp(scenario, "normal_cycle") == 0) {
        rc = scenario_normal_cycle(coid);
    } else if (strcmp(scenario, "stop_mid_cycle") == 0) {
        rc = scenario_stop_mid_cycle(coid, arg3);
    } else if (strcmp(scenario, "resume_after_stop") == 0) {
        rc = scenario_resume_after_stop(coid, mgr);
    } else if (strcmp(scenario, "stop_during_every_state") == 0) {
        rc = scenario_stop_during_every_state(coid, arg3, arg4);
    } else {
        fprintf(stderr, "[t] unknown scenario '%s'\n", scenario);
        rc = 2;
    }

    name_close(coid);
    printf("\nSUMMARY: %d passed, %d failed\n", g_pass, g_fail);
    if (rc != 0) return rc;
    return (g_fail == 0) ? 0 : 1;
}

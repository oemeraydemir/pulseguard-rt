/*
 * safe_state_manager.c  —  PulseGuard RT · Sprint 1 · TASK 3
 * ============================================================================
 * Independent safe-state authority for the protective path.
 *
 *   rt_controller --PROTECT/CLEAR pulses--> safe_state_manager
 *
 * State machine (explicit, latched):
 *   NORMAL  ->  SAFE_STATE_ACTIVE   (on first valid PROTECT pulse)
 *             ->  RESET_REJECTED     (a RESET attempted while the fault
 *                                     condition is still active)
 *
 * Observation vs. action (strict separation + freshness):
 *   - CLEAR pulses are OBSERVATION only.  They set the internal
 *     `condition_cleared` flag (the controller has seen the cause go away)
 *     and refresh `last_clear_ms`.  They NEVER change the state machine.
 *   - Each fault event carries a fault sequence number (see prt_proto.h).  A
 *     CLEAR is accepted as an observation ONLY when its fault sequence matches
 *     the currently active fault; a stale/duplicate/mismatched CLEAR is
 *     ignored and cannot authorize RESET.
 *   - Every newly accepted PROTECT (a first fault, or a NEWER fault) resets
 *     `condition_cleared` and `last_clear_ms` so a previously CLEAR can never
 *     authorize RESET for the newer fault.
 *   - A PROTECT is accepted as a new fault only when its fault seq is
 *     STRICTLY greater than the manager's persistent high-water mark
 *     `highest_fault_seq` (monotonic check).  The high-water mark is NEVER
 *     reset by RESET: it survives the RESET for the lifetime of the manager
 *     process, so a stale/duplicate PROTECT from a previous fault episode is
 *     still rejected AFTER a RESET, while a genuinely newer fault is
 *     accepted.  Equal => duplicate (ignored); lower => stale (rejected,
 *     state unchanged).  This prevents an old PROTECT from replacing the
 *     current fault context — including across a RESET.
 *   - `highest_fault_seq` is updated ONLY when a new PROTECT is accepted.
 *     RESET clears the ACTIVE fault context (`active_fault_seq`,
 *     `condition_cleared`, `last_clear_ms`, `fault_active`) but preserves
 *     the high-water mark.
 *   - RESET is the ONLY ACTION that may transition out of the latched safe
 *     state, and only when the observation confirms the clear:
 *     `state == SAFE_STATE_ACTIVE && condition_cleared`.  Otherwise it is
 *     rejected and the state remains latched.
 *
 * Rules
 *   - On the FIRST valid PROTECT pulse: immediately transition to
 *     SAFE_STATE_ACTIVE, print "SAFE STATE ACTIVATED: <reason>", and record
 *     the fault reason/timestamp.
 *   - STAYS latched even if normal heartbeats resume.  A CLEAR pulse only
 *     records the observation; it does NOT return to NORMAL.
 *   - Ignores duplicate PROTECT pulses without clearing or restarting state.
 *   - NEVER returns to NORMAL automatically.
 *   - RESET is an EXPLICIT request delivered as the SIGUSR1 signal (an
 *     existing QNX command-line mechanism: `kill -USR1 <pid>`).  A reset
 *     does NOT clear the fault by itself: it is REJECTED while the observed
 *     condition is still active (state -> RESET_REJECTED, stays latched).
 *     It is accepted ONLY after the controller has confirmed the condition
 *     is clear (condition_cleared == true).
 *
 * BUILD (host cross-compile)
 *   qcc -O2 -o safe_state_manager safe_state_manager.c
 *
 * STATUS: Sprint 0-proven patterns + new application logic.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <pthread.h>
#include <errno.h>
#include <time.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "prt_proto.h"
#include "prt_rt.h"
#include "prt_latch_store.h"   /* OWNER DECISION 2026-12-01: persistent protective latch */

typedef enum {
    ST_NORMAL = 0,
    ST_SAFE_ACTIVE,
    ST_RESET_REJECTED
} state_t;

static volatile sig_atomic_t g_reset_requested = 0;
static void on_reset(int sig) { (void)sig; g_reset_requested = 1; }

/* OWNER DECISION 2026-12-01 - BUILD IDENTITY EVIDENCE FOR OPTION A.
 *
 * The owner decision requires that the production build ACTUALLY passes -DPRT_REASSERT_STOP_ON_REJECTED_RESET, that the flag is
 * recorded in the build identity, and that the DEPLOYED BINARY can be shown to contain the expected feature.  Automating that
 * verification is the whole point: reading a shell variable proves nothing about the artefact that was deployed.
 *
 * This function returns a string that always appears in the binary of BOTH configurations, with a different value, so a hash
 * match or a `strings`/grep on the deployed file is a positive test rather than an assumption:
 *     PRT_FEATURE_REASSERT_STOP_ON_REJECTED_RESET=on|off
 * It is used by `--build-id` (see main) and by the startup banner, so the running process states its own configuration instead of
 * an operator having to remember which build was copied to the target.  A feature flag is NOT a safety claim: "on" says the code
 * is compiled in, never that the behaviour has been executed or accepted. */
static const char *prt_feature_identity(void)
{
#ifdef PRT_REASSERT_STOP_ON_REJECTED_RESET
    return "PRT_FEATURE_REASSERT_STOP_ON_REJECTED_RESET=on";
#else
    return "PRT_FEATURE_REASSERT_STOP_ON_REJECTED_RESET=off";
#endif
}

static const char *reason_str(long code)
{
    switch (code) {
    case PRT_REASON_MISSED_HB: return "MISSED_HEARTBEAT";
    case PRT_REASON_OOB:       return "OUT_OF_BOUNDS_SENSOR";
    case PRT_REASON_CLOCK:     return "MONOTONIC_CLOCK_UNUSABLE";
    default:                   return "UNKNOWN";
    }
}

static const char *state_str(state_t s)
{
    switch (s) {
    case ST_NORMAL:         return "NORMAL";
    case ST_SAFE_ACTIVE:    return "SAFE_STATE_ACTIVE";
    case ST_RESET_REJECTED: return "RESET_REJECTED";
    }
    return "?";
}

/* --------------------------------------------------------------------------
 * Task 2 — actuator command / ACK handshake (command-specific pending episode).
 * The manager sends SAFE_STOP / RESUME commands to the virtual cell on
 * 'prt_cell' and awaits a matching ACK within PRT_CELL_ACK_TIMEOUT_MS.
 * ------------------------------------------------------------------------ */
typedef struct {
    int        cell_coid;
    const char *cell_name;
    uint32_t   cmd_seq;             /* next command sequence to use        */
    int        pending_active;      /* 1 while an ACK is awaited           */
    uint8_t    pending_type;        /* PRT_CELL_CMD_*                     */
    uint32_t   pending_seq;         /* cmd_seq of the pending command      */
    uint64_t   pending_deadline_ms; /* absolute monotonic deadline         */
    uint8_t    actuator_result;     /* 0=UNKNOWN, else PRT_ACK_STATE_*     */
    int        reset_pending_finalize; /* 1 while a RESET awaits RESUME_ACK */
#ifdef PRT_REASSERT_STOP_ON_REJECTED_RESET
    /* Option A bookkeeping (feature build only).  reassert_attempted is set BEFORE the SAFE_STOP is sent, so a failed send can never lead to a
     * second attempt; it is cleared only when a NEW RESUME transaction starts.  reassert_seq identifies the reasserted SAFE_STOP episode. */
    int        reassert_attempted;
    int        reassert_seq_valid;
    uint32_t   reassert_seq;
#endif
    /* Structured observation stream (JSON Lines) of the command/ACK episode lifecycle, for pgrt.  OBSERVER ONLY: it is
     * written AFTER decisions are made, never read back, and any write error silently disables it (the protective path
     * never depends on it).  NULL = not recording. */
    FILE      *obs;
    uint64_t   obs_seq;
    char       obs_session[48];
    char       obs_run_ref[64];
    char       obs_vm_id[48];
    int        stop_received_seen;  /* 1 once a correlated STOP_RECEIVED receipt arrived for the PENDING SAFE_STOP;
                                     * a RECEIPT only: the episode stays pending until SAFE_STOPPED or the deadline */
} ack_ctrl_t;

static void ack_ctrl_init(ack_ctrl_t *a, const char *cell_name, int randomize_seq_base)
{
    memset(a, 0, sizeof *a);
    a->cell_coid = -1;
    a->cell_name = cell_name ? cell_name : PRT_CELL_NAME;
    /* Session separation (no wire change): the ACK wire carries no session id, so a late ACK from a PREVIOUS manager
     * instance could carry the same small sequence number as a new episode.  Each manager instance therefore starts
     * its command sequence at a per-instance base in [1, 2^26) derived from the monotonic clock and PID; the cell
     * does not dedupe on sequence, and >= 2^26 values remain before exhaustion (which still never wraps).  This is a
     * probabilistic collision mitigation, NOT authentication of the sender. */
    if (randomize_seq_base) {       /* opt-in (-R): default keeps the deterministic base 0 that existing tools assume */
        uint64_t seed = prt_now_ms() ^ ((uint64_t)(uint32_t)getpid() * 2654435761u);
        a->cmd_seq = (uint32_t)(seed & 0x03FFFFFFu);
        if (a->cmd_seq == 0) a->cmd_seq = 1;
    }
}

static int obs_id_ok(const char *v)    /* only [A-Za-z0-9_.-], first char alnum: safe to embed in JSON */
{
    if (!v || !v[0]) return 0;
    for (const char *c = v; *c; c++) {
        int alnum = (*c >= '0' && *c <= '9') || (*c >= 'A' && *c <= 'Z') || (*c >= 'a' && *c <= 'z');
        if (!alnum && !(c != v && (*c == '_' || *c == '.' || *c == '-'))) return 0;
    }
    return 1;
}

/* One observation of the command/ACK episode lifecycle.  Facts only (what the manager did or saw); NO inference.
 * `reason` is a constant from this source (quotes/backslashes/control chars are neutralised).  Any write error disables
 * the stream; the protective path is unaffected. */
static void mgr_obs(ack_ctrl_t *a, const char *what, int have_cmd, uint8_t cmd, int have_seq, uint32_t seq,
                    int have_ack, uint8_t ack_state, uint8_t zf, const char *reason)
{
    if (!a->obs) return;
    char cmdb[24], seqb[16], ackb[16], zfb[16], rsb[112], runb[80], vmb[64], tmp[96];
    if (have_cmd) snprintf(cmdb, sizeof cmdb, "\"%s\"", cmd == PRT_CELL_CMD_SAFE_STOP ? "SAFE_STOP" : "RESUME");
    else snprintf(cmdb, sizeof cmdb, "null");
    if (have_seq) snprintf(seqb, sizeof seqb, "%u", (unsigned)seq); else snprintf(seqb, sizeof seqb, "null");
    if (have_ack) { snprintf(ackb, sizeof ackb, "%u", (unsigned)ack_state); snprintf(zfb, sizeof zfb, "%u", (unsigned)zf); }
    else { snprintf(ackb, sizeof ackb, "null"); snprintf(zfb, sizeof zfb, "null"); }
    if (reason) {
        size_t i, n = strlen(reason);
        for (i = 0; i < n && i < sizeof tmp - 1; i++)
            tmp[i] = (reason[i] == '"' || reason[i] == '\\' || (unsigned char)reason[i] < 0x20) ? '\'' : reason[i];
        tmp[i] = 0;
        snprintf(rsb, sizeof rsb, "\"%s\"", tmp);
    } else snprintf(rsb, sizeof rsb, "null");
    if (a->obs_run_ref[0]) snprintf(runb, sizeof runb, "\"%s\"", a->obs_run_ref); else snprintf(runb, sizeof runb, "null");
    if (a->obs_vm_id[0]) snprintf(vmb, sizeof vmb, "\"%s\"", a->obs_vm_id); else snprintf(vmb, sizeof vmb, "null");
    a->obs_seq++;
    fprintf(a->obs,
            "{\"seq\":%llu,\"event_type\":\"MANAGER_COMMAND_EVENT\",\"observer\":\"target:safe_state_manager\","
            "\"manager_session\":\"%s\",\"run_ref\":%s,\"vm_id\":%s,\"t_mono_ms\":%llu,\"clock\":\"CLOCK_MONOTONIC\","
            "\"payload\":{\"what\":\"%s\",\"command\":%s,\"cmd_seq\":%s,\"ack_state\":%s,\"zero_motion_flag\":%s,"
            "\"reason\":%s,\"ack_timeout_ms\":%u}}\n",
            (unsigned long long)a->obs_seq, a->obs_session, runb, vmb, (unsigned long long)prt_now_ms(),
            what, cmdb, seqb, ackb, zfb, rsb, (unsigned)PRT_CELL_ACK_TIMEOUT_MS);
    if (ferror(a->obs) || fflush(a->obs) != 0) { fclose(a->obs); a->obs = NULL; }   /* fail silent: observer only */
}

/* Protection-layer observation of the manager's OWN handling of PROTECT / CLEAR / RESET (facts only, written after the
 * decision; observer only).  `pstate` is the manager's protective state string at that moment. */
static void mgr_obs_prot(ack_ctrl_t *a, const char *what, int have_seq, uint32_t fseq, uint32_t high_water,
                         const char *pstate, const char *reason)
{
    if (!a->obs) return;
    char seqb[16], rsb[96], runb[80], vmb[64];
    if (have_seq) snprintf(seqb, sizeof seqb, "%u", (unsigned)fseq); else snprintf(seqb, sizeof seqb, "null");
    if (reason) snprintf(rsb, sizeof rsb, "\"%s\"", reason); else snprintf(rsb, sizeof rsb, "null");
    if (a->obs_run_ref[0]) snprintf(runb, sizeof runb, "\"%s\"", a->obs_run_ref); else snprintf(runb, sizeof runb, "null");
    if (a->obs_vm_id[0]) snprintf(vmb, sizeof vmb, "\"%s\"", a->obs_vm_id); else snprintf(vmb, sizeof vmb, "null");
    a->obs_seq++;
    fprintf(a->obs,
            "{\"seq\":%llu,\"event_type\":\"MANAGER_PROTECTION_EVENT\",\"observer\":\"target:safe_state_manager\","
            "\"manager_session\":\"%s\",\"run_ref\":%s,\"vm_id\":%s,\"t_mono_ms\":%llu,\"clock\":\"CLOCK_MONOTONIC\","
            "\"payload\":{\"what\":\"%s\",\"fault_seq\":%s,\"high_water\":%u,\"protective_state\":\"%s\",\"reason\":%s}}\n",
            (unsigned long long)a->obs_seq, a->obs_session, runb, vmb, (unsigned long long)prt_now_ms(),
            what, seqb, (unsigned)high_water, pstate, rsb);
    if (ferror(a->obs) || fflush(a->obs) != 0) { fclose(a->obs); a->obs = NULL; }   /* fail silent: observer only */
}

/* Arm a fresh pending-ACK episode for a NEW command.  Every new command
 * invalidates the previous episode's result and installs a fresh 200 ms
 * deadline, INDEPENDENT of any prior actuator state (a pending RESUME must
 * time out even if the actuator was previously stopped). */
/* Returns 0 if a fresh episode was armed.  Returns -1 WITHOUT modifying any
 * state if cmd_seq is exhausted: the sequence never wraps, and the caller MUST
 * NOT transmit a command (there is no valid new sequence to send or to
 * correlate an ACK against). */
static int arm_episode(ack_ctrl_t *a, uint8_t type)
{
    if (a->cmd_seq == PRT_CELL_SEQ_MASK) {
        fprintf(stderr, "[safe] WARNING: cmd_seq exhausted (0x07FFFFFF); "
                "not wrapping — command suppressed\n");
        return -1;
    }
    a->cmd_seq++;
    a->pending_active = 1;
    a->pending_type = type;
    a->pending_seq = a->cmd_seq;
    a->pending_deadline_ms = prt_now_ms() + PRT_CELL_ACK_TIMEOUT_MS;
    a->actuator_result = 0;         /* invalidate any previous result */
    a->stop_received_seen = 0;
    return 0;
}

/* A command that cannot be transmitted produces an explicit UNKNOWN actuator
 * result (ACTUATOR_STATE_UNKNOWN) and invalidates any previous pending ACK
 * episode AND any previously accepted result — a prior SAFE_STOPPED must NOT
 * survive a failed subsequent command.  Applies to both SAFE_STOP and RESUME. */
static void fail_cmd_episode(ack_ctrl_t *a, uint8_t type, uint32_t seq_if_any,
                             const char *why)
{
    a->pending_active = 0;
    a->actuator_result = 0;          /* ACTUATOR_STATE_UNKNOWN */
    mgr_obs(a, "command_not_sent", 1, type, seq_if_any != 0, seq_if_any, 0, 0, 0, why);
    printf("[safe] CMD FAILED -> UNKNOWN: %s seq=%u (%s)\n",
           (type == PRT_CELL_CMD_SAFE_STOP) ? "SAFE_STOP" : "RESUME",
           (unsigned)seq_if_any, why);
}

/* Send a command to the virtual cell and arm its pending-ACK episode.  If the
 * cell is unreachable (name_open fails) or the send fails (MsgSendPulse), the
 * command did NOT succeed: the episode is not left pending and the actuator
 * result becomes UNKNOWN (invalidating any prior result, e.g. a previous
 * SAFE_STOPPED).  Returns 0 on success, -1 on failure. */
static int send_cmd(ack_ctrl_t *a, uint8_t type, const char *what)
{
    if (a->cell_coid == -1) {
        a->cell_coid = name_open(a->cell_name, 0);
        if (a->cell_coid == -1) {
            printf("[safe] connect to virtual_cell '%s' failed (%s)\n",
                   a->cell_name, strerror(errno));
            fail_cmd_episode(a, type, 0,
                             "virtual_cell unavailable (name_open failed)");
            return -1;
        }
        printf("[safe] (re)connected to virtual_cell '%s' coid=%d\n",
               a->cell_name, a->cell_coid);
    }
    uint32_t saved_seq = a->cmd_seq;
    if (arm_episode(a, type) != 0) {
        /* Exhausted: nothing was sent and no episode is pending.  Same
         * fail-closed result as any other undeliverable command: actuator
         * result UNKNOWN, prior result invalidated, return -1 so a RESET is
         * REJECTED and the protective latch is left untouched. */
        fail_cmd_episode(a, type, saved_seq, "cmd_seq exhausted; not sent");
        return -1;
    }
    uint32_t my_seq = a->pending_seq;
    uint32_t packed = prt_cell_pack(type, my_seq);
    if (packed == PRT_CELL_PACK_INVALID) {
        fprintf(stderr, "[safe] BUG: prt_cell_pack invalid (type=%u seq=%u) — "
                "command not sent\n", type, (unsigned)my_seq);
        a->cmd_seq = saved_seq;
        fail_cmd_episode(a, type, my_seq, "pack returned INVALID");
        return -1;
    }
    if (MsgSendPulse(a->cell_coid, -1, PRT_PULSE_CMD, (int)packed) == -1) {
        a->cmd_seq = saved_seq;
        fail_cmd_episode(a, type, my_seq, "MsgSendPulse failed");
        return -1;
    }
    printf("[safe] sent %s command to cell (seq=%u, packed=0x%08X); awaiting "
           "ACK by %llu ms\n", what, (unsigned)my_seq, (unsigned)packed,
           (unsigned long long)a->pending_deadline_ms);
    mgr_obs(a, "command_sent", 1, type, 1, my_seq, 0, 0, 0, NULL);   /* a REQUEST only: not a confirmation */
    return 0;
}

/* 1 while the REASSERTED SAFE_STOP of Option A is still awaiting its ACK.  Always 0 in the default build (feature compiled out). */
static int reassert_stop_unacked(const ack_ctrl_t *a)
{
#ifdef PRT_REASSERT_STOP_ON_REJECTED_RESET
    return a->reassert_seq_valid && a->pending_active && a->pending_type == PRT_CELL_CMD_SAFE_STOP && a->pending_seq == a->reassert_seq;
#else
    (void)a;
    return 0;
#endif
}

/* Per-iteration timeout check: a pending episode expires strictly when the
 * monotonically-increasing clock passes its deadline — never gated on the
 * actuator's previous state.  For a pending RESET (RESUME sent, awaiting
 * RESUME_ACK), the timeout REJECTS the RESET: the manager stays in
 * SAFE_STATE_ACTIVE with actuator_result=UNKNOWN, and the fault-clear
 * observation (fault_active / condition_cleared / active_fault_seq) is
 * PRESERVED — recovery was blocked, but the clear is not forgotten. */
static void check_timeout_impl(ack_ctrl_t *a, unsigned long tick, state_t state)
{
    if (!a->pending_active) return;
    if (prt_now_ms() > a->pending_deadline_ms) {
        if (a->pending_type == PRT_CELL_CMD_RESUME &&
            a->reset_pending_finalize) {
            printf("[safe] RESET REJECTED: RESUME ACK timeout seq=%u -> "
                   "remaining SAFE_STATE_ACTIVE; actuator UNKNOWN (tick %lu)\n",
                   (unsigned)a->pending_seq, tick);
            a->reset_pending_finalize = 0;
            a->pending_active = 0;
            a->actuator_result = 0;
#ifdef PRT_REASSERT_STOP_ON_REJECTED_RESET
            /* OPTIONAL, DEFAULT OFF (owner decision pending, see docs/RESUME_ACK_DIVERGENCE_DECISION.md).  When the RESUME receipt
             * never arrived the cell may already have resumed (it applies RESUME before it sends the receipt), while this manager
             * stays SAFE_STATE_ACTIVE.  With this flag the manager starts a NEW SAFE_STOP episode (new sequence, own 200 ms deadline,
             * own ACK validation) so the protective state is re-asserted instead of left diverged.  It only ever sends SAFE_STOP,
             * never RESUME, never clears a latch, and fabricates no ACK.  Without the flag the behaviour is exactly as before. */
            if (!a->reassert_attempted) {
                a->reassert_attempted = 1;          /* recorded BEFORE sending: exactly one attempt per failed RESUME transaction, even if the send fails */
                a->reassert_seq_valid = 0;
                printf("[safe] REASSERT SAFE_STOP (one-shot, attempt recorded before send)\n");
                if (send_cmd(a, PRT_CELL_CMD_SAFE_STOP, "reassert_stop_after_rejected_reset") == 0) {
                    a->reassert_seq = a->pending_seq;
                    a->reassert_seq_valid = 1;
                    /* Component 8 evidence: without this observation the reassertion is INVISIBLE to pgrt, so the ledger
                     * would show a failed RESUME with no indication that the manager ever tried to re-stop the cell.
                     * Observation only (mgr_obs writes AFTER the decision); it confirms NOTHING -- the reasserted stop is a
                     * REQUEST until a correlated SAFE_STOPPED arrives.  Restored from the integration of 2026-11-30; the
                     * Option A payload was built from a base that predates it. */
                    mgr_obs(a, "reassert_stop_after_rejected_reset", 1, PRT_CELL_CMD_SAFE_STOP, 1, a->pending_seq, 0, 0, 0,
                            "one_shot_for_failed_resume");
                }   /* on failure send_cmd/fail_cmd_episode already left the actuator UNKNOWN; NO retry, NO fabricated state */
            }
#endif
            return;
        }
        printf("[safe] CMD TIMEOUT: %s seq=%u deadline passed — actuator result "
               "= UNKNOWN (state=%s; tick %lu)%s\n",
               a->pending_type == PRT_CELL_CMD_SAFE_STOP ? "SAFE_STOP" : "RESUME",
               (unsigned)a->pending_seq, state_str(state), tick,
               (a->pending_type == PRT_CELL_CMD_SAFE_STOP && a->stop_received_seen)
                   ? "; STOP_RECEIVED receipt was seen but SAFE_STOPPED never arrived in time" : "");
        a->pending_active = 0;
        a->actuator_result = 0;      /* protective latch / fault state are NOT touched by an ACK timeout */
        a->stop_received_seen = 0;
    }
}

static void check_timeout(ack_ctrl_t *a, unsigned long tick, state_t state)
{
    const int had = a->pending_active;
    const uint32_t pseq = a->pending_seq;
    const uint8_t ptype = a->pending_type;
    const int receipt = a->stop_received_seen;
    check_timeout_impl(a, tick, state);
    if (had && (!a->pending_active || a->pending_seq != pseq))   /* the deadline passed (a reasserted SAFE_STOP may already be pending under a NEW seq): the result became UNKNOWN (latch untouched) */
        mgr_obs(a, "command_timeout_unknown", 1, ptype, 1, pseq, 0, 0, 0,
                (ptype == PRT_CELL_CMD_SAFE_STOP && receipt) ? "STOP_RECEIVED receipt seen; SAFE_STOPPED never arrived in time" : NULL);
}

/* Handle an incoming actuator ACK pulse.  Only an ACK that matches the CURRENT
 * pending command (same cmd_seq) is accepted; late (no pending command) and
 * superseded (different seq) ACKs are logged and rejected.
 *
 * For a pending RESET (RESUME sent, reset_pending_finalize set), ONLY a valid
 * matching RESUME_ACK finalizes the transition: achieved_state must be
 * PRT_ACK_STATE_RESUME_RECEIVED (3), zero_motion_flag must be 0 (enforced by
 * unpack), and cmd_seq must match the pending RESUME command.  Any other
 * achieved_state for a RESUME pending is contradictory (it does not prove the
 * cell resumed) and is rejected, latch preserved.
 *
 * Returns 1 if a RESUME_ACK was accepted (caller must finalize to NORMAL);
 * returns 0 otherwise. */
static int handle_ack_impl(ack_ctrl_t *a, uint32_t raw, unsigned long tick)
{
    uint8_t st, zf; uint32_t cs;
    if (prt_ack_unpack(raw, &st, &zf, &cs) != 0) {
        fprintf(stderr, "[safe] WARNING: invalid ACK wire value 0x%08X — "
                "ignored\n", (unsigned)raw);
        return 0;
    }
    if (!a->pending_active) {
        printf("[safe] ACK ignored (tick %lu): no pending command (late/"
               "unsolicited) state=%u zero=%u seq=%u\n",
               tick, st, zf, (unsigned)cs);
        return 0;
    }
    if (cs != a->pending_seq) {
        printf("[safe] ACK REJECTED (tick %lu): superseded/stale seq=%u "
               "(pending seq=%u) state=%u zero=%u\n",
               tick, (unsigned)cs, (unsigned)a->pending_seq, st, zf);
        return 0;
    }
    /* The ACK state must be a legitimate answer to the PENDING command type.  A matching sequence alone is not
     * enough: a SAFE_STOP episode accepts only STOP_RECEIVED / SAFE_STOPPED, a RESUME episode only RESUME_RECEIVED.
     * Anything else (e.g. RESUME_RECEIVED answering a SAFE_STOP) is REJECTED and never becomes the actuator result;
     * the episode stays pending and, absent a valid ACK, times out to UNKNOWN. */
    if (a->pending_type == PRT_CELL_CMD_SAFE_STOP) {
        if (st != PRT_ACK_STATE_STOP_RECEIVED && st != PRT_ACK_STATE_SAFE_STOPPED) {
            printf("[safe] ACK REJECTED (tick %lu): state=%u is not a valid answer to SAFE_STOP seq=%u\n",
                   tick, st, (unsigned)cs);
            return 0;
        }
        if (st == PRT_ACK_STATE_STOP_RECEIVED) {
            /* STOP_RECEIVED is a RECEIPT only: the request reached the cell.  It does NOT complete the episode.  The
             * episode stays pending (same sequence, SAME ORIGINAL 200 ms deadline — no extension) until a correlated
             * SAFE_STOPPED arrives or the deadline passes (-> UNKNOWN).  A duplicate receipt is rejected. */
            if (a->stop_received_seen) {
                printf("[safe] ACK REJECTED (tick %lu): duplicate STOP_RECEIVED seq=%u\n", tick, (unsigned)cs);
                return 0;
            }
            a->stop_received_seen = 1;
            a->actuator_result = st;     /* displays the RECEIPT only; replaced by SAFE_STOPPED or UNKNOWN */
            printf("[safe] STOP_RECEIVED (receipt only) seq=%u (tick %lu): episode remains PENDING until SAFE_STOPPED "
                   "or timeout\n", (unsigned)cs, tick);
            return 0;
        }
    } else if (st != PRT_ACK_STATE_RESUME_RECEIVED) {
        printf("[safe] ACK REJECTED (tick %lu): state=%u is not a valid answer to RESUME seq=%u\n",
               tick, st, (unsigned)cs);
        return 0;
    }
    if (a->pending_type == PRT_CELL_CMD_RESUME &&
        a->reset_pending_finalize) {
        if (st != PRT_ACK_STATE_RESUME_RECEIVED) {
            printf("[safe] ACK REJECTED (tick %lu): RESUME pending requires "
                   "state=%u (achieved_state=%u zero=%u seq=%u) — latch "
                   "preserved\n", tick, PRT_ACK_STATE_RESUME_RECEIVED,
                   st, zf, (unsigned)cs);
            return 0;
        }
        /* Valid matching RESUME_ACK -> mark finalize (caller transitions to
         * NORMAL).  zero_motion_flag==0 is guaranteed by prt_ack_unpack. */
        a->actuator_result = st;
        a->pending_active = 0;
        a->reset_pending_finalize = 0;
        printf("[safe] RESET ACCEPTED FINAL: RESUME_ACK seq=%u received -> "
               "NORMAL\n", (unsigned)cs);
        return 1;
    }
    a->actuator_result = st;
    a->pending_active = 0;
    printf("[safe] ACK RECEIVED (tick %lu): state=%u zero_motion=%u seq=%u -> "
           "actuator_result=0x%X\n", tick, st, zf, (unsigned)cs, st);
    return 0;
}

static int handle_ack(ack_ctrl_t *a, uint32_t raw, unsigned long tick)
{
    const int had = a->pending_active;
    const uint32_t pseq = a->pending_seq;
    const uint8_t ptype = a->pending_type;
    const int receipt_before = a->stop_received_seen;
    uint8_t st = 0, zf = 0;
    uint32_t cs = 0;
    const int unpack_ok = (prt_ack_unpack(raw, &st, &zf, &cs) == 0);
    const int fin = handle_ack_impl(a, raw, tick);
    if (!a->obs) return fin;
    /* Classification by comparing state before/after the (unchanged) decision logic; nothing is decided here. */
    const char *what;
    if (!unpack_ok)                               what = "ack_malformed";
    else if (!had)                                what = "ack_ignored_no_pending";
    else if (cs != pseq)                          what = "ack_wrong_sequence";
    else if (fin)                                 what = "reset_finalized_by_resume_receipt";
    else if (!a->pending_active)                  what = "ack_completed_episode";
    else if (a->stop_received_seen && !receipt_before) what = "stop_received_receipt";
    else                                          what = "ack_rejected";
    mgr_obs(a, what, had, ptype, unpack_ok, unpack_ok ? cs : 0, unpack_ok, st, zf, NULL);
    return fin;
}

/* --------------------------------------------------------------------------
 * Dedicated ACK receiver ('prt_ack').
 *
 * OWNERSHIP / CONCURRENCY MODEL (explicit):
 *   - A dedicated receiver THREAD owns the 'prt_ack' channel and is the ONLY
 *     code that calls MsgReceive on it.  It never reads or writes ack_ctrl_t,
 *     the protective latch, the state machine, or any other manager state.
 *   - Its only output is a bounded FIFO of WELL-FORMED raw ACK wire values,
 *     each stamped with its own arrival time (prt_now_ms), protected by
 *     `lock`.  Malformed ACKs are counted and dropped inside the thread.
 *   - The manager MAIN loop is the SOLE owner of ack_ctrl_t and of every
 *     safety decision.  It drains the FIFO and runs handle_ack() (command
 *     sequence / episode correlation, stale/duplicate/mismatch rejection)
 *     exactly as before.  The receiver therefore cannot bypass the manager's
 *     authority: it can only deliver candidate observations.
 *   - ACKs are NOT accepted on the query/PROTECT channel 'prt_safe'; they are
 *     rejected there and counted.  ('prt_ack' is the single ACK receiver.)
 *
 * FAILURE BEHAVIOUR (conservative):
 *   - FIFO overflow drops the OLDEST entry (freshest ACK kept) and counts it;
 *     a lost ACK only ever results in a timeout -> actuator UNKNOWN.
 *   - A late ACK (arrival time after the pending deadline) is discarded; the
 *     episode expires -> UNKNOWN.  A late ACK is never promoted to success.
 *   - If the receiver thread fails (MsgReceive/TimerTimeout error), the main
 *     loop invalidates any pending episode (actuator UNKNOWN; a pending RESET
 *     is REJECTED and the latch is preserved), then restarts the receiver
 *     (detach/attach/re-spawn) with a back-off.  The protective latch, the
 *     fault high-water mark and the actuator result live in the main thread
 *     and are untouched by a receiver restart.  The FIFO is cleared on restart
 *     so no pre-restart ACK can be replayed.
 *   - Receive is bounded (100 ms) so shutdown joins promptly.
 * Trust boundary: a pulse carries no authenticated sender identity; correctness
 * relies on sequence/episode correlation, not on sender authentication.
 * ------------------------------------------------------------------------ */
#define ACK_Q_LEN           16
#define ACK_RX_POLL_NS      100000000ULL    /* 100 ms bounded receive          */
#define ACK_RX_RESTART_MS   1000            /* receiver restart back-off       */

typedef struct { uint32_t raw; uint64_t rx_ms; } ack_rx_entry_t;

typedef struct {
    const char     *name;               /* 'prt_ack' (or derived/override)     */
    name_attach_t  *attach;
    pthread_t       thr;
    int             thr_started;
    pthread_mutex_t lock;
    volatile int    stop;
    /* --- guarded by `lock` --- */
    ack_rx_entry_t  q[ACK_Q_LEN];
    unsigned        head, count;
    int             failed;
    int             overflowed;         /* queue overflowed since last drain: ordering/completeness lost */
    unsigned long   rx_total, rx_malformed, rx_overflow, rx_unexpected;
    /* --- main-thread only --- */
    unsigned long   on_safe_rejected;
    unsigned        restarts;
    uint64_t        next_restart_ms;
} ack_rx_t;

static void ack_rx_mark_failed(ack_rx_t *r)
{
    pthread_mutex_lock(&r->lock);
    r->failed = 1;
    pthread_mutex_unlock(&r->lock);
}

static void *ack_rx_thread(void *arg)
{
    ack_rx_t *r = (ack_rx_t *)arg;
    /* The explicit-RESET signal is for the main thread only. */
    sigset_t blk; sigemptyset(&blk); sigaddset(&blk, SIGUSR1);
    pthread_sigmask(SIG_BLOCK, &blk, NULL);

    /* RT state of THIS thread is read back, never assumed from the main thread's setup: a new thread only
     * inherits scheduling attributes, and nothing is claimed unless the read-back says so. */
    (void)prt_rt_report_thread("safe_state_manager", "ack_receiver");

    struct sigevent ev; SIGEV_UNBLOCK_INIT(&ev);
    while (!r->stop) {
        uint64_t tmo = ACK_RX_POLL_NS;
        if (TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE, &ev, &tmo,
                         NULL) == -1) {
            fprintf(stderr, "[safe/ack] TimerTimeout failed: %s — receiver "
                    "failing\n", strerror(errno));
            ack_rx_mark_failed(r);
            break;
        }
        struct _pulse p;
        int rcvid = MsgReceive(r->attach->chid, &p, sizeof p, NULL);
        if (rcvid == -1) {
            if (errno == ETIMEDOUT || errno == EINTR) continue;
            fprintf(stderr, "[safe/ack] MsgReceive failed: %s — receiver "
                    "failing\n", strerror(errno));
            ack_rx_mark_failed(r);
            break;
        }
        if (rcvid > 0) {
            /* The ACK channel carries pulses only.  Reject a message. */
            MsgError(rcvid, ENOSYS);
            pthread_mutex_lock(&r->lock); r->rx_unexpected++;
            pthread_mutex_unlock(&r->lock);
            continue;
        }
        if (p.code == _PULSE_CODE_DISCONNECT) { ConnectDetach(p.scoid); continue; }
        if (p.code == _PULSE_CODE_COIDDEATH || p.code == _PULSE_CODE_UNBLOCK)
            continue;
        if (p.code != PRT_PULSE_ACK) {
            pthread_mutex_lock(&r->lock); r->rx_unexpected++;
            pthread_mutex_unlock(&r->lock);
            continue;
        }
        uint32_t raw = (uint32_t)p.value.sival_int;
        uint8_t st, zf; uint32_t cs;
        if (prt_ack_unpack(raw, &st, &zf, &cs) != 0) {
            pthread_mutex_lock(&r->lock); r->rx_malformed++;
            pthread_mutex_unlock(&r->lock);
            fprintf(stderr, "[safe/ack] malformed ACK wire value 0x%08X — "
                    "dropped\n", (unsigned)raw);
            continue;
        }
        pthread_mutex_lock(&r->lock);
        r->rx_total++;
        if (r->count == ACK_Q_LEN) {
            /* Overflow is NEVER silent and NEVER treated as healthy: a potentially valid ACK may be
             * lost.  Flag it; the main loop invalidates any pending episode (actuator UNKNOWN, RESET
             * rejected) and discards the queue.  The incoming ACK is not enqueued. */
            r->rx_overflow++;
            r->overflowed = 1;
            pthread_mutex_unlock(&r->lock);
            fprintf(stderr, "[safe/ack] ACK queue OVERFLOW (#%lu) — receiver degraded; pending "
                    "episode will be invalidated\n", r->rx_overflow);
            continue;
        }
        unsigned tail = (r->head + r->count) % ACK_Q_LEN;
        r->q[tail].raw = raw;
        r->q[tail].rx_ms = prt_now_ms();
        r->count++;
        pthread_mutex_unlock(&r->lock);
    }
    return NULL;
}

static void ack_rx_init(ack_rx_t *r, const char *name)
{
    memset(r, 0, sizeof *r);
    r->name = name;
    prt_mutex_init_pi(&r->lock);
}

/* Attach the ACK channel and start the receiver thread.  Returns 0/-1. */
static int ack_rx_open(ack_rx_t *r)
{
    r->stop = 0;
    pthread_mutex_lock(&r->lock);
    r->failed = 0;
    r->overflowed = 0;
    r->head = 0; r->count = 0;          /* never replay pre-(re)start ACKs */
    pthread_mutex_unlock(&r->lock);
    r->attach = name_attach(NULL, r->name, 0);
    if (!r->attach) { perror("name_attach(ack)"); return -1; }
    if (pthread_create(&r->thr, NULL, ack_rx_thread, r) != 0) {
        perror("pthread_create(ack_rx)");
        name_detach(r->attach, 0); r->attach = NULL;
        return -1;
    }
    r->thr_started = 1;
    return 0;
}

/* Stop the receiver (bounded by ACK_RX_POLL_NS) and release the channel. */
static void ack_rx_close(ack_rx_t *r)
{
    r->stop = 1;
    if (r->thr_started) { pthread_join(r->thr, NULL); r->thr_started = 0; }
    if (r->attach) { name_detach(r->attach, 0); r->attach = NULL; }
}

/* Conservative invalidation of the pending command episode: no ACK can be trusted to complete it.
 * Actuator result becomes UNKNOWN; a pending RESET is REJECTED; the protective latch is untouched. */
static void ack_invalidate_pending(ack_ctrl_t *a, const char *why)
{
    if (!a->pending_active) return;
    mgr_obs(a, "episode_invalidated_receiver", 1, a->pending_type, 1, a->pending_seq, 0, 0, 0, why);
    printf("[safe] %s: pending %s seq=%u -> actuator UNKNOWN%s\n", why,
           a->pending_type == PRT_CELL_CMD_SAFE_STOP ? "SAFE_STOP" : "RESUME",
           (unsigned)a->pending_seq,
           a->reset_pending_finalize ? "; pending RESET REJECTED (latch preserved)" : "");
    a->reset_pending_finalize = 0;
    a->pending_active = 0;
    a->actuator_result = 0;
}

/* Main-thread supervision.  On receiver failure: invalidate any pending
 * episode conservatively (UNKNOWN; pending RESET rejected, latch preserved),
 * then restart the receiver with back-off. */
static void ack_rx_supervise(ack_rx_t *r, ack_ctrl_t *a, uint64_t now_ms)
{
    int failed;
    pthread_mutex_lock(&r->lock); failed = r->failed; pthread_mutex_unlock(&r->lock);
    if (!failed) return;
    ack_invalidate_pending(a, "ACK receiver FAILED");
    if (now_ms < r->next_restart_ms) return;
    r->next_restart_ms = now_ms + ACK_RX_RESTART_MS;
    ack_rx_close(r);
    if (ack_rx_open(r) == 0) {
        r->restarts++;
        printf("[safe] ACK receiver restarted on '%s' (restart #%u); latch, "
               "fault high-water and actuator result untouched\n",
               r->name, r->restarts);
    } else {
        ack_rx_mark_failed(r);
        printf("[safe] ACK receiver restart FAILED; ACK path unavailable "
               "(fail-closed: commands will end UNKNOWN)\n");
    }
}

/* Main-thread drain: feed queued ACKs through handle_ack() (the only place an
 * ACK is judged).  Returns 1 if a valid matching RESUME_ACK finalized a pending
 * RESET (caller releases the latch exactly as the previous in-loop path did). */
static int ack_rx_drain(ack_rx_t *r, ack_ctrl_t *a, unsigned long tick)
{
    int finalize = 0;
    int ovf;
    pthread_mutex_lock(&r->lock);
    ovf = r->overflowed;
    if (ovf) { r->overflowed = 0; r->head = 0; r->count = 0; }   /* completeness lost: discard queue */
    pthread_mutex_unlock(&r->lock);
    if (ovf) ack_invalidate_pending(a, "ACK queue OVERFLOW");
    for (;;) {
        ack_rx_entry_t e;
        pthread_mutex_lock(&r->lock);
        if (r->count == 0) { pthread_mutex_unlock(&r->lock); break; }
        e = r->q[r->head];
        r->head = (r->head + 1) % ACK_Q_LEN;
        r->count--;
        pthread_mutex_unlock(&r->lock);
        if (a->pending_active && e.rx_ms > a->pending_deadline_ms) {
            printf("[safe] ACK LATE (tick %lu): arrived %llu ms after the "
                   "episode deadline passed; discarded (episode will expire "
                   "-> UNKNOWN)\n", tick,
                   (unsigned long long)(e.rx_ms - a->pending_deadline_ms));
            continue;
        }
        if (handle_ack(a, e.raw, tick)) finalize = 1;
    }
    return finalize;
}

/* The RESET decision once the controller has observed the cause clear (moved verbatim out of main() so that a host test can exercise it;
 * behaviour of the default build is unchanged).  Touches only the ack controller; the caller's state / latch variables are not modified. */
static void reset_try_resume(ack_ctrl_t *a, state_t state, uint32_t active_fault_seq, uint32_t highest_fault_seq)
{
    /* A RESET may be REQUESTED repeatedly, but only ONE RESUME
     * command / pending-ACK episode may be outstanding at a
     * time.  A duplicate RESET while a RESET is already
     * awaiting its RESUME_ACK is IGNORED: no second RESUME is
     * sent and the pending deadline is not reset. */
    if (a->reset_pending_finalize) {
        mgr_obs_prot(a, "reset_ignored_previous_pending", 1, active_fault_seq, highest_fault_seq, state_str(state), NULL);
        printf("[safe] RESET IGNORED: previous RESET awaiting "
               "RESUME_ACK seq=%u\n",
               (unsigned)a->pending_seq);
    } else if (reassert_stop_unacked(a)) {
        /* Option A: a RESET must NOT overtake the reasserted SAFE_STOP.  Sending RESUME now would abandon that episode (arm_episode
         * overwrites the pending one) and could resume a plant the manager just asked to stop.  Latch kept; recovery needs a NEW
         * operator RESET after the reasserted STOP has been ACKed or has timed out (-> UNKNOWN).
         *
         * The refusal is emitted under its OWN name.  Reporting it as reset_ignored_previous_pending would be wrong twice over:
         * nothing was "ignored" (the RESET was REFUSED for a different reason) and pgrt's reset_decision stage would then be
         * unable to tell the two apart.  Restored from the integration of 2026-11-30; the Option A payload was built from a base
         * that predates the name. */
        mgr_obs_prot(a, "reset_rejected_reassert_pending", 1, active_fault_seq, highest_fault_seq, state_str(state), "latch_kept");
        printf("[safe] RESET REJECTED: reasserted SAFE_STOP seq=%u still awaiting its ACK - remaining SAFE_STATE_ACTIVE "
               "(no RESUME sent)\n", (unsigned)a->pending_seq);
    } else {
        /* Fail-closed, TWO-STAGE: (1) DELIVER the RESUME
         * command (if delivery fails — name_open /
         * MsgSendPulse / pack — the RESET is REJECTED and the
         * manager stays latched, never claiming recovery while
         * the cell never received the command); (2) do NOT
         * release the latch yet — a successful MsgSendPulse
         * only proves the pulse was QUEUED, not that the cell
         * processed it.  We set reset_pending_finalize and
         * remain in SAFE_STATE_ACTIVE until a valid matching
         * RESUME_ACK arrives (see handle_ack).  This closes the
         * last fail-open window (cell crashes/hangs between
         * receive and ACK -> manager would otherwise clear the
         * latch while the cell is still stopped).  The RESET
         * precondition is unchanged (state==SAFE_STATE_ACTIVE
         * && condition_cleared). */
#ifdef PRT_REASSERT_STOP_ON_REJECTED_RESET
        a->reassert_attempted = 0;                    /* new RESUME transaction -> at most one reassertion if THIS one fails */
        a->reassert_seq_valid = 0;
#endif
        int rc = send_cmd(a, PRT_CELL_CMD_RESUME, "RESUME");
        if (rc == 0) {
            /* Delivery queued -> arm the deferred finalize.
             * Stay latched (state is still ST_SAFE_ACTIVE). */
            a->reset_pending_finalize = 1;
            mgr_obs_prot(a, "reset_accepted_awaiting_resume_receipt", 1, active_fault_seq, highest_fault_seq, state_str(state), "latch_kept_until_matching_resume_receipt");
            printf("[safe] RESET ACCEPTED (pending RESUME_ACK): "
                   "seq=%u sent, awaiting ACK (high-water %u)\n",
                   (unsigned)a->pending_seq,
                   highest_fault_seq);
        } else {
            /* Delivery failed: fail_cmd_episode() (inside
             * send_cmd) already set actuator_result=UNKNOWN and
             * cleared any pending episode.  Stay latched — do
             * NOT release the protective latch. */
            mgr_obs_prot(a, "reset_rejected_resume_not_delivered", 1, active_fault_seq, highest_fault_seq, state_str(state), "latch_kept");
            printf("[safe] RESET REJECTED: RESUME delivery failed — "
                   "remaining SAFE_STATE_ACTIVE (result UNKNOWN; "
                   "fault seq %u)\n", active_fault_seq);
        }
    }
}

static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s [options]\n"
        "  -n NAME   our named channel (default %s)\n"
        "  -A NAME   dedicated ACK channel (default %s; derived from -n)\n"
        "  -R        randomize the per-instance command-sequence base (session separation; default: base 0)\n"
        "  -o FILE   append structured command/ACK episode observations (JSON Lines) for pgrt (default: $PRT_MGR_OBS_FILE or off)\n"
        "  -p MS     poll period in ms (default 50)\n"
        "  -l FILE   persistent protective-latch record (default $PRT_LATCH_FILE or " PRT_LATCH_DEFAULT_PATH ")\n"
        "  --build-id  print the compiled-in feature identity (Option A on/off) and exit\n"
        "  -h        this help\n",
        prog, PRT_SAFE_NAME, PRT_ACK_NAME);
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);   /* unbuffered: robust log capture */

    /* Opt-in real-time hardening (PRT_RT=1): mlockall + SCHED_FIFO at the
     * documented default priority for the safety authority (54). */
    prt_rt_setup("safe_state_manager", 54);

    const char *safe_name = PRT_SAFE_NAME;
    const char *ack_name_opt = NULL;
    int seq_base_random = 0;
    const char *obs_path = getenv("PRT_MGR_OBS_FILE");
    /* OWNER DECISION 2026-12-01: path of the persistent protective-latch record.  -l overrides the default. */
    const char *latch_path = getenv("PRT_LATCH_FILE");
    char ack_name_buf[96];
    long period_ms = 50;
    /* --build-id: print the compiled-in feature identity and exit 0.  This is the deployment check for OWNER DECISION
     * 2026-12-01 (Option A in production): the DEPLOYED binary is asked what it was built with, so the answer cannot come
     * from a build log, a shell variable or an assumption.  Exit 0 on success, no side effects, no channel attach. */
    if (argc > 1 && strcmp(argv[1], "--build-id") == 0) {
        printf("%s\n", prt_feature_identity());
        return 0;
    }
    int opt;
    while ((opt = getopt(argc, argv, "n:A:p:Ro:l:h")) != -1) {
        switch (opt) {
        case 'n': safe_name = optarg; break;
        case 'A': ack_name_opt = optarg; break;
        case 'R': seq_base_random = 1; break;
        case 'o': obs_path = optarg; break;
        case 'p': period_ms = atol(optarg); break;
        case 'l': latch_path = optarg; break;   /* persistent latch record; empty string = in-memory only (not recommended) */
        default: usage(argv[0]); return EXIT_FAILURE;
        }
    }
    if (period_ms <= 0) { fprintf(stderr, "period must be > 0\n"); return EXIT_FAILURE; }

    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_reset;
    sigaction(SIGUSR1, &sa, NULL);      /* EXPLICIT RESET trigger: kill -USR1 */

    /* Establish BOTH owned receive endpoints before advertising readiness
     * (INTERFACE_CONTRACTS): the dedicated ACK channel first, so that by the
     * time 'prt_safe' is visible 'prt_ack' already exists.  Failure to
     * establish either is a startup failure (fail closed). */
    ack_rx_t rx;
    ack_rx_init(&rx, ack_name_opt ? ack_name_opt
                : prt_ack_name_for(safe_name, ack_name_buf, sizeof ack_name_buf));
    if (ack_rx_open(&rx) != 0) {
        fprintf(stderr, "[safe] cannot establish ACK channel '%s' — "
                "refusing to start\n", rx.name);
        return EXIT_FAILURE;
    }
    printf("[safe] ACK receiver attached '%s' (dedicated thread)\n", rx.name);

    name_attach_t *attach = name_attach(NULL, safe_name, 0);
    if (!attach) { perror("name_attach"); ack_rx_close(&rx); return EXIT_FAILURE; }
    printf("[safe] attached '%s' chid=%d; state machine armed\n", safe_name, attach->chid);

    /* non-blocking receive */
    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t zero = 0;

    /* NOT initialised to NORMAL on purpose (OWNER DECISION 2026-12-01): the startup state is decided by the persistent
     * latch record alone, a few lines below.  A default of NORMAL here would be a second, silent "start unlocked" path. */
    state_t state;
    int fault_active = 0;        /* a protective fault is latched (set on PROTECT) */
    int condition_cleared = 0;   /* OBSERVATION: controller saw the cause clear (CLEAR) */
    uint64_t last_clear_ms = 0;  /* timestamp of the most recent CLEAR observation */
    long last_reason = 0;
    uint32_t active_fault_seq = 0; /* fault id of the currently active fault (0=none) */
    uint32_t highest_fault_seq = 0; /* persistent high-water mark; survives RESET */
    uint64_t start_ms = prt_now_ms();
    unsigned long tick = 0;

    /* Task 2: actuator command / ACK handshake. */
    ack_ctrl_t actl;
    ack_ctrl_init(&actl, PRT_CELL_NAME, seq_base_random);
    snprintf(actl.obs_session, sizeof actl.obs_session, "mgr-%ld-%llu", (long)getpid(), (unsigned long long)prt_now_ms());
    {
        const char *rr = getenv("PRT_SESSION_ID");
        const char *vm = getenv("PGRT_VM_ID");
        if (obs_id_ok(rr) && strlen(rr) < sizeof actl.obs_run_ref) snprintf(actl.obs_run_ref, sizeof actl.obs_run_ref, "%s", rr);
        if (obs_id_ok(vm) && strlen(vm) < sizeof actl.obs_vm_id) snprintf(actl.obs_vm_id, sizeof actl.obs_vm_id, "%s", vm);
        if (obs_path && obs_path[0]) {
            actl.obs = fopen(obs_path, "a");
            if (!actl.obs) fprintf(stderr, "[safe] WARNING: cannot open observation file '%s' (%s) — no structured episode "
                                   "evidence will be recorded (the protective path is unaffected)\n", obs_path, strerror(errno));
        }
        /* OWNER DECISION 2026-12-01: a manager RESTART must not clear the latch.  The record written by a previous instance is
         * read here; unless it explicitly says CLEAR, this instance starts PROTECTIVE and stays that way until the explicit
         * RESET handshake reconciles it.  Missing record = fresh install = NORMAL.  Unreadable or torn record = fail closed =
         * PROTECTIVE (a half-written file must never be read as "nothing was latched").
         * There is NO automatic resume of any kind: the only path from here to NORMAL is the operator RESET (SIGUSR1), plus
         * the controller's CLEAR observation, plus a valid matching RESUME receipt in THIS session. */
        prt_latch_record_t latch;
        prt_latch_load(latch_path, &latch);
        if (latch.outcome == PRT_LATCH_NONE) {
            state = ST_NORMAL;      /* the ONLY startup path to NORMAL: no record, or an explicitly reconciled one */
            mgr_obs_prot(&actl, "manager_started_no_latched_fault", 0, 0, 0, state_str(state), latch.detail);
        } else {
            state = ST_SAFE_ACTIVE;
            fault_active = 1;
            condition_cleared = 0;
            active_fault_seq = latch.fault_seq;
            highest_fault_seq = latch.fault_seq;   /* a restarted manager must not accept a replayed older PROTECT */
            last_reason = (long)latch.reason;
            mgr_obs_prot(&actl, "manager_started_latch_inherited", 1, latch.fault_seq, highest_fault_seq, state_str(state),
                         latch.outcome == PRT_LATCH_UNREADABLE ? "unreadable_record_fail_closed" : "persisted_latch");
            printf("[safe] PROTECTIVE STATE INHERITED from a previous instance (fault_seq=%u reason=%u record=%s): staying in %s "
                   "until an explicit RESET with a confirmed-clear condition AND a matching RESUME receipt in this session\n",
                   (unsigned)latch.fault_seq, (unsigned)latch.reason, latch.detail, state_str(state));
        }
        mgr_obs_prot(&actl, "manager_session_started", 0, 0, 0, state_str(state),
                     latch.outcome == PRT_LATCH_NONE ? "normal" : "protective");
        /* The process states its own build configuration (see prt_feature_identity).  Machine-readable so a deployment check can
         * assert it rather than trust a build log. */
        mgr_obs_prot(&actl, "manager_build_identity", 0, 0, 0, state_str(state), prt_feature_identity());
        printf("[safe] build identity: %s\n", prt_feature_identity());
    }
    if (seq_base_random) printf("[safe] command-sequence base randomized per instance (session separation): %u\n", (unsigned)actl.cmd_seq);

    struct timespec target;
    if (clock_gettime(CLOCK_MONOTONIC, &target) == -1) {
        perror("clock_gettime"); return EXIT_FAILURE;
    }

    for (;;) {
        /* OWNER DECISION 2026-12-01 (clock failure policy).  The manager's whole protective timing - the ACK deadline, the
         * RESET-rejection timeout, the restart backoff - is derived from CLOCK_MONOTONIC.  If the clock cannot be read we
         * must not compute any of them from a 0 reading: a bogus deadline can time out a RESUME that was actually fine, and
         * a bogus "now" can also mask a real timeout.  Fail closed: keep the current protective state, send nothing, and
         * retry next period.  The manager stays in whatever state it was in (never a synthesized NORMAL), which is the
         * protective direction; no automatic resume is performed. */
        uint64_t now_ms_guard = 0;
        static int mgr_clock_fault = 0;
        if (prt_clock_guard(&now_ms_guard, &mgr_clock_fault) != 0) {
            static unsigned long clock_fault_logged = 0;
            if (clock_fault_logged++ == 0)
                printf("[safe] WARNING: monotonic clock unusable (%lu failed read(s)): protective deadlines are NOT being "
                       "evaluated from an invalid time; state kept=%s\n", prt_clock_fail_count, state_str(state));
            mgr_obs(&actl, "clock_unusable_protective_timing_frozen", 0, 0, 0, 0, 0, 0, 0, "invalid_time_no_deadline");
            target.tv_sec += period_ms / 1000;
            target.tv_nsec += (long)(period_ms % 1000) * 1000000L;
            if (target.tv_nsec >= 1000000000L) { target.tv_sec += 1; target.tv_nsec -= 1000000000L; }
            clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
            continue;
        }
        uint64_t elapsed_ms = now_ms_guard - start_ms;
        tick++;

        /* ACK intake: supervise the dedicated receiver, then feed queued ACKs
         * through handle_ack() (this loop is the sole owner of actl).  Drained
         * BEFORE the timeout check so an ACK that arrived in time is judged
         * against its episode; one that arrived late is discarded. */
        ack_rx_supervise(&rx, &actl, prt_now_ms());
        if (ack_rx_drain(&rx, &actl, tick)) {
            /* A valid matching RESUME_ACK finalized a pending RESET: the sole
             * place the manager leaves SAFE_STATE_ACTIVE for a successful
             * RESET. */
            state = ST_NORMAL;
            fault_active = 0;
            condition_cleared = 0;
            last_clear_ms = 0;
            active_fault_seq = 0;
            /* highest_fault_seq is INTENTIONALLY preserved (see RESET). */
            /* OWNER DECISION 2026-12-01: this is the ONLY point at which the persistent record may be released - the handshake
             * has completed (operator RESET in this session + confirmed-clear condition + a RESUME receipt matching the
             * pending sequence).  If the clear write fails the record keeps saying LATCHED, so the next restart stays
             * protective: the failure direction is safe. */
            if (prt_latch_clear(latch_path) != 0) {
                mgr_obs_prot(&actl, "latch_record_clear_failed", 0, 0, highest_fault_seq, state_str(state),
                             "restart_will_stay_protective");
                fprintf(stderr, "[safe] WARNING: could not clear the persistent latch record '%s' (%s) — this instance is NORMAL, "
                        "but a restart will come up PROTECTIVE until the record is reconciled\n",
                        latch_path ? latch_path : PRT_LATCH_DEFAULT_PATH, strerror(errno));
            }
        }

        /* Expire a pending command/ACK episode once its deadline passes. */
        check_timeout(&actl, tick, state);

        /* Handle a pending explicit RESET at the TOP of the iteration so it
         * gets its own fresh timestamp, independent of any pulse that may
         * have arrived in the previous iteration. */
        if (g_reset_requested) {
            g_reset_requested = 0;
            mgr_obs_prot(&actl, "reset_requested", fault_active, active_fault_seq, highest_fault_seq, state_str(state), NULL);
            printf("[safe] RESET requested at %llu ms (tick %lu; state=%s; "
                   "last_CLEAR_obs=%llu ms)\n",
                   (unsigned long long)elapsed_ms, tick, state_str(state),
                   (unsigned long long)last_clear_ms);
            if (state == ST_NORMAL) {
                mgr_obs_prot(&actl, "reset_noop_already_normal", 0, 0, highest_fault_seq, state_str(state), NULL);
                printf("[safe] reset: already NORMAL, nothing to clear\n");
            } else {
                /* RESET is the ONLY trigger permitted to attempt a transition
                 * out of the latched safe state.  It succeeds ONLY if the
                 * controller has first OBSERVED the cause as clear
                 * (condition_cleared == true).  A CLEAR pulse alone never
                 * changes the state machine. */
                if (condition_cleared) {
                    reset_try_resume(&actl, state, active_fault_seq, highest_fault_seq);
                } else {
                    state = ST_RESET_REJECTED;
                    mgr_obs_prot(&actl, "reset_rejected_condition_not_observed_clear", 1, active_fault_seq, highest_fault_seq, state_str(ST_SAFE_ACTIVE), "latch_kept");
                    printf("[safe] RESET REJECTED: condition still active (%s) "
                           "- staying latched in %s (fault seq %u)\n",
                           reason_str(last_reason), state_str(ST_SAFE_ACTIVE),
                           active_fault_seq);
                    state = ST_SAFE_ACTIVE;   /* remain latched */
                }
            }
        }

        /* Drain all currently-queued pulses.  The receive timeout is RE-ARMED
         * before EVERY receive so we never block indefinitely between sparse
         * pulses; and each pulse is stamped with its OWN arrival time (honest
         * evidence) rather than the loop's single top-of-iteration value. */
        for (;;) {
            if (TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                             &ublk, &zero, NULL) == -1) {
                perror("TimerTimeout(receive)"); goto out;
            }
            struct _pulse p; int rcvid;
            rcvid = MsgReceive(attach->chid, &p, sizeof(p), NULL);
            if (rcvid == -1) break;         /* no (more) queued pulse -> done */
            uint64_t el = prt_now_ms() - start_ms;
            if (rcvid == 0) {
                if (p.code == _PULSE_CODE_UNBLOCK) {
                    /* A query client (e.g. the telemetry bridge) timed out
                     * waiting for a reply.  Release it with ETIMEDOUT so its
                     * poll loop cannot block indefinitely on this channel. */
                    MsgError((int)p.value.sival_int, ETIMEDOUT);
                    continue;
                }
                if (p.code == _PULSE_CODE_DISCONNECT) {
                    ConnectDetach(p.scoid);
                    continue;
                }
                if (p.code == _PULSE_CODE_COIDDEATH) {
                    /* A send-side connection ID this process owns died (e.g.
                     * the virtual cell was shut down).  The dead coid is
                     * carried in p.value.sival_int (distinct from
                     * DISCONNECT's server-side scoid).  Reverse direction of
                     * DISCONNECT.  If it matches our stored cell connection,
                     * invalidate it so the next command send reconnects via
                     * name_open() instead of reusing the dead coid.  We do
                     * NOT ConnectDetach() here (that is only for DISCONNECT),
                     * and the protective latch is untouched: an unreachable
                     * cell still fails closed (fail_cmd_episode -> UNKNOWN)
                     * until it is reachable again.  An unrelated/obsolete
                     * coid is ignored without touching any other state. */
                    if (actl.cell_coid != -1 &&
                        (int)p.value.sival_int == actl.cell_coid) {
                        printf("[safe] cell connection coid=%d died "
                               "(COIDDEATH); marking unavailable\n",
                               actl.cell_coid);
                        actl.cell_coid = -1;
                    }
                    continue;
                }
                if (p.code == PRT_PULSE_PROTECT) {
                    uint32_t fseq; uint8_t freason;
                    if (prt_fault_unpack((uint32_t)p.value.sival_int,
                                         &fseq, &freason) != 0) {
                        mgr_obs_prot(&actl, "protect_malformed_ignored", 0, 0, highest_fault_seq, state_str(state), NULL);
                        fprintf(stderr, "[safe] WARNING: invalid PROTECT/CLEAR "
                                "wire value 0x%08X — ignored\n",
                                (unsigned)p.value.sival_int);
                        /* Do not change state machine */
                    } else {
                        /* Monotonic freshness check.  A PROTECT is accepted as a
                         * NEW fault only when its seq is STRICTLY greater than
                         * the manager's persistent high-water mark
                         * `highest_fault_seq`.  The high-water mark is NOT reset
                         * by RESET, so post-RESET stale/duplicate PROTECTs from
                         * an earlier fault episode are still rejected, while a
                         * genuinely newer fault is accepted.  Equal => duplicate
                         * (ignored); lower => stale (rejected, state unchanged). */
                        if (fseq > highest_fault_seq) {
                            /* If a RESET is pending (RESUME sent, awaiting
                             * RESUME_ACK) and a NEWER fault arrives, the
                             * pending RESET is CANCELLED: the new fault
                             * supersedes recovery.  Invalidate the pending ACK
                             * episode (any RESUME_ACK for the old seq arriving
                             * later is rejected as stale), and clear the
                             * deferred-finalize flag. */
                            if (actl.reset_pending_finalize) {
                                mgr_obs_prot(&actl, "reset_pending_cancelled_by_newer_protect", 1, fseq, highest_fault_seq, state_str(state), NULL);
                                printf("[safe] RESET pending CANCELLED: new "
                                       "PROTECT seq=%u supersedes\n", fseq);
                                actl.reset_pending_finalize = 0;
                                actl.pending_active = 0;
                                actl.actuator_result = 0;
                            }
                            /* Newly accepted fault event: invalidate any previous
                             * CLEAR observation so it can never authorize RESET
                             * for this newer fault.  Advance the high-water mark. */
                            state = ST_SAFE_ACTIVE;
                            fault_active = 1;
                            condition_cleared = 0;
                            last_clear_ms = 0;
                            active_fault_seq = fseq;
                            highest_fault_seq = fseq;
                            last_reason = (long)freason;
                            /* OWNER DECISION 2026-12-01: persist BEFORE announcing the transition.  Order matters: if the
                             * process dies between these two lines the record already says LATCHED, so the next instance
                             * starts protective.  The reverse order would lose the latch in exactly that window.  A write
                             * failure is reported in the evidence stream (latch durability is weakened, not hidden) and
                             * leaves the in-memory latch authoritative for this process. */
                            if (prt_latch_store(latch_path, fseq, (uint32_t)freason) != 0) {
                                mgr_obs_prot(&actl, "latch_record_write_failed", 1, fseq, highest_fault_seq, state_str(state),
                                             "in_memory_latch_authoritative_persistence_lost");
                                fprintf(stderr, "[safe] WARNING: could not persist the protective latch to '%s' (%s) — the latch "
                                        "is still active in this process, but a restart would not inherit it\n",
                                        latch_path ? latch_path : PRT_LATCH_DEFAULT_PATH, strerror(errno));
                            }
                            printf("[safe] *** SAFE STATE ACTIVATED: %s (fault "
                                   "seq %u; high-water %u) at %llu ms (tick %lu)\n",
                                   reason_str(last_reason), fseq,
                                   highest_fault_seq,
                                   (unsigned long long)el, tick);
                            mgr_obs_prot(&actl, "protect_accepted_safe_state_active", 1, fseq, highest_fault_seq, state_str(state),
                                         freason == PRT_REASON_OOB ? "sensor_out_of_bounds" : "missed_heartbeat");
                            /* Command the virtual actuator to safe-stop and
                             * arm this command's pending-ACK episode. */
                            send_cmd(&actl, PRT_CELL_CMD_SAFE_STOP, "SAFE_STOP");
                        } else if (fseq == highest_fault_seq) {
                            mgr_obs_prot(&actl, "protect_duplicate_ignored", 1, fseq, highest_fault_seq, state_str(state), NULL);
                            printf("[safe] duplicate PROTECT ignored (fault seq "
                                   "%u; high-water %u; state=%s)\n",
                                   fseq, highest_fault_seq, state_str(state));
                        } else {
                            mgr_obs_prot(&actl, "protect_stale_rejected", 1, fseq, highest_fault_seq, state_str(state), "seq_below_high_water");
                            printf("[safe] REJECTED: stale PROTECT seq %u at %llu "
                                   "ms (tick %lu) - high-water mark %u; state "
                                   "unchanged (%s)\n",
                                   fseq, (unsigned long long)el, tick,
                                   highest_fault_seq, state_str(state));
                        }
                    }
                } else if (p.code == PRT_PULSE_CLEAR) {
                    /* CLEAR is an OBSERVATION only.  It records that the
                     * controller saw the condition clear, and only when it is
                     * demonstrably associated with the CURRENTLY ACTIVE fault
                     * (fault seq matches).  It NEVER changes the state machine.
                     * Stale/duplicate/mismatched CLEAR pulses are ignored. */
                    uint32_t fseq; uint8_t freason;
                    if (prt_fault_unpack((uint32_t)p.value.sival_int,
                                         &fseq, &freason) != 0) {
                        fprintf(stderr, "[safe] WARNING: invalid PROTECT/CLEAR "
                                "wire value 0x%08X — ignored\n",
                                (unsigned)p.value.sival_int);
                    } else if (state != ST_NORMAL && fault_active &&
                               fseq == active_fault_seq) {
                        condition_cleared = 1;
                        last_clear_ms = el;
                        mgr_obs_prot(&actl, "clear_observed_state_unchanged", 1, fseq, highest_fault_seq, state_str(state), "observation_only");
                        printf("[safe] CLEAR observed at %llu ms (tick %lu) "
                               "- fault seq %u matches active fault; "
                               "condition_cleared=true; state UNCHANGED (%s)\n",
                               (unsigned long long)el, tick, fseq,
                               state_str(state));
                    } else {
                        mgr_obs_prot(&actl, "clear_ignored", 1, fseq, highest_fault_seq, state_str(state), "no_active_fault_or_mismatched_seq");
                        printf("[safe] CLEAR ignored (tick %lu): no active "
                               "fault or stale/mismatched fault seq %u "
                               "(active %u; state=%s)\n",
                               tick, fseq, active_fault_seq, state_str(state));
                    }
                } else if (p.code == PRT_PULSE_ACK) {
                    /* ACKs are accepted ONLY on the dedicated 'prt_ack'
                     * channel (ack_rx_*).  An ACK arriving on the query /
                     * PROTECT channel (e.g. a not-yet-migrated virtual_cell)
                     * is REJECTED — never accepted as success — so the
                     * episode times out to UNKNOWN. */
                    rx.on_safe_rejected++;
                    printf("[safe] ACK on '%s' REJECTED (tick %lu, #%lu): ACKs "
                           "are accepted only on '%s'\n", safe_name, tick,
                           rx.on_safe_rejected, rx.name);
                } else {
                    printf("[safe] unknown pulse code=%d\n", p.code);
                }
            } else {
                /* Task 2: process-boundary state-observability query.  A test
                 * process MsgSend()s a prt_state_query_t; reply with a
                 * prt_state_snapshot_t.  This is the ONLY legitimate way an
                 * integration test can observe internal manager state (a C
                 * getter inside the manager cannot be called by another
                 * process). */
                prt_state_query_t q;
                if (MsgRead(rcvid, &q, sizeof q, 0) == sizeof q &&
                    q.magic == PRT_QUERY_MAGIC &&
                    q.query_type == PRT_QUERY_MANAGER_STATE) {
                    prt_state_snapshot_t snap;
                    memset(&snap, 0, sizeof snap);
                    snap.magic = PRT_QUERY_MAGIC;
                    snap.request_id = q.request_id;
                    snap.state = (uint32_t)state;
                    snap.fault_active = (uint32_t)fault_active;
                    snap.condition_cleared = (uint32_t)condition_cleared;
                    snap.active_fault_seq = active_fault_seq;
                    snap.highest_fault_seq = highest_fault_seq;
                    snap.last_reason = (uint32_t)last_reason;
                    snap.actuator_result = (uint32_t)actl.actuator_result;
                    snap.pending_active = (uint32_t)actl.pending_active;
                    snap.pending_type = (uint32_t)actl.pending_type;
                    snap.pending_seq = actl.pending_seq;
                    snap.pending_deadline_ms = actl.pending_deadline_ms;
                    snap.uptime_ms = prt_now_ms() - start_ms;
                    MsgReply(rcvid, EOK, &snap, sizeof snap);
                } else {
                    MsgReply(rcvid, ENOSYS, NULL, 0);
                }
            }
        }

        target.tv_nsec += (long)(period_ms * 1000000L);
        while (target.tv_nsec >= 1000000000L) {
            target.tv_nsec -= 1000000000L;
            target.tv_sec++;
        }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
    }

out:
    printf("[safe] exiting\n");
    ack_rx_close(&rx);
    name_detach(attach, 0);
    return EXIT_SUCCESS;
}

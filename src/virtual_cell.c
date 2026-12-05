/*
 * virtual_cell.c  —  PulseGuard RT · TASK 3 · Virtual PLC + SIMULATED actuator
 * ============================================================================
 * Simulated robotic-cell process that combines:
 *
 *   1. A Virtual PLC production sequence (normal pick-and-place cycle):
 *          IDLE -> APPROACH -> GRIP -> LIFT -> CARRY -> PLACE -> RELEASE
 *               -> RETURN -> APPROACH -> ...   (loop)
 *      Each active production state lasts ~PRT_CELL_PLC_STATE_DURATION_MS
 *      (500 ms).  cycle_count increments ONLY when a complete cycle finishes
 *      (RETURN -> APPROACH) and is NEVER reset by SAFE_STOP/RESUME.
 *      The sequence is executed by the CANONICAL PLC model (src/plc_model.h)
 *      through the thin adapter src/cell_plc.h — this file no longer contains
 *      a production state machine of its own (one authoritative PLC scan).
 *
 *   2. A deterministic SIMULATED motion model.  The cell exposes a simulated
 *      velocity that is driven toward a target while producing, and toward
 *      zero while a SAFE_STOP is active.  Zero motion is only VERIFIED when
 *      the simulated velocity is within a configured tolerance; only then is
 *      the SAFE_STOPPED ACK (zero_motion_flag=1) sent.  This is SOFTWARE
 *      SIMULATION — no physical motor, no physical measurement.
 *
 *   3. The existing actuator command receiver: SAFE_STOP / RESUME commands on
 *      'prt_cell' (pulse PRT_PULSE_CMD) and actuator ACKs on the manager's
 *      'prt_safe' channel (pulse PRT_PULSE_ACK).  The SAFE_STOP / RESUME wire
 *      protocol is unchanged.
 *
 * THREAD ARCHITECTURE (thread-level separation only — not process isolation):
 *   - Receiver thread (main): owns 'prt_cell', processes protective commands
 *     independently of the PLC's production timing, and sends the RESUME ACK
 *     (receipt-only).  SAFE_STOP preempts production and hands zero-motion
 *     verification to the PLC loop.
 *   - PLC thread: absolute-time (CLOCK_MONOTONIC + clock_nanosleep
 *     TIMER_ABSTIME) production schedule; decelerates to zero when stopping and
 *     sends the SAFE_STOPPED ACK once zero velocity is verified.
 *   - Shared world state (PLC model + simulated plant, velocity, flags) is
 *     guarded by ONE mutex (world.lock, priority-inheritance).  The PLC thread
 *     (scan) and the receiver thread (protective commands, queries) both take
 *     it; no other lock exists in this process, so there is no lock ordering
 *     to violate.  Network/IPC sends (ACKs) happen OUTSIDE the lock.
 *   - PROTECTIVE ARBITRATION: the protective command path always wins.  The
 *     cell's `stopping` flag is an input to every PLC scan, and SAFE_STOP also
 *     runs a dt=0 scan under the lock, so the model is STOPPED before any ACK.
 *     A PLC output-image command can never restart motion while stopping is set.
 *
 * SIMULATION / SAFETY LABELING:
 *   - No physical safety claims.  'zero_motion_flag' is a simulated flag, not
 *     a measured physical quantity.
 *   - PLC_RUNNING is a derived concept of the PLC state sequence, NOT part of
 *     the actuator result.  RESUME_ACK_RECEIVED means command receipt only.
 *
 * Option -d S|R|A drops ACKs (SIMULATED fault injection), preserved from Task 2.
 *
 * BUILD (host cross-compile):  qcc -O2 -o virtual_cell virtual_cell.c
 */

#include <stdio.h>
#include <ctype.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <time.h>
#include <pthread.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "prt_proto.h"
#include "prt_rt.h"
#include "plc_adapter.h"           /* PLC adapter boundary (simulated default; physical = stub, NOT IMPLEMENTED) */
#include "plca_vplc.h"             /* optional backend (-P vplc): SYNTHETIC virtual PLC over Modbus TCP, SIMULATED provenance */
#include "cell_pipeline_plc.h"     /* adapter -> pipelined multi-package production model (sorting_pipeline.h) */

/* --------------------------------------------------------------------------
 * Simulated motion-model parameters (all software simulation).
 * ------------------------------------------------------------------------ */
#define SIM_ACTIVE_SPEED   1000.0   /* speed during an active production state */
#define SIM_ZERO_VEL_TOL   1.0      /* zero-velocity tolerance (verification)  */
#define SIM_DECEL_RATE     12000.0  /* units/s^2 -> 1000..0 in ~83 ms          */
#define SIM_IDLE_HOLD_MS   60       /* hold IDLE before restarting production   */

/* --------------------------------------------------------------------------
 * Shared cell world state (guarded by a mutex).
 * ------------------------------------------------------------------------ */
typedef struct {
    pthread_mutex_t lock;

    const char *safe_name;        /* manager channel name (informational) */
    const char *ack_name;         /* manager's dedicated ACK channel (send-side) */
    int      safe_coid;           /* connection to manager ACK channel (-1 until connected) */
    /* ACK-channel SESSION tracking.  The ACK wire carries no session id, so the cell uses what it has: the identity
     * of the connection to the manager's 'prt_ack' channel (server pid + chid).  A restarted manager has a new
     * channel; the old connection is dead.  An ACK may only be emitted in the SAME session in which the command it
     * answers was received; obligations of an earlier session are voided, never sent to a new manager. */
    uint32_t ack_session;         /* increments each time a NEW connection to the ACK channel is established */
    int      ack_session_valid;   /* a connection has existed at least once */
    int      ack_srv_pid, ack_srv_chid;
    uint32_t cmd_ack_session;     /* ack_session in effect when the latest manager command was received */
    /* Structured observation stream (JSON Lines) for pgrt: PLC adapter health and fail-closed events.  Written by this
     * process about ITSELF; never parsed from logs.  NULL = not recording (then the evidence simply has no such file). */
    FILE    *obs;
    uint64_t obs_seq;
    char     cell_session[48];
    char     run_ref[64];         /* guest lifecycle session id from $PRT_SESSION_ID (validated), or empty */
    char     vm_id[48];           /* from $PGRT_VM_ID (validated), or empty */
    int      drop_stop_ack;       /* -d S/A : drop SAFE_STOP ACK */
    int      drop_resume_ack;     /* -d R/A : drop RESUME ACK */

    cell_pipeline_plc_t cp;       /* pipelined production model + SIMULATED plant. */
    uint8_t  actuator_state;      /* last ACK state sent / 0=UNKNOWN */
    uint8_t  zero_motion_flag;    /* SIMULATED zero-motion verified */
    double   sim_velocity;        /* simulated velocity (units/s) */
    int      motion_zeroed;       /* == (sim_velocity <= ZERO_VEL_TOL) */

    int      stopping;            /* SAFE_STOP active (deceleration) */
    int      resume_requested;    /* RESUME handed to the PLC model; consumed by the next scan */
    uint32_t pending_stop_seq;    /* cmd_seq awaiting zero-verified STOP ACK */

    uint32_t interrupted_state;   /* PLC state at stop (status/log) */
    uint32_t stopped_cycle;       /* executing cycle number at stop (log) */
    uint32_t timestamp_ms;        /* CLOCK_MONOTONIC ms of last PLC update */

    /* PLC adapter boundary.  Default = SIMULATED adapter over this process's PLC model.  The PHYSICAL adapter
     * is an unimplemented stub and is never selected.  All access is under `lock`. */
    plca_core_t plca;
    plca_sim_t  plca_sim;
    plca_vplc_t vplc;             /* used only with -P vplc; vplc.sim is a copy of plca_sim (same model callbacks) */
    uint32_t    plca_fail;        /* adapter calls that failed (comm failure / invalid / timeout / disconnect) */
    uint32_t    plca_refused;     /* PLC refused (model's own decision; not a comm failure) */
    int         plca_stop_seen;   /* stop input value the ADAPTER last accepted (-1 = none yet); a mirror only */

    /* D13 four-arm extension (observation only; never read by any protective decision) */
    uint32_t    fa_session;       /* non-zero id of THIS cell process instance (derived from pid + start time) */
    uint32_t    fa_rev;           /* snapshot revision, +1 per produced snapshot, valid within fa_session only */
    uint64_t    fa_sig;           /* signature of the discrete four-arm fields at the last recorded snapshot */
    uint64_t    fa_last_emit_ms;  /* cell monotonic ms of the last FOUR_ARM_SNAPSHOT record */
    uint64_t    fa_unavail_ms;    /* rate limiter for the four-arm 'unavailable' adapter events */
    uint32_t    resume_seq;       /* cmd_seq of the RESUME last handed to the PLC model (log/obs correlation only) */
} cell_world_t;

/* ---- simulated-adapter backend callbacks (run under w->lock, called from cell_adapter_call) ---- */
static int cell_be_read_status(void *model, plca_status_t *out)
{
    cell_world_t *w = (cell_world_t *)model;
    out->valid = 1;
    out->plc_state = (uint8_t)cell_plc_state(&w->cp);
    out->completed_cycles = cell_plc_completed_cycles(&w->cp);
    out->fault_mask = (uint8_t)(cell_plc_fault_mask(&w->cp) & 0xFFu);
    cellp_four_arm_fill(&w->cp, out);          /* per-arm detail travels THROUGH the adapter, never collapsed */
    return 1;
}
static void cell_be_set_stop(void *model, int stop)
{
    /* Records that the adapter carried the stop input.  It deliberately does NOT drive the model: the
     * protective stop is applied directly to the PLC model, so an adapter fault can never prevent a stop. */
    ((cell_world_t *)model)->plca_stop_seen = stop ? 1 : 0;
}
static int cell_be_accept_resume(void *model)
{
    cell_world_t *w = (cell_world_t *)model;
    return cell_plc_accept_resume(&w->cp);
}

#define CELL_AD_OK       1     /* valid, correlated, SIMULATED-provenance OK response */
#define CELL_AD_REFUSED  0     /* the PLC (model) itself refused: a decision, not a failure */
#define CELL_AD_FAILED  (-1)   /* no valid answer (not connected, busy, timeout, disconnect, mismatch, malformed, wrong provenance) */

/* Execute ONE adapter request synchronously (the simulated backend answers on the first poll).  Caller holds
 * w->lock.  A response is trusted ONLY if corr_id and kind match AND status is OK/REJECTED AND provenance is
 * SIMULATED; anything else is FAILED and is never success.  The safety-critical STOP is NOT routed through here:
 * it is applied directly to the model so an adapter fault can never prevent a stop. */
static int cell_adapter_call(cell_world_t *w, plca_req_kind_t kind, uint32_t value, plca_response_t *out)
{
    const uint64_t now = prt_now_ms();
    plca_service(&w->plca, now);                         /* lifecycle: connect / reconnect with backoff */
    uint32_t corr = 0;
    int rc = plca_submit(&w->plca, kind, value, now, &corr);
    if (rc != PLCA_OK) { w->plca_fail++; return CELL_AD_FAILED; }
    plca_service(&w->plca, now);                         /* simulated backend completes here */
    plca_response_t r;
    if (!plca_take_done(&w->plca, &r)) { w->plca_fail++; return CELL_AD_FAILED; }
    if (r.corr_id != corr || r.kind != kind || r.prov != w->plca.ops->prov) { w->plca_fail++; return CELL_AD_FAILED; }
    if (r.status == PLCA_RESP_REJECTED) { w->plca_refused++; return CELL_AD_REFUSED; }
    if (r.status != PLCA_RESP_OK) { w->plca_fail++; return CELL_AD_FAILED; }
    if (out) *out = r;
    return CELL_AD_OK;
}

/* Production-path gate for a SAFE_STOPPED ACK.  Caller holds w->lock.  Returns 1 ONLY if, through the adapter,
 *   (a) the stop input was carried (SET_STOP_INPUT=1, valid correlated OK, SIMULATED provenance) and
 *   (b) a READ_STATUS read-back is valid and reports PLC_STOPPED.
 * Anything else (adapter down, timeout, mismatch, refusal, read-back not STOPPED) => 0: the ACK is WITHHELD, the
 * manager times out and the actuator result stays UNKNOWN.  This can only make the cell MORE conservative: the stop
 * itself was already applied directly to the model and is never conditional on the adapter.  The result proves only
 * the SIMULATED PLC state, not physical motion. */
static int cell_adapter_confirm_stopped(cell_world_t *w)
{
    plca_response_t r;
    if (cell_adapter_call(w, PLCA_REQ_SET_STOP_INPUT, 1u, NULL) != CELL_AD_OK) return 0;
    if (cell_adapter_call(w, PLCA_REQ_READ_STATUS, 0u, &r) != CELL_AD_OK || !r.st.valid) return 0;
    if (w->plca_stop_seen != 1) return 0;
    return r.st.plc_state == (uint8_t)PLC_STOPPED;
}

static const char *plc_name(cell_plc_state_t s)
{
    static const char *const names[] = {
        "IDLE", "APPROACH", "GRIP", "LIFT", "CARRY", "PLACE",
        "RELEASE", "RETURN", "STOPPED"
    };
    return names[(unsigned)s];
}

static int plc_is_active(cell_plc_state_t s)
{
    return s >= PLC_APPROACH && s <= PLC_RETURN;
}

static void cell_obs_event(cell_world_t *w, const char *what, uint32_t cmd_seq);
static void cell_obs_emit(cell_world_t *w, const char *event_type, const char *payload);

/* ---- D13 four-arm snapshot (observation only) ---------------------------------------------------------------
 * Built from the adapter's READ_STATUS response (so a snapshot only exists if the adapter delivered a valid,
 * correlated, SIMULATED-provenance answer), converted field-by-field, then SELF-VALIDATED with the same
 * prt_four_arm_validate() every consumer uses.  Caller holds w->lock.  Returns 0 or a negative reason. */
#define FA_BUILD_OK                  0
#define FA_BUILD_ADAPTER_UNAVAILABLE (-1)
#define FA_BUILD_NOT_PROVIDED        (-2)
#define FA_BUILD_SELF_INVALID        (-3)
static const char *const FA_ZONE_NAME[PRT_FA_NZONES] = { "RED", "BLUE", "GREEN", "YELLOW" };

static int fa_build(cell_world_t *w, uint32_t request_id, prt_four_arm_snapshot_t *out)
{
    plca_response_t sr;
    memset(out, 0, sizeof *out);
    if (cell_adapter_call(w, PLCA_REQ_READ_STATUS, 0u, &sr) != CELL_AD_OK || !sr.st.valid) return FA_BUILD_ADAPTER_UNAVAILABLE;
    if (!sr.st.four_arm_present) return FA_BUILD_NOT_PROVIDED;
    if (sr.st.prov != PLCA_PROV_SIMULATED) return FA_BUILD_ADAPTER_UNAVAILABLE;   /* no physical adapter exists; refuse to relabel */
    out->magic = PRT_FOUR_ARM_MAGIC;
    out->version = (uint16_t)PRT_FOUR_ARM_VERSION;
    out->struct_size = (uint16_t)sizeof *out;
    out->request_id = request_id;
    out->cell_session = w->fa_session;
    out->snapshot_rev = ++w->fa_rev;
    out->observed_ms = sr.st.observed_ms;
    out->plant_clock_ms = sr.st.plant_clock_ms;
    out->provenance = PRT_FA_PROV_SIMULATED_NATIVE;
    out->clock_id = PRT_FA_CLOCK_CELL_MONOTONIC_MS;
    out->n_zones = (uint8_t)PRT_FA_NZONES;
    out->dws_step = sr.st.dws_step;
    out->flags = (uint8_t)(PRT_FA_F_COMPLETE | (sr.st.plant_stopped ? PRT_FA_F_PLANT_STOPPED : 0u));
    for (uint32_t i = 0; i < PRT_FA_NZONES; i++) {
        const plca_arm_t *a = &sr.st.arm[i];
        prt_four_arm_zone_t *z = &out->zone[i];
        z->zone_id = (uint8_t)i; z->arm_id = (uint8_t)i;
        z->validity = PRT_FA_ZV_OBSERVED;
        z->arm_step = a->step; z->hand_present = a->hand_present; z->amr_state = a->amr_state;
        z->amr_cargo_len = a->amr_cargo_len; z->lane_len = a->lane_len;
        z->hand_package_id = a->hand_present ? a->hand_package_id : 0u;
        z->arm_step_ms = a->step_ms; z->amr_ms = a->amr_ms;
        z->delivered = a->delivered; z->amr_total_loaded = a->amr_total_loaded; z->amr_docks = a->amr_docks;
        for (uint32_t k = 0; k < PRT_FA_LANE_CAP_MAX; k++) z->lane_id[k] = (k < a->lane_len) ? a->lane_id[k] : 0u;
        for (uint32_t k = 0; k < PRT_FA_AMR_CAP_MAX; k++) z->cargo_id[k] = (k < a->amr_cargo_len) ? a->cargo_id[k] : 0u;
        if (a->zone_id != i || a->arm_id != i) { z->validity = PRT_FA_ZV_NOT_RECORDED; memset(z, 0, sizeof *z); z->zone_id = (uint8_t)i; z->arm_id = (uint8_t)i; out->flags &= (uint8_t)~PRT_FA_F_COMPLETE; }
    }
    /* legacy-compatible view of THIS snapshot: taken from the SAME READ_STATUS response (same adapter call, same lock) */
    if (sr.st.legacy_present) {
        prt_four_arm_legacy_t *l = &out->legacy;
        l->validity = PRT_FA_LV_OBSERVED;
        l->completed_cycles = sr.st.completed_cycles;
        l->plc_state = sr.st.plc_state;
        l->plc_fault_mask = sr.st.fault_mask;
        l->legacy_step = sr.st.legacy_step;
        l->package_present = sr.st.legacy_pkg_present ? 1u : 0u;
        l->package_id = l->package_present ? sr.st.legacy_pkg_id : 0u;
        l->cnt_manual = sr.st.cnt_manual; l->cnt_reject = sr.st.cnt_reject;
        for (uint32_t i = 0; i < PRT_FA_NZONES; i++) l->cnt_zone[i] = sr.st.arm[i].delivered;
    }
    if (prt_four_arm_validate(out, request_id) != PRT_FA_OK) { memset(out, 0, sizeof *out); return FA_BUILD_SELF_INVALID; }
    return FA_BUILD_OK;
}

/* Signature over the DISCRETE fields only (timers excluded) so a record is written on a real change, not every scan. */
static uint64_t fa_signature(const sorting_pipeline_t *p)
{
    uint64_t h = 1469598103934665603ull;
#define FA_MIX(v) do { h ^= (uint64_t)(v); h *= 1099511628211ull; } while (0)
    FA_MIX(p->stopped); FA_MIX(p->dws_step);
    FA_MIX(p->completed_cycles); FA_MIX(p->cnt_manual); FA_MIX(p->cnt_reject);   /* legacy-compatible scalars of the same snapshot */
    for (int z = 0; z < SP_NZONES; z++) {
        FA_MIX(p->r_step[z]); FA_MIX(p->r_hand[z]); FA_MIX(p->amr_state[z]); FA_MIX(p->amr_cargo_len[z]);
        FA_MIX(p->lane_len[z]); FA_MIX(p->cnt_zone[z]); FA_MIX(p->amr_total_loaded[z]); FA_MIX(p->amr_docks[z]);
        for (int k = 0; k < SP_LANE_CAP; k++) FA_MIX(p->lane[z][k]);
        for (int k = 0; k < SP_AMR_CAP; k++) FA_MIX(p->amr_cargo[z][k]);
    }
#undef FA_MIX
    return h;
}

/* One FOUR_ARM_SNAPSHOT record (structured JSON; pgrt imports it).  Caller holds w->lock. */
static void cell_obs_four_arm(cell_world_t *w, const prt_four_arm_snapshot_t *s, const char *emit_reason)
{
    /* Lane OCCUPANCY EVENT counter (observability only, not part of the fixed-size D13 snapshot):
     * see sorting_pipeline.h "LANE OCCUPANCY OBSERVABILITY".  Emitted alongside the snapshot so a
     * consumer can prove the per-zone lane was exercised even when lane_len reads 0 at every scan
     * boundary.  These are CUMULATIVE counters for this cell session, so a consumer compares
     * successive records.  They never influence any decision and are not part of the ABI. */
    const sorting_pipeline_t *pp = &w->cp.pipe;
    char lc[768]; size_t lm = 0;
    lm += (size_t)snprintf(lc + lm, sizeof lc - lm, "\"lane_occupancy\":[");
    for (int z = 0; z < SP_NZONES && lm < sizeof lc - 96; z++) {
        lm += (size_t)snprintf(lc + lm, sizeof lc - lm,
            "%s{\"zone\":\"%s\",\"push\":%u,\"pop\":%u,\"peak_depth\":%u,\"max_depth\":%u,\"depth_scans\":%u}",
            z ? "," : "", FA_ZONE_NAME[z],
            (unsigned)pp->lane_push_cnt[z], (unsigned)pp->lane_pop_cnt[z],
            (unsigned)pp->lane_peak_depth[z], (unsigned)pp->lane_max_depth[z],
            (unsigned)pp->lane_depth_scans[z]);
    }
    if (lm < sizeof lc - 2) snprintf(lc + lm, sizeof lc - lm, "]");

    char b[4096]; size_t n = 0;
    n += (size_t)snprintf(b + n, sizeof b - n,
        "\"schema\":\"d13-four-arm/2\",\"provenance\":\"SIMULATED\",\"emit_reason\":\"%s\",\"fa_session\":%u,\"snapshot_rev\":%u,"
        "\"observed_ms\":%llu,\"plant_clock_ms\":%llu,\"complete\":%s,\"plant_stopped\":%s,\"dws_step\":%u,\"zones\":[",
        emit_reason, (unsigned)s->cell_session, (unsigned)s->snapshot_rev, (unsigned long long)s->observed_ms,
        (unsigned long long)s->plant_clock_ms, (s->flags & PRT_FA_F_COMPLETE) ? "true" : "false",
        (s->flags & PRT_FA_F_PLANT_STOPPED) ? "true" : "false", (unsigned)s->dws_step);
    for (uint32_t i = 0; i < PRT_FA_NZONES && n < sizeof b; i++) {
        const prt_four_arm_zone_t *z = &s->zone[i];
        char hid[16];
        if (z->hand_present) snprintf(hid, sizeof hid, "%u", (unsigned)z->hand_package_id); else snprintf(hid, sizeof hid, "null");
        char ln[96] = ""; size_t m = 0;   /* must be terminated even when lane_len == 0: uninitialised stack leaked into the evidence JSON */
        for (uint32_t k = 0; k < z->lane_len && k < PRT_FA_LANE_CAP_MAX && m < sizeof ln - 12; k++)
            m += (size_t)snprintf(ln + m, sizeof ln - m, "%s%u", k ? "," : "", (unsigned)z->lane_id[k]);
        char cg[80] = ""; size_t cm = 0;
        for (uint32_t k = 0; k < z->amr_cargo_len && k < PRT_FA_AMR_CAP_MAX && cm < sizeof cg - 12; k++)
            cm += (size_t)snprintf(cg + cm, sizeof cg - cm, "%s%u", k ? "," : "", (unsigned)z->cargo_id[k]);
        n += (size_t)snprintf(b + n, sizeof b - n,
            "%s{\"zone\":\"%s\",\"arm\":%u,\"validity\":\"%s\",\"step\":%u,\"hand_package_id\":%s,\"amr_state\":%u,"
            "\"amr_cargo\":%u,\"lane_len\":%u,\"delivered\":%u,\"amr_total_loaded\":%u,\"amr_docks\":%u,\"step_ms\":%u,\"amr_ms\":%u,"
            "\"lane_ids\":[%s],\"cargo_ids\":[%s]}",
            i ? "," : "", FA_ZONE_NAME[i], (unsigned)z->arm_id,
            z->validity == PRT_FA_ZV_OBSERVED ? "OBSERVED" : (z->validity == PRT_FA_ZV_NOT_AVAILABLE ? "NOT_AVAILABLE" : "NOT_RECORDED"),
            (unsigned)z->arm_step, hid, (unsigned)z->amr_state,
            (unsigned)z->amr_cargo_len, (unsigned)z->lane_len, (unsigned)z->delivered, (unsigned)z->amr_total_loaded,
            (unsigned)z->amr_docks, (unsigned)z->arm_step_ms, (unsigned)z->amr_ms, ln, cg);
    }
    if (n < sizeof b) n += (size_t)snprintf(b + n, sizeof b - n, "]");
    /* legacy-compatible scalar view of the SAME snapshot (same session + revision as the zones above) */
    if (n < sizeof b) {
        const prt_four_arm_legacy_t *l = &s->legacy;
        char pid[16];
        if (l->package_present) snprintf(pid, sizeof pid, "%u", (unsigned)l->package_id); else snprintf(pid, sizeof pid, "null");
        if (l->validity == PRT_FA_LV_OBSERVED)
            n += (size_t)snprintf(b + n, sizeof b - n,
                ",\"legacy_scalar\":{\"validity\":\"OBSERVED\",\"plc_state\":%u,\"completed_cycles\":%u,\"plc_fault_mask\":%u,"
                "\"legacy_step\":%u,\"package_id\":%s,\"cnt_zone\":[%u,%u,%u,%u],\"cnt_manual\":%u,\"cnt_reject\":%u}",
                (unsigned)l->plc_state, (unsigned)l->completed_cycles, (unsigned)l->plc_fault_mask, (unsigned)l->legacy_step,
                pid, (unsigned)l->cnt_zone[0], (unsigned)l->cnt_zone[1],
                (unsigned)l->cnt_zone[2], (unsigned)l->cnt_zone[3], (unsigned)l->cnt_manual, (unsigned)l->cnt_reject);
        else
            n += (size_t)snprintf(b + n, sizeof b - n, ",\"legacy_scalar\":{\"validity\":\"NOT_RECORDED\"}");
    }
    /* Observability-only lane occupancy counters (cumulative per cell session). */
    if (n < sizeof b) n += (size_t)snprintf(b + n, sizeof b - n, ",%s", lc);
    if (n >= sizeof b) return;     /* truncated: write NO record rather than a malformed one */
    cell_obs_emit(w, "FOUR_ARM_SNAPSHOT", b);
}

/* Answer a read-only cell-state query (Task 5.6).  Runs in the receiver thread
 * and never blocks the PLC periodic thread.  Takes the world mutex briefly to
 * copy a consistent snapshot.  This is an OBSERVATION ONLY: it never modifies
 * PLC state and never triggers SAFE_STOP/RESUME/RESET or any control action. */
static void handle_query(cell_world_t *w, const void *msg, int rcvid)
{
    const prt_state_query_t *q = (const prt_state_query_t *)msg;
    if (q->magic == PRT_QUERY_MAGIC && q->query_type == PRT_QUERY_CELL_FOUR_ARM) {
        /* D13 four-arm extension: read-only; a failure replies ENODATA with no payload (consumer: UNAVAILABLE). */
        prt_four_arm_snapshot_t fa;
        pthread_mutex_lock(&w->lock);
        int rc = fa_build(w, q->request_id, &fa);
        if (rc != FA_BUILD_OK) {
            const uint64_t now = prt_now_ms();
            if (now >= w->fa_unavail_ms) {            /* rate-limited: at most one record per 5 s */
                w->fa_unavail_ms = now + 5000u;
                cell_obs_event(w, rc == FA_BUILD_NOT_PROVIDED ? "four_arm_not_provided_by_backend" :
                                  rc == FA_BUILD_SELF_INVALID ? "four_arm_snapshot_rejected_invalid" :
                                                                "four_arm_snapshot_adapter_unavailable", 0u);
            }
        }
        pthread_mutex_unlock(&w->lock);
        if (rc != FA_BUILD_OK) { MsgReply(rcvid, ENODATA, NULL, 0); return; }
        MsgReply(rcvid, EOK, &fa, sizeof fa);
        return;
    }
    if (q->magic != PRT_QUERY_MAGIC || q->query_type != PRT_QUERY_CELL_STATE) {
        MsgReply(rcvid, ENOSYS, NULL, 0);
        return;
    }
    prt_cell_snapshot_t r;
    memset(&r, 0, sizeof r);
    pthread_mutex_lock(&w->lock);
    r.magic = PRT_QUERY_MAGIC;
    r.request_id = q->request_id;
    {
        /* Status comes through the adapter boundary (SIMULATED provenance).  If the adapter cannot deliver a
         * valid, correlated status the query is ANSWERED WITH ENOSYS-equivalent absence: the fields stay zero
         * and the reply is not sent as a valid PLC snapshot (the bridge then reports PLC data unavailable). */
        plca_response_t sr;
        if (cell_adapter_call(w, PLCA_REQ_READ_STATUS, 0u, &sr) != CELL_AD_OK || !sr.st.valid) {
            pthread_mutex_unlock(&w->lock);
            MsgReply(rcvid, ENODATA, NULL, 0);
            return;
        }
        r.completed_cycles = sr.st.completed_cycles;
        r.current_cycle = sr.st.completed_cycles + 1u;
        r.plc_state = sr.st.plc_state;
        r.plc_fault_mask = sr.st.fault_mask;   /* read-only observation of the PLC fault latch */
    }
    r.actuator_state = w->actuator_state;
    r.zero_motion_flag = w->zero_motion_flag;
    r.timestamp_ms = w->timestamp_ms;

    /* Additive Task 5.8: sorting-specific telemetry */
    r.sorting_step = cellp_t_step(&w->cp);
    if (cellp_t_has_pkg(&w->cp)) {            /* focus package: held by robot, else on the DWS */
        const package_t *fp = cellp_t_pkg(&w->cp);
        r.package_id = fp->id;
        r.package_color = (uint8_t)fp->color;
        r.package_weight_g = fp->weight_g;
        r.package_classification = (uint8_t)fp->classification;
        r.package_destination = (uint8_t)fp->destination;
        r.package_station = (uint8_t)fp->current_station;
        r.package_processing_status = (uint8_t)fp->processing_status;
    }
    r.cnt_A = cellp_t_cnt_zone(&w->cp, ZONE_R);
    r.cnt_B = cellp_t_cnt_zone(&w->cp, ZONE_B);
    r.cnt_C = cellp_t_cnt_zone(&w->cp, ZONE_G);
    r.cnt_Y = cellp_t_cnt_zone(&w->cp, ZONE_Y);
    r.cnt_manual = cellp_t_cnt_manual(&w->cp);
    r.cnt_reject = cellp_t_cnt_reject(&w->cp);
    pthread_mutex_unlock(&w->lock);
    MsgReply(rcvid, EOK, &r, sizeof r);
}

/* Establish (once) the send-side connection to the manager.  Returns the coid
 * or -1.  Callable from any thread; retries on each attempt until reachable. */
/* ---- structured observations (observer role only; no control path) ------------------------------------ */
static pthread_mutex_t g_obs_lock = PTHREAD_MUTEX_INITIALIZER;

static int obs_id_ok(const char *v)    /* only [A-Za-z0-9_.-], first char alnum: safe to embed in JSON */
{
    if (!v || !v[0] || !isalnum((unsigned char)v[0])) return 0;
    for (; *v; v++) if (!isalnum((unsigned char)*v) && *v != '_' && *v != '.' && *v != '-') return 0;
    return 1;
}

/* One JSON line.  `payload` is a pre-formatted JSON object body built ONLY from numbers and constant strings. */
static void cell_obs_emit(cell_world_t *w, const char *event_type, const char *payload)
{
    if (!w->obs) return;
    pthread_mutex_lock(&g_obs_lock);
    w->obs_seq++;
    fprintf(w->obs, "{\"seq\":%llu,\"event_type\":\"%s\",\"observer\":\"target:virtual_cell\",\"cell_session\":\"%s\","
            "\"run_ref\":%s%s%s,\"vm_id\":%s%s%s,\"t_mono_ms\":%llu,\"clock\":\"CLOCK_MONOTONIC\",\"payload\":{%s}}\n",
            (unsigned long long)w->obs_seq, event_type, w->cell_session,
            w->run_ref[0] ? "\"" : "", w->run_ref[0] ? w->run_ref : "null", w->run_ref[0] ? "\"" : "",
            w->vm_id[0] ? "\"" : "", w->vm_id[0] ? w->vm_id : "null", w->vm_id[0] ? "\"" : "",
            (unsigned long long)prt_now_ms(), payload);
    fflush(w->obs);
    pthread_mutex_unlock(&g_obs_lock);
}

/* A discrete fail-closed / session event of the PLC adapter path (simulated unless the adapter says otherwise). */
static void cell_obs_event(cell_world_t *w, const char *what, uint32_t cmd_seq)
{
    char b[160];
    snprintf(b, sizeof b, "\"what\":\"%s\",\"cmd_seq\":%u,\"provenance\":\"%s\"", what, (unsigned)cmd_seq,
             w->plca.ops && w->plca.ops->prov == PLCA_PROV_PHYSICAL ? "PHYSICAL" : "SIMULATED");
    cell_obs_emit(w, "PLC_ADAPTER_EVENT", b);
}

/* Periodic adapter health (caller holds w->lock).  comm_supervision is INACTIVE for the simulated adapter. */
static void cell_obs_health(cell_world_t *w)
{
    static const char *const LK[] = {"DISCONNECTED", "CONNECTING", "CONNECTED", "FAULT"};
    char b[420];
    snprintf(b, sizeof b,
             "\"adapter\":\"%s\",\"provenance\":\"%s\",\"link\":\"%s\",\"comm_supervision\":\"%s\","
             "\"failed\":%u,\"refused\":%u,\"timeouts\":%u,\"mismatched\":%u,\"malformed\":%u,"
             "\"disconnects\":%u,\"connect_failures\":%u,\"ack_session\":%u",
             w->plca.ops->name, w->plca.ops->prov == PLCA_PROV_PHYSICAL ? "PHYSICAL" : "SIMULATED",
             LK[(unsigned)w->plca.link & 3u], w->plca.ops->prov == PLCA_PROV_PHYSICAL ? "UNKNOWN" : "INACTIVE",
             (unsigned)w->plca_fail, (unsigned)w->plca_refused, (unsigned)w->plca.n_timeout, (unsigned)w->plca.n_mismatch,
             (unsigned)w->plca.n_malformed, (unsigned)w->plca.n_disconnect, (unsigned)w->plca.n_connect_fail,
             (unsigned)w->ack_session);
    cell_obs_emit(w, "PLC_ADAPTER_HEALTH", b);
}

/* Caller holds w->lock.  Validates the connection to the manager's ACK channel (server identity must be unchanged),
 * (re)connects if needed, and returns the current ACK-channel session id.  If the previous session is gone, every
 * obligation that belonged to it (pending SAFE_STOPPED) is VOIDED here: it is never sent to a new manager. */
static uint32_t cell_ack_session_locked(cell_world_t *w)
{
    int alive = 0;
    if (w->safe_coid != -1) {
        struct _server_info info;
        memset(&info, 0, sizeof info);
        if (ConnectServerInfo(0, w->safe_coid, &info) == w->safe_coid &&
            info.pid == w->ack_srv_pid && info.chid == w->ack_srv_chid) {
            alive = 1;
        } else {
            ConnectDetach(w->safe_coid);
            w->safe_coid = -1;
        }
    }
    if (!alive) {
        if (w->ack_session_valid && w->pending_stop_seq) {
            printf("[cell] manager ACK session lost: voiding pending SAFE_STOPPED obligation seq=%u "
                   "(never sent to a new manager)\n", (unsigned)w->pending_stop_seq);
        }
        if (w->ack_session_valid && w->pending_stop_seq) cell_obs_event(w, "stop_obligation_voided_session_lost", w->pending_stop_seq);
        if (w->ack_session_valid) w->pending_stop_seq = 0;
        int c = name_open(w->ack_name, 0);
        if (c == -1) {
            printf("[cell] WARN: cannot connect to '%s' (%s)\n", w->ack_name, strerror(errno));
        } else {
            struct _server_info info;
            memset(&info, 0, sizeof info);
            if (ConnectServerInfo(0, c, &info) != c) {
                ConnectDetach(c);               /* identity unknown: refuse to use it */
                printf("[cell] WARN: ACK channel identity unavailable — not connected (fail closed)\n");
            } else {
                w->safe_coid = c;
                w->ack_srv_pid = (int)info.pid;
                w->ack_srv_chid = (int)info.chid;
                w->ack_session++;
                w->ack_session_valid = 1;
                cell_obs_event(w, "ack_session_established", 0u);   /* adapter/ACK-channel session (re)established; see PLC_ADAPTER_HEALTH.ack_session */
                printf("[cell] connected to ACK channel '%s' coid=%d session=%u (server pid=%d chid=%d)\n",
                       w->ack_name, c, (unsigned)w->ack_session, w->ack_srv_pid, w->ack_srv_chid);
            }
        }
    }
    return w->ack_session;
}

/* Sends a SIMULATED ACK ONLY if the ACK-channel session is still the one in which the answered command was
 * received.  Otherwise the ACK is DROPPED (the manager of that session, if any, times out -> UNKNOWN). */
static void send_ack(cell_world_t *w, uint8_t st, uint8_t zf, uint32_t seq)
{
    uint32_t packed = prt_ack_pack(st, zf, seq);
    if (packed == PRT_ACK_PACK_INVALID) {
        fprintf(stderr, "[cell] BUG: prt_ack_pack invalid (st=%u zf=%u seq=%u)\n", st, zf, (unsigned)seq);
        return;
    }
    pthread_mutex_lock(&w->lock);
    uint32_t cur = cell_ack_session_locked(w);
    int cid = w->safe_coid;
    int same = (cid != -1) && w->ack_session_valid && cur == w->cmd_ack_session;
    pthread_mutex_unlock(&w->lock);
    if (!same) {
        printf("[cell] ACK DROPPED (state=%u seq=%u): ACK-channel session changed since the command was received "
               "or no connection (fail closed)\n", st, (unsigned)seq);
        pthread_mutex_lock(&w->lock);
        cell_obs_event(w, "ack_dropped_session_changed", seq);
        pthread_mutex_unlock(&w->lock);
        return;
    }
    if (MsgSendPulse(cid, -1, PRT_PULSE_ACK, (int)packed) == -1) {
        printf("[cell] ACK send FAILED: errno=%d (%s) — connection dropped; the next ACK re-validates the session\n",
               errno, strerror(errno));
        pthread_mutex_lock(&w->lock);
        cell_obs_event(w, "ack_send_failed", seq);
        if (w->safe_coid == cid) { ConnectDetach(cid); w->safe_coid = -1; }
        pthread_mutex_unlock(&w->lock);
    } else {
        printf("[cell] sent SIMULATED ACK: state=%u zero_motion=%u seq=%u (0x%08X)\n", st, zf, (unsigned)seq, (unsigned)packed);
    }
}

/* --------------------------------------------------------------------------
 * PLC scan loop.  A drive schedule (clock_nanosleep TIMER_ABSTIME) avoids
 * accumulated timing drift.  Each period runs ONE scan of the canonical PLC
 * model (cell_plc_scan -> plc_scan) with the nominal scan period as dt (the
 * model has no time source; scan-count based time keeps replay deterministic
 * and cannot raise spurious interlock timeouts after a scheduling stall).
 *
 * While a SAFE_STOP is active the model is held STOPPED (stopping is a scan
 * input), the simulated velocity is decelerated to zero and, once within
 * tolerance, the SAFE_STOPPED ACK is sent — NOT before, and only while the
 * model is actually STOPPED with motion_enable low.
 * ------------------------------------------------------------------------ */
static void *plc_thread(void *arg)
{
    (void)prt_rt_report_thread("virtual_cell", "plc_thread");
    cell_world_t *w = arg;

    struct timespec next;
    clock_gettime(CLOCK_MONOTONIC, &next);
    next.tv_nsec += (long)(PRT_CELL_PLC_PERIOD_MS * 1000000L);
    while (next.tv_nsec >= 1000000000L) { next.tv_nsec -= 1000000000L; next.tv_sec++; }

    for (;;) {
        uint64_t now = prt_now_ms();
        uint32_t ack_seq = 0;
        int send_stop_ack = 0, drop = 0;

        pthread_mutex_lock(&w->lock);
        w->timestamp_ms = (uint32_t)now;

        /* PLC adapter health (operator log; every 5 s).  Provenance is always SIMULATED here; a non-CONNECTED link or
         * rising failure counters mean the adapter is NOT confirming stops/resumes (ACKs are then withheld).  Link
         * state is a statement about the SIMULATED adapter, never about physical PLC communication. */
        {
            static uint64_t next_health_ms = 0;
            if (now >= next_health_ms) {
                next_health_ms = now + 5000u;
                plca_service(&w->plca, now);            /* drive reconnect/backoff even when idle */
                cell_obs_health(w);                     /* structured record for pgrt (the printf below is operator log only) */
                static const char *const LK[] = {"DISCONNECTED", "CONNECTING", "CONNECTED", "FAULT"};
                printf("[cell] PLC adapter health: %s link=%s provenance=SIMULATED failed=%u refused=%u timeouts=%u "
                       "mismatched=%u malformed=%u disconnects=%u connect_failures=%u comm_supervision=INACTIVE(simulation stub)\n",
                       w->plca.ops->name, LK[(unsigned)w->plca.link & 3u], (unsigned)w->plca_fail, (unsigned)w->plca_refused,
                       (unsigned)w->plca.n_timeout, (unsigned)w->plca.n_mismatch, (unsigned)w->plca.n_malformed,
                       (unsigned)w->plca.n_disconnect, (unsigned)w->plca.n_connect_fail);
            }
        }

        const cell_plc_state_t from = cell_plc_state(&w->cp);
        const int resume_pending = w->resume_requested;

        /* ---- the ONE authoritative PLC scan (protective input = stopping) ---- */
        cell_plc_scan(&w->cp, PRT_CELL_PLC_PERIOD_MS, w->stopping);

        const cell_plc_state_t to = cell_plc_state(&w->cp);

        if (resume_pending) {
            /* RESUME was handed to the model by the receiver thread; the scan
             * above either took it (STOPPED -> IDLE) or refused it (model fault
             * latch still set / protective stop re-asserted).  Either way the
             * request is consumed (the model clears resume_req itself). */
            w->resume_requested = 0;
            if (from == PLC_STOPPED && to != PLC_STOPPED) {
                w->sim_velocity = 0.0;
                w->motion_zeroed = 1;
                w->zero_motion_flag = 1;
                w->actuator_state = PRT_ACK_STATE_RESUME_RECEIVED;
                printf("[cell] SIMULATED RESUME from state=STOPPED -> %s; cycle=%u\n",
                       plc_name(to), (unsigned)cell_plc_current_cycle(&w->cp));
                cell_obs_event(w, "resume_applied_simulated_model_observed_not_stopped", w->resume_seq);   /* the SIMULATED model left STOPPED: not physical, not proof of motion */
            } else if (from != PLC_STOPPED && to != PLC_STOPPED) {
                /* The RESUME command is applied in the receiver thread BEFORE its receipt-ACK is sent, so by the time this scan runs the
                 * model has already left STOPPED and the STOPPED->X edge is never sampled here.  That is "applied earlier", not
                 * "not applied" (the earlier wording was a false negative).  Logging only - no behaviour change. */
                printf("[cell] RESUME already applied before this scan (receiver path); state=%s cycle=%u - the STOPPED->X edge was not sampled\n",
                       plc_name(to), (unsigned)cell_plc_current_cycle(&w->cp));
                cell_obs_event(w, "resume_applied_simulated_model_observed_not_stopped", w->resume_seq);   /* existing, whitelisted event: the model is observed NOT stopped (simulated; not physical) */
            } else {
                printf("[cell] RESUME not applied by PLC: state=%s plc_fault_mask=0x%02X "
                       "stopping=%d\n", plc_name(to), (unsigned)cell_plc_fault_mask(&w->cp),
                       w->stopping);
                cell_obs_event(w, "resume_not_applied_simulated_model", w->resume_seq);
            }
        } else if (from != to) {
            if (to == PLC_STOPPED) {
                /* Model-internal stop (latched PLC fault / field interlock) with
                 * NO protective command: report it, do not call it production. */
                printf("[cell] PLC model stopped itself from state=%s (plc_fault_mask=0x%02X); "
                       "protective path not involved\n", plc_name(from),
                       (unsigned)cell_plc_fault_mask(&w->cp));
            } else if (from != PLC_STOPPED) {
                printf("[cell] PLC cycle=%u state=%s -> %s\n",
                       (unsigned)cell_plc_current_cycle(&w->cp), plc_name(from), plc_name(to));
            }
        }

        /* D13 four-arm record: written when a discrete per-arm field CHANGED (or every 5 s as a keyframe).  Sampling is per
         * PLC scan (20 ms): a change shorter than one scan cannot occur in the model.  If the adapter cannot deliver the
         * snapshot nothing is written here (the unavailable fact is recorded by the query path / health records). */
        if (w->obs) {
            const uint64_t sig = fa_signature(&w->cp.pipe);
            const int changed = (sig != w->fa_sig);
            if (changed || now >= w->fa_last_emit_ms + 5000u) {
                prt_four_arm_snapshot_t fa;
                if (fa_build(w, 0u, &fa) == FA_BUILD_OK) {
                    cell_obs_four_arm(w, &fa, changed ? "CHANGE" : "KEYFRAME");
                    w->fa_sig = sig; w->fa_last_emit_ms = now;
                } else if (now >= w->fa_unavail_ms) {
                    w->fa_unavail_ms = now + 5000u;
                    cell_obs_event(w, "four_arm_snapshot_adapter_unavailable", 0u);
                }
            }
        }

        if (cell_plc_motion_permitted(&w->cp, w->stopping)) {
            /* --- production: simulated velocity follows the model's step --- */
            if (plc_is_active(to)) {
                w->sim_velocity = SIM_ACTIVE_SPEED;
                w->motion_zeroed = 0;
                w->zero_motion_flag = 0;
            } else if (to == PLC_IDLE) {
                w->sim_velocity = 0.0;      /* at rest between restart and APPROACH */
                w->motion_zeroed = 1;
                w->zero_motion_flag = 1;
            }
        } else {
            /* --- stopping (protective) or model STOPPED: decelerate to zero --- */
            w->sim_velocity -= SIM_DECEL_RATE
                             * ((double)PRT_CELL_PLC_PERIOD_MS / 1000.0);
            if (w->sim_velocity < 0.0) w->sim_velocity = 0.0;
            if (!w->motion_zeroed && w->sim_velocity <= SIM_ZERO_VEL_TOL) {
                w->motion_zeroed = 1;
                w->zero_motion_flag = 1;
                if (w->stopping && !cell_adapter_confirm_stopped(w)) {
                    /* The adapter could not confirm STOPPED: do not report zero-motion or an ACK.  Re-verify on the
                     * next scan (retry) until the manager's episode expires (-> UNKNOWN). */
                    w->motion_zeroed = 0;
                    w->zero_motion_flag = 0;
                    w->actuator_state = 0;
                    cell_obs_event(w, "ack_withheld_stop_not_confirmed", w->pending_stop_seq);
                    if ((w->plca_fail & 0x3Fu) == 1u)
                        fprintf(stderr, "[cell] PLC adapter could NOT confirm STOPPED — SAFE_STOPPED ACK withheld "
                                "(fail closed; adapter failures so far=%u)\n", (unsigned)w->plca_fail);
                } else if (w->stopping) {
                    w->actuator_state = PRT_ACK_STATE_SAFE_STOPPED;
                    printf("[cell] SIMULATED motion verified zero (velocity <= tol)\n");
                    /* ACK only if the model really is STOPPED with motion
                     * disabled (the actual simulated actuator behaviour). */
                    if (w->pending_stop_seq && to == PLC_STOPPED &&
                        !cell_plc_motion_permitted(&w->cp, w->stopping)) {
                        ack_seq = w->pending_stop_seq;
                        w->pending_stop_seq = 0;
                        send_stop_ack = 1;
                        drop = w->drop_stop_ack;
                    }
                } else {
                    /* PLC-internal stop: no manager command pending, so no ACK
                     * and actuator_state (last ACK state) is left untouched. */
                    printf("[cell] SIMULATED motion verified zero after PLC-internal stop\n");
                }
            }
        }
        pthread_mutex_unlock(&w->lock);

        if (send_stop_ack) {
            if (drop) {
                printf("[cell] SIMULATED FAULT INJECTION: dropping ACK for "
                       "SAFE_STOP seq=%u (manager will time out)\n",
                       (unsigned)ack_seq);
            } else {
                send_ack(w, PRT_ACK_STATE_SAFE_STOPPED, 1, ack_seq);
            }
        }

        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
        next.tv_nsec += (long)(PRT_CELL_PLC_PERIOD_MS * 1000000L);
        while (next.tv_nsec >= 1000000000L) {
            next.tv_nsec -= 1000000000L; next.tv_sec++;
        }
    }
    return NULL;
}

static const char *cmd_str(uint8_t cmd)
{
    return (cmd == PRT_CELL_CMD_SAFE_STOP) ? "SAFE_STOP" : "RESUME";
}

/* Handle one actuator command.  Runs in the receiver thread; never blocks on
 * production timing. */
static void handle_cmd(cell_world_t *w, uint8_t cmd, uint32_t cs, int drop_this)
{
    if (cmd == PRT_CELL_CMD_SAFE_STOP) {
        pthread_mutex_lock(&w->lock);
        w->cmd_ack_session = cell_ack_session_locked(w);   /* voids obligations of a lost session FIRST */
        int was_zero = w->motion_zeroed;
        const cell_plc_state_t prev = cell_plc_state(&w->cp);
        int was_stopped = (prev == PLC_STOPPED);
        if (!was_stopped) {
            w->interrupted_state = (uint32_t)prev;
            w->stopped_cycle = cell_plc_current_cycle(&w->cp);
            printf("[cell] SIMULATED SAFE_STOP from state=%s -> STOPPED; cycle=%u\n",
                   plc_name((cell_plc_state_t)w->interrupted_state),
                   w->stopped_cycle);
        }
        /* Protective arbitration: assert the stop FIRST (it is an input of every
         * PLC scan from now on), then apply it to the canonical model right now
         * with a dt=0 scan under the same lock.  The model is therefore STOPPED
         * (motion_enable low) before any ACK below can be generated, and a
         * pending RESUME request is dropped by the model itself. */
        w->stopping = 1;
        w->resume_requested = 0;
        w->drop_stop_ack = drop_this;
        cell_plc_scan(&w->cp, 0, 1);
        cell_obs_event(w, cell_plc_state(&w->cp) == PLC_STOPPED ? "stop_applied_simulated_model_observed_stopped"
                                                                : "stop_not_applied_model_not_stopped", cs);   /* SIMULATED model state only */
        if (cell_plc_state(&w->cp) != PLC_STOPPED || cell_plc_motion_permitted(&w->cp, 1)) {
            /* Cannot happen (safe_stop_cmd forces STOPPED).  Fail closed: do not
             * claim an immediate zero-motion ACK. */
            fprintf(stderr, "[cell] BUG: PLC model not STOPPED after SAFE_STOP "
                    "(state=%s) — no immediate ACK\n",
                    plc_name(cell_plc_state(&w->cp)));
            was_zero = 0;
        }
        if (was_zero && !cell_adapter_confirm_stopped(w)) {
            /* Adapter cannot confirm STOPPED: no immediate ACK; the PLC loop re-verifies and retries. */
            fprintf(stderr, "[cell] PLC adapter could NOT confirm STOPPED for SAFE_STOP seq=%u — immediate ACK "
                    "withheld (fail closed)\n", (unsigned)cs);
            cell_obs_event(w, "ack_withheld_stop_not_confirmed", cs);
            was_zero = 0;
        }
        if (was_zero) {
            w->pending_stop_seq = 0;   /* already verified: ACK immediately */
        } else {
            w->motion_zeroed = 0;
            w->zero_motion_flag = 0;
            w->pending_stop_seq = cs;  /* PLC loop ACKs after zero verification */
        }
        pthread_mutex_unlock(&w->lock);

        if (was_zero) {
            if (drop_this) {
                printf("[cell] SIMULATED FAULT INJECTION: dropping ACK for "
                       "SAFE_STOP seq=%u (manager will time out)\n", (unsigned)cs);
            } else {
                send_ack(w, PRT_ACK_STATE_SAFE_STOPPED, 1, cs);
            }
        }
    } else {
        /* RESUME: receipt/acceptance only.  Production restarts separately. */
        int adapter_failed = 0;
        pthread_mutex_lock(&w->lock);
        w->cmd_ack_session = cell_ack_session_locked(w);
        if (cell_plc_state(&w->cp) == PLC_STOPPED && w->stopping) {
            w->stopping = 0;
            /* Hand the request to the PLC THROUGH THE ADAPTER; it is applied by the next scan and is refused if
             * the model's own fault latch is set.  RESUME never clears PLC faults.  If the adapter cannot give a
             * valid correlated answer, fail closed: stay stopped, apply nothing, and send NO ACK (the manager
             * then times out -> actuator UNKNOWN -> RESET rejected). */
            int ad = cell_adapter_call(w, PLCA_REQ_ACCEPT_RESUME, 0u, NULL);
            if (ad == CELL_AD_OK && cell_adapter_call(w, PLCA_REQ_SET_STOP_INPUT, 0u, NULL) != CELL_AD_OK)
                ad = CELL_AD_FAILED;          /* the release of the stop input could not be carried */
            w->resume_seq = cs;
            if (ad == CELL_AD_OK) { w->resume_requested = 1; cell_obs_event(w, "resume_accepted_by_plc_model", cs); }   /* accepted, NOT yet applied */
            else if (ad == CELL_AD_REFUSED) { w->resume_requested = 0; cell_obs_event(w, "resume_refused_by_plc_model", cs); }
            else { w->stopping = 1; w->resume_requested = 0; adapter_failed = 1; cell_obs_event(w, "resume_failed_closed", cs); }
        }
        w->pending_stop_seq = 0;
        pthread_mutex_unlock(&w->lock);

        if (adapter_failed) {
            fprintf(stderr, "[cell] PLC adapter FAILED during RESUME seq=%u: staying STOPPED, no ACK sent "
                    "(fail closed)\n", (unsigned)cs);
        } else if (drop_this) {
            printf("[cell] SIMULATED FAULT INJECTION: dropping ACK for "
                   "RESUME seq=%u (manager will time out)\n", (unsigned)cs);
        } else {
            send_ack(w, PRT_ACK_STATE_RESUME_RECEIVED, 0, cs);
        }
    }
}

static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s [options]\n"
        "  -n NAME   our named channel (default %s)\n"
        "  -s NAME   safe_state_manager named channel (default %s)\n"
        "  -a NAME   manager ACK channel (default derived from -s: %s)\n"
        "  -o FILE   append structured PLC-adapter observations (JSON Lines) for pgrt (default: $PRT_CELL_OBS_FILE or off)\n"
        "  -P sim|vplc|physical  PLC adapter (default sim = SIMULATED; vplc = SYNTHETIC virtual PLC over Modbus TCP at $PRT_VPLC_ADDR, still SIMULATED; physical is NOT IMPLEMENTED and refuses to start)\n"
        "  -d S|R|A drop ACKs (SIMULATED fault injection): S=SAFE_STOP, "
        "R=RESUME, A=all\n"
        "  -h        this help\n",
        prog, PRT_CELL_NAME, PRT_SAFE_NAME, PRT_ACK_NAME);
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);   /* unbuffered: robust log capture */
    (void)prt_rt_setup("virtual_cell", 40);   /* opt-in: PRT_RT=1 */

    const char *cell_name = PRT_CELL_NAME;
    const char *safe_name = PRT_SAFE_NAME;
    const char *ack_name_opt = NULL;
    const char *plc_adapter_opt = "sim";
    const char *obs_path = getenv("PRT_CELL_OBS_FILE");
    char ack_name_buf[96];
    int drop_ack = 0;
    int opt;
    while ((opt = getopt(argc, argv, "n:s:a:P:o:d:h")) != -1) {
        switch (opt) {
        case 'n': cell_name = optarg; break;
        case 's': safe_name = optarg; break;
        case 'a': ack_name_opt = optarg; break;
        case 'P': plc_adapter_opt = optarg; break;
        case 'o': obs_path = optarg; break;
        case 'd':
            if (strchr(optarg, 'S')) drop_ack |= 1 << 0;
            if (strchr(optarg, 'R')) drop_ack |= 1 << 1;
            if (strchr(optarg, 'A')) drop_ack |= (1 << 0) | (1 << 1);
            break;
        default: usage(argv[0]); return EXIT_FAILURE;
        }
    }

    cell_world_t world;
    memset(&world, 0, sizeof world);
    prt_mutex_init_pi(&world.lock);
    (void)plca_register(&PLCA_SIM_OPS);       /* the SIMULATED adapter is the default; "-P vplc" additionally selects the SYNTHETIC virtual-PLC backend */
    (void)plca_register(&PLCA_VPLC_OPS);
    const plca_ops_t *plc_ops = plca_select(plc_adapter_opt);
    if (!plc_ops) {
        fprintf(stderr, "[cell] PLC adapter '%s' is UNAVAILABLE: %s — refusing to start; no physical PLC connectivity "
                "is claimed\n", plc_adapter_opt,
                strcmp(plc_adapter_opt, "physical") == 0
                    ? "no real, explicitly authorized physical adapter is registered (the stub is never selectable)"
                    : "unknown mode (use sim or vplc)");
        return EXIT_FAILURE;
    }
    if (plc_ops->prov == PLCA_PROV_PHYSICAL) {
        /* Physical adapters supply their own context; the SIMULATED glue below must not be used with them. */
        fprintf(stderr, "[cell] physical adapter '%s' (authorization %s) selected, but virtual_cell has no wiring "
                "for a physical model/context yet — refusing to start (fail closed)\n", plc_ops->name, plc_ops->authorization_ref);
        return EXIT_FAILURE;
    }
    world.safe_name = safe_name;
    world.ack_name = ack_name_opt ? ack_name_opt
        : prt_ack_name_for(safe_name, ack_name_buf, sizeof ack_name_buf);
    world.safe_coid = -1;
    /* Canonical PLC model: IDLE, 0 cycles completed (first executing cycle = 1). */
    cell_plc_init(&world.cp, PRT_CELL_PLC_STATE_DURATION_MS, SIM_IDLE_HOLD_MS);
    /* PLC adapter: SIMULATED is the explicit default; the physical adapter (PLCA_HW_STUB_OPS) is never selected
     * here because it is NOT IMPLEMENTED.  set_stop only records the mirror: the stop input is applied directly to
     * the model (safety path); the adapter must merely CONFIRM it before a SAFE_STOPPED ACK is sent. */
    world.plca_sim.be.model = &world;
    world.plca_sim.be.read_status = cell_be_read_status;
    world.plca_sim.be.set_stop = cell_be_set_stop;
    world.plca_stop_seen = -1;
    world.plca_sim.be.accept_resume = cell_be_accept_resume;
    {
        void *plca_ctx = &world.plca_sim;
        if (strcmp(plc_adapter_opt, "vplc") == 0) {
            const char *spec = getenv("PRT_VPLC_ADDR");      /* "a.b.c.d:port"; default 127.0.0.1:1502 */
            if (plca_vplc_parse_addr(&world.vplc, spec) != 0) {
                fprintf(stderr, "[cell] PRT_VPLC_ADDR='%s' is not a valid IPv4 host[:port] — refusing to start (fail closed)\n", spec ? spec : "");
                return EXIT_FAILURE;
            }
            world.vplc.sim = world.plca_sim;                  /* identical model callbacks; the backend layers the virtual PLC on top */
            plca_ctx = &world.vplc;
            printf("[cell] PLC backend: %s -> %s:%u (SYNTHETIC virtual PLC, Modbus TCP; provenance SIMULATED)\n",
                   PLCA_VPLC_OPS.name, world.vplc.host, (unsigned)world.vplc.port);
        }
        plca_init(&world.plca, plc_ops, plca_ctx);
    }
    snprintf(world.cell_session, sizeof world.cell_session, "cell-%ld-%llu", (long)getpid(), (unsigned long long)prt_now_ms());
    /* numeric session id for the D13 four-arm extension: distinguishes THIS cell process instance from any other (never 0) */
    world.fa_session = ((uint32_t)getpid() * 2654435761u) ^ (uint32_t)prt_now_ms();
    if (world.fa_session == 0u) world.fa_session = 1u;
    {
        const char *rr = getenv("PRT_SESSION_ID");
        const char *vm = getenv("PGRT_VM_ID");
        if (obs_id_ok(rr) && strlen(rr) < sizeof world.run_ref) snprintf(world.run_ref, sizeof world.run_ref, "%s", rr);
        if (obs_id_ok(vm) && strlen(vm) < sizeof world.vm_id) snprintf(world.vm_id, sizeof world.vm_id, "%s", vm);
    }
    if (obs_path && obs_path[0]) {
        world.obs = fopen(obs_path, "a");
        if (!world.obs) fprintf(stderr, "[cell] WARNING: cannot open observation file '%s' (%s) — no structured PLC-adapter "
                                "evidence will be recorded\n", obs_path, strerror(errno));
    }
    plca_service(&world.plca, prt_now_ms());       /* connect */
    printf("[cell] PLC adapter: %s (provenance SIMULATED; physical adapter NOT IMPLEMENTED)\n", plc_ops->name);
    world.sim_velocity = 0.0;
    world.motion_zeroed = 1;     /* at rest in IDLE */
    world.zero_motion_flag = 1;
    world.drop_stop_ack = (drop_ack & (1 << 0)) ? 1 : 0;
    world.drop_resume_ack = (drop_ack & (1 << 1)) ? 1 : 0;
    world.actuator_state = 0;

    if (drop_ack) {
        printf("[cell] SIMULATED fault injection ENABLED: dropping ACKs for "
               "S=%d R=%d\n", world.drop_stop_ack, world.drop_resume_ack);
    }

    name_attach_t *attach = name_attach(NULL, cell_name, 0);
    if (!attach) { perror("name_attach"); return EXIT_FAILURE; }
    printf("[cell] attached '%s' chid=%d; Virtual PLC starting (IDLE, motion "
           "SIMULATED)\n", cell_name, attach->chid);

    /* Start the PLC production loop. */
    pthread_t plc;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    if (pthread_create(&plc, &attr, plc_thread, &world) != 0) {
        perror("pthread_create(plc)");
        name_detach(attach, 0);
        return EXIT_FAILURE;
    }
    pthread_attr_destroy(&attr);

    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t rcv_timeout_ns = 20 * 1000000u;
    uint64_t start_ms = prt_now_ms();

    for (;;) {
        if (TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                         &ublk, &rcv_timeout_ns, NULL) == -1) {
            perror("TimerTimeout(receive)"); break;
        }
        /* Unified buffer sized to carry either a pulse, a query request, or a
         * query reply.  Messages (rcvid != 0) are read-only queries handled by
         * handle_query(); pulses are the existing command path. */
        union {
            struct _pulse p;
            prt_state_query_t q;
            prt_cell_snapshot_t s;
        } buf; int rcvid;
        rcvid = MsgReceive(attach->chid, &buf, sizeof buf, NULL);
        if (rcvid == -1) continue;              /* timed out / no pulse */
        if (rcvid != 0) {
            handle_query(&world, &buf, rcvid);
            continue;
        }
        if (buf.p.code == _PULSE_CODE_UNBLOCK) {
            /* A client (e.g. the telemetry bridge) timed out waiting for a
             * reply to its read-only query.  Release it with ETIMEDOUT so its
             * poll thread cannot be blocked indefinitely by a slow/hung query
             * reply path.  This keeps the bridge's bounded IPC bound working
             * for the reply phase too (see telemetry_bridge.c). */
            MsgError((int)buf.p.value.sival_int, ETIMEDOUT);
            continue;
        }
        if (buf.p.code == _PULSE_CODE_DISCONNECT) { ConnectDetach(buf.p.scoid); continue; }
        if (buf.p.code == _PULSE_CODE_COIDDEATH) {
            /* A connection ID this process owns (send-side) died — e.g. the
             * manager was shut down.  The dead coid is carried in
             * buf.p.value.sival_int (distinct from DISCONNECT's server-side
             * scoid).  This is the reverse direction of DISCONNECT.  If it
             * matches our stored manager connection, invalidate it under the
             * world lock so the next ACK send reconnects via cell_connect()
             * instead of reusing the dead coid.  We do NOT ConnectDetach()
             * here (that is only for DISCONNECT).  An unrelated/obsolete coid
             * is ignored without touching any other state. */
            pthread_mutex_lock(&world.lock);
            if (world.safe_coid != -1 &&
                (int)buf.p.value.sival_int == world.safe_coid) {
                printf("[cell] manager connection coid=%d died (COIDDEATH); "
                       "marking unavailable\n", world.safe_coid);
                world.safe_coid = -1;
            }
            pthread_mutex_unlock(&world.lock);
            continue;
        }
        if (buf.p.code != PRT_PULSE_CMD) {
            printf("[cell] unknown pulse code=%d\n", buf.p.code);
            continue;
        }

        uint8_t cmd; uint32_t cs;
        if (prt_cell_unpack((uint32_t)buf.p.value.sival_int, &cmd, &cs) != 0) {
            fprintf(stderr, "[cell] WARNING: invalid CMD wire value 0x%08X "
                    "— ignored\n", (unsigned)buf.p.value.sival_int);
            cell_obs_event(&world, "command_rejected_malformed", 0u);   /* no usable sequence: never correlated to a command */
            continue;
        }
        cell_obs_event(&world, cmd == PRT_CELL_CMD_SAFE_STOP ? "stop_command_received_valid" : "resume_command_received_valid", cs);   /* receipt + wire validation only */
        printf("[cell] received CMD: %s seq=%u (tick %llu ms)\n",
               cmd_str(cmd), (unsigned)cs,
               (unsigned long long)(prt_now_ms() - start_ms));

        int drop_this = 0;
        if (drop_ack == 3) drop_this = 1;                     /* A: all */
        else if (cmd == PRT_CELL_CMD_SAFE_STOP && (drop_ack & (1 << 0)))
            drop_this = 1;
        else if (cmd == PRT_CELL_CMD_RESUME && (drop_ack & (1 << 1)))
            drop_this = 1;

        handle_cmd(&world, cmd, cs, drop_this);
    }

    name_detach(attach, 0);
    return EXIT_SUCCESS;
}

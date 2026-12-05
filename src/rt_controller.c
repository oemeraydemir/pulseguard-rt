/*
 * rt_controller.c  —  PulseGuard RT · Sprint 1 · TASK 2
 * ============================================================================
 * Periodic watchdog and fault detector for the protective path.
 *
 *   sensor_sim --heartbeat pulses--> rt_controller --PROTECT pulse--> safe_state_manager
 *
 * Architecture (two threads — proven IPC, robust on this target):
 *   - A RECEIVER thread does a BOUNDED MsgReceive() (TimerTimeout, refreshed
 *     every RECEIVER_LIVE_PERIOD_MS) and records the latest raw sensor sample
 *     into a small mutex-protected structure.  Blocking MsgReceive is the
 *     pulse-delivery mechanism proven in Sprint 0 D2; the receive is bounded
 *     so the thread also refreshes a liveness timestamp even when no
 *     heartbeats are arriving.
 *   - The MAIN thread runs the required ABSOLUTE periodic loop
 *     (clock_nanosleep + TIMER_ABSTIME + CLOCK_MONOTONIC), copies the WHOLE
 *     shared struct in one locked snapshot (so it can never read a
 *     half-updated sample), validates it, checks receiver-thread liveness,
 *     runs the watchdog, and (on fault) sends a NON-BLOCKING PROTECT pulse
 *     to safe_state_manager.
 *
 * Watchdog (no false positives):
 *   - Arms only after the FIRST valid heartbeat (avoids a startup race).
 *   - Measures how long the heartbeat stream has been SILENT (monotonic time since the last
 *     valid heartbeat); only when this reaches `watchdog_miss` periods (default 5 x 50 ms) is a
 *     missed-heartbeat fault declared.  Delayed or bunched loop ticks (controller stall) never
 *     count as missed heartbeats - see prt_watchdog.h.
 *   - Duplicate/stale sequence numbers are rejected (not counted as valid).
 *
 * Latching:
 *   - On fault the controller latches its OWN fault state and stays latched
 *     even if the sensor recovers.  When healthy heartbeats resume it sends
 *     a CLEAR pulse so safe_state_manager knows the *condition* is clear
 *     (the manager still requires an explicit RESET).
 *   - If safe_state_manager is unavailable, the controller still latches
 *     locally and reports the failed notification.
 *
 * BUILD (host cross-compile):  qcc -O2 -o rt_controller rt_controller.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <time.h>
#include <pthread.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "prt_proto.h"
#include "prt_fault_seq.h"
#include "prt_watchdog.h"
#include "prt_hb_session.h"
#include "prt_rt.h"

/* Default manager-reconciliation period (ms).  While a fault is locally
 * latched, the controller periodically re-checks the manager's state so it
 * can (a) re-latch a manager that (re)started during an active fault, and
 * (b) re-arm for the next fault episode after the manager confirms recovery
 * (returns to NORMAL).  Idempotent; no protocol additions. */
#define DEFAULT_RECONCILE_PERIOD_MS 1000

/* Minimum interval between per-heartbeat "hb ok" log lines.  The watchdog
 * accounting itself is unchanged and runs every loop iteration (50 ms); only
 * the unbuffered write is throttled, because a blocking write per heartbeat on
 * the 50 ms loop was stretching the loop on the live target. */
#define CTL_HB_LOG_PERIOD_MS 1000u

/* --- shared receiver state ---------------------------------------------- */
/* All fields are written by the receiver thread and read by the watchdog
 * (main) thread, always under `lock`.  The watchdog copies the whole struct
 * in one locked snapshot, so it can never observe a half-updated state. */
typedef struct {
    pthread_mutex_t lock;
    unsigned   sample_pending;   /* 1 when a new raw sample is available     */
    uint16_t   seq;              /* raw sequence of latest sample            */
    uint8_t    val;              /* raw sensor value of latest sample        */
    uint8_t    status;           /* raw status byte of latest sample         */
    uint8_t    epoch;            /* session epoch of latest sample (bits 26..30) */
    uint64_t   arrival_ms;       /* monotonic ms when it arrived             */
    uint64_t   last_live_ms;     /* receiver liveness: refreshed each cycle  */
} hb_state_t;

/* Receiver-thread liveness thresholds.  The receiver refreshes last_live_ms
 * at least every RECEIVER_LIVE_PERIOD_MS; the watchdog declares the receiver
 * dead if no refresh is seen within RECEIVER_DEAD_MS. */
#define RECEIVER_LIVE_PERIOD_MS   500
#define RECEIVER_DEAD_MS          1500

static hb_state_t g_hb;

/* Heartbeat producer-session tracking (Phase 2.0 Task 0).  See
 * prt_hb_session.h.  A producer epoch change marks a new sensor session; an
 * older-epoch packet is stale and is rejected. */
static prt_hb_session_t g_sess;

/* --- manager (safe_state_manager) send-side connection -------------------- */
/* Owned by the main watchdog thread for pulse sends; the receiver thread may
 * also invalidate it when it receives a _PULSE_CODE_COIDDEATH for it.  Guarded
 * by `lock`.  A stale coid is invalidated so the next send/query reconnects
 * via name_open() instead of reusing the dead connection (Task 6.1/Phase 1). */
typedef struct {
    pthread_mutex_t lock;
    int   mgr_coid;          /* connection to manager (-1 until connected) */
    const char *mgr_name;    /* manager channel name */
} mgr_conn_t;

static mgr_conn_t g_mgr;

static void mgr_init(const char *name)
{
    pthread_mutex_init(&g_mgr.lock, NULL);
    g_mgr.mgr_coid = -1;
    g_mgr.mgr_name = name;
}

static void hb_init(void)
{
    pthread_mutex_init(&g_hb.lock, NULL);
    g_hb.sample_pending = 0;
}

/* Receiver thread: bounded MsgReceive, stash the latest raw sample.  The
 * receive is bounded (RECEIVER_LIVE_PERIOD_MS) so the thread wakes up
 * periodically even when no heartbeats are arriving and refreshes its
 * liveness timestamp for the watchdog.  Heartbeat pulses still wake it
 * early and are processed normally. */
static void *receiver_thread(void *arg)
{
    int chid = *(int *)arg;
    struct _pulse p;
    int rcvid;
    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t rcv_timeout_ns = (uint64_t)RECEIVER_LIVE_PERIOD_MS * 1000000u;
    for (;;) {
        /* Refresh liveness unconditionally each cycle. */
        pthread_mutex_lock(&g_hb.lock);
        g_hb.last_live_ms = prt_now_ms();
        pthread_mutex_unlock(&g_hb.lock);

        if (TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                         &ublk, &rcv_timeout_ns, NULL) == -1) {
            perror("TimerTimeout(receive)"); break;
        }
        rcvid = MsgReceive(chid, &p, sizeof(p), NULL);
        if (rcvid == -1) continue;   /* timed out: no message this interval */

        if (rcvid != 0) { MsgReply(rcvid, ENOSYS, NULL, 0); continue; }
        if (p.code == _PULSE_CODE_DISCONNECT) {
            ConnectDetach(p.scoid);
            printf("[ctl] sensor disconnected (DISCONNECT pulse)\n");
            continue;
        }
        if (p.code == _PULSE_CODE_COIDDEATH) {
            /* A send-side connection this process owns died — e.g. the
             * safe_state_manager was shut down.  The dead coid is carried in
             * p.value.sival_int (distinct from DISCONNECT's server-side scoid).
             * Invalidate our stored manager connection so the next send/query
             * reconnects via name_open() instead of reusing the dead coid. */
            pthread_mutex_lock(&g_mgr.lock);
            if (g_mgr.mgr_coid != -1 &&
                (int)p.value.sival_int == g_mgr.mgr_coid) {
                printf("[ctl] manager connection coid=%d died (COIDDEATH); "
                       "marking unavailable\n", g_mgr.mgr_coid);
                g_mgr.mgr_coid = -1;
            }
            pthread_mutex_unlock(&g_mgr.lock);
            continue;
        }
        if (p.code != PRT_PULSE_HEARTBEAT) continue;

        uint16_t seq; uint8_t status, val, epoch;
        prt_hb_unpack((uint32_t)p.value.sival_int, &seq, &status, &val, &epoch);
        pthread_mutex_lock(&g_hb.lock);
        g_hb.seq = seq;
        g_hb.status = status;
        g_hb.val = val;
        g_hb.epoch = epoch;
        g_hb.arrival_ms = prt_now_ms();
        g_hb.sample_pending = 1;
        pthread_mutex_unlock(&g_hb.lock);
    }
    return NULL;
}

static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s [options]\n"
        "  -n NAME   our named channel (default %s)\n"
        "  -s NAME   safe_state_manager named channel (default %s)\n"
        "  -p MS     loop period in ms (default 50)\n"
        "  -m N      watchdog: consecutive empty polls to fault (default %d)\n"
        "  -R MS     manager-reconciliation period while latched (default %d)\n"
        "  -o FILE   append structured controller observations (JSON Lines) for pgrt (default: $PRT_CTL_OBS_FILE or off)\n"
        "  -h        this help\n",
        prog, PRT_CTL_NAME, PRT_SAFE_NAME, PRT_DEFAULT_WATCHDOG_MISS,
        DEFAULT_RECONCILE_PERIOD_MS);
}

/* Send a PROTECT/CLEAR pulse to safe_state_manager; retries the connection via
 * name_open() when the stored coid is invalid (never reuses a dead coid).
 * Never blocks.  Returns 0 on success, -1 on failure (caller keeps its local
 * latch either way). */
static int notify(int code, long val, const char *what)
{
    int coid = -1;
    pthread_mutex_lock(&g_mgr.lock);
    if (g_mgr.mgr_coid == -1) {
        g_mgr.mgr_coid = name_open(g_mgr.mgr_name, 0);
        if (g_mgr.mgr_coid == -1) {
            int e = errno;
            pthread_mutex_unlock(&g_mgr.lock);
            printf("[ctl] %s FAILED: safe_state_manager unavailable (%s) — "
                   "protection remains latched locally\n", what, strerror(e));
            return -1;
        }
        printf("[ctl] (re)connected to safe_state_manager coid=%d\n",
               g_mgr.mgr_coid);
    }
    coid = g_mgr.mgr_coid;
    pthread_mutex_unlock(&g_mgr.lock);

    if (MsgSendPulse(coid, -1, code, val) == -1) {
        printf("[ctl] %s FAILED: MsgSendPulse errno=%d (%s) — "
               "protection remains latched locally\n", what, errno, strerror(errno));
        return -1;
    }
    printf("[ctl] sent %s pulse\n", what);
    return 0;
}

/* Manager state values (must match the manager's private state_t enum). */
#define MGR_ST_NORMAL         0u
#define MGR_ST_SAFE_ACTIVE    1u
#define MGR_ST_RESET_REJECTED 2u


/* Bounded query of the manager's protective state (prt_state_snapshot_t).
 * Returns 1 on success and fills `state` / `active_seq`; 0 on failure
 * (manager unreachable / not the manager).  Mirrors telemetry_bridge's
 * bounded MsgSend pattern; never blocks beyond the send timeout. */
static int query_manager_state(uint32_t *state, uint32_t *active_seq, uint32_t *highest_seq)
{
    int coid = -1;
    pthread_mutex_lock(&g_mgr.lock);
    if (g_mgr.mgr_coid == -1) {
        g_mgr.mgr_coid = name_open(g_mgr.mgr_name, 0);
        if (g_mgr.mgr_coid == -1) {
            pthread_mutex_unlock(&g_mgr.lock);
            return 0;                       /* manager not reachable */
        }
        printf("[ctl] (re)connected to safe_state_manager coid=%d (query)\n",
               g_mgr.mgr_coid);
    }
    coid = g_mgr.mgr_coid;
    pthread_mutex_unlock(&g_mgr.lock);

    prt_state_query_t q;
    memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC;
    q.query_type = PRT_QUERY_MANAGER_STATE;
    q.request_id = 0xB0B0u;

    prt_state_snapshot_t snap;
    memset(&snap, 0, sizeof snap);

    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t send_timeout_ns = 250ull * 1000000ull;  /* 250 ms send+reply */
    if (TimerTimeout(CLOCK_MONOTONIC,
                     _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY,
                     &ublk, &send_timeout_ns, NULL) == -1)
        return 0;
    if (MsgSend(coid, &q, sizeof q, &snap, sizeof snap) == -1)
        return 0;
    if (snap.magic != PRT_QUERY_MAGIC) return 0;
    *state = snap.state;
    *active_seq = snap.active_fault_seq;
    *highest_seq = snap.highest_fault_seq;
    return 1;
}

/* ---- structured observations of the controller's OWN fault/heartbeat facts (observer only) ------------------------- */
/* Written AFTER each decision, never read back; a write error silently disables the stream; the local latch and every
 * notification are unaffected.  Facts only; reasons are constants from this source. */
static FILE    *g_obs = NULL;
static uint64_t g_obs_seq = 0;
static char     g_obs_session[48] = "";
static char     g_obs_run_ref[64] = "";
static char     g_obs_vm[48] = "";

static int ctl_id_ok(const char *v)
{
    if (!v || !v[0]) return 0;
    for (const char *c = v; *c; c++) {
        int alnum = (*c >= '0' && *c <= '9') || (*c >= 'A' && *c <= 'Z') || (*c >= 'a' && *c <= 'z');
        if (!alnum && !(c != v && (*c == '_' || *c == '.' || *c == '-'))) return 0;
    }
    return 1;
}

static void ctl_obs(const char *what, int have_seq, uint32_t fseq, const char *reason, int epoch)
{
    if (!g_obs) return;
    char seqb[16], rsb[80], epb[16], runb[80], vmb[64];
    if (have_seq) snprintf(seqb, sizeof seqb, "%u", (unsigned)fseq); else snprintf(seqb, sizeof seqb, "null");
    if (reason) snprintf(rsb, sizeof rsb, "\"%s\"", reason); else snprintf(rsb, sizeof rsb, "null");
    if (epoch >= 0) snprintf(epb, sizeof epb, "%d", epoch); else snprintf(epb, sizeof epb, "null");
    if (g_obs_run_ref[0]) snprintf(runb, sizeof runb, "\"%s\"", g_obs_run_ref); else snprintf(runb, sizeof runb, "null");
    if (g_obs_vm[0]) snprintf(vmb, sizeof vmb, "\"%s\"", g_obs_vm); else snprintf(vmb, sizeof vmb, "null");
    g_obs_seq++;
    fprintf(g_obs,
            "{\"seq\":%llu,\"event_type\":\"CONTROLLER_EVENT\",\"observer\":\"target:rt_controller\","
            "\"controller_session\":\"%s\",\"run_ref\":%s,\"vm_id\":%s,\"t_mono_ms\":%llu,\"clock\":\"CLOCK_MONOTONIC\","
            "\"payload\":{\"what\":\"%s\",\"fault_seq\":%s,\"reason\":%s,\"heartbeat_epoch\":%s}}\n",
            (unsigned long long)g_obs_seq, g_obs_session, runb, vmb, (unsigned long long)prt_now_ms(), what, seqb, rsb, epb);
    if (ferror(g_obs) || fflush(g_obs) != 0) { fclose(g_obs); g_obs = NULL; }   /* fail silent: observer only */
}

/* fault_seq exhaustion policy (no wrap, no stale reuse).
 * fault_seq is a 24-bit per-fault id.  When it is exhausted a NEW fault
 * episode cannot be given a fresh, manager-acceptable id.  The controller's
 * LOCAL protective latch is still taken (independent local protection is
 * never weakened), but the episode is marked UNREPORTED: no PROTECT/CLEAR is
 * ever sent for it, because re-sending the previous episode's seq would be a
 * stale/duplicate value that the manager (correctly) rejects and that would be
 * misleading evidence.  An unreported episode stays locally latched; it is
 * never re-armed by reconciliation, because a manager NORMAL state cannot
 * confirm recovery of a fault the manager was never told about.  Recovery
 * requires a controller restart (new session).  No synchronization between the
 * controller and manager latches is inferred here. */
static int g_fault_unreported = 0;

/* Advance *fault_seq for a new fault episode.  Returns 0 on success; returns
 * -1 (leaving *fault_seq unchanged) when exhausted.  The monotone/no-wrap
 * policy itself lives in prt_fault_seq.h so it can be unit-tested on a host. */
static int fault_seq_advance(uint32_t *fault_seq)
{
    if (prt_fault_seq_next(fault_seq) != 1) {
        fprintf(stderr, "[ctl] ERROR: fault_seq exhausted (0x%06X); not "
                "wrapping. Local latch is taken but this fault is NOT "
                "reported to the manager (no stale seq re-sent); restart "
                "required.\n", (unsigned)PRT_FAULT_SEQ_MAX);
        g_fault_unreported = 1;
        return -1;
    }
    return 0;
}

/* While a fault is locally latched, reconcile with the manager (Phase 1):
 *  - fault condition still present: ensure the manager is latched on OUR
 *    fault_seq (re-send PROTECT if it is NORMAL / not synced / unreachable);
 *  - fault condition cleared: if the manager has returned to NORMAL (a RESET
 *    was completed), re-arm the local latch for the next episode; otherwise
 *    keep the CLEAR observation in sync.
 *
 *  Sequence convergence (2026-12-02 defect fix): the manager's high-water is
 *  persisted with its latch, while the controller's counter is volatile.  A
 *  controller that is already latched when the manager restarts can therefore
 *  hold an id that the restarted manager must reject as stale forever.  When
 *  that is detected the controller rebases to the manager's high-water and
 *  allocates a NEW id (never a reused/wrapped one), so PROTECT/CLEAR can
 *  actually converge.  The local protective latch is never weakened by this;
 *  only the episode id changes. */
static void reconcile_manager(int *fault_latched, int *condition_clear,
                              uint32_t *fault_seq, uint8_t latched_reason,
                              long reconcile_period_ms, uint64_t elapsed_ms,
                              uint64_t *last_reconcile_ms)
{
    static uint32_t converged_seq = 0;
    static int converged_valid = 0;

    if (!*fault_latched || reconcile_period_ms <= 0) return;
    if (elapsed_ms - *last_reconcile_ms < (uint64_t)reconcile_period_ms) return;
    *last_reconcile_ms = elapsed_ms;

    if (g_fault_unreported) {
        /* Exhausted-sequence episode: stay locally latched, send nothing,
         * never re-arm (see fault_seq exhaustion policy above). */
        return;
    }

    uint32_t mstate, mseq, mhigh;
    if (query_manager_state(&mstate, &mseq, &mhigh)) {
        /* Positive convergence proof: the authority is SAFE_STATE_ACTIVE on
         * the SAME episode id the controller holds.  Emitted once per episode
         * so a restart scenario can assert it without relying on a re-send. */
        if (mstate == MGR_ST_SAFE_ACTIVE && mseq == *fault_seq) {
            if (!converged_valid || converged_seq != *fault_seq) {
                converged_seq = *fault_seq;
                converged_valid = 1;
                ctl_obs("manager_sequence_converged", 1, *fault_seq,
                        "safe_active_same_fault_seq", -1);
                printf("[ctl] manager sequence converged (SAFE_STATE_ACTIVE, fault seq=%u)\n",
                       (unsigned)*fault_seq);
            }
            return;
        }

        /* condition cleared: the authority must CONFIRM recovery before the local latch is released.  A manager
         * that reports NORMAL is only a confirmation if it provably KNOWS this fault episode: the manager
         * preserves highest_fault_seq across a RESET (by design), so after a genuine RESET mhigh >= fault_seq.
         * A manager that restarted lost its volatile latch and reports NORMAL with mhigh < fault_seq: that is
         * NOT recovery.  The local latch is kept and the episode is re-asserted (PROTECT then CLEAR, so the
         * manager latches SAFE_STATE_ACTIVE and still waits for an explicit RESET).  No automatic resume. */
        if (mstate == MGR_ST_NORMAL && mhigh >= *fault_seq) {
            ctl_obs("recovery_confirmed_latch_released", 1, *fault_seq, "manager_normal_and_knows_episode", -1);
            printf("[ctl] recovery confirmed (manager NORMAL, knows episode seq=%u); clearing "
                   "local latch — re-armed for next fault episode\n", (unsigned)*fault_seq);
            *fault_latched = 0;
            *condition_clear = 0;
            converged_valid = 0;
            return;
        }

        /* Our id can never be accepted: the restarted manager inherited a
         * strictly newer episode.  Rebase and allocate a fresh id instead of
         * re-sending a stale PROTECT that is rejected on every reconcile. */
        if (mhigh > *fault_seq) {
            uint32_t old_seq = *fault_seq;
            if (prt_fault_seq_adopt_baseline(fault_seq, mhigh) &&
                fault_seq_advance(fault_seq) == 0) {
                ctl_obs("fault_seq_rebased_after_manager_restart", 1, *fault_seq,
                        "manager_high_water", -1);
                printf("[ctl] fault_seq rebased after manager restart: %u -> %u "
                       "(manager high-water %u); local latch KEPT\n",
                       (unsigned)old_seq, (unsigned)*fault_seq, (unsigned)mhigh);
                uint32_t packed = prt_fault_pack(*fault_seq, latched_reason);
                if (packed != PRT_FAULT_PACK_INVALID) {
                    notify(PRT_PULSE_PROTECT, (long)packed, "PROTECT(reconcile: rebased)");
                    if (*condition_clear)
                        notify(PRT_PULSE_CLEAR, (long)packed, "CLEAR(reconcile: rebased)");
                }
            }
            return;
        }

        if (!*condition_clear) {
            /* fault condition present: manager must be latched on our seq */
            if (!(mstate == MGR_ST_SAFE_ACTIVE && mseq == *fault_seq)) {
                uint32_t packed = prt_fault_pack(*fault_seq, latched_reason);
                if (packed != PRT_FAULT_PACK_INVALID)
                    notify(PRT_PULSE_PROTECT, (long)packed, "PROTECT(reconcile)");
            }
        } else if (mstate == MGR_ST_NORMAL) {
            uint32_t packed = prt_fault_pack(*fault_seq, latched_reason);
            ctl_obs("manager_lost_episode_reasserted", 1, *fault_seq, "manager_normal_but_episode_unknown", -1);
            printf("[ctl] manager reports NORMAL but does NOT know fault episode seq=%u (highest=%u): manager "
                   "restart suspected — local latch KEPT, re-asserting episode (no automatic resume)\n",
                   (unsigned)*fault_seq, (unsigned)mhigh);
            if (packed != PRT_FAULT_PACK_INVALID) {
                notify(PRT_PULSE_PROTECT, (long)packed, "PROTECT(reconcile: manager lost episode)");
                notify(PRT_PULSE_CLEAR, (long)packed, "CLEAR(reconcile: manager lost episode)");
            }
        } else {
            uint32_t packed = prt_fault_pack(*fault_seq, latched_reason);
            if (packed != PRT_FAULT_PACK_INVALID)
                notify(PRT_PULSE_CLEAR, (long)packed, "CLEAR(reconcile)");
        }
    } else {
        /* manager unreachable: probe to re-establish the connection and to
         * permit re-latch / re-observe once the manager returns. */
        uint32_t packed = prt_fault_pack(*fault_seq, latched_reason);
        if (packed != PRT_FAULT_PACK_INVALID) {
            if (*condition_clear)
                notify(PRT_PULSE_CLEAR, (long)packed, "CLEAR(reconcile-probe)");
            else
                notify(PRT_PULSE_PROTECT, (long)packed, "PROTECT(reconcile-probe)");
        }
    }
}

/* Latch a protective fault locally and notify the manager (Phase 2.0
 * Task 0 refactor).  Idempotent: never re-latches an already-latched fault. */
/* Reason label for observations.  Kept in one place so a new latch reason can never be reported under an old name
 * (a clock fault reported as "missed_heartbeat" would be a false statement in the evidence stream). */
static const char *prt_fault_reason_name(uint8_t reason)
{
    switch (reason) {
    case PRT_REASON_OOB:   return "sensor_out_of_bounds";
    case PRT_REASON_CLOCK: return "monotonic_clock_unusable";
    default:               return "missed_heartbeat";
    }
}

static void latch_fault(int *fault_latched, int *condition_clear,
                        uint32_t *fault_seq, uint8_t *latched_reason,
                        uint8_t reason, uint64_t elapsed_ms)
{
    if (*fault_latched) return;
    *fault_latched = 1;
    *condition_clear = 0;
    *latched_reason = reason;
    if (fault_seq_advance(fault_seq) != 0) {
        /* Local latch taken above; nothing is sent for this episode. */
        ctl_obs("fault_latched_local_unreported_seq_exhausted", 0, 0, prt_fault_reason_name(reason), -1);
        (void)elapsed_ms;
        return;
    }
    ctl_obs("fault_latched_local", 1, *fault_seq, prt_fault_reason_name(reason), -1);
    uint32_t packed = prt_fault_pack(*fault_seq, reason);
    if (packed == PRT_FAULT_PACK_INVALID) {
        fprintf(stderr, "[ctl] BUG: prt_fault_pack returned invalid — "
                "fault_seq=%u reason=%u\n", *fault_seq, reason);
    } else {
        if (reason == PRT_REASON_OOB)
            notify(PRT_PULSE_PROTECT, (long)packed, "PROTECT(OOB)");
        else if (reason == PRT_REASON_CLOCK)
            notify(PRT_PULSE_PROTECT, (long)packed, "PROTECT(clock)");
        else
            notify(PRT_PULSE_PROTECT, (long)packed, "PROTECT(missed-hb)");
    }
    (void)elapsed_ms;
}

/* When valid heartbeats resume while a fault is latched, send CLEAR once
 * (independence: the controller stays latched until the manager RESETS). */
static void maybe_clear_condition(int fault_latched, int *condition_clear,
                                  uint32_t fault_seq, uint8_t latched_reason)
{
    if (fault_latched && !*condition_clear && g_fault_unreported) {
        /* Unreported (seq-exhausted) episode: record local condition only;
         * never send a CLEAR carrying a stale seq. */
        *condition_clear = 1;
        return;
    }
    if (fault_latched && !*condition_clear) {
        *condition_clear = 1;
        ctl_obs("condition_clear_observed_latch_kept", 1, fault_seq, NULL, -1);   /* CLEAR is observational; latch kept */
        printf("[ctl] Local fault remains latched despite sensor recovery - "
               "sending CLEAR (independence; not returning to normal)\n");
        uint32_t packed = prt_fault_pack(fault_seq, latched_reason);
        if (packed != PRT_FAULT_PACK_INVALID)
            notify(PRT_PULSE_CLEAR, (long)packed, "CLEAR");
    }
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);   /* unbuffered: robust log capture */

    /* Opt-in real-time hardening (PRT_RT=1): mlockall + SCHED_FIFO at the
     * documented default priority for the watchdog (56).  Applies to the
     * MAIN watchdog thread (the receiver thread remains at default). */
    prt_rt_setup("rt_controller", 56);

    const char *ctl_name = PRT_CTL_NAME;
    const char *safe_name = PRT_SAFE_NAME;
    long period_ms = 50;
    long watchdog_miss = PRT_DEFAULT_WATCHDOG_MISS;
    long reconcile_period_ms = DEFAULT_RECONCILE_PERIOD_MS;
    int opt;
    const char *obs_path = getenv("PRT_CTL_OBS_FILE");
    while ((opt = getopt(argc, argv, "n:s:p:m:R:o:h")) != -1) {
        switch (opt) {
        case 'n': ctl_name = optarg; break;
        case 's': safe_name = optarg; break;
        case 'p': period_ms = atol(optarg); break;
        case 'm': watchdog_miss = atol(optarg); break;
        case 'o': obs_path = optarg; break;
        case 'R': reconcile_period_ms = atol(optarg); break;
        default: usage(argv[0]); return EXIT_FAILURE;
        }
    }
    if (period_ms <= 0 || watchdog_miss <= 0) {
        fprintf(stderr, "period and watchdog_miss must be > 0\n");
        return EXIT_FAILURE;
    }
    if (reconcile_period_ms <= 0) {
        fprintf(stderr, "reconcile period must be > 0\n");
        return EXIT_FAILURE;
    }

    /* Structured observation stream (observer only; see ctl_obs).  Opened before the first protective decision so the
     * start of this controller SESSION is itself recorded: a restart appears as a new controller_session. */
    snprintf(g_obs_session, sizeof g_obs_session, "ctl-%ld-%llu", (long)getpid(), (unsigned long long)prt_now_ms());
    {
        const char *rr = getenv("PRT_SESSION_ID");
        const char *vm = getenv("PGRT_VM_ID");
        if (ctl_id_ok(rr) && strlen(rr) < sizeof g_obs_run_ref) snprintf(g_obs_run_ref, sizeof g_obs_run_ref, "%s", rr);
        if (ctl_id_ok(vm) && strlen(vm) < sizeof g_obs_vm) snprintf(g_obs_vm, sizeof g_obs_vm, "%s", vm);
        if (obs_path && obs_path[0]) {
            g_obs = fopen(obs_path, "a");
            if (!g_obs) fprintf(stderr, "[ctl] WARNING: cannot open observation file '%s' (%s) — no structured controller "
                                "evidence will be recorded (the protective path is unaffected)\n", obs_path, strerror(errno));
        }
        ctl_obs("controller_started", 0, 0, "local_latch_state_is_volatile_and_starts_clear", -1);
    }

    name_attach_t *attach = name_attach(NULL, ctl_name, 0);
    if (!attach) { perror("name_attach"); return EXIT_FAILURE; }
    printf("[ctl] attached '%s' chid=%d; period=%ldms watchdog_miss=%ld\n",
           ctl_name, attach->chid, period_ms, watchdog_miss);

    hb_init();
    mgr_init(safe_name);
    memset(&g_sess, 0, sizeof g_sess);

    pthread_t th;
    if (pthread_create(&th, NULL, receiver_thread, &attach->chid) != 0) {
        perror("pthread_create"); return EXIT_FAILURE;
    }

    /* Volatile local fault counter.  It is based on the manager's persisted
     * high-water as soon as the manager answers, so a controller started after
     * an inherited latch cannot emit an id that the manager must reject. */
    uint32_t fault_seq = 0;      /* per-fault-instance id (for PROTECT/CLEAR) */

    { /* eager (non-fatal) connect; retried by notify()/query on demand */
        uint32_t ms, as_, hs_;
        if (!query_manager_state(&ms, &as_, &hs_))
            printf("[ctl] WARN: safe_state_manager '%s' not present yet (%s); "
                   "will retry on each notify\n", safe_name, strerror(errno));
        else if (prt_fault_seq_adopt_baseline(&fault_seq, hs_)) {
            ctl_obs("fault_seq_baseline_adopted", 1, hs_, "manager_high_water", -1);
            printf("[ctl] adopted manager fault high-water %u as local fault_seq baseline "
                   "(no local latch in this session yet)\n", (unsigned)hs_);
        }
    }

    uint64_t last_valid_ms = 0;     /* monotonic ms (loop-relative) of the last accepted valid heartbeat / arming instant */
    int fault_latched = 0;
    int condition_clear = 0;
    int first_hb_seen = 0;
    uint8_t latched_reason = 0;  /* reason of the currently latched fault    */
    uint64_t start_ms = prt_now_ms();
    uint64_t last_reconcile_ms = 0;
    uint64_t ctl_last_hb_log = 0;   /* rate limit for the per-heartbeat "hb ok" line */

    struct timespec target;
    if (clock_gettime(CLOCK_MONOTONIC, &target) == -1) {
        perror("clock_gettime"); return EXIT_FAILURE;
    }

    for (;;) {
        /* OWNER DECISION 2026-12-01 (clock failure policy): no protective decision may be computed from an invalid time.
         * `elapsed_ms` is derived from CLOCK_MONOTONIC; if the read fails we must not treat it as 0 (0 would look like
         * "no silence", silently DISARMING the watchdog and every deadline below).  Instead a clock fault latches the same
         * protective path as a missed heartbeat, and the latch is released only by the existing explicit RESET - never
         * automatically when the clock comes back. */
        uint64_t now_raw = 0;
        static int clock_fault_latched = 0;
        if (prt_clock_guard(&now_raw, &clock_fault_latched) != 0) {
            if (!fault_latched) {
                printf("[ctl] FAULT DETECTED: monotonic clock unusable (%lu failed read(s)); "
                       "refusing to derive a watchdog deadline from an invalid time\n", prt_clock_fail_count);
                latch_fault(&fault_latched, &condition_clear, &fault_seq, &latched_reason, PRT_REASON_CLOCK, 0);
            }
            /* Fail closed: do not advance any timer, do not accept DB timestamps, do not clear anything.  Sleep one period
             * on the absolute kernel schedule (no clock reading required) and re-test.  The local latch above survives a
             * recovered clock. */
            target.tv_sec += period_ms / 1000;
            target.tv_nsec += (long)(period_ms % 1000) * 1000000L;
            if (target.tv_nsec >= 1000000000L) { target.tv_sec += 1; target.tv_nsec -= 1000000000L; }
            clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
            continue;
        }
        uint64_t elapsed_ms = now_raw - start_ms;
        int got_valid_this_tick = 0;

        /* Read a consistent ATOMIC snapshot of the receiver's state under the
         * mutex (a single copy -> the watchdog can never see a half-updated
         * struct).  Then consume the pending sample, if any. */
        uint16_t sseq = 0; uint8_t sval = 0, sstatus = 0, s_epoch = 0;
        int have = 0;
        uint64_t last_live = 0;
        pthread_mutex_lock(&g_hb.lock);
        {
            hb_state_t snap = g_hb;   /* one consistent snapshot */
            have = snap.sample_pending;
            sseq = snap.seq; sval = snap.val; sstatus = snap.status;
            s_epoch = snap.epoch;
            last_live = snap.last_live_ms;
            g_hb.sample_pending = 0;
        }
        pthread_mutex_unlock(&g_hb.lock);

        /* --- receiver-thread liveness ------------------------------------ */
        /* Detects whether the receiver thread has died/crashed: it refreshes
         * last_live_ms at least every RECEIVER_LIVE_PERIOD_MS; if it goes
         * silent beyond RECEIVER_DEAD_MS it is presumed dead. */
        {
            static int rec_dead_reported = 0;
            uint64_t now_ms = prt_now_ms();
            int dead = (last_live != 0) &&
                       (now_ms - last_live) > RECEIVER_DEAD_MS;
            if (dead && !rec_dead_reported) {
                printf("[ctl] WARN: receiver thread appears DEAD "
                       "(no live update for %llu ms)\n",
                       (unsigned long long)(now_ms - last_live));
                rec_dead_reported = 1;
            } else if (!dead) {
                rec_dead_reported = 0;
            }
        }

        if (have) {
            int oob = (sval > PRT_SENSOR_VALUE_MAX) ||
                      !(sstatus & PRT_STATUS_VALID);
            /* Session decision runs FIRST: only samples that belong to the
             * current producer session (or a freshly-restarted, NEWER-epoch
             * session) may count as liveness or be checked for OOB.  A stale
             * packet from an OLD session (older epoch) is rejected, so it can
             * neither feed the watchdog nor trigger OOB. */
            int sess = prt_hb_session_decide(&g_sess, s_epoch, sseq);
            if (sess == PRT_SESS_NOT_ANCHORED) {
                /* First-ever sample (controller boot): establish the session.
                 * This self-heals a controller restart and handles delayed
                 * sensor availability (watchdog stays disarmed until here). */
                prt_hb_session_reanchor(&g_sess, s_epoch, sseq);
                first_hb_seen = 1;
                last_valid_ms = elapsed_ms;      /* arming instant */
                ctl_obs("heartbeat_session_anchored", 0, 0, NULL, (int)s_epoch);
                if (oob) {
                    printf("[ctl] FAULT DETECTED: out-of-bounds value=%u "
                           "seq=%u epoch=%u at %llu ms\n", sval, sseq,
                           s_epoch, (unsigned long long)elapsed_ms);
                    latch_fault(&fault_latched, &condition_clear, &fault_seq,
                                &latched_reason, PRT_REASON_OOB, elapsed_ms);
                } else {
                    got_valid_this_tick = 1;
                    printf("[ctl] hb ok (anchor) seq=%u val=%u epoch=%u at "
                           "%llu ms\n", sseq, sval, s_epoch,
                           (unsigned long long)elapsed_ms);
                    maybe_clear_condition(fault_latched, &condition_clear,
                                          fault_seq, latched_reason);
                }
            } else if (sess == PRT_SESS_ACCEPT_NEW) {
                /* Producer RESTART: a newer-epoch session.  Re-anchor, reset
                 * the watchdog miss count, and treat the sample as fresh.  This
                 * is the legitimate restart path (no permanent lockout). */
                prt_hb_session_reanchor(&g_sess, s_epoch, sseq);
                first_hb_seen = 1;
                last_valid_ms = elapsed_ms;      /* new session: silence is measured from here */
                ctl_obs("heartbeat_session_changed", 0, 0, "producer_restart_newer_epoch", (int)s_epoch);
                printf("[ctl] new sensor session epoch=%u seq=%u at %llu ms "
                       "(producer restart)\n", s_epoch, sseq,
                       (unsigned long long)elapsed_ms);
                if (oob) {
                    printf("[ctl] FAULT DETECTED: out-of-bounds value=%u "
                           "seq=%u epoch=%u at %llu ms\n", sval, sseq,
                           s_epoch, (unsigned long long)elapsed_ms);
                    latch_fault(&fault_latched, &condition_clear, &fault_seq,
                                &latched_reason, PRT_REASON_OOB, elapsed_ms);
                } else {
                    got_valid_this_tick = 1;
                    maybe_clear_condition(fault_latched, &condition_clear,
                                          fault_seq, latched_reason);
                }
            } else if (sess == PRT_SESS_ACCEPT) {
                /* Current session: exact match or forward gap.  A forward jump
                 * (single-slot coalescing) does NOT weaken the watchdog. */
                uint16_t prev = g_sess.expected_seq;
                g_sess.expected_seq = sseq + 1;
                if (oob) {
                    printf("[ctl] FAULT DETECTED: out-of-bounds value=%u "
                           "seq=%u epoch=%u at %llu ms\n", sval, sseq,
                           s_epoch, (unsigned long long)elapsed_ms);
                    latch_fault(&fault_latched, &condition_clear, &fault_seq,
                                &latched_reason, PRT_REASON_OOB, elapsed_ms);
                } else {
                    got_valid_this_tick = 1;
                    /* Rate-limited logging: an unbuffered write per accepted
                     * heartbeat is a blocking syscall on the 50 ms watchdog
                     * loop and was stretching the loop on the live target.
                     * Fault/anchor/session-change lines stay unthrottled. */
                    if (elapsed_ms - ctl_last_hb_log >= CTL_HB_LOG_PERIOD_MS) {
                        ctl_last_hb_log = elapsed_ms;
                        if (sseq > prev) {
                            printf("[ctl] hb ok (forward-gap resync) seq=%u (was "
                                   "expected %u) at %llu ms\n",
                                   sseq, prev, (unsigned long long)elapsed_ms);
                        } else {
                            printf("[ctl] hb ok seq=%u val=%u at %llu ms\n",
                                   sseq, sval, (unsigned long long)elapsed_ms);
                        }
                    }
                    maybe_clear_condition(fault_latched, &condition_clear,
                                          fault_seq, latched_reason);
                }
            } else if (sess == PRT_SESS_REJECT_DUP) {
                printf("[ctl] reject heartbeat seq=%u (expected %u) — "
                       "duplicate/stale (backward)\n", sseq, g_sess.expected_seq);
            } else { /* PRT_SESS_REJECT_STALE */
                printf("[ctl] reject heartbeat epoch=%u seq=%u — stale packet "
                       "from OLD session (current epoch=%u)\n",
                       s_epoch, sseq, g_sess.current_epoch);
            }
        }

        /* --- watchdog accounting ------------------------------------------ */
        /* Arms only after the first heartbeat; a delayed scheduling interval
         * never triggers a fault — only real SILENCE of at least
         * `watchdog_miss` periods (monotonic time) does. */
        if (got_valid_this_tick) last_valid_ms = elapsed_ms;
        /* The watchdog measures real SILENCE (monotonic time since the last accepted valid heartbeat), not the number of loop ticks:
         * after a controller stall the absolute schedule replays the missed ticks back-to-back, which a tick counter would count as
         * missed heartbeats (see prt_watchdog.h).  Detection bound unchanged: watchdog_miss * period_ms. */
        if (!got_valid_this_tick && !fault_latched && first_hb_seen) {
            if (prt_wd_expired(elapsed_ms, last_valid_ms, period_ms, watchdog_miss)) {
                printf("[ctl] FAULT DETECTED: missed %ld consecutive heartbeats "
                       "(watchdog) at %llu ms; heartbeat stream silent for %llu ms (last valid at %llu ms)\n", watchdog_miss,
                       (unsigned long long)elapsed_ms,
                       (unsigned long long)(elapsed_ms - last_valid_ms), (unsigned long long)last_valid_ms);
                fault_latched = 1;
                condition_clear = 0;
                latched_reason = PRT_REASON_MISSED_HB;
                if (fault_seq_advance(&fault_seq) != 0) {
                    /* local latch taken; no stale-seq PROTECT is sent */
                    ctl_obs("fault_latched_local_unreported_seq_exhausted", 0, 0, "missed_heartbeat", -1);
                } else {
                    ctl_obs("fault_latched_local", 1, fault_seq, "missed_heartbeat", -1);
                    uint32_t packed = prt_fault_pack(fault_seq, latched_reason);
                    if (packed == PRT_FAULT_PACK_INVALID) {
                        fprintf(stderr, "[ctl] BUG: prt_fault_pack returned "
                                "invalid — fault_seq=%u reason=%u\n",
                                fault_seq, latched_reason);
                        /* Latch remains; do not send a bogus pulse. */
                    } else {
                        notify(PRT_PULSE_PROTECT, (long)packed,
                               "PROTECT(missed-hb)");
                    }
                }
            }
        }

        /* --- manager reconciliation (fault-recovery / peer-loss resilience) - */
        /* While locally latched, reconcile with the manager: re-latch a manager
         * that (re)started during an active fault and re-arm for the next
         * episode after the manager confirms recovery (returns to NORMAL). */
        reconcile_manager(&fault_latched, &condition_clear, &fault_seq,
                          latched_reason, reconcile_period_ms, elapsed_ms,
                          &last_reconcile_ms);

        /* --- absolute periodic schedule ----------------------------------- */
        target.tv_nsec += (long)(period_ms * 1000000L);
        while (target.tv_nsec >= 1000000000L) {
            target.tv_nsec -= 1000000000L;
            target.tv_sec++;
        }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
    }

    /* unreachable in practice (runs until killed) */
    return EXIT_SUCCESS;
}

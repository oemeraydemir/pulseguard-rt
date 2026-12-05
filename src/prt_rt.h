/*
 * prt_rt.h — PulseGuard RT · opt-in real-time hardening (header-only)
 * ============================================================================
 * Gives a process the properties a protective path needs on a real-time OS:
 *
 *   1. mlockall(MCL_CURRENT|MCL_FUTURE)  — no page-fault latency spikes
 *   2. SCHED_FIFO at a fixed priority    — the watchdog is never preempted by
 *                                          lower-priority work (logging, UI)
 *   3. (QNX) ThreadCtl(_NTO_TCTL_IO_PRIV) is NOT requested: no I/O privilege
 *      is needed, keeping the protective processes least-privileged.
 *
 * ACTIVATION (default OFF, so the audited baseline behaves exactly as before):
 *     PRT_RT=1                 enable
 *     PRT_RT_PRIO=<1..63>      FIFO priority (default per process, see below)
 *
 * FAIL-SOFT BUT NEVER SILENT: if the OS refuses (not root / no privilege) the
 * process keeps running with default scheduling and prints which feature is NOT
 * active ("** DEGRADED **").  FIFO is only reported active after a read-back.  Nothing here changes
 * the wire protocol or any safety decision.
 *
 * Default priorities (higher = more urgent):
 *     rt_controller 56 · safe_state_manager 54 · virtual_cell 40
 *     sensor_sim 38 · telemetry_bridge 20 (observer path must never starve
 *     the protective path)
 *
 * EVIDENCE LABEL: IMPLEMENTED. Host-compiles; QNX execution still to be
 * recorded by running `PRT_RT=1 tool/rt_bench` on the guest.
 */
#ifndef PRT_RT_H
#define PRT_RT_H

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <sys/mman.h>

#define PRT_RT_FEATURE_FIFO   1   /* SCHED_FIFO active (verified by read-back) */
#define PRT_RT_FEATURE_MLOCK  2   /* mlockall active                           */

/* Per-thread RT report.  A new thread only INHERITS scheduling attributes; this reads the CALLING thread's policy
 * back and prints it, so nothing is ever assumed from the main thread's setup.  Silent (returns 0) unless PRT_RT=1.
 * Returns 1 only if the read-back says SCHED_FIFO.  These lines are log text for the operator, NOT structured
 * evidence: nothing downstream parses them into events. */
static inline int prt_rt_report_thread(const char *who, const char *thread);

/* Read back the CALLING thread's policy: 1 only if it really is SCHED_FIFO. */
static inline int prt_rt_verify_fifo(int *prio_out)
{
    int policy = 0;
    struct sched_param sp;
    memset(&sp, 0, sizeof(sp));
    if (pthread_getschedparam(pthread_self(), &policy, &sp) != 0) return 0;
    if (prio_out) *prio_out = sp.sched_priority;
    return policy == SCHED_FIFO;
}

/* Returns a bitmask of the features that are ACTUALLY active (0 = none).
 * When PRT_RT=1 was requested, the outcome of EVERY feature is printed, so a
 * silent downgrade is impossible.  When PRT_RT is unset, prints nothing and
 * returns 0 (baseline behaviour). */
static inline int prt_rt_report_thread(const char *who, const char *thread)
{
    const char *en = getenv("PRT_RT");
    if (en == NULL || en[0] != '1') return 0;
    /* Read back the CALLING thread's scheduling state.  "Could not read" is reported as UNAVAILABLE and is never
     * folded into "not FIFO"; the configured request (prt_rt_setup) and this observation are separate facts.  No
     * timing, latency or jitter claim is made: a policy/priority read-back is not a timing guarantee. */
    int policy = 0;
    struct sched_param sp;
    memset(&sp, 0, sizeof(sp));
    int rc = pthread_getschedparam(pthread_self(), &policy, &sp);
    if (rc != 0) {
        printf("[rt] %s/%s: scheduling read-back UNAVAILABLE (rc=%d)\n", who, thread, rc);
        fflush(stdout);
        return 0;
    }
    const char *pn = policy == SCHED_FIFO ? "SCHED_FIFO" : policy == SCHED_RR ? "SCHED_RR" : policy == SCHED_OTHER ? "SCHED_OTHER" : "OTHER";
    printf("[rt] %s/%s: observed policy=%s prio=%d (read-back of this thread; not a timing guarantee)\n", who, thread, pn, sp.sched_priority);
    fflush(stdout);
    return policy == SCHED_FIFO;
}

static inline int prt_rt_setup(const char *who, int default_prio)
{
    const char *en = getenv("PRT_RT");
    if (en == NULL || en[0] != '1') {
        return 0;
    }
    int prio = default_prio;
    const char *p = getenv("PRT_RT_PRIO");
    if (p != NULL && atoi(p) > 0) {
        prio = atoi(p);
    }
    int mask = 0;
    char mlock_msg[96] = "OK";
    char fifo_msg[96] = "OK";
    if (mlockall(MCL_CURRENT | MCL_FUTURE) == 0) {
        mask |= PRT_RT_FEATURE_MLOCK;
    } else {
        snprintf(mlock_msg, sizeof(mlock_msg), "NOT ACTIVE (%s)", strerror(errno));
    }
    struct sched_param sp;
    memset(&sp, 0, sizeof(sp));
    sp.sched_priority = prio;
    int rc = pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp);
    int got = 0;
    if (rc != 0) {
        snprintf(fifo_msg, sizeof(fifo_msg), "NOT ACTIVE (%s)", strerror(rc));
    } else if (prt_rt_verify_fifo(&got) && got == prio) {
        mask |= PRT_RT_FEATURE_FIFO;
    } else {
        snprintf(fifo_msg, sizeof(fifo_msg), "NOT ACTIVE (read-back mismatch: prio %d)", got);
    }
    printf("[%s] RT requested: SCHED_FIFO(prio %d)=%s | mlockall=%s | active-mask=%d%s\n",
           who, prio, fifo_msg, mlock_msg, mask,
           (mask == (PRT_RT_FEATURE_FIFO | PRT_RT_FEATURE_MLOCK)) ? "" : "  ** DEGRADED **");
    return mask;
}

/* Mutex with PRIORITY INHERITANCE: a low-priority holder is boosted while a
 * higher-priority thread waits, which bounds priority inversion.  Falls back
 * to a default mutex (and says so) if the OS rejects the protocol. */
static inline int prt_mutex_init_pi(pthread_mutex_t *m)
{
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    int rc = pthread_mutexattr_setprotocol(&a, PTHREAD_PRIO_INHERIT);
    if (rc != 0) {
        printf("[rt] WARNING: PTHREAD_PRIO_INHERIT unavailable (%s) — default mutex\n", strerror(rc));
        pthread_mutexattr_destroy(&a);
        return pthread_mutex_init(m, NULL);
    }
    rc = pthread_mutex_init(m, &a);
    pthread_mutexattr_destroy(&a);
    return rc;
}

/* ==========================================================================================================================
 * STRUCTURED SCHEDULING STATUS (component 4).  The older prt_rt_setup() only prints text; it cannot tell a REQUEST THAT WAS NEVER
 * MADE (PRT_RT unset -> "SCHED_FIFO=no") from a request the OS REFUSED.  prt_rt_setup_ex() keeps the identical behaviour and
 * additionally fills a status record, so evidence can say which of the two happened.  "ACTIVE" is only ever set after a read-back
 * of the CALLING thread.  A scheduling status is NOT a timing guarantee.
 * ======================================================================================================================== */
typedef enum {
    PRT_RT_FIFO_NOT_REQUESTED = 0,      /* PRT_RT unset: nothing was attempted; this is NOT a failure and NOT RT evidence */
    PRT_RT_FIFO_ACTIVE,                 /* setschedparam ok AND read-back = SCHED_FIFO at the requested priority          */
    PRT_RT_FIFO_REFUSED_EPERM,          /* OS refused: no privilege (QNX: not root / no PROCMGR_AID_SCHEDULE ability)     */
    PRT_RT_FIFO_REFUSED_OTHER,          /* OS refused for another reason (set_errno holds it)                             */
    PRT_RT_FIFO_READBACK_UNAVAILABLE,   /* the call succeeded but the policy could not be read back: unverified           */
    PRT_RT_FIFO_READBACK_MISMATCH       /* the call succeeded but read-back differs: not active                           */
} prt_rt_fifo_state_t;

typedef struct {
    int requested;                      /* PRT_RT=1 was set                                                               */
    int prio_requested;
    prt_rt_fifo_state_t fifo_state;
    int set_errno;                      /* errno-style value returned by pthread_setschedparam (0 = none)                  */
    int policy_observed;                /* SCHED_* read back, or -1 if unavailable                                         */
    int prio_observed;                  /* read back, or -1                                                                */
    int fifo_active;                    /* == (fifo_state == PRT_RT_FIFO_ACTIVE)                                           */
    int mlock_requested;
    int mlock_active;
    int mlock_errno;
} prt_rt_status_t;

/* PURE classification (no OS calls), so every outcome can be unit-tested on a host.
 *   set_rc: return value of pthread_setschedparam;  readback_ok: pthread_getschedparam succeeded;
 *   policy/prio: the read-back values;  prio_req: requested priority. */
static inline prt_rt_fifo_state_t prt_rt_classify_fifo(int requested, int set_rc, int readback_ok, int policy, int prio, int prio_req)
{
    if (!requested) return PRT_RT_FIFO_NOT_REQUESTED;
    if (set_rc == EPERM || set_rc == EACCES) return PRT_RT_FIFO_REFUSED_EPERM;
    if (set_rc != 0) return PRT_RT_FIFO_REFUSED_OTHER;
    if (!readback_ok) return PRT_RT_FIFO_READBACK_UNAVAILABLE;
    if (policy == SCHED_FIFO && prio == prio_req) return PRT_RT_FIFO_ACTIVE;
    return PRT_RT_FIFO_READBACK_MISMATCH;
}

static inline const char *prt_rt_fifo_state_name(prt_rt_fifo_state_t st)
{
    switch (st) {
    case PRT_RT_FIFO_NOT_REQUESTED:       return "NOT_REQUESTED";
    case PRT_RT_FIFO_ACTIVE:              return "ACTIVE";
    case PRT_RT_FIFO_REFUSED_EPERM:       return "REFUSED_EPERM";
    case PRT_RT_FIFO_REFUSED_OTHER:       return "REFUSED_OTHER";
    case PRT_RT_FIFO_READBACK_UNAVAILABLE:return "READBACK_UNAVAILABLE";
    case PRT_RT_FIFO_READBACK_MISMATCH:   return "READBACK_MISMATCH";
    }
    return "UNKNOWN";
}

static inline const char *prt_rt_policy_name(int policy)
{
    return policy == SCHED_FIFO ? "SCHED_FIFO" : policy == SCHED_RR ? "SCHED_RR" : policy == SCHED_OTHER ? "SCHED_OTHER" : policy < 0 ? "UNAVAILABLE" : "OTHER";
}

/* Same effect as prt_rt_setup() (same env vars, same printing, same returned mask) plus a filled status record.  Priority is
 * bounded to the POSIX range reported by the OS; an out-of-range request is REFUSED_OTHER (EINVAL), never silently clamped. */
static inline int prt_rt_setup_ex(const char *who, int default_prio, prt_rt_status_t *st)
{
    prt_rt_status_t z;
    memset(&z, 0, sizeof z);
    z.policy_observed = -1; z.prio_observed = -1;
    const char *en = getenv("PRT_RT");
    z.requested = (en != NULL && en[0] == '1');
    z.prio_requested = default_prio;
    if (z.requested) {
        const char *p = getenv("PRT_RT_PRIO");
        if (p != NULL && atoi(p) > 0) z.prio_requested = atoi(p);
    }
    if (!z.requested) { z.fifo_state = PRT_RT_FIFO_NOT_REQUESTED; if (st) *st = z; return 0; }

    int mask = 0;
    z.mlock_requested = 1;
    if (mlockall(MCL_CURRENT | MCL_FUTURE) == 0) { mask |= PRT_RT_FEATURE_MLOCK; z.mlock_active = 1; }
    else z.mlock_errno = errno;

    int set_rc;
    int lo = sched_get_priority_min(SCHED_FIFO), hi = sched_get_priority_max(SCHED_FIFO);
    if (lo < 0 || hi < 0 || z.prio_requested < lo || z.prio_requested > hi) {
        set_rc = EINVAL;                                      /* out of range: refused, not clamped */
    } else {
        struct sched_param sp;
        memset(&sp, 0, sizeof sp);
        sp.sched_priority = z.prio_requested;
        set_rc = pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp);
    }
    z.set_errno = set_rc;
    int policy = -1, prio = -1, rb_ok = 0;
    if (set_rc == 0) {
        struct sched_param sp2;
        memset(&sp2, 0, sizeof sp2);
        if (pthread_getschedparam(pthread_self(), &policy, &sp2) == 0) { rb_ok = 1; prio = sp2.sched_priority; }
        else { policy = -1; }
    }
    z.policy_observed = policy; z.prio_observed = prio;
    z.fifo_state = prt_rt_classify_fifo(1, set_rc, rb_ok, policy, prio, z.prio_requested);
    z.fifo_active = (z.fifo_state == PRT_RT_FIFO_ACTIVE);
    if (z.fifo_active) mask |= PRT_RT_FEATURE_FIFO;
    printf("[%s] RT requested: SCHED_FIFO(prio %d)=%s%s%s | mlockall=%s | active-mask=%d%s\n", who, z.prio_requested,
           prt_rt_fifo_state_name(z.fifo_state), set_rc ? " errno=" : "", set_rc ? strerror(set_rc) : "",
           z.mlock_active ? "OK" : "NOT ACTIVE", mask,
           (mask == (PRT_RT_FEATURE_FIFO | PRT_RT_FEATURE_MLOCK)) ? "" : "  ** DEGRADED **");
    if (st) *st = z;
    return mask;
}

#endif /* PRT_RT_H */

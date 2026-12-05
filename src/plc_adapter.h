/*
 * plc_adapter.h — PulseGuard RT · PLC adapter boundary (header-only, freestanding C99).
 * ============================================================================
 * PURPOSE
 *   One narrow software boundary between "the cell side" (virtual_cell today, a real PLC transport in the
 *   future) and a PLC.  Hardware/transport specifics live BEHIND this interface.  safe_state_manager never
 *   includes this header and never contains hardware-specific code: safety arbitration stays outside the PLC.
 *
 * WHAT THIS IS NOT
 *   - Not a protective authority: the adapter can neither latch nor clear a protective fault, and it has no
 *     request kind that does.  PLCA_REQ_SET_STOP_INPUT only presents the manager's decision to the PLC as a
 *     scan input.
 *   - Not a physical PLC: the only implemented adapter is the SIMULATED backend glue.  The PHYSICAL adapter is
 *     an explicit stub whose connect() fails with PLCA_ERR_NOT_IMPLEMENTED; no physical connectivity is claimed.
 *   - Not a transport: no sockets, no fieldbus, no QNX calls.  A real transport implements plca_ops_t.
 *
 * GUARANTEES (enforced in plca_core, independent of the backend)
 *   - Provenance is explicit on every status/response: PLCA_PROV_SIMULATED vs PLCA_PROV_PHYSICAL.
 *   - Command correlation: one outstanding request; every request gets a fresh corr_id; a response is accepted
 *     ONLY if corr_id AND kind match the outstanding request.  Missing / stale / duplicate / mismatched /
 *     malformed responses are never success (PLCA_RESP_MISMATCH / MALFORMED are failures and counted).
 *   - Timeout: an outstanding request that is not answered by its deadline completes as PLCA_RESP_TIMEOUT.
 *   - Disconnect: a request in flight when the link drops completes as PLCA_RESP_DISCONNECTED and is NEVER
 *     re-sent automatically (no replay of possibly-executed commands).
 *   - Recovery: link FAULT -> bounded exponential reconnect backoff -> CONNECTING -> CONNECTED; a reconnect never
 *     implies resume of anything.
 *   - comm supervision: reported as PLCA_COMM_INACTIVE for the simulated backend (the cell protocol carries no
 *     protective-core liveness; core_alive is a simulation stub, see cell_plc.h).  A backend may only report
 *     SUPERVISED_OK / SUPERVISED_LOST if it genuinely supervises its link.  Never derived from `core_alive`.
 *   - Time: callers pass `now_ms` from ONE monotonic clock they own; the adapter never reads a clock.
 */
#ifndef PLC_ADAPTER_H
#define PLC_ADAPTER_H

#include <stdint.h>
#include <string.h>

typedef enum { PLCA_PROV_SIMULATED = 1, PLCA_PROV_PHYSICAL = 2 } plca_prov_t;
typedef enum { PLCA_LINK_DISCONNECTED = 0, PLCA_LINK_CONNECTING, PLCA_LINK_CONNECTED, PLCA_LINK_FAULT } plca_link_t;
typedef enum { PLCA_COMM_UNKNOWN = 0, PLCA_COMM_INACTIVE, PLCA_COMM_SUPERVISED_OK, PLCA_COMM_SUPERVISED_LOST } plca_comm_t;

typedef enum {
    PLCA_REQ_NONE = 0,
    PLCA_REQ_READ_STATUS,        /* observation: read PLC status                                   */
    PLCA_REQ_SET_STOP_INPUT,     /* value 0/1: present the manager's stop decision as a scan input */
    PLCA_REQ_ACCEPT_RESUME       /* PLC-side acceptance of an already-authorised resume command    */
} plca_req_kind_t;

typedef enum {
    PLCA_RESP_NONE = 0,
    PLCA_RESP_OK,
    PLCA_RESP_REJECTED,          /* PLC refused (e.g. resume not acceptable)                        */
    PLCA_RESP_TIMEOUT,
    PLCA_RESP_DISCONNECTED,
    PLCA_RESP_MISMATCH,          /* corr_id/kind did not match the outstanding request              */
    PLCA_RESP_MALFORMED
} plca_resp_status_t;

/* errors (negative) */
#define PLCA_OK                    0
#define PLCA_ERR_NOT_CONNECTED   (-1)
#define PLCA_ERR_BUSY            (-2)   /* a request is already outstanding */
#define PLCA_ERR_BAD_ARG         (-3)
#define PLCA_ERR_NOT_IMPLEMENTED (-4)
#define PLCA_ERR_IO              (-5)
#define PLCA_ERR_RESYNC          (-6)   /* after a link fault a fresh READ_STATUS must complete before RESUME / stop-release is allowed */

typedef struct { uint32_t corr_id; plca_req_kind_t kind; uint32_t value; } plca_request_t;

/* Per-arm (per-zone robot) observation carried through the adapter WITHOUT collapsing it to one scalar.  Additive:
 * a backend that does not provide it leaves four_arm_present == 0 and the consumer reports the arms as NOT_AVAILABLE
 * (never as idle).  Plain integers only: this header stays freestanding (no prt_proto.h dependency). */
#define PLCA_NARMS 4
typedef struct {
    uint8_t  zone_id, arm_id;        /* 0..3 = RED/BLUE/GREEN/YELLOW (arm i serves zone i)          */
    uint8_t  step;                   /* this arm's own phase (backend-defined id)                    */
    uint8_t  hand_present;
    uint8_t  amr_state, amr_cargo_len, lane_len;
    uint32_t hand_package_id;        /* meaningful only if hand_present                               */
    uint32_t step_ms, amr_ms;        /* plant-model clock durations                                   */
    uint32_t delivered, amr_total_loaded, amr_docks;
    /* additive: package ids in the lane / on the AMR (first lane_len / amr_cargo_len valid) */
    uint32_t lane_id[8];
    uint32_t cargo_id[6];
} plca_arm_t;

typedef struct {
    int      valid;              /* 0 until a real status was read */
    uint8_t  plc_state;          /* backend-defined step id (cell_plc_state_t for the simulated backend) */
    uint32_t completed_cycles;
    uint8_t  fault_mask;
    plca_comm_t comm;
    plca_prov_t prov;
    uint64_t observed_ms;        /* caller's monotonic clock at observation */
    /* additive four-arm detail (see plca_arm_t).  0 = the backend did not provide it. */
    int      four_arm_present;
    uint8_t  plant_stopped;      /* backend's own stop latch mirror (observation only) */
    uint8_t  dws_step;           /* belt/DWS station step (not an arm) */
    uint64_t plant_clock_ms;     /* backend/plant model clock (event time of the model) */
    plca_arm_t arm[PLCA_NARMS];
    /* additive: legacy-compatible scalar view of the SAME status read (same backend call, same lock).  0 = not provided. */
    int      legacy_present;
    uint8_t  legacy_step;        /* legacy scalar step (first non-idle robot) - never an arm state */
    uint8_t  legacy_pkg_present;
    uint32_t legacy_pkg_id;
    uint32_t cnt_manual, cnt_reject;
} plca_status_t;

typedef struct {
    uint32_t corr_id;
    plca_req_kind_t kind;
    plca_resp_status_t status;
    plca_prov_t prov;
    plca_status_t st;            /* filled for READ_STATUS when status == OK */
    uint64_t completed_ms;
} plca_response_t;

/* ---- backend operations (implemented by a simulated or a real-transport adapter) ---------------- */
typedef struct plca_ops {
    plca_prov_t prov;
    const char *name;
    int  (*connect)(void *ctx);                                  /* PLCA_OK or error; may be re-tried   */
    void (*disconnect)(void *ctx);
    /* Start executing a request.  Return PLCA_OK if accepted for execution (completion is then fetched via
     * poll), or an error.  A synchronous backend may complete immediately inside poll(). */
    int  (*submit)(void *ctx, const plca_request_t *rq, uint64_t now_ms);
    /* Return 1 and fill *out when a response is available, 0 if none yet, <0 on link failure. */
    int  (*poll)(void *ctx, uint64_t now_ms, plca_response_t *out);
    /* --- fields below are for REAL (physical) adapters; the simulated adapter leaves them zero ---------------- */
    void *(*ctx_create)(void);        /* creates the adapter's own context (transport handle, configuration)       */
    const char *authorization_ref;    /* id of the OWNER authorization record that permits this adapter to run     */
} plca_ops_t;

/* ---- backend registry ---------------------------------------------------------------------------
 * A real PLC transport is added by implementing plca_ops_t in its own translation unit and calling plca_register()
 * at startup.  Selection by MODE: "sim" -> a registered SIMULATED adapter; "physical" -> a registered PHYSICAL adapter
 * that ALSO has a ctx_create and a non-empty authorization_ref.  Nothing is selectable by default except the simulated
 * adapter; the unimplemented physical stub is never registered, so "physical" is unavailable until a real, explicitly
 * authorized adapter exists.  Selection returns NULL (fail closed) otherwise. */
#define PLCA_MAX_BACKENDS 4
static inline const plca_ops_t **plca__slots(void)
{
    static const plca_ops_t *slots[PLCA_MAX_BACKENDS];
    return slots;
}
static inline int plca_ops_valid(const plca_ops_t *o)
{
    return o && o->name && o->connect && o->disconnect && o->submit && o->poll &&
           (o->prov == PLCA_PROV_SIMULATED || o->prov == PLCA_PROV_PHYSICAL);
}
static inline int plca_register(const plca_ops_t *o)
{
    const plca_ops_t **sl = plca__slots();
    int i, free_i = -1;
    if (!plca_ops_valid(o)) return PLCA_ERR_BAD_ARG;
    for (i = 0; i < PLCA_MAX_BACKENDS; i++) {
        if (sl[i] == o) return PLCA_OK;                           /* idempotent */
        if (sl[i] && strcmp(sl[i]->name, o->name) == 0) return PLCA_ERR_BAD_ARG;
        if (!sl[i] && free_i < 0) free_i = i;
    }
    if (free_i < 0) return PLCA_ERR_BUSY;
    sl[free_i] = o;
    return PLCA_OK;
}
static inline const plca_ops_t *plca_select(const char *mode)
{
    const plca_ops_t **sl = plca__slots();
    int i;
    if (!mode) return 0;
    for (i = 0; i < PLCA_MAX_BACKENDS; i++) {
        const plca_ops_t *o = sl[i];
        if (!o) continue;
        if (strcmp(mode, "sim") == 0 && o->prov == PLCA_PROV_SIMULATED && strcmp(o->name, "virtual-plc-modbus") != 0) return o;
        if (strcmp(mode, "vplc") == 0 && o->prov == PLCA_PROV_SIMULATED && strcmp(o->name, "virtual-plc-modbus") == 0) return o;   /* SYNTHETIC virtual PLC over Modbus TCP; still SIMULATED provenance */
        if (strcmp(mode, "physical") == 0 && o->prov == PLCA_PROV_PHYSICAL &&
            o->ctx_create && o->authorization_ref && o->authorization_ref[0]) return o;
    }
    return 0;
}

/* ---- generic core: lifecycle + correlation + timeout ------------------------------------------- */
#define PLCA_REQ_TIMEOUT_MS      200u
#define PLCA_BACKOFF_MIN_MS      500u
#define PLCA_BACKOFF_MAX_MS     8000u

typedef struct {
    const plca_ops_t *ops;
    void *ctx;
    plca_link_t link;
    uint32_t next_corr;
    int      outstanding;
    plca_request_t cur;
    uint64_t cur_deadline_ms;
    uint64_t next_connect_ms;
    uint32_t backoff_ms;
    plca_status_t last_status;           /* last VALID status only */
    plca_response_t done;                /* completion of the last request */
    int      have_done;
    uint32_t n_timeout, n_mismatch, n_malformed, n_disconnect, n_connect_fail;
    /* additive (component 10): status freshness + post-reconnect gate.  Cumulative counters saturate, never wrap. */
    uint32_t link_epoch;                 /* incremented on every link fault; a status from an older epoch is STALE */
    uint32_t status_epoch;               /* link_epoch when last_status was accepted */
    int      needs_resync;               /* 1 after a link fault until a valid READ_STATUS completes on the new link */
    uint32_t n_late, n_resync_refused, n_reconnect;
} plca_core_t;

#define PLCA_STATUS_MAX_AGE_MS 1000u
typedef enum { PLCA_STATUS_NEVER = 0, PLCA_STATUS_STALE, PLCA_STATUS_FRESH } plca_status_state_t;
static inline void plca__sat(uint32_t *c) { if (*c != UINT32_MAX) (*c)++; }

static inline void plca_init(plca_core_t *c, const plca_ops_t *ops, void *ctx)
{
    memset(c, 0, sizeof *c);
    c->ops = plca_ops_valid(ops) ? ops : 0;           /* an invalid backend leaves the core permanently unusable (fail closed) */
    c->ctx = ctx; c->link = PLCA_LINK_DISCONNECTED;
    c->next_corr = 0; c->backoff_ms = PLCA_BACKOFF_MIN_MS;
}

static inline void plca__finish(plca_core_t *c, plca_resp_status_t st, uint64_t now_ms)
{
    memset(&c->done, 0, sizeof c->done);
    c->done.corr_id = c->cur.corr_id; c->done.kind = c->cur.kind; c->done.status = st;
    c->done.prov = c->ops->prov; c->done.completed_ms = now_ms;
    c->have_done = 1; c->outstanding = 0;
}

static inline void plca__link_fault(plca_core_t *c, uint64_t now_ms)
{
    if (c->outstanding) { plca__sat(&c->n_disconnect); plca__finish(c, PLCA_RESP_DISCONNECTED, now_ms); }   /* never re-sent */
    c->link_epoch++; c->needs_resync = 1;             /* PLC-side state is unknown after any link loss */
    if (c->ops->disconnect) c->ops->disconnect(c->ctx);
    c->link = PLCA_LINK_FAULT;
    c->next_connect_ms = now_ms + c->backoff_ms;
    c->backoff_ms = (c->backoff_ms * 2u > PLCA_BACKOFF_MAX_MS) ? PLCA_BACKOFF_MAX_MS : c->backoff_ms * 2u;
}

/* A backend status is trusted only if it cannot make a consumer index outside its arrays or relabel the arms. */
static inline int plca__status_plausible(const plca_status_t *s)
{
    int i;
    if (s->comm > PLCA_COMM_SUPERVISED_LOST) return 0;
    if (s->four_arm_present) {
        for (i = 0; i < PLCA_NARMS; i++) {
            const plca_arm_t *a = &s->arm[i];
            if (a->zone_id != (uint8_t)i || a->arm_id != (uint8_t)i) return 0;
            if (a->lane_len > 8 || a->amr_cargo_len > 6) return 0;
        }
    }
    return 1;
}

/* Drive the lifecycle; call periodically with the caller's monotonic now_ms. */
static inline void plca_service(plca_core_t *c, uint64_t now_ms)
{
    if (!c->ops) return;
    if (c->link == PLCA_LINK_DISCONNECTED || (c->link == PLCA_LINK_FAULT && now_ms >= c->next_connect_ms)) {
        c->link = PLCA_LINK_CONNECTING;
        if (c->ops->connect(c->ctx) == PLCA_OK) { c->link = PLCA_LINK_CONNECTED; c->backoff_ms = PLCA_BACKOFF_MIN_MS; if (c->link_epoch) plca__sat(&c->n_reconnect); }
        else { plca__sat(&c->n_connect_fail); plca__link_fault(c, now_ms); }
        return;
    }
    if (c->link != PLCA_LINK_CONNECTED || !c->outstanding) return;

    plca_response_t r; memset(&r, 0, sizeof r);
    int p = c->ops->poll(c->ctx, now_ms, &r);
    if (p < 0) { plca__link_fault(c, now_ms); return; }
    if (p == 1 && now_ms >= c->cur_deadline_ms) {          /* a response after its deadline is NEVER promoted to success */
        plca__sat(&c->n_late); plca__sat(&c->n_timeout); plca__finish(c, PLCA_RESP_TIMEOUT, now_ms); return;
    }
    if (p == 1) {
        if (r.corr_id != c->cur.corr_id || r.kind != c->cur.kind) {          /* stale/duplicate/mismatched */
            plca__sat(&c->n_mismatch); plca__finish(c, PLCA_RESP_MISMATCH, now_ms); return;
        }
        if (r.status < PLCA_RESP_OK || r.status > PLCA_RESP_REJECTED) {        /* only OK/REJECTED may come from a backend */
            plca__sat(&c->n_malformed); plca__finish(c, PLCA_RESP_MALFORMED, now_ms); return;
        }
        if (r.status == PLCA_RESP_OK && r.kind == PLCA_REQ_READ_STATUS) {
            if (!r.st.valid || !plca__status_plausible(&r.st)) { plca__sat(&c->n_malformed); plca__finish(c, PLCA_RESP_MALFORMED, now_ms); return; }
            r.st.prov = c->ops->prov; r.st.observed_ms = now_ms;               /* provenance/time are the adapter's, not the backend's claim */
            if (c->ops->prov == PLCA_PROV_SIMULATED) r.st.comm = PLCA_COMM_INACTIVE;
            c->last_status = r.st; c->status_epoch = c->link_epoch; c->needs_resync = 0;   /* observed again on this link */
        }
        plca__finish(c, r.status, now_ms);
        if (r.kind == PLCA_REQ_READ_STATUS && r.status == PLCA_RESP_OK) c->done.st = r.st;   /* no backend-claimed status for any other kind */
        return;
    }
    if (now_ms >= c->cur_deadline_ms) { plca__sat(&c->n_timeout); plca__finish(c, PLCA_RESP_TIMEOUT, now_ms); }
}

/* Submit one request.  Returns PLCA_OK (corr_id in *corr_out) or an error; never blocks. */
static inline int plca_submit(plca_core_t *c, plca_req_kind_t kind, uint32_t value, uint64_t now_ms, uint32_t *corr_out)
{
    if (!c->ops) return PLCA_ERR_BAD_ARG;
    if (kind <= PLCA_REQ_NONE || kind > PLCA_REQ_ACCEPT_RESUME) return PLCA_ERR_BAD_ARG;
    if (kind == PLCA_REQ_SET_STOP_INPUT && value > 1u) return PLCA_ERR_BAD_ARG;
    if (c->link != PLCA_LINK_CONNECTED) return PLCA_ERR_NOT_CONNECTED;
    if (c->outstanding) return PLCA_ERR_BUSY;
    /* A reconnect never implies resume: until a valid READ_STATUS completed on the NEW link, only observation and the PROTECTIVE
     * direction (stop input = 1) are allowed.  The adapter has no request that clears a protective fault. */
    if (c->needs_resync && (kind == PLCA_REQ_ACCEPT_RESUME || (kind == PLCA_REQ_SET_STOP_INPUT && value == 0u))) {
        plca__sat(&c->n_resync_refused); return PLCA_ERR_RESYNC;
    }
    c->cur.corr_id = ++c->next_corr; if (c->cur.corr_id == 0) c->cur.corr_id = ++c->next_corr;
    c->cur.kind = kind; c->cur.value = value;
    int rc = c->ops->submit(c->ctx, &c->cur, now_ms);
    if (rc != PLCA_OK) { if (rc == PLCA_ERR_IO) plca__link_fault(c, now_ms); return rc; }
    c->outstanding = 1; c->have_done = 0; c->cur_deadline_ms = now_ms + PLCA_REQ_TIMEOUT_MS;
    if (corr_out) *corr_out = c->cur.corr_id;
    return PLCA_OK;
}

/* Fetch the completion of the last request (returns 1 once, then 0). */
static inline int plca_take_done(plca_core_t *c, plca_response_t *out)
{
    if (!c->have_done) return 0;
    *out = c->done; c->have_done = 0; return 1;
}

/* Status freshness: NEVER (no valid status yet) / STALE (older than max_age_ms, or taken on a previous link) / FRESH.  A status from before
 * a link fault is STALE however recent it is.  `last_status` must only be used as current data when this returns FRESH. */
static inline plca_status_state_t plca_status_state(const plca_core_t *c, uint64_t now_ms, uint32_t max_age_ms)
{
    if (!c->last_status.valid) return PLCA_STATUS_NEVER;
    if (c->link != PLCA_LINK_CONNECTED || c->status_epoch != c->link_epoch) return PLCA_STATUS_STALE;
    if (now_ms < c->last_status.observed_ms || now_ms - c->last_status.observed_ms > max_age_ms) return PLCA_STATUS_STALE;
    return PLCA_STATUS_FRESH;
}
/* The adapter is "available" only when connected AND its status is fresh.  A missing/unreachable PLC is never healthy. */
static inline int plca_available(const plca_core_t *c, uint64_t now_ms)
{
    return c->ops && c->link == PLCA_LINK_CONNECTED && plca_status_state(c, now_ms, PLCA_STATUS_MAX_AGE_MS) == PLCA_STATUS_FRESH;
}

/* ---- protocol-NEUTRAL frame guard -----------------------------------------------------------------
 * A real transport decodes its OWN wire format (not defined here and not invented here) and hands the DECODED envelope facts to this guard
 * before it reports a response to the core.  Any verdict other than PLCA_FRAME_OK must be reported to the core as PLCA_RESP_MALFORMED
 * (counted, never success).  Hardware protocol details, register maps and version numbers are the transport's: they are INPUT here. */
typedef struct { uint32_t version, length; uint64_t seq; int have_seq; } plca_frame_meta_t;
typedef struct { uint32_t supported_versions_mask; uint32_t min_len, max_len; } plca_frame_limits_t;   /* bit n = version n (n < 32) */
typedef enum { PLCA_FRAME_OK = 0, PLCA_FRAME_NO_META, PLCA_FRAME_SHORT, PLCA_FRAME_OVERSIZED, PLCA_FRAME_VERSION,
               PLCA_FRAME_SEQ_DUPLICATE, PLCA_FRAME_SEQ_REORDER, PLCA_FRAME_SEQ_GAP } plca_frame_verdict_t;
typedef struct { plca_frame_limits_t lim; int have_last; uint64_t last_seq; uint32_t n_reject, n_gap; } plca_frame_guard_t;
static inline void plca_frame_guard_init(plca_frame_guard_t *g, const plca_frame_limits_t *l) { memset(g, 0, sizeof *g); if (l) g->lim = *l; }
/* Sequence rule: strictly +1.  A gap is reported (frames were lost) and the guard RESYNCHRONISES to the received seq so later frames can be
 * judged, but the gap frame itself is never accepted.  Call plca_frame_guard_reset() on a new link/session. */
static inline void plca_frame_guard_reset(plca_frame_guard_t *g) { g->have_last = 0; g->last_seq = 0; }
static inline plca_frame_verdict_t plca_frame_check(plca_frame_guard_t *g, const plca_frame_meta_t *m)
{
    plca_frame_verdict_t v = PLCA_FRAME_OK;
    if (!g || !m || !m->have_seq) v = PLCA_FRAME_NO_META;
    else if (g->lim.supported_versions_mask == 0 || m->version >= 32u || !((g->lim.supported_versions_mask >> m->version) & 1u)) v = PLCA_FRAME_VERSION;
    else if (m->length < g->lim.min_len) v = PLCA_FRAME_SHORT;
    else if (m->length > g->lim.max_len) v = PLCA_FRAME_OVERSIZED;
    else if (g->have_last) {
        if (m->seq == g->last_seq) v = PLCA_FRAME_SEQ_DUPLICATE;
        else if (m->seq < g->last_seq) v = PLCA_FRAME_SEQ_REORDER;
        else if (m->seq != g->last_seq + 1u) { v = PLCA_FRAME_SEQ_GAP; plca__sat(&g->n_gap); g->last_seq = m->seq; }
    }
    if (v == PLCA_FRAME_OK) { g->have_last = 1; g->last_seq = m->seq; }
    else if (g) plca__sat(&g->n_reject);
    return v;
}

/* ---- SIMULATED backend glue ---------------------------------------------------------------------
 * The cell side supplies three callbacks over its own model (e.g. virtual_cell's cell_plc_*).  Everything
 * here is simulation; responses are produced synchronously on the next poll. */
typedef struct {
    void *model;
    int  (*read_status)(void *model, plca_status_t *out);     /* 1 = status valid */
    void (*set_stop)(void *model, int stop);
    int  (*accept_resume)(void *model);                        /* 1 = accepted */
} plca_sim_backend_t;

typedef struct { plca_sim_backend_t be; int connected; int have; plca_request_t rq; } plca_sim_t;

static inline int  plca_sim_connect(void *x) { ((plca_sim_t *)x)->connected = 1; return PLCA_OK; }
static inline void plca_sim_disconnect(void *x) { ((plca_sim_t *)x)->connected = 0; ((plca_sim_t *)x)->have = 0; }
static inline int  plca_sim_submit(void *x, const plca_request_t *rq, uint64_t now_ms)
{
    plca_sim_t *s = (plca_sim_t *)x; (void)now_ms;
    if (!s->connected) return PLCA_ERR_IO;
    s->rq = *rq; s->have = 1; return PLCA_OK;
}
static inline int plca_sim_poll(void *x, uint64_t now_ms, plca_response_t *out)
{
    plca_sim_t *s = (plca_sim_t *)x; (void)now_ms;
    if (!s->connected) return PLCA_ERR_IO;
    if (!s->have) return 0;
    s->have = 0;
    memset(out, 0, sizeof *out);
    out->corr_id = s->rq.corr_id; out->kind = s->rq.kind; out->status = PLCA_RESP_OK;
    switch (s->rq.kind) {
    case PLCA_REQ_READ_STATUS:
        out->st.valid = s->be.read_status ? s->be.read_status(s->be.model, &out->st) : 0;
        break;
    case PLCA_REQ_SET_STOP_INPUT:
        if (s->be.set_stop) s->be.set_stop(s->be.model, (int)s->rq.value); else out->status = PLCA_RESP_REJECTED;
        break;
    case PLCA_REQ_ACCEPT_RESUME:
        if (!(s->be.accept_resume && s->be.accept_resume(s->be.model))) out->status = PLCA_RESP_REJECTED;
        break;
    default: out->status = PLCA_RESP_REJECTED; break;
    }
    return 1;
}
static const plca_ops_t PLCA_SIM_OPS = { PLCA_PROV_SIMULATED, "simulated-plc",
    plca_sim_connect, plca_sim_disconnect, plca_sim_submit, plca_sim_poll };

/* ---- PHYSICAL adapter: explicit stub ------------------------------------------------------------
 * A real transport (fieldbus/OPC UA/vendor protocol) must implement plca_ops_t with PLCA_PROV_PHYSICAL.
 * Until an approved hardware scope exists this stub never connects, so nothing can be mistaken for a
 * physical PLC link. */
static inline int  plca_hw_connect(void *x) { (void)x; return PLCA_ERR_NOT_IMPLEMENTED; }
static inline void plca_hw_disconnect(void *x) { (void)x; }
static inline int  plca_hw_submit(void *x, const plca_request_t *r, uint64_t t) { (void)x; (void)r; (void)t; return PLCA_ERR_NOT_IMPLEMENTED; }
static inline int  plca_hw_poll(void *x, uint64_t t, plca_response_t *o) { (void)x; (void)t; (void)o; return PLCA_ERR_NOT_IMPLEMENTED; }
static const plca_ops_t PLCA_HW_STUB_OPS = { PLCA_PROV_PHYSICAL, "physical-plc (NOT IMPLEMENTED)",
    plca_hw_connect, plca_hw_disconnect, plca_hw_submit, plca_hw_poll };

#endif /* PLC_ADAPTER_H */

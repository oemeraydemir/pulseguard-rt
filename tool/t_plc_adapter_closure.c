/* t_plc_adapter_closure.c - software-side closure tests for src/plc_adapter.h (component 10).
 * HOST test with SCRIPTED TEST DOUBLES.  Every backend here is a simulation; none is a physical PLC and no response here is a physical ACK.
 * No hardware protocol, register map or device is assumed.  Hardware-dependent functions stay BLOCKED.
 * build: gcc -O2 -Wall -Wextra -Wno-missing-field-initializers -Isrc -o /tmp/t_plc_adapter_closure tool/t_plc_adapter_closure.c */
#include <stdio.h>
#include <stddef.h>
#include "plc_adapter.h"

static int g_fail, g_n;
#define CK(c, m) do { g_n++; if (!(c)) { g_fail++; printf("FAIL: %s (line %d)\n", m, __LINE__); } } while (0)

/* compile-time ABI pins (an accidental layout/enum change breaks the build, not a runtime check) */
_Static_assert(PLCA_NARMS == 4, "four arms");
_Static_assert(sizeof(((plca_arm_t *)0)->lane_id) / sizeof(uint32_t) == 8 && sizeof(((plca_arm_t *)0)->cargo_id) / sizeof(uint32_t) == 6, "lane/cargo id arrays");
_Static_assert(PLCA_PROV_SIMULATED == 1 && PLCA_PROV_PHYSICAL == 2, "provenance values");
_Static_assert(PLCA_REQ_READ_STATUS == 1 && PLCA_REQ_SET_STOP_INPUT == 2 && PLCA_REQ_ACCEPT_RESUME == 3, "request kinds");
_Static_assert(PLCA_RESP_OK == 1 && PLCA_RESP_REJECTED == 2 && PLCA_RESP_MALFORMED == 6, "response status values");
_Static_assert(PLCA_ERR_NOT_CONNECTED == -1 && PLCA_ERR_BUSY == -2 && PLCA_ERR_BAD_ARG == -3 && PLCA_ERR_NOT_IMPLEMENTED == -4 && PLCA_ERR_IO == -5, "legacy error codes unchanged");
_Static_assert(offsetof(plca_request_t, corr_id) == 0, "request layout");

enum { B_OK, B_WRONG_CORR, B_WRONG_KIND, B_BAD_STATUS, B_LATE, B_LANE_OVERFLOW, B_CLAIM_PHYSICAL, B_IO_ERROR, B_SILENT, B_INVALID_VALID0, B_BAD_ARM_ID };
typedef struct { int connect_rc, mode, submits, connects, delay_polls; plca_request_t rq; int have; uint64_t ready_ms; } dbl_t;

static int d_connect(void *x) { dbl_t *d = x; d->connects++; return d->connect_rc; }
static void d_disc(void *x) { (void)x; }
static int d_submit(void *x, const plca_request_t *r, uint64_t t) { dbl_t *d = x; d->submits++; d->rq = *r; d->have = 1; d->ready_ms = t + (uint64_t)d->delay_polls; return PLCA_OK; }
static int d_poll(void *x, uint64_t t, plca_response_t *o)
{
    dbl_t *d = x;
    if (d->mode == B_IO_ERROR) return PLCA_ERR_IO;
    if (!d->have || d->mode == B_SILENT || t < d->ready_ms) return 0;
    d->have = 0; memset(o, 0, sizeof *o);
    o->corr_id = d->rq.corr_id; o->kind = d->rq.kind; o->status = PLCA_RESP_OK;
    o->st.valid = 1; o->st.completed_cycles = 7; o->st.prov = PLCA_PROV_SIMULATED;
    switch (d->mode) {
    case B_WRONG_CORR: o->corr_id += 5; break;
    case B_WRONG_KIND: o->kind = (d->rq.kind == PLCA_REQ_READ_STATUS) ? PLCA_REQ_SET_STOP_INPUT : PLCA_REQ_READ_STATUS; break;
    case B_BAD_STATUS: o->status = (plca_resp_status_t)99; break;
    case B_LANE_OVERFLOW: o->st.four_arm_present = 1; for (int i = 0; i < PLCA_NARMS; i++) { o->st.arm[i].zone_id = o->st.arm[i].arm_id = (uint8_t)i; } o->st.arm[2].lane_len = 200; break;
    case B_BAD_ARM_ID: o->st.four_arm_present = 1; for (int i = 0; i < PLCA_NARMS; i++) { o->st.arm[i].zone_id = o->st.arm[i].arm_id = (uint8_t)i; } o->st.arm[1].arm_id = 3; break;
    case B_CLAIM_PHYSICAL: o->prov = PLCA_PROV_PHYSICAL; o->st.prov = PLCA_PROV_PHYSICAL; o->st.comm = PLCA_COMM_SUPERVISED_OK; break;
    case B_INVALID_VALID0: o->st.valid = 0; break;
    default: break;
    }
    return 1;
}
static const plca_ops_t DOUBLE_SIM = { PLCA_PROV_SIMULATED, "test-double-sim", d_connect, d_disc, d_submit, d_poll };

static void up(plca_core_t *c, dbl_t *d, uint64_t t) { plca_init(c, &DOUBLE_SIM, d); plca_service(c, t); }
static plca_resp_status_t call(plca_core_t *c, plca_req_kind_t k, uint32_t v, uint64_t t, uint64_t svc_at, int *rc_out)
{
    uint32_t corr; plca_response_t r; int rc = plca_submit(c, k, v, t, &corr);
    if (rc_out) *rc_out = rc;
    if (rc != PLCA_OK) return PLCA_RESP_NONE;
    plca_service(c, svc_at);
    return plca_take_done(c, &r) ? r.status : PLCA_RESP_NONE;
}

int main(void)
{
    printf("t_plc_adapter_closure: SCRIPTED TEST DOUBLES - no physical PLC, no hardware protocol assumed\n");
    dbl_t d; plca_core_t c; int rc; plca_response_t r;

    /* missing device / never connects: never healthy, never available */
    memset(&d, 0, sizeof d); d.connect_rc = PLCA_ERR_IO; plca_init(&c, &DOUBLE_SIM, &d);
    for (uint64_t t = 0; t < 40000; t += 100) plca_service(&c, t);
    CK(c.link != PLCA_LINK_CONNECTED && c.n_connect_fail >= 2 && !plca_available(&c, 40000), "missing device: never CONNECTED, connect failures counted, adapter NOT available");
    CK(plca_status_state(&c, 40000, 1000) == PLCA_STATUS_NEVER, "missing device: status NEVER (no fabricated status)");
    CK(plca_submit(&c, PLCA_REQ_READ_STATUS, 0, 40000, 0) == PLCA_ERR_NOT_CONNECTED, "missing device: submit refused");
    CK(c.backoff_ms <= PLCA_BACKOFF_MAX_MS, "reconnect backoff bounded");
    plca_core_t nul; plca_init(&nul, NULL, NULL); plca_service(&nul, 1);
    CK(nul.ops == NULL && plca_submit(&nul, PLCA_REQ_READ_STATUS, 0, 1, 0) == PLCA_ERR_BAD_ARG && !plca_available(&nul, 1), "invalid/NULL backend: core unusable, fail closed, no crash");
    plca_ops_t bad = DOUBLE_SIM; bad.poll = NULL; plca_init(&nul, &bad, &d);
    CK(nul.ops == NULL, "backend with a missing callback is rejected at init");

    /* healthy round trip + freshness */
    memset(&d, 0, sizeof d); up(&c, &d, 1000);
    CK(call(&c, PLCA_REQ_READ_STATUS, 0, 1000, 1001, &rc) == PLCA_RESP_OK && plca_available(&c, 1002), "healthy: OK + available (FRESH)");
    CK(plca_status_state(&c, 1000 + PLCA_STATUS_MAX_AGE_MS + 5, PLCA_STATUS_MAX_AGE_MS) == PLCA_STATUS_STALE, "status becomes STALE by age");
    CK(!plca_available(&c, 1001 + PLCA_STATUS_MAX_AGE_MS + 1), "stale status => adapter not available");

    /* malformed / mismatched / out-of-protocol responses are never success */
    struct { int mode; plca_resp_status_t want; const char *m; } cases[] = {
        { B_WRONG_CORR, PLCA_RESP_MISMATCH, "foreign corr_id -> MISMATCH" }, { B_WRONG_KIND, PLCA_RESP_MISMATCH, "wrong kind -> MISMATCH" },
        { B_BAD_STATUS, PLCA_RESP_MALFORMED, "out-of-range status -> MALFORMED" }, { B_LANE_OVERFLOW, PLCA_RESP_MALFORMED, "lane_len beyond array -> MALFORMED (no OOB for consumers)" },
        { B_BAD_ARM_ID, PLCA_RESP_MALFORMED, "arm id not matching its index -> MALFORMED" }, { B_INVALID_VALID0, PLCA_RESP_MALFORMED, "READ_STATUS OK with valid=0 -> MALFORMED" } };
    for (unsigned i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        memset(&d, 0, sizeof d); d.mode = cases[i].mode; up(&c, &d, 2000);
        CK(call(&c, PLCA_REQ_READ_STATUS, 0, 2000, 2001, &rc) == cases[i].want, cases[i].m);
        CK(plca_status_state(&c, 2002, 1000) == PLCA_STATUS_NEVER, "rejected response never becomes last_status");
    }
    CK(c.n_mismatch + c.n_malformed >= 1, "counters record the rejections");

    /* timeout + late response */
    memset(&d, 0, sizeof d); d.mode = B_SILENT; up(&c, &d, 3000);
    CK(call(&c, PLCA_REQ_READ_STATUS, 0, 3000, 3000 + PLCA_REQ_TIMEOUT_MS + 1, &rc) == PLCA_RESP_TIMEOUT, "silent backend -> TIMEOUT");
    memset(&d, 0, sizeof d); d.delay_polls = (int)PLCA_REQ_TIMEOUT_MS + 50; up(&c, &d, 4000);
    CK(call(&c, PLCA_REQ_READ_STATUS, 0, 4000, 4000 + PLCA_REQ_TIMEOUT_MS + 60, &rc) == PLCA_RESP_TIMEOUT && c.n_late == 1, "a response AFTER the deadline is a TIMEOUT, never success");
    CK(plca_status_state(&c, 4300, 1000) == PLCA_STATUS_NEVER, "late response did not become status");

    /* provenance: a simulated backend can never produce a PHYSICAL ack */
    memset(&d, 0, sizeof d); d.mode = B_CLAIM_PHYSICAL; up(&c, &d, 5000);
    uint32_t corr; plca_submit(&c, PLCA_REQ_READ_STATUS, 0, 5000, &corr); plca_service(&c, 5001);
    CK(plca_take_done(&c, &r) && r.prov == PLCA_PROV_SIMULATED && r.st.prov == PLCA_PROV_SIMULATED && r.st.comm == PLCA_COMM_INACTIVE, "backend claiming PHYSICAL/SUPERVISED is overwritten: SIMULATED + comm INACTIVE");
    plca_submit(&c, PLCA_REQ_SET_STOP_INPUT, 1, 5002, &corr); plca_service(&c, 5003);
    CK(plca_take_done(&c, &r) && r.prov == PLCA_PROV_SIMULATED && r.st.valid == 0, "non-status response carries NO backend status");

    /* registry: physical stays unselectable */
    CK(plca_select("physical") == NULL, "no physical backend selectable by default");
    (void)plca_register(&PLCA_SIM_OPS);
    CK(plca_select("sim") == &PLCA_SIM_OPS && plca_select("physical") == NULL && plca_select(NULL) == NULL && plca_select("bogus") == NULL, "sim selectable; physical/NULL/unknown fail closed");
    (void)plca_register(&PLCA_HW_STUB_OPS);
    CK(plca_select("physical") == NULL, "registered PHYSICAL stub without ctx_create/authorization_ref is still NOT selectable");
    { plca_core_t h; plca_init(&h, &PLCA_HW_STUB_OPS, NULL); for (uint64_t t = 0; t < 20000; t += 250) plca_service(&h, t);
      CK(h.link != PLCA_LINK_CONNECTED && !plca_available(&h, 20000) && h.n_connect_fail > 0, "physical stub never connects, never available (BLOCKED: no hardware scope)"); }

    /* link loss: in-flight disconnect, no replay, reconnect != resume */
    memset(&d, 0, sizeof d); d.mode = B_SILENT; up(&c, &d, 6000);
    plca_submit(&c, PLCA_REQ_ACCEPT_RESUME, 0, 6000, &corr); int sub_before = d.submits;
    d.mode = B_IO_ERROR; plca_service(&c, 6010);
    CK(plca_take_done(&c, &r) && r.status == PLCA_RESP_DISCONNECTED && c.link == PLCA_LINK_FAULT, "link loss: in-flight request completes DISCONNECTED");
    d.mode = B_OK; for (uint64_t t = 6011; t < 20000; t += 50) plca_service(&c, t);
    CK(c.link == PLCA_LINK_CONNECTED && d.submits == sub_before, "reconnect happened and the interrupted command was NOT re-sent");
    CK(c.needs_resync == 1 && c.n_reconnect >= 1, "after reconnect: resync required");
    CK(plca_available(&c, 20000) == 0, "after reconnect: not available until a fresh status is read");
    CK(plca_submit(&c, PLCA_REQ_ACCEPT_RESUME, 0, 20000, 0) == PLCA_ERR_RESYNC, "RESUME refused after reconnect until a status was observed");
    CK(plca_submit(&c, PLCA_REQ_SET_STOP_INPUT, 0, 20000, 0) == PLCA_ERR_RESYNC, "stop-input RELEASE refused after reconnect");
    CK(call(&c, PLCA_REQ_SET_STOP_INPUT, 1, 20000, 20001, &rc) == PLCA_RESP_OK, "stop-input ASSERT (protective direction) still allowed during resync: SAFE_STOP propagates");
    CK(call(&c, PLCA_REQ_READ_STATUS, 0, 20010, 20011, &rc) == PLCA_RESP_OK && c.needs_resync == 0, "fresh READ_STATUS clears the resync gate");
    CK(d.submits == sub_before + 2, "nothing was sent automatically: only the two explicit requests");
    CK(plca_status_state(&c, 20012, 1000) == PLCA_STATUS_FRESH, "status after resync FRESH");
    c.link_epoch++;      /* model another link loss without touching the backend */
    CK(plca_status_state(&c, 20013, 1000) == PLCA_STATUS_STALE, "a status taken on a previous link is STALE regardless of age");

    /* duplicates / ordering: one outstanding request, corr ids unique and non-zero, wrap safe */
    memset(&d, 0, sizeof d); d.mode = B_SILENT; up(&c, &d, 7000);
    uint32_t c1 = 0, c2 = 0;
    CK(plca_submit(&c, PLCA_REQ_SET_STOP_INPUT, 1, 7000, &c1) == PLCA_OK && plca_submit(&c, PLCA_REQ_SET_STOP_INPUT, 1, 7000, &c2) == PLCA_ERR_BUSY, "duplicate command while one is outstanding refused (BUSY)");
    memset(&d, 0, sizeof d); up(&c, &d, 7100); c.next_corr = 0xFFFFFFFFu;
    CK(plca_submit(&c, PLCA_REQ_READ_STATUS, 0, 7100, &c1) == PLCA_OK && c1 != 0, "corr_id wrap never yields 0");
    memset(&d, 0, sizeof d); up(&c, &d, 7200);
    CK(plca_submit(&c, PLCA_REQ_SET_STOP_INPUT, 2, 7200, NULL) == PLCA_ERR_BAD_ARG && plca_submit(&c, (plca_req_kind_t)0, 0, 7200, NULL) == PLCA_ERR_BAD_ARG && plca_submit(&c, (plca_req_kind_t)9, 0, 7200, NULL) == PLCA_ERR_BAD_ARG, "bad value / bad kind rejected");
    CK(d.submits == 0, "rejected requests never reach the backend");

    /* counters saturate */
    c.n_timeout = UINT32_MAX; plca__sat(&c.n_timeout); CK(c.n_timeout == UINT32_MAX, "counters saturate (no wrap to 0)");

    /* frame guard (protocol-neutral) */
    { plca_frame_guard_t g; plca_frame_limits_t lim = { (1u << 1) | (1u << 2), 8, 64 }; plca_frame_guard_init(&g, &lim);
      plca_frame_meta_t m = { 1, 16, 10, 1 };
      CK(plca_frame_check(&g, &m) == PLCA_FRAME_OK, "valid frame accepted");
      m.seq = 11; CK(plca_frame_check(&g, &m) == PLCA_FRAME_OK, "next sequence accepted");
      m.seq = 11; CK(plca_frame_check(&g, &m) == PLCA_FRAME_SEQ_DUPLICATE, "duplicate sequence rejected");
      m.seq = 9;  CK(plca_frame_check(&g, &m) == PLCA_FRAME_SEQ_REORDER, "out-of-order (older) sequence rejected");
      m.seq = 15; CK(plca_frame_check(&g, &m) == PLCA_FRAME_SEQ_GAP && g.n_gap == 1, "sequence gap rejected and counted");
      m.seq = 16; CK(plca_frame_check(&g, &m) == PLCA_FRAME_OK, "after a gap the guard resynchronised: next frame judged normally");
      m.seq = 17; m.length = 7;  CK(plca_frame_check(&g, &m) == PLCA_FRAME_SHORT, "short frame rejected");
      m.length = 65; CK(plca_frame_check(&g, &m) == PLCA_FRAME_OVERSIZED, "oversized frame rejected");
      m.length = 16; m.version = 3; CK(plca_frame_check(&g, &m) == PLCA_FRAME_VERSION, "unsupported version rejected");
      m.version = 40; CK(plca_frame_check(&g, &m) == PLCA_FRAME_VERSION, "version beyond mask range rejected");
      m.version = 2; m.have_seq = 0; CK(plca_frame_check(&g, &m) == PLCA_FRAME_NO_META, "frame without sequence rejected");
      CK(plca_frame_check(&g, NULL) == PLCA_FRAME_NO_META, "NULL meta rejected");
      plca_frame_guard_t z; plca_frame_guard_init(&z, NULL); m.have_seq = 1; m.version = 1; m.seq = 1;
      CK(plca_frame_check(&z, &m) == PLCA_FRAME_VERSION, "guard without configured versions accepts nothing (fail closed)");
      plca_frame_guard_reset(&g); m.seq = 500; m.length = 16; CK(plca_frame_check(&g, &m) == PLCA_FRAME_OK, "reset (new session) accepts a fresh sequence base");
      CK(g.n_reject >= 8, "rejections counted"); }

    printf("\nPLC adapter closure (SCRIPTED DOUBLES; hardware BLOCKED): %s  checks=%d failures=%d\n", g_fail ? "FAIL" : "PASS", g_n, g_fail);
    return g_fail ? 1 : 0;
}

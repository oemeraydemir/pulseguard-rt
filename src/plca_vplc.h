/*
 * plca_vplc.h — PulseGuard RT · PLC adapter backend: Modbus TCP client for the PulseGuard Virtual PLC.
 * ============================================================================
 * EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC.  Provenance is PLCA_PROV_SIMULATED.  The peer is src/virtual_plc.c (a project-owned PLC
 * simulator).  Nothing here claims or enables a physical PLC; the register map is the virtual PLC's (src/vplc_core.h).
 *
 * WHAT THIS BACKEND DOES (a "tee" over the cell's own model)
 *   The cell's canonical model (cell_plc_*) stays the plant and stays the source of the four-arm status.  This backend ADDS the virtual PLC
 *   as a second, independent party that must AGREE before the cell reports a stop or a resume as confirmed:
 *     READ_STATUS      model status (unchanged) + the virtual PLC must be reachable and identify itself (input[12] == 0xB001).
 *                      While a stop is presented, the PLC must also report motion output 0, otherwise REJECTED (never OK).
 *     SET_STOP_INPUT   1: write holding[5]=1, then wait (bounded) until the PLC reports motion output 0; not seen -> REJECTED.
 *                      0: write holding[5]=0; if a resume was accepted, send the gated RESET and require the PLC back in RUN.
 *     ACCEPT_RESUME    the model must accept (its decision is unchanged); the PLC-side reset is performed at the following stop-input
 *                      release because the PLC refuses a reset while its safe input is still 1.
 *   Heartbeat: a dedicated thread with its OWN connection writes holding[0] periodically.  It never touches the request connection.
 *
 * WHAT THIS BACKEND CAN NEVER DO (fail-closed by construction)
 *   - It cannot make a stop conditional: virtual_cell applies SAFE_STOP to its model directly, before and independent of any adapter call.
 *   - It cannot clear a protective fault: the only reset it can send is the PLC's own gated RESET, and only after the model accepted the
 *     resume and the stop input was released.  A refused/failed reset leaves the cell stopped and ACK-less (manager times out).
 *   - Any I/O error, short read, wrong transaction id, wrong function code, exception response or implausible register image is a link
 *     failure (poll() < 0) -> plca core marks the link FAULT, forces a fresh READ_STATUS before any resume (needs_resync) and never replays.
 *   - An unreachable virtual PLC is never "healthy": READ_STATUS fails, telemetry gets ENODATA, stop confirmation is withheld.
 *
 * Time: the backend uses CLOCK_MONOTONIC only for bounded waits; protocol time comes from the caller's now_ms.
 */
#ifndef PLCA_VPLC_H
#define PLCA_VPLC_H

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "plc_adapter.h"
#include "vplc_core.h"     /* register indices and enums ONLY; the core itself is not instantiated here */

#define PLCA_VPLC_NAME            "virtual-plc-modbus"
#define PLCA_VPLC_IO_TIMEOUT_MS   60      /* one Modbus transaction                                    */
#define PLCA_VPLC_CONNECT_MS      100     /* bounded connect                                            */
#define PLCA_VPLC_CONFIRM_MS      120     /* bounded wait for the PLC to reflect a stop / a reset      */
#define PLCA_VPLC_HB_PERIOD_MS    25      /* virtual_plc default hb timeout is 100 ms                  */
#define PLCA_VPLC_NIN             13      /* input registers 0..12 (STATE .. ID)                       */

typedef struct {
    plca_sim_t sim;                 /* MUST stay first: the cell fills sim.be (model callbacks)                */
    char     host[64];
    uint16_t port;
    int      fd;                    /* request connection (-1 = none)                                         */
    uint16_t tid;
    int      have;                  /* a request is stored and not yet answered                              */
    plca_request_t rq;
    int      stop_presented;        /* last stop input value this backend carried (0/1)                       */
    int      resume_accepted;       /* the model accepted a resume; PLC reset happens at stop-input release   */
    /* last observation of the virtual PLC (for logs/evidence; never used as protective authority) */
    uint16_t last_state, last_faults, last_motion;
    int      have_obs;
    uint32_t n_io_err, n_proto_err, n_unconfirmed_stop, n_reset_refused, n_hb_err;
    /* heartbeat thread */
    pthread_t hb_thr;
    int      hb_started;
    volatile int hb_run;
    uint16_t hb_val;
} plca_vplc_t;

/* ------------------------------------------------------------------------------------------ time */
static inline int64_t plca_vplc__mono_ms(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return -1;
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
static inline void plca_vplc__sleep_ms(long ms)
{
    struct timespec ts; ts.tv_sec = ms / 1000; ts.tv_nsec = (ms % 1000) * 1000000L;
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
}

/* ------------------------------------------------------------------------------------ transport */
static inline int plca_vplc__open(const char *host, uint16_t port)
{
    struct sockaddr_in sa;
    int fd, one = 1, rc;
    memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET; sa.sin_port = htons(port);
    if (inet_pton(AF_INET, host, &sa.sin_addr) != 1) return -1;
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    if (fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK) != 0) { close(fd); return -1; }
    rc = connect(fd, (struct sockaddr *)&sa, sizeof sa);
    if (rc != 0) {
        struct pollfd p; int soerr = 0; socklen_t sl = sizeof soerr;
        if (errno != EINPROGRESS) { close(fd); return -1; }
        p.fd = fd; p.events = POLLOUT; p.revents = 0;
        if (poll(&p, 1, PLCA_VPLC_CONNECT_MS) != 1 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &sl) != 0 || soerr != 0) { close(fd); return -1; }
    }
    return fd;
}

static inline int plca_vplc__send_all(int fd, const uint8_t *b, int n, int64_t deadline)
{
    int off = 0;
    while (off < n) {
        struct pollfd p; int64_t left = deadline - plca_vplc__mono_ms();
        ssize_t w;
        if (left <= 0) return -1;
        p.fd = fd; p.events = POLLOUT; p.revents = 0;
        if (poll(&p, 1, (int)left) != 1) return -1;
        w = send(fd, b + off, (size_t)(n - off), 0
#ifdef MSG_NOSIGNAL
                 | MSG_NOSIGNAL
#endif
                 );
        if (w < 0) { if (errno == EINTR || errno == EAGAIN) continue; return -1; }
        off += (int)w;
    }
    return 0;
}
static inline int plca_vplc__recv_all(int fd, uint8_t *b, int n, int64_t deadline)
{
    int off = 0;
    while (off < n) {
        struct pollfd p; int64_t left = deadline - plca_vplc__mono_ms();
        ssize_t r;
        if (left <= 0) return -1;
        p.fd = fd; p.events = POLLIN; p.revents = 0;
        if (poll(&p, 1, (int)left) != 1) return -1;
        r = recv(fd, b + off, (size_t)(n - off), 0);
        if (r == 0) return -1;
        if (r < 0) { if (errno == EINTR || errno == EAGAIN) continue; return -1; }
        off += (int)r;
    }
    return 0;
}

/* One Modbus TCP transaction.  Returns the response PDU length (>= 1) or -1 on ANY deviation: I/O failure/timeout, MBAP mismatch (protocol id,
 * transaction id, unit id, length), wrong function code, exception response.  `*exc` receives the exception code (0 if none). */
static inline int plca_vplc__txn(int fd, uint16_t *tid, const uint8_t *pdu, int plen, uint8_t *rsp, int rcap, int *exc)
{
    uint8_t out[7 + 260], hdr[7];
    int64_t deadline = plca_vplc__mono_ms() + PLCA_VPLC_IO_TIMEOUT_MS;
    uint16_t id; unsigned ln;
    if (exc) *exc = 0;
    if (fd < 0 || plen < 1 || plen > 253 || deadline < PLCA_VPLC_IO_TIMEOUT_MS) return -1;
    id = ++(*tid);
    out[0] = (uint8_t)(id >> 8); out[1] = (uint8_t)id; out[2] = 0; out[3] = 0;
    out[4] = (uint8_t)((plen + 1) >> 8); out[5] = (uint8_t)(plen + 1); out[6] = 1;
    memcpy(out + 7, pdu, (size_t)plen);
    if (plca_vplc__send_all(fd, out, 7 + plen, deadline) != 0) return -1;
    if (plca_vplc__recv_all(fd, hdr, 7, deadline) != 0) return -1;
    ln = ((unsigned)hdr[4] << 8) | hdr[5];
    if ((((unsigned)hdr[0] << 8) | hdr[1]) != id || hdr[2] != 0 || hdr[3] != 0 || hdr[6] != 1 || ln < 2 || ln - 1 > (unsigned)rcap || ln > 254) return -1;
    if (plca_vplc__recv_all(fd, rsp, (int)ln - 1, deadline) != 0) return -1;
    if (rsp[0] == (uint8_t)(pdu[0] | 0x80u)) { if (exc && ln >= 3) *exc = rsp[1]; return -1; }
    if (rsp[0] != pdu[0]) return -1;
    return (int)ln - 1;
}

static inline int plca_vplc__read_in(int fd, uint16_t *tid, int addr, int n, uint16_t *vals)
{
    uint8_t pdu[5], rsp[260]; int i, rl;
    pdu[0] = 4; pdu[1] = (uint8_t)(addr >> 8); pdu[2] = (uint8_t)addr; pdu[3] = (uint8_t)(n >> 8); pdu[4] = (uint8_t)n;
    rl = plca_vplc__txn(fd, tid, pdu, 5, rsp, (int)sizeof rsp, NULL);
    if (rl != 2 + 2 * n || rsp[1] != (uint8_t)(2 * n)) return -1;
    for (i = 0; i < n; i++) vals[i] = (uint16_t)(((unsigned)rsp[2 + 2 * i] << 8) | rsp[3 + 2 * i]);
    return 0;
}
static inline int plca_vplc__write1(int fd, uint16_t *tid, int addr, uint16_t v)
{
    uint8_t pdu[5], rsp[260]; int rl;
    pdu[0] = 6; pdu[1] = (uint8_t)(addr >> 8); pdu[2] = (uint8_t)addr; pdu[3] = (uint8_t)(v >> 8); pdu[4] = (uint8_t)v;
    rl = plca_vplc__txn(fd, tid, pdu, 5, rsp, (int)sizeof rsp, NULL);
    return (rl == 5 && memcmp(rsp, pdu, 5) == 0) ? 0 : -1;       /* FC6 echoes the request exactly */
}

/* An input image is plausible only if the PLC identifies as the virtual class and its enumerations are in range. */
static inline int plca_vplc__image_ok(const uint16_t *in)
{
    int a;
    if (in[VPLC_I_ID] != VPLC_ID_CLASS_VIRTUAL) return 0;
    if (in[VPLC_I_STATE] > VPLC_ST_FAULT) return 0;
    if (in[VPLC_I_MOTION] > 1) return 0;
    for (a = 0; a < 4; a++) if (in[VPLC_I_ARM1 + a] > VPLC_ARM_DONE) return 0;
    if (in[VPLC_I_MOTION] == 1 && in[VPLC_I_STATE] != VPLC_ST_RUN) return 0;   /* motion output energised outside RUN would be a PLC bug */
    return 1;
}
static inline void plca_vplc__note(plca_vplc_t *v, const uint16_t *in)
{
    if (v->have_obs && (v->last_state != in[VPLC_I_STATE] || v->last_faults != in[VPLC_I_FAULTS]))
        fprintf(stderr, "[plca-vplc] virtual PLC state %u->%u faults 0x%X->0x%X motion=%u (observation only; the protective decision stays in safe_state_manager)\n",
                (unsigned)v->last_state, (unsigned)in[VPLC_I_STATE], (unsigned)v->last_faults, (unsigned)in[VPLC_I_FAULTS], (unsigned)in[VPLC_I_MOTION]);
    v->last_state = in[VPLC_I_STATE]; v->last_faults = in[VPLC_I_FAULTS]; v->last_motion = in[VPLC_I_MOTION]; v->have_obs = 1;
}

/* Poll the PLC until `pred` holds or the confirm window ends.  Returns 1 = satisfied, 0 = window ended, -1 = link failure. */
typedef int (*plca_vplc__pred_t)(const uint16_t *in);
static inline int plca_vplc__wait_for(plca_vplc_t *v, plca_vplc__pred_t pred)
{
    int64_t end = plca_vplc__mono_ms() + PLCA_VPLC_CONFIRM_MS;
    uint16_t in[PLCA_VPLC_NIN];
    for (;;) {
        if (plca_vplc__read_in(v->fd, &v->tid, 0, PLCA_VPLC_NIN, in) != 0 || !plca_vplc__image_ok(in)) return -1;
        plca_vplc__note(v, in);
        if (pred(in)) return 1;
        if (plca_vplc__mono_ms() >= end) return 0;
        plca_vplc__sleep_ms(5);
    }
}
static inline int plca_vplc__p_stopped(const uint16_t *in) { return in[VPLC_I_MOTION] == 0 && in[VPLC_I_STATE] != VPLC_ST_RUN && in[VPLC_I_STATE] != VPLC_ST_INIT; }
static inline int plca_vplc__p_running(const uint16_t *in) { return in[VPLC_I_STATE] == VPLC_ST_RUN && in[VPLC_I_FAULTS] == 0 && in[VPLC_I_MOTION] == 1; }

/* ------------------------------------------------------------------------------------ heartbeat */
static inline void *plca_vplc__hb_main(void *arg)
{
    plca_vplc_t *v = (plca_vplc_t *)arg;
    int fd = -1; uint16_t tid = 0;
    while (v->hb_run) {
        if (fd < 0) { fd = plca_vplc__open(v->host, v->port); if (fd < 0) { v->n_hb_err++; plca_vplc__sleep_ms(200); continue; } }
        v->hb_val = (uint16_t)(v->hb_val + 1u);
        if (v->hb_val == 0) v->hb_val = 1;
        if (plca_vplc__write1(fd, &tid, VPLC_H_HB, v->hb_val) != 0) { v->n_hb_err++; close(fd); fd = -1; continue; }
        plca_vplc__sleep_ms(PLCA_VPLC_HB_PERIOD_MS);
    }
    if (fd >= 0) close(fd);
    return NULL;
}

/* ----------------------------------------------------------------------------------------- ops */
static inline void plca_vplc_init(plca_vplc_t *v, const char *host, uint16_t port)
{
    memset(v, 0, sizeof *v);
    snprintf(v->host, sizeof v->host, "%s", host && host[0] ? host : "127.0.0.1");
    v->port = port ? port : 1502; v->fd = -1; v->stop_presented = -1;
}
/* Parse "host:port" / "host" / ":port"; returns 0 on success.  Only dotted IPv4 is accepted (no resolver in the protective neighbourhood). */
static inline int plca_vplc_parse_addr(plca_vplc_t *v, const char *spec)
{
    char buf[80], *c; long p = 1502;
    if (!spec || !spec[0]) { plca_vplc_init(v, "127.0.0.1", 1502); return 0; }
    if (strlen(spec) >= sizeof buf) return -1;
    strcpy(buf, spec);
    c = strrchr(buf, ':');
    if (c) { char *e; *c = 0; errno = 0; p = strtol(c + 1, &e, 10); if (errno || e == c + 1 || *e || p < 1 || p > 65535) return -1; }
    plca_vplc_init(v, buf[0] ? buf : "127.0.0.1", (uint16_t)p);
    return 0;
}

static inline int plca_vplc_connect(void *x)
{
    plca_vplc_t *v = (plca_vplc_t *)x;
    uint16_t in[PLCA_VPLC_NIN];
    if (v->fd >= 0) { close(v->fd); v->fd = -1; }
    v->fd = plca_vplc__open(v->host, v->port);
    if (v->fd < 0) { v->n_io_err++; return PLCA_ERR_IO; }
    /* identity check BEFORE the link counts as connected: something else listening on the port must not be taken for the PLC */
    if (plca_vplc__read_in(v->fd, &v->tid, 0, PLCA_VPLC_NIN, in) != 0 || !plca_vplc__image_ok(in)) {
        v->n_proto_err++; close(v->fd); v->fd = -1; return PLCA_ERR_IO;
    }
    plca_vplc__note(v, in);
    v->have = 0; v->stop_presented = -1; v->resume_accepted = 0;
    plca_sim_connect(&v->sim);
    if (!v->hb_started) {
        v->hb_run = 1;
        if (pthread_create(&v->hb_thr, NULL, plca_vplc__hb_main, v) != 0) { v->hb_run = 0; close(v->fd); v->fd = -1; return PLCA_ERR_IO; }
        v->hb_started = 1;
    }
    return PLCA_OK;
}
static inline void plca_vplc_disconnect(void *x)
{
    plca_vplc_t *v = (plca_vplc_t *)x;
    if (v->fd >= 0) { close(v->fd); v->fd = -1; }
    v->have = 0; v->stop_presented = -1; v->resume_accepted = 0;
    plca_sim_disconnect(&v->sim);
}
static inline int plca_vplc_submit(void *x, const plca_request_t *rq, uint64_t now_ms)
{
    plca_vplc_t *v = (plca_vplc_t *)x; (void)now_ms;
    if (v->fd < 0) return PLCA_ERR_IO;
    v->rq = *rq; v->have = 1;
    return PLCA_OK;
}

/* Returns 1 with *out filled, <0 on link failure.  Synchronous: bounded by (a few transactions) + PLCA_VPLC_CONFIRM_MS. */
static inline int plca_vplc_poll(void *x, uint64_t now_ms, plca_response_t *out)
{
    plca_vplc_t *v = (plca_vplc_t *)x;
    uint16_t in[PLCA_VPLC_NIN];
    (void)now_ms;
    if (v->fd < 0) return PLCA_ERR_IO;
    if (!v->have) return 0;
    v->have = 0;
    memset(out, 0, sizeof *out);
    out->corr_id = v->rq.corr_id; out->kind = v->rq.kind; out->status = PLCA_RESP_OK;

    switch (v->rq.kind) {
    case PLCA_REQ_READ_STATUS: {
        plca_response_t m;
        if (plca_vplc__read_in(v->fd, &v->tid, 0, PLCA_VPLC_NIN, in) != 0 || !plca_vplc__image_ok(in)) { v->n_io_err++; return PLCA_ERR_IO; }
        plca_vplc__note(v, in);
        /* the cell model's status, through the existing simulated glue (same call path as before) */
        v->sim.have = 1; v->sim.rq = v->rq;
        if (plca_sim_poll(&v->sim, now_ms, &m) != 1) return PLCA_ERR_IO;
        *out = m;
        /* while a stop is presented the PLC must show motion 0; otherwise the status is NOT a confirmation (REJECTED is never success) */
        if (v->stop_presented == 1 && in[VPLC_I_MOTION] != 0) { v->n_unconfirmed_stop++; out->status = PLCA_RESP_REJECTED; memset(&out->st, 0, sizeof out->st); }
        break;
    }
    case PLCA_REQ_SET_STOP_INPUT: {
        int w, ok;
        /* mirror in the cell model glue first (same as the plain simulated backend) */
        v->sim.have = 1; v->sim.rq = v->rq; { plca_response_t m; (void)plca_sim_poll(&v->sim, now_ms, &m); }
        if (v->rq.value == 1u) {
            v->stop_presented = 1;
            if (plca_vplc__write1(v->fd, &v->tid, VPLC_H_SAFE, 1) != 0) { v->n_io_err++; return PLCA_ERR_IO; }
            w = plca_vplc__wait_for(v, plca_vplc__p_stopped);
            if (w < 0) { v->n_io_err++; return PLCA_ERR_IO; }
            if (w == 0) { v->n_unconfirmed_stop++; out->status = PLCA_RESP_REJECTED; }
        } else {
            if (plca_vplc__write1(v->fd, &v->tid, VPLC_H_SAFE, 0) != 0) { v->n_io_err++; return PLCA_ERR_IO; }
            if (v->resume_accepted) {
                /* the PLC refuses a reset while its safe input is high or its heartbeat is stale; a refusal leaves everything stopped */
                if (plca_vplc__read_in(v->fd, &v->tid, 0, PLCA_VPLC_NIN, in) != 0 || !plca_vplc__image_ok(in)) { v->n_io_err++; return PLCA_ERR_IO; }
                plca_vplc__note(v, in);
                if (plca_vplc__p_running(in)) {
                    ok = 1;                      /* the PLC never left RUN (stop released before a scan applied it): nothing to reset */
                } else {
                    if (plca_vplc__write1(v->fd, &v->tid, VPLC_H_RESET, VPLC_RESET_MAGIC) != 0) { v->n_io_err++; return PLCA_ERR_IO; }
                    ok = plca_vplc__wait_for(v, plca_vplc__p_running);
                    if (ok < 0) { v->n_io_err++; return PLCA_ERR_IO; }
                }
                v->resume_accepted = 0;
                if (ok == 0) {
                    v->n_reset_refused++;
                    (void)plca_vplc__write1(v->fd, &v->tid, VPLC_H_SAFE, 1);   /* re-present the stop: best effort, the cell stays stopped anyway */
                    v->stop_presented = 1;
                    out->status = PLCA_RESP_REJECTED;
                    break;
                }
            } else {
                /* releasing the input without a model-accepted resume only lowers the PLC's safe input; it does not restart the PLC */
            }
            v->stop_presented = 0;
        }
        break;
    }
    case PLCA_REQ_ACCEPT_RESUME: {
        plca_response_t m;
        v->sim.have = 1; v->sim.rq = v->rq;
        if (plca_sim_poll(&v->sim, now_ms, &m) != 1) return PLCA_ERR_IO;
        if (m.status != PLCA_RESP_OK) { out->status = PLCA_RESP_REJECTED; break; }       /* the model refused: the PLC is not asked at all */
        v->resume_accepted = 1;
        break;
    }
    default: out->status = PLCA_RESP_REJECTED; break;
    }
    return 1;
}

static const plca_ops_t PLCA_VPLC_OPS = { PLCA_PROV_SIMULATED, PLCA_VPLC_NAME,
    plca_vplc_connect, plca_vplc_disconnect, plca_vplc_submit, plca_vplc_poll, 0, 0 };

#endif /* PLCA_VPLC_H */

/* virtual_plc.c -- PulseGuard Virtual PLC as a native process: Modbus TCP server around src/vplc_core.h.
 *
 * EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC.  A software PLC SIMULATOR; not a certified PLC, not a vendor runtime, not a physical device.
 * Compiling it with gcc proves a host build only.  It counts as "built for QNX" only after tool/build_virtual_plc_qnx.sh (qcc) succeeded,
 * and as "ran on QNX" only for what a guest run recorded.  It is NOT one of the five protective-path processes and is not part of the
 * S08 build set: nothing about the protective path depends on it.
 *
 * Design: one thread, poll() loop, non-blocking sockets.  The scan period is driven from CLOCK_MONOTONIC.  Fail-closed: if the clock
 * cannot be read the process exits (non-zero) instead of scanning with a stale time; a client that cannot be answered in full is dropped.
 * Security: binds 127.0.0.1 by default.  Modbus TCP has no authentication; do not bind a routable address on a shared network.
 *
 * Usage: virtual_plc [--bind ADDR] [--port N] [--scan-ms N] [--hb-ms N] [--comms-ms N] [--task-scans N]     (port 0 = pick a free port)
 */
#define _POSIX_C_SOURCE 200112L
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include "vplc_core.h"

#define MAX_CLIENTS 8
#define CBUF 300                       /* a full Modbus TCP frame is at most 6 + 260 bytes */

typedef struct { int fd; int len; uint8_t buf[CBUF]; } client_t;

static volatile sig_atomic_t g_stop = 0;
static void on_signal(int s) { (void)s; g_stop = 1; }

static int64_t mono_ms(int64_t t0, int *ok)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) { *ok = 0; return 0; }
    *ok = 1;
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000 - t0;
}

static int parse_int(const char *s, long lo, long hi, long *out)
{
    char *end;
    long v;
    errno = 0;
    v = strtol(s, &end, 10);
    if (errno || end == s || *end || v < lo || v > hi) return -1;
    *out = v;
    return 0;
}

static void drop(client_t *c) { if (c->fd >= 0) close(c->fd); c->fd = -1; c->len = 0; }

/* returns 0 normally, -1 when the connection must be closed (protocol violation or unanswerable) */
static int serve_frames(vplc_t *plc, client_t *c, int64_t now)
{
    while (c->len >= 7) {
        unsigned tid = vplc_u16_pub(c->buf), pid = vplc_u16_pub(c->buf + 2), ln = vplc_u16_pub(c->buf + 4);
        uint8_t rsp[260], out[6 + 1 + 260];
        int rl, total, sent;
        if (pid != 0 || ln < 2 || ln > 260) return -1;           /* not Modbus TCP: close, as the Python reference does */
        if (c->len < (int)(6 + ln)) break;                       /* incomplete frame: wait for more bytes */
        vplc_note_activity(plc, now);
        rl = vplc_handle_pdu(plc, c->buf + 7, (int)ln - 1, now, rsp);
        out[0] = (uint8_t)(tid >> 8); out[1] = (uint8_t)tid; out[2] = 0; out[3] = 0;
        out[4] = (uint8_t)((rl + 1) >> 8); out[5] = (uint8_t)(rl + 1); out[6] = c->buf[6];
        memcpy(out + 7, rsp, (size_t)rl);
        total = 7 + rl;
        sent = (int)send(c->fd, out, (size_t)total, 0);
        if (sent != total) return -1;                            /* partial/failed send: drop the client rather than desynchronise */
        memmove(c->buf, c->buf + 6 + ln, (size_t)(c->len - (int)(6 + ln)));
        c->len -= (int)(6 + ln);
    }
    return 0;
}

int main(int argc, char **argv)
{
    const char *bind_addr = "127.0.0.1";
    long port = 1502, scan_ms = 10, hb_ms = 100, comms_ms = 500, task = 50;
    int i, lfd, one = 1, ok;
    struct sockaddr_in sa;
    socklen_t sl = sizeof sa;
    client_t cl[MAX_CLIENTS];
    vplc_t plc;
    int64_t t0, now, next_scan;
    struct timespec ts0;

    for (i = 1; i < argc; i++) {
        long v;
        const char *a = argv[i];
        const char *val = (i + 1 < argc) ? argv[i + 1] : NULL;
        if (!strcmp(a, "--help") || !strcmp(a, "-h")) {
            printf("virtual_plc [--bind ADDR] [--port N] [--scan-ms N] [--hb-ms N] [--comms-ms N] [--task-scans N]\n"
                   "PulseGuard Virtual PLC (SYNTHETIC): Modbus TCP, default 127.0.0.1:1502. Not a certified or physical PLC.\n");
            return 0;
        }
        if (!val) { fprintf(stderr, "virtual_plc: %s needs a value\n", a); return 64; }
        if (!strcmp(a, "--bind")) bind_addr = val;
        else if (!strcmp(a, "--port") && parse_int(val, 0, 65535, &v) == 0) port = v;
        else if (!strcmp(a, "--scan-ms") && parse_int(val, 1, 1000, &v) == 0) scan_ms = v;
        else if (!strcmp(a, "--hb-ms") && parse_int(val, 1, 600000, &v) == 0) hb_ms = v;
        else if (!strcmp(a, "--comms-ms") && parse_int(val, 1, 600000, &v) == 0) comms_ms = v;
        else if (!strcmp(a, "--task-scans") && parse_int(val, 1, 100000, &v) == 0) task = v;
        else { fprintf(stderr, "virtual_plc: bad option or value: %s %s\n", a, val); return 64; }
        i++;
    }
    if (clock_gettime(CLOCK_MONOTONIC, &ts0) != 0) { fprintf(stderr, "virtual_plc: CLOCK_MONOTONIC unavailable: refusing to run\n"); return 2; }
    t0 = (int64_t)ts0.tv_sec * 1000 + ts0.tv_nsec / 1000000;

    memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, bind_addr, &sa.sin_addr) != 1) { fprintf(stderr, "virtual_plc: bad bind address %s\n", bind_addr); return 64; }
    signal(SIGPIPE, SIG_IGN);
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) { perror("virtual_plc: socket"); return 1; }
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    if (bind(lfd, (struct sockaddr *)&sa, sizeof sa) != 0 || listen(lfd, 8) != 0) { perror("virtual_plc: bind/listen"); return 1; }
    fcntl(lfd, F_SETFL, fcntl(lfd, F_GETFL, 0) | O_NONBLOCK);
    if (getsockname(lfd, (struct sockaddr *)&sa, &sl) == 0) port = ntohs(sa.sin_port);
    if (strcmp(bind_addr, "127.0.0.1") != 0)
        fprintf(stderr, "virtual_plc: WARNING bound to %s: Modbus TCP is unauthenticated, do not expose this on a shared network\n", bind_addr);
    printf("VIRTUAL_PLC_SYNTHETIC listening on %s:%ld (Modbus TCP, core vplc_core.h, scan %ld ms)\n", bind_addr, port, scan_ms);
    fflush(stdout);

    vplc_init(&plc, (int)scan_ms, (int)hb_ms, (int)comms_ms, (int)task);
    for (i = 0; i < MAX_CLIENTS; i++) { cl[i].fd = -1; cl[i].len = 0; }
    now = mono_ms(t0, &ok);
    next_scan = now;

    while (!g_stop) {
        struct pollfd pf[1 + MAX_CLIENTS];
        int n = 0, idx[1 + MAX_CLIENTS], to;
        pf[n].fd = lfd; pf[n].events = POLLIN; idx[n] = -1; n++;
        for (i = 0; i < MAX_CLIENTS; i++)
            if (cl[i].fd >= 0) { pf[n].fd = cl[i].fd; pf[n].events = POLLIN; idx[n] = i; n++; }
        now = mono_ms(t0, &ok);
        if (!ok) { fprintf(stderr, "virtual_plc: clock read failed: fail-closed exit\n"); return 2; }
        to = (int)(next_scan > now ? next_scan - now : 0);
        if (poll(pf, (nfds_t)n, to) < 0 && errno != EINTR) { perror("virtual_plc: poll"); return 1; }
        now = mono_ms(t0, &ok);
        if (!ok) { fprintf(stderr, "virtual_plc: clock read failed: fail-closed exit\n"); return 2; }
        if (now >= next_scan) {
            vplc_step(&plc, now);
            next_scan += scan_ms;
            if (next_scan < now) next_scan = now + scan_ms;     /* never burst-catch-up after a stall */
        }
        for (i = 0; i < n; i++) {
            if (!(pf[i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
            if (idx[i] < 0) {
                int fd = accept(lfd, NULL, NULL), k, placed = 0;
                if (fd < 0) continue;
                for (k = 0; k < MAX_CLIENTS && !placed; k++)
                    if (cl[k].fd < 0) { cl[k].fd = fd; cl[k].len = 0; placed = 1; fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK); }
                if (!placed) close(fd);                         /* table full: refuse */
            } else {
                client_t *c = &cl[idx[i]];
                ssize_t r = recv(c->fd, c->buf + c->len, (size_t)(CBUF - c->len), 0);
                if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) { drop(c); continue; }
                if (r > 0) {
                    c->len += (int)r;
                    now = mono_ms(t0, &ok);
                    if (!ok) { fprintf(stderr, "virtual_plc: clock read failed: fail-closed exit\n"); return 2; }
                    if (serve_frames(&plc, c, now) != 0) drop(c);
                }
            }
        }
    }
    for (i = 0; i < MAX_CLIENTS; i++) drop(&cl[i]);
    close(lfd);
    return 0;
}

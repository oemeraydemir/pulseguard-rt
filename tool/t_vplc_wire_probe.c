/* t_vplc_wire_probe.c -- end-to-end probe of the native Virtual PLC (src/virtual_plc.c) over real TCP, in plain C (no Python needed).
 *
 * EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC.  Built with gcc it is a HOST check; built with qcc and run on a QNX guest
 * (tool/guest_virtual_plc_check.sh) it records what was observed THERE (uname is written into the result).  The probe talks to a software PLC
 * simulator: it shows protocol and fail-closed behaviour, not a physical PLC and not real-time timing (latencies are informational).
 *
 * Usage: t_vplc_wire_probe [--port N] [--hb-ms N] [--json PATH]     (server must run with the same --hb-ms; default 150)
 * Exit: 0 all checks passed, 1 a check failed, 2 could not connect.
 */
#define _POSIX_C_SOURCE 200112L
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>
#include "../src/vplc_core.h"

static int g_checks = 0, g_fails = 0;
static char g_log[40][200];
static int g_pass[40];

static void check(const char *name, int ok, const char *detail)
{
    if (g_checks < 40) { snprintf(g_log[g_checks], sizeof g_log[0], "%s | %s", name, detail ? detail : ""); g_pass[g_checks] = ok; }
    g_checks++;
    if (!ok) g_fails++;
    printf("PROBE %02d %s %s%s%s\n", g_checks, ok ? "PASS" : "FAIL", name, detail && *detail ? " : " : "", detail ? detail : "");
    fflush(stdout);
}

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}
static void sleep_ms(int ms) { struct timespec ts; ts.tv_sec = ms / 1000; ts.tv_nsec = (long)(ms % 1000) * 1000000L; nanosleep(&ts, NULL); }

static int connect_to(int port)
{
    struct sockaddr_in a;
    int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    if (fd < 0) return -1;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_port = htons((uint16_t)port); inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) { close(fd); return -1; }
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    return fd;
}

static int rx_all(int fd, uint8_t *b, int n, int timeout_ms)
{
    int got = 0;
    while (got < n) {
        struct pollfd p; ssize_t r;
        p.fd = fd; p.events = POLLIN;
        if (poll(&p, 1, timeout_ms) <= 0) return -1;
        r = recv(fd, b + got, (size_t)(n - got), 0);
        if (r <= 0) return -1;
        got += (int)r;
    }
    return got;
}

static uint16_t g_tid = 0;
/* returns response PDU length (>0) or -1 on I/O failure; the response PDU is copied to rsp */
static int mb(int fd, const uint8_t *pdu, int len, uint8_t *rsp)
{
    uint8_t out[300], h[7];
    int ln;
    g_tid++;
    out[0] = (uint8_t)(g_tid >> 8); out[1] = (uint8_t)g_tid; out[2] = 0; out[3] = 0; out[4] = (uint8_t)((len + 1) >> 8); out[5] = (uint8_t)(len + 1); out[6] = 1;
    memcpy(out + 7, pdu, (size_t)len);
    if (send(fd, out, (size_t)(7 + len), 0) != 7 + len) return -1;
    if (rx_all(fd, h, 7, 2000) < 0) return -1;
    ln = (h[4] << 8) | h[5];
    if (h[0] != (g_tid >> 8) || h[1] != (g_tid & 0xFF) || ln < 2 || ln > 255) return -1;
    if (rx_all(fd, rsp, ln - 1, 2000) < 0) return -1;
    return ln - 1;
}

static int read_in(int fd, int addr, int n, uint16_t *v)
{
    uint8_t q[5], r[300];
    int i, rl;
    q[0] = 4; q[1] = (uint8_t)(addr >> 8); q[2] = (uint8_t)addr; q[3] = 0; q[4] = (uint8_t)n;
    rl = mb(fd, q, 5, r);
    if (rl != 2 + 2 * n || r[0] != 4) return -1;
    for (i = 0; i < n; i++) v[i] = (uint16_t)((r[2 + 2 * i] << 8) | r[3 + 2 * i]);
    return 0;
}
static int w1(int fd, int addr, int val)
{
    uint8_t q[5], r[300];
    q[0] = 6; q[1] = (uint8_t)(addr >> 8); q[2] = (uint8_t)addr; q[3] = (uint8_t)(val >> 8); q[4] = (uint8_t)val;
    return mb(fd, q, 5, r) == 5 ? 0 : -1;
}
static int wn(int fd, int addr, const uint16_t *v, int n)
{
    uint8_t q[300], r[300];
    int i;
    q[0] = 16; q[1] = (uint8_t)(addr >> 8); q[2] = (uint8_t)addr; q[3] = 0; q[4] = (uint8_t)n; q[5] = (uint8_t)(2 * n);
    for (i = 0; i < n; i++) { q[6 + 2 * i] = (uint8_t)(v[i] >> 8); q[7 + 2 * i] = (uint8_t)v[i]; }
    return mb(fd, q, 6 + 2 * n, r) == 5 ? 0 : -1;
}
static int exc_code(int fd, const uint8_t *pdu, int len)
{
    uint8_t r[300];
    int rl = mb(fd, pdu, len, r);
    return (rl == 2 && (r[0] & 0x80)) ? r[1] : -1;
}

static int cmp_d(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

int main(int argc, char **argv)
{
    int port = 1502, hb_ms = 150, i, fd;
    const char *json = NULL;
    uint16_t v[16], blk[4];
    uint8_t q[16];
    char d[160];
    uint16_t hbv = 100;
    struct utsname un;
    double lat[300], t0;

    for (i = 1; i + 1 < argc; i += 2) {
        if (!strcmp(argv[i], "--port")) port = atoi(argv[i + 1]);
        else if (!strcmp(argv[i], "--hb-ms")) hb_ms = atoi(argv[i + 1]);
        else if (!strcmp(argv[i], "--json")) json = argv[i + 1];
        else { fprintf(stderr, "bad option %s\n", argv[i]); return 64; }
    }
    fd = connect_to(port);
    if (fd < 0) { fprintf(stderr, "probe: cannot connect to 127.0.0.1:%d\n", port); return 2; }

    /* 1 identity */
    check("identity is the virtual-PLC class", read_in(fd, VPLC_I_ID, 1, v) == 0 && v[0] == VPLC_ID_CLASS_VIRTUAL, "input[12] == 0xB001");

    /* 2 command round trip: accepted, arm BUSY, then DONE (heartbeat kept alive while waiting) */
    w1(fd, VPLC_H_HB, hbv++);
    blk[0] = 1; blk[1] = 2; blk[2] = 1; blk[3] = 3;
    check("command block written", wn(fd, VPLC_H_SEQ, blk, 4) == 0, "seq=1 arm=2 action=PICK_PLACE zone=3");
    {
        int busy = 0, done = 0, acked = 0;
        t0 = now_ms();
        while (now_ms() - t0 < 4000 && !done) {
            w1(fd, VPLC_H_HB, hbv++);
            if (read_in(fd, VPLC_I_ACKSEQ, 6, v) == 0) {
                if (v[0] == 1 && v[1] == VPLC_ACK_OK) acked = 1;
                if (v[3] == VPLC_ARM_BUSY) busy = 1;
                if (v[3] == VPLC_ARM_DONE) done = 1;
            }
            sleep_ms(10);
        }
        snprintf(d, sizeof d, "acked=%d busy_seen=%d done=%d after %.0f ms", acked, busy, done, now_ms() - t0);
        check("command accepted, arm 2 BUSY then DONE", acked && busy && done, d);
    }

    /* 3 Modbus exceptions */
    q[0] = 0x2b; q[1] = 0;
    check("unsupported function -> exception 1", exc_code(fd, q, 2) == 1, "");
    q[0] = 4; q[1] = 0; q[2] = 60; q[3] = 0; q[4] = 10;
    check("read past the table -> exception 2", exc_code(fd, q, 5) == 2, "");
    q[0] = 3; q[1] = 0; q[2] = 0; q[3] = 0; q[4] = 0;
    check("zero quantity -> exception 3", exc_code(fd, q, 5) == 3, "");

    /* 4 sequence discipline: a newer command is judged, an older one is stale and does not move an arm */
    w1(fd, VPLC_H_HB, hbv++);
    blk[0] = 5; blk[1] = 1; blk[2] = 1; blk[3] = 1;
    wn(fd, VPLC_H_SEQ, blk, 4);
    sleep_ms(40);
    w1(fd, VPLC_H_HB, hbv++);
    blk[0] = 3; blk[1] = 4; blk[2] = 1; blk[3] = 4;
    wn(fd, VPLC_H_SEQ, blk, 4);
    sleep_ms(40);
    snprintf(d, sizeof d, "ack_seq=%u ack=%u arm4=%u", 0u, 0u, 0u);
    if (read_in(fd, VPLC_I_ACKSEQ, 6, v) == 0) snprintf(d, sizeof d, "ack_seq=%u ack=%u arm4=%u", v[0], v[1], v[5]);
    check("older sequence is stale and no arm moves", v[0] == 3 && v[1] == VPLC_ACK_STALE && v[5] == VPLC_ARM_IDLE, d);

    /* 5 heartbeat loss: the PLC faults and de-energises (we keep talking, only the heartbeat value stops changing) */
    {
        int st = -1, mo = -1, fl = -1;
        t0 = now_ms();
        while (now_ms() - t0 < hb_ms * 12 + 1000) {
            if (read_in(fd, VPLC_I_STATE, 11, v) == 0) { st = v[0]; fl = v[1]; mo = v[10]; if (st == VPLC_ST_FAULT) break; }
            sleep_ms(10);
        }
        snprintf(d, sizeof d, "state=%d faults=%d motion=%d after %.0f ms (hb timeout %d ms)", st, fl, mo, now_ms() - t0, hb_ms);
        check("heartbeat loss -> FAULT, HB_TIMEOUT latched, motion output 0", st == VPLC_ST_FAULT && (fl & VPLC_F_HB) && mo == 0, d);
    }

    /* 6 reset is refused while the heartbeat is still stale */
    w1(fd, VPLC_H_RESET, (int)VPLC_RESET_MAGIC);
    sleep_ms(60);
    read_in(fd, VPLC_I_STATE, 12, v);
    snprintf(d, sizeof d, "state=%u reset_result=%u", v[0], v[11]);
    check("reset refused while the heartbeat is missing", v[0] == VPLC_ST_FAULT && v[11] == 2, d);

    /* 7 heartbeat back is not an automatic recovery; an explicit reset is */
    for (i = 0; i < 6; i++) { w1(fd, VPLC_H_HB, hbv++); sleep_ms(20); }
    read_in(fd, VPLC_I_STATE, 1, v);
    check("heartbeat returning does not restart motion by itself", v[0] == VPLC_ST_FAULT, "state stays FAULT");
    w1(fd, VPLC_H_HB, hbv++);
    w1(fd, VPLC_H_RESET, (int)VPLC_RESET_MAGIC);
    sleep_ms(40);
    w1(fd, VPLC_H_HB, hbv++);
    read_in(fd, VPLC_I_STATE, 12, v);
    snprintf(d, sizeof d, "state=%u faults=%u reset_result=%u", v[0], v[1], v[11]);
    check("explicit reset accepted once the cause is gone", v[0] == VPLC_ST_RUN && v[1] == 0 && v[11] == 1, d);

    /* 8 a non-Modbus frame closes the connection */
    {
        int fd2 = connect_to(port);
        uint8_t bad[8] = {0, 1, 0, 7, 0, 2, 1, 3}, one[1];
        struct pollfd p;
        int closed = 0;
        if (fd2 >= 0) {
            send(fd2, bad, sizeof bad, 0);
            p.fd = fd2; p.events = POLLIN;
            if (poll(&p, 1, 1500) > 0 && recv(fd2, one, 1, 0) == 0) closed = 1;
            close(fd2);
        }
        check("non-Modbus frame closes the connection", closed, "protocol id != 0");
    }

    /* 9 informational round-trip sample */
    for (i = 0; i < 300; i++) { double a = now_ms(); read_in(fd, 0, 13, v); lat[i] = now_ms() - a; }
    qsort(lat, 300, sizeof lat[0], cmp_d);
    snprintf(d, sizeof d, "p50=%.3f ms p99=%.3f ms max=%.3f ms (informational, loopback, not a real-time result)", lat[150], lat[297], lat[299]);
    printf("PROBE -- latency %s\n", d);
    close(fd);

    uname(&un);
    printf("PROBE_RESULT %s checks=%d failed=%d sysname=%s release=%s machine=%s\n", g_fails ? "FAIL" : "PASS", g_checks, g_fails, un.sysname, un.release, un.machine);
    if (json) {
        FILE *f = fopen(json, "w");
        if (f) {
            fprintf(f, "{\n  \"schema\": \"pulseguard.vplc_probe/1\",\n  \"evidence_class\": \"VIRTUAL_PLC_SYNTHETIC\",\n  \"result\": \"%s\",\n  \"checks\": %d,\n  \"failed\": %d,\n",
                    g_fails ? "FAIL" : "PASS", g_checks, g_fails);
            fprintf(f, "  \"uname\": {\"sysname\": \"%s\", \"release\": \"%s\", \"machine\": \"%s\"},\n", un.sysname, un.release, un.machine);
            fprintf(f, "  \"latency_ms_informational\": {\"p50\": %.3f, \"p99\": %.3f, \"max\": %.3f},\n", lat[150], lat[297], lat[299]);
            fprintf(f, "  \"not_proven\": \"physical PLC behaviour, real-time timing, isolation\",\n  \"log\": [");
            for (i = 0; i < g_checks && i < 40; i++) {
                char *c;
                for (c = g_log[i]; *c; c++) if (*c == '"' || *c == '\\') *c = ' ';
                fprintf(f, "%s\n    {\"pass\": %s, \"text\": \"%s\"}", i ? "," : "", g_pass[i] ? "true" : "false", g_log[i]);
            }
            fprintf(f, "\n  ]\n}\n");
            fclose(f);
        }
    }
    return g_fails ? 1 : 0;
}

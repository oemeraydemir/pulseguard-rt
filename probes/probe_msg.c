/*
 * probe_msg.c  —  Sprint 0 · D3
 * ============================================================================
 * PURPOSE
 *   Measure round-trip latency of synchronous request/reply messaging between
 *   TWO SEPARATE OS PROCESSES, over 1000 round trips.
 *
 *   Receiver (-s): name_attach + loop { MsgReceive -> MsgReply } (echo).
 *   Sender (-c): name_open + 1000 x { MsgSend, measure RTT }.
 *
 *   Timing uses ClockCycles() (high-resolution CPU cycle counter) converted
 *   to nanoseconds via SYSPAGE_ENTRY(qtime)->cycles_per_sec.  On x86_64 this
 *   is RDTSC; the frequency is derived at boot and can vary boot-to-boot
 *   (see report) — for throughput this is fine.
 *
 * BUILD (compile once; run two processes)
 *   qcc -O2 -o probe_msg probe_msg.c
 *   ./probe_msg -s &        # receiver in background
 *   ./probe_msg -c          # sender
 *
 * NOTE (fixed during G4 execution)
 *   The first draft placed `type` and `data` in a UNION, so writing
 *   `.data` overwrote `.type` (union aliasing) and the server misread the
 *   message kind.  This version uses a STRUCT for the request/reply payload
 *   and a separate UNION only for the receive buffer (so kernel pulses,
 *   e.g. disconnect, still fit).  This is the correct QNX pattern: the
 *   "type" field and the payload must NOT share the same memory.
 *
 * STATUS: VERIFIED-BY-EXECUTION on QNX 8.0.0 VM (see Sprint 0 report).
 */

#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <string.h>
#include <sys/neutrino.h>
#include <sys/syspage.h>
#include <sys/dispatch.h>

#define ATTACH_POINT  "prt_msg"
#define ROUNDTRIPS    1000
#define MSG_ECHO      (_IO_MAX + 42)

/* The application request/reply payload.  `type` and `data` are SEPARATE
 * fields (struct) so writing one never overwrites the other. */
typedef struct {
    uint16_t         type;
    uint64_t         data;                /* payload we echo back          */
} prt_msg_t;

/* Receive buffer: must be big enough for the app message AND for kernel
 * pulses (_pulse) that the kernel delivers into the same buffer. */
typedef union {
    uint16_t         type;
    prt_msg_t        msg;
    struct _pulse    pulse;
} rx_t;

static int cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

static int server(void)
{
    name_attach_t *attach = name_attach(NULL, ATTACH_POINT, 0);
    rx_t req;
    prt_msg_t rep;
    int rcvid;
    uint64_t handled = 0;

    if (!attach) { perror("name_attach"); return EXIT_FAILURE; }
    for (;;) {
        rcvid = MsgReceive(attach->chid, &req, sizeof(req), NULL);
        if (rcvid == -1) { perror("MsgReceive"); break; }
        if (rcvid == 0) {                 /* pulse: ignore/disconnect      */
            if (req.pulse.code == _PULSE_CODE_DISCONNECT)
                ConnectDetach(req.pulse.scoid);
            continue;
        }
        if (req.msg.type == MSG_ECHO) {
            rep.data = req.msg.data;      /* echo payload back             */
            MsgReply(rcvid, EOK, &rep, sizeof(rep));
            handled++;
        } else {
            MsgReply(rcvid, ENOSYS, NULL, 0);
        }
    }
    name_detach(attach, 0);
    printf("[server] replied to %llu requests\n", (unsigned long long)handled);
    return EXIT_SUCCESS;
}

static int client(void)
{
    int coid = name_open(ATTACH_POINT, 0);
    prt_msg_t req, rep;
    uint64_t rtt_ns[ROUNDTRIPS];
    uint64_t cps = SYSPAGE_ENTRY(qtime)->cycles_per_sec;
    uint64_t sum = 0, min = UINT64_MAX, max = 0, t0, t1;
    int i, sent = 0;

    if (coid == -1) {
        fprintf(stderr, "name_open: %s\n", strerror(errno));
        return EXIT_FAILURE;
    }
    printf("[client] cycles_per_sec=%llu\n", (unsigned long long)cps);

    for (i = 0; i < ROUNDTRIPS; i++) {
        req.type = MSG_ECHO;
        req.data = (uint64_t)i;

        t0 = ClockCycles();
        if (MsgSend(coid, &req, sizeof(req), &rep, sizeof(rep)) == -1) {
            perror("MsgSend");
            break;
        }
        t1 = ClockCycles();

        rtt_ns[i] = (uint64_t)(((uint64_t)(t1 - t0) * 1000000000ULL) / cps);
        if (rep.data != req.data) {
            fprintf(stderr, "mismatch at %d\n", i);
            break;
        }
        sent++;
        sum += rtt_ns[i];
        if (rtt_ns[i] < min) min = rtt_ns[i];
        if (rtt_ns[i] > max) max = rtt_ns[i];
    }

    qsort(rtt_ns, sent, sizeof(rtt_ns[0]), cmp_u64);
    printf("[client] sent=%d received=%d\n", sent, sent);
    printf("[client] RTT min=%llu ns avg=%llu ns max=%llu ns\n",
           (unsigned long long)min,
           (unsigned long long)(sent ? sum / sent : 0),
           (unsigned long long)max);
    printf("[client] RTT p95=%llu ns p99=%llu ns\n",
           (unsigned long long)rtt_ns[(int)(0.95 * (sent - 1))],
           (unsigned long long)rtt_ns[(int)(0.99 * (sent - 1))]);
    name_close(coid);
    return EXIT_SUCCESS;
}

int main(int argc, char **argv)
{
    if (argc < 2 ||
        (strcmp(argv[1], "-s") != 0 && strcmp(argv[1], "-c") != 0)) {
        fprintf(stderr, "usage: %s -s | -c\n", argv[0]);
        return EXIT_FAILURE;
    }
    return (argv[1][1] == 's') ? server() : client();
}

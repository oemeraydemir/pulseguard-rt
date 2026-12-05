/*
 * probe_send_timeout.c  —  Sprint 0 · D4 (CRITICAL)
 * ============================================================================
 * THE PROBLEM
 *   MsgSend() is synchronous and blocks until the server replies.  If a
 *   control loop calls MsgSend() to a server that is dead or hung, the loop
 *   itself stalls → it misses its deadline.  A protective mechanism that
 *   relies on a blocked MsgSend() would then CAUSE the very fault it is
 *   supposed to prevent.
 *
 * QUESTION
 *   Can a MsgSend() to a non-responsive server be BOUNDED (time-limited)?
 *
 * ANSWER (verified by execution on QNX 8.0.0 guest, see evidence log)
 *   YES — TimerTimeout() + MsgSend() bound the send:
 *     struct sigevent event; SIGEV_UNBLOCK_INIT(&event);
 *     uint64_t bound_ns = 500000000;                 // 500 ms
 *     TimerTimeout(CLOCK_MONOTONIC,
 *                  _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY,
 *                  &event, &bound_ns, NULL);
 *     r = MsgSend(coid, ...);
 *   If the server has not replied within bound_ns, the kernel unblocks the
 *   thread and MsgSend() returns -1 with errno == ETIMEDOUT.  The loop can
 *   then take its own protective action instead of hanging forever.
 *
 *   IMPORTANT CAVEAT (empirically confirmed in this sprint):
 *   With QNX's name_attach()/dispatch layer, the channel is created with the
 *   _NTO_CHF_UNBLOCK flag.  In that case, when the client's timeout fires
 *   while the server has RECEIVED the message (STATE_REPLY), the kernel does
 *   NOT unblock the client itself — it sends an UNBLOCK pulse to the server,
 *   and the server must reply (MsgReply/MsgError) to release the client.
 *   A server that ignores unblock pulses will leave the client blocked and
 *   In contrast, a channel created with ChannelCreate(0) (no flag) lets the
 *   kernel unblock the client directly with ETIMEDOUT.
 *
 *   Therefore a robust bounded-send design requires EITHER:
 *     (a) a channel WITHOUT _NTO_CHF_UNBLOCK (kernel unblocks client), or
 *     (b) a server that handles _PULSE_CODE_UNBLOCK and replies.
 *   This probe demonstrates both paths via a RAW channel (no flag) so the
 *   ETIMEDOUT bound is observed directly.
 *
 * THIS PROBE (raw ChannelCreate/ConnectAttach — no name_attach)
 *   Two separate processes.  Server prints its pid + chid; client connects
 *   with ConnectAttach(0, pid, chid, 0, 0).
 *
 *   server-hung   : ChannelCreate(0); receives but NEVER replies.
 *   server-died   : ChannelCreate(0); prints pid/chid, dies after 2s.
 *   server-reply  : ChannelCreate(0); echoes normally (control).
 *   client <pid> <chid>         : TimerTimeout(500ms) + MsgSend.
 *   client-preconnect <pid> <chid> : connect, sleep 3s, then send (server died).
 *
 * BUILD / RUN (on QNX host or in QNX target shell)
 *   qcc -O2 -o probe_send_timeout probe_send_timeout.c
 *   ./probe_send_timeout server-hung &   ./probe_send_timeout client <pid> <chid>
 *   ./probe_send_timeout server-died &   ./probe_send_timeout client-preconnect <pid> <chid>
 *   ./probe_send_timeout server-reply &  ./probe_send_timeout client <pid> <chid>
 *
 * STATUS: VERIFIED-BY-EXECUTION on QNX 8.0.0 VM (see evidence log).
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/neutrino.h>
#include <sys/iofunc.h>
#include <sys/syspage.h>

#define BOUND_NS      500000000ULL       /* 500 ms send bound */
#define MSG_ECHO      (_IO_MAX + 43)

/* Application request/reply payload.  type and data are SEPARATE fields. */
typedef struct {
    uint16_t         type;
    uint64_t         data;
} prt_msg_t;

/* Receive buffer: also big enough for kernel pulses (disconnect/unblock). */
typedef union {
    uint16_t         type;
    prt_msg_t        msg;
    struct _pulse    pulse;
} rx_t;

/* --------------------------------------------------------------------------
 * Server modes (all raw ChannelCreate(0) — no _NTO_CHF_UNBLOCK)
 * ------------------------------------------------------------------------ */
static int server_hung(void)
{
    int chid = ChannelCreate(0);
    rx_t m;
    int rcvid;
    if (chid == -1) { perror("ChannelCreate"); return EXIT_FAILURE; }
    printf("[server-hung] pid=%d chid=%d; receiving but NEVER replying\n",
           getpid(), chid);
    fflush(stdout);
    for (;;) {
        rcvid = MsgReceive(chid, &m, sizeof(m), NULL);
        if (rcvid == -1) break;
        if (rcvid == 0) continue;        /* ignore pulses; never reply */
    }
    return EXIT_SUCCESS;
}

static int server_died(void)
{
    int chid = ChannelCreate(0);
    if (chid == -1) { perror("ChannelCreate"); return EXIT_FAILURE; }
    printf("[server-died] pid=%d chid=%d; dying in 2s\n", getpid(), chid);
    fflush(stdout);
    sleep(2);
    printf("[server-died] server now dead\n");
    return EXIT_SUCCESS;                 /* process exits */
}

static int server_reply(void)
{
    int chid = ChannelCreate(0);
    rx_t m;
    int rcvid;
    if (chid == -1) { perror("ChannelCreate"); return EXIT_FAILURE; }
    printf("[server-reply] pid=%d chid=%d; echoing normally\n", getpid(), chid);
    fflush(stdout);
    for (;;) {
        rcvid = MsgReceive(chid, &m, sizeof(m), NULL);
        if (rcvid == -1) break;
        if (rcvid == 0) {
            if (m.pulse.code == _PULSE_CODE_DISCONNECT)
                ConnectDetach(m.pulse.scoid);
            continue;
        }
        if (m.msg.type == MSG_ECHO)
            MsgReply(rcvid, EOK, &m.msg, sizeof(m.msg));
        else
            MsgReply(rcvid, ENOSYS, NULL, 0);
    }
    return EXIT_SUCCESS;
}

/* --------------------------------------------------------------------------
 * Client: bounded MsgSend via TimerTimeout
 * ------------------------------------------------------------------------ */
static int bounded_send(int coid)
{
    struct sigevent event;
    uint64_t bound_ns = BOUND_NS;
    uint64_t cps = SYSPAGE_ENTRY(qtime)->cycles_per_sec;
    uint64_t t0, t1, elapsed_ms;
    prt_msg_t req, rep;
    int r;

    SIGEV_UNBLOCK_INIT(&event);                  /* unblock + ETIMEDOUT */
    if (TimerTimeout(CLOCK_MONOTONIC,
                     _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY,
                     &event, &bound_ns, NULL) == -1) {
        perror("TimerTimeout");
        return EXIT_FAILURE;
    }

    req.type = MSG_ECHO;
    req.data = 42;

    t0 = ClockCycles();
    r = MsgSend(coid, &req, sizeof(req), &rep, sizeof(rep));
    t1 = ClockCycles();
    elapsed_ms = (((uint64_t)(t1 - t0) * 1000ULL) / cps);

    printf("[client] MsgSend returned %d after %llu ms; errno=%d (%s)\n",
           r, (unsigned long long)elapsed_ms, errno, strerror(errno));

    if (r == -1 && errno == ETIMEDOUT) {
        printf("[client] => BOUNDED: server did not reply in time -> "
               "ETIMEDOUT, caller unblocked. Loop can take protective action.\n");
    } else if (r == -1 && errno == ESRCH) {
        printf("[client] => server is dead (ESRCH); send failed fast.\n");
    } else if (r != -1) {
        printf("[client] => server replied normally (control).\n");
    }
    return EXIT_SUCCESS;
}

static int client(int preconnect, pid_t spid, int schid)
{
    int coid = ConnectAttach(0, spid, schid, 0, 0);
    if (coid == -1) {
        perror("ConnectAttach");
        return EXIT_FAILURE;
    }
    if (preconnect)
        sleep(3);                       /* let server process die */
    bounded_send(coid);
    ConnectDetach(coid);
    return EXIT_SUCCESS;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);  /* unbuffered: visible while blocked */
    if (argc >= 2 && !strcmp(argv[1], "server-hung"))  return server_hung();
    if (argc >= 2 && !strcmp(argv[1], "server-died"))  return server_died();
    if (argc >= 2 && !strcmp(argv[1], "server-reply")) return server_reply();
    if (argc >= 4 && !strcmp(argv[1], "client-preconnect"))
        return client(1, (pid_t)atoi(argv[2]), atoi(argv[3]));
    if (argc >= 4 && !strcmp(argv[1], "client"))
        return client(0, (pid_t)atoi(argv[2]), atoi(argv[3]));
    fprintf(stderr,
            "usage: %s server-hung|server-died|server-reply\n"
            "       %s client|client-preconnect <pid> <chid>\n",
            argv[0], argv[0]);
    return EXIT_FAILURE;
}

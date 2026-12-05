/*
 * probe_pulse.c  —  Sprint 0 · D2
 * ============================================================================
 * PURPOSE
 *   Prove pulse IPC between TWO SEPARATE OS PROCESSES (not two threads).
 *   Each process is a distinct compiled binary run from the shell.
 *
 *   Sender  (run with -c): opens the server by NAME (name_open), sends
 *                         PULSE_COUNT pulses, then sends a final "done"
 *                         message so the server knows when to stop.
 *   Receiver (run with -s): registers a NAME (name_attach), receives pulses
 *                         (rcvid == 0) and the final "done" message.
 *
 *   Both counts MUST be visible in the output: sender prints how many it
 *   sent; receiver prints how many it received.  Loss shows as a mismatch.
 *
 * BUILD (compile ONCE; run two processes)
 *   qcc -O2 -o probe_pulse probe_pulse.c
 *   ./probe_pulse -s &          # receiver in background
 *   ./probe_pulse -c            # sender
 *
 * QNX IPC in 10 lines
 *   - name_attach() makes a channel reachable by a string name under
 *     /dev/name/local/; the returned structure carries the channel ID chid.
 *   - name_open() resolves that name into a connection ID (coid).
 *   - MsgSendPulse() is a non-blocking, low-payload send (no reply expected).
 *   - MsgReceive() returns 0 when the received object is a pulse (never
 *     reply to a pulse); returns a positive rcvid for a real message.
 *
 * STATUS: source authored against documented QNX 8.0 signatures.  Output
 *   below is NOT real execution — label with VERIFIED-BY-EXECUTION once run.
 */

#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <string.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>

#define ATTACH_POINT  "prt_pulse"        /* name in /dev/name/local/       */
#define PULSE_COUNT   500                /* pulses the sender will send    */
#define MSG_DONE      (_IO_MAX + 41)     /* custom message type (> _IO_MAX)*/

/*
 * Messages the app handles.  Every real QNX server must give its receive
 * buffer a first field that classifies the message type; we also MUST make
 * the union big enough to hold a struct _pulse (the kernel delivers
 * disconnect/unblock pulses into this same buffer).
 */
typedef union {
    uint16_t         type;               /* always first                      */
    int              payload;            /* payload of our "done" message     */
    struct _pulse    pulse;              /* kernel-delivered pulses           */
} prt_msg_t;

/* --------------------------------------------------------------------------
 * Server / receiver process
 * ------------------------------------------------------------------------ */
static int server(void)
{
    name_attach_t *attach;
    prt_msg_t msg;
    int rcvid;
    long received = 0;

    /* Register our named channel.  NULL => no pre-made dispatch handle. */
    attach = name_attach(NULL, ATTACH_POINT, 0);
    if (attach == NULL) {
        perror("name_attach");
        return EXIT_FAILURE;
    }

    printf("[server] attached name '%s' chid=%d\n", ATTACH_POINT, attach->chid);

    for (;;) {
        rcvid = MsgReceive(attach->chid, &msg, sizeof(msg), NULL);
        if (rcvid == -1) {
            perror("MsgReceive");
            break;
        }
        if (rcvid == 0) {               /* rcvid 0 => it was a pulse      */
            if (msg.pulse.code == _PULSE_CODE_DISCONNECT) {
                /* A client detached (or died).  Free its connection. */
                ConnectDetach(msg.pulse.scoid);
            } else if (msg.pulse.code == _PULSE_CODE_MINAVAIL + 1) {
                received++;              /* our sender's app pulse          */
            }
            continue;
        }
        /* A real message.  Only our own MSG_DONE type is expected. */
        if (msg.type == MSG_DONE) {
            printf("[server] received=%ld pulses (sender said %d)\n",
                   received, PULSE_COUNT);
            MsgReply(rcvid, EOK, NULL, 0);
            break;
        }
        MsgReply(rcvid, ENOSYS, NULL, 0);  /* reject anything unknown      */
    }

    name_detach(attach, 0);
    return EXIT_SUCCESS;
}

/* --------------------------------------------------------------------------
 * Client / sender process
 * ------------------------------------------------------------------------ */
static int client(void)
{
    int coid;
    int i;
    prt_msg_t msg;

    /* Resolve the server by name into a connection ID (coid). */
    coid = name_open(ATTACH_POINT, 0);
    if (coid == -1) {
        fprintf(stderr, "name_open(%s) failed: %s\n",
                ATTACH_POINT, strerror(errno));
        return EXIT_FAILURE;
    }

    printf("[client] connected to '%s' coid=%d\n", ATTACH_POINT, coid);

    /* Send the pulses.  MsgSendPulse never blocks; it just enqueues. */
    for (i = 0; i < PULSE_COUNT; i++) {
        if (MsgSendPulse(coid, -1, _PULSE_CODE_MINAVAIL + 1, i) == -1) {
            perror("MsgSendPulse");
            break;
        }
    }

    /* Tell the server we are done; it prints its count and exits. */
    msg.type = MSG_DONE;
    if (MsgSend(coid, &msg, sizeof(msg), NULL, 0) == -1) {
        perror("MsgSend(done)");
    }

    printf("[client] sent=%d pulses\n", i);
    name_close(coid);
    return EXIT_SUCCESS;
}

int main(int argc, char **argv)
{
    if (argc < 2 ||
        (strcmp(argv[1], "-s") != 0 && strcmp(argv[1], "-c") != 0)) {
        fprintf(stderr, "usage: %s -s | -c   (-s=server, -c=client)\n",
                argv[0]);
        return EXIT_FAILURE;
    }
    return (argv[1][1] == 's') ? server() : client();
}

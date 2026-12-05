/*
 * server.c — QNX 8.0 named-service request/reply server (minimal example).
 *
 * Demonstrates:
 *   - publishing a named service via name_attach() (visible under
 *     /dev/name/local/<name>);
 *   - receiving a FIXED-SIZE request with MsgReceive();
 *   - replying with MsgReply().
 *
 * Build (on the host, with the QNX SDP toolchain on PATH):
 *   qcc -O2 -Wall -o server server.c
 *
 * Run (on the QNX guest):
 *   ./server                       # then, in another shell: ./client
 *
 * The client sends a struct prt_req_t { op, a, b }. The server computes:
 *   op 0 -> a + b
 *   op 1 -> a - b
 *   op 2 -> a * b
 *   op 3 -> a / b  (status 0 on success, 1 on divide-by-zero)
 * and replies with struct prt_resp_t { status, result }.
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <signal.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>

/* ---- fixed-size wire messages ---- */
typedef struct {
    uint32_t op;    /* operation selector            */
    int32_t  a;     /* operand 1                     */
    int32_t  b;     /* operand 2                     */
} prt_req_t;

typedef struct {
    int32_t  status;    /* 0 = ok, non-zero = error  */
    int32_t  result;    /* computed value             */
} prt_resp_t;

/*
 * The receive buffer must be large enough to hold either a client request or
 * a kernel pulse.  A struct _pulse is larger than prt_req_t on this target.
 * Receiving into a smaller buffer makes MsgReceive() spuriously fail with
 * EFAULT when a pulse arrives -- exactly the failure this example fixes.
 */
typedef union {
    prt_req_t      req;    /* client request (sizeof(prt_req_t) bytes) */
    struct _pulse  pulse;  /* kernel pulse (sizeof(struct _pulse) bytes) */
} prt_pkt_t;

#define PRT_SVC_NAME "prt_demo.svc"

static volatile sig_atomic_t g_stop = 0;

static void on_sig(int sig) {
    (void)sig;
    g_stop = 1;
}

static int compute(const prt_req_t *req, prt_resp_t *resp) {
    resp->status = 0;
    resp->result = 0;
    switch (req->op) {
    case 0: resp->result = req->a + req->b; break;
    case 1: resp->result = req->a - req->b; break;
    case 2: resp->result = req->a * req->b; break;
    case 3:
        if (req->b == 0) {
            resp->status = 1;              /* divide by zero */
            return 0;
        }
        resp->result = req->a / req->b;
        break;
    default:
        resp->status = 2;                  /* unknown op */
        break;
    }
    return 0;
}

int main(void) {
    name_attach_t *attach;
    prt_pkt_t     pkt;
    prt_resp_t    resp;
    int           rcvid;
    int           msg_count = 0;
    int           exit_status = EXIT_SUCCESS;

    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);

    /* Publish the named service: create a channel and register /dev/name/local/<name>.
     * Passing NULL as the dispatch pointer is fine for a plain receive loop.
     *
     * Note on the third argument: in QNX 8.0 the `flags` argument of
     * name_attach() is unused and does NOT configure channel flags.  The
     * channel created internally by name_attach() is built with disconnect and
     * unblock notification already enabled (_NTO_CHF_DISCONNECT /
     * _NTO_CHF_COID_DISCONNECT / _NTO_CHF_UNBLOCK), so we pass 0 here. */
    attach = name_attach(NULL, PRT_SVC_NAME, 0);
    if (attach == NULL) {
        perror("name_attach");
        return EXIT_FAILURE;
    }
    printf("[server] attached '%s' chid=%d\n", PRT_SVC_NAME, attach->chid);

    while (!g_stop) {
        /* Receive into a buffer sized for either a fixed-size request or a
         * kernel pulse.  MsgReceive() returns 0 for a pulse and a positive
         * rcvid for a pending client message.  Receiving into a buffer too
         * small to hold a full struct _pulse makes the call fail with EFAULT
         * when a pulse arrives -- exactly the failure this fix removes. */
        rcvid = MsgReceive(attach->chid, &pkt, sizeof(pkt), NULL);
        if (rcvid == -1) {
            int err = errno;   /* capture immediately */

            if (err == EINTR) {
                /* A signal interrupted the receive; if it was our shutdown
                 * signal (SIGINT/SIGTERM), exit the loop cleanly. */
                if (g_stop) break;
                continue;
            }

            if (err == EFAULT) {
                /* With a pulse-sized buffer this is a genuine error (e.g. an
                 * invalid or non-writable buffer address), NOT a benign client
                 * disconnect.  Never swallow it silently: report and abort. */
                fprintf(stderr,
                        "[server] Fatal: MsgReceive() failed with EFAULT "
                        "(bad receive-buffer address); buffer=%zu bytes, "
                        "struct _pulse=%zu bytes. Aborting.\n",
                        sizeof(pkt), sizeof(struct _pulse));
                exit_status = EXIT_FAILURE;
                break;
            }

            /* Any other receive error: the channel cannot be served safely. */
            fprintf(stderr, "[server] MsgReceive() failed: %s (errno=%d)\n",
                    strerror(err), err);
            exit_status = EXIT_FAILURE;
            break;
        }

        if (rcvid == 0) {
            /* A pulse arrived (not a client message). */
            const struct _pulse *p = &pkt.pulse;

            if (p->code == _PULSE_CODE_DISCONNECT) {
                /* A client detached (name_close / ConnectDetach, or exited).
                 * This pulse carries the SERVER-side connection ID in
                 * `scoid`; release our end of that connection with
                 * ConnectDetach() so the connection id is not leaked.
                 *
                 * NOTE: this is NOT _PULSE_CODE_COIDDEATH, which is the
                 * reverse direction (delivered to a client when the server
                 * side of its connection dies).  Do not treat them alike. */
                int rc = ConnectDetach(p->scoid);
                if (rc == -1) {
                    int e = errno;   /* capture immediately */
                    fprintf(stderr,
                            "[server] ConnectDetach(%d) failed: %s (errno=%d)\n",
                            p->scoid, strerror(e), e);
                } else {
                    printf("[server] client disconnected: released connection "
                           "id %d (ConnectDetach ok)\n", p->scoid);
                }
                continue;
            }
            if (p->code == _PULSE_CODE_UNBLOCK) {
                /* A client unblocked its pending send (e.g. after a timeout).
                 * No local cleanup applies here -- do NOT ConnectDetach for an
                 * UNBLOCK pulse.  Benign because we always reply promptly. */
                continue;
            }
            printf("[server] ignoring unhandled pulse code=%d\n", p->code);
            continue;
        }

        /* Normal client request message. */
        compute(&pkt.req, &resp);
        msg_count++;

        printf("[server] req #%d op=%u a=%d b=%d -> status=%d result=%d\n",
               msg_count, pkt.req.op, pkt.req.a, pkt.req.b,
               resp.status, resp.result);

        /* Reply to the client that sent this message. */
        if (MsgReply(rcvid, EOK, &resp, sizeof(resp)) == -1) {
            perror("MsgReply");
        }
    }

    name_detach(attach, 0);
    printf("[server] shut down after %d request(s)\n", msg_count);
    return exit_status;
}

/*
 * client.c — QNX 8.0 named-service request/reply client (minimal example).
 *
 * Demonstrates:
 *   - connecting to a named service via name_open();
 *   - sending a FIXED-SIZE request and receiving a reply with MsgSend().
 *
 * Build (on the host, with the QNX SDP toolchain on PATH):
 *   qcc -O2 -Wall -o client client.c
 *
 * Run (on the QNX guest, after starting ./server):
 *   ./client
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>

/* ---- mirrors the server's fixed-size wire messages ---- */
typedef struct {
    uint32_t op;
    int32_t  a;
    int32_t  b;
} prt_req_t;

typedef struct {
    int32_t  status;
    int32_t  result;
} prt_resp_t;

#define PRT_SVC_NAME "prt_demo.svc"

static void run_request(int coid, uint32_t op, int32_t a, int32_t b) {
    prt_req_t req;
    prt_resp_t resp;
    ssize_t    n;

    memset(&req, 0, sizeof(req));
    memset(&resp, 0, sizeof(resp));
    req.op = op;
    req.a  = a;
    req.b  = b;

    /* Send the fixed-size request and block for a fixed-size reply. */
    n = MsgSend(coid, &req, sizeof(req), &resp, sizeof(resp));
    if (n == -1) {
        perror("MsgSend");
        return;
    }
    if (resp.status == 0) {
        printf("[client] %u: %d %s %d = %d\n",
               op, a, op == 0 ? "+" : (op == 1 ? "-" : (op == 2 ? "*" : "/")),
               b, resp.result);
    } else {
        printf("[client] %u: error status=%d\n", op, resp.status);
    }
}

int main(void) {
    int coid;

    /* Connect to the named service.  Returns a connection ID (coid). */
    coid = name_open(PRT_SVC_NAME, 0);
    if (coid == -1) {
        perror("name_open");
        fprintf(stderr, "[client] is the server running? (name_attach '%s')\n",
                PRT_SVC_NAME);
        return EXIT_FAILURE;
    }
    printf("[client] connected to '%s' coid=%d\n", PRT_SVC_NAME, coid);

    run_request(coid, 0, 20, 7);   /* add  */
    run_request(coid, 1, 20, 7);   /* sub  */
    run_request(coid, 2, 6, 7);    /* mul  */
    run_request(coid, 3, 20, 5);   /* div  */
    run_request(coid, 3, 20, 0);   /* div by zero -> status 1 */
    run_request(coid, 9, 1, 1);    /* unknown op -> status 2  */

    name_close(coid);   /* alternative: ConnectDetach(coid) */
    printf("[client] done\n");
    return EXIT_SUCCESS;
}

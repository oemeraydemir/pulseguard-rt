/*
 * t_hung_cell.c — Task 5.6 test harness: an UNRESPONSIVE virtual cell.
 * ============================================================================
 * Attaches to the same named channel as virtual_cell ("prt_cell") and RECEIVES
 * incoming messages but NEVER replies.  This simulates a cell that is present
 * (name_open succeeds, the bridge gets a live coid) yet hangs in processing a
 * snapshot query.
 *
 * Purpose: exercise the bridge's bounded SENDER-side IPC timeout
 * (_NTO_TIMEOUT_SEND, 150 ms armed immediately before MsgSend in query_cell()).
 * When this harness absorbs a PRT_QUERY_CELL_STATE request without replying,
 * the bridge's MsgSend must time out (~150 ms) rather than block forever, and
 * the bridge must report plc_data_available=false while leaving the protective
 * telemetry (protective_state, stale) fully intact (requirement 5.6 #3/#4).
 *
 * BUILD (host cross-compile):
 *   qcc -O2 -Wall -Wextra -o t_hung_cell t_hung_cell.c
 *
 * USAGE:
 *   t_hung_cell          # run on the QNX guest (occupies prt_cell)
 */

#include <stdio.h>
#include <unistd.h>
#include <errno.h>
#include <sys/dispatch.h>
#include "../src/prt_proto.h"

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);   /* unbuffered so each absorbed msg logs */
    name_attach_t *att = name_attach(NULL, PRT_CELL_NAME, 0);
    if (!att) {
        perror("name_attach(prt_cell)");
        return 1;
    }
    printf("[hung] attached to '%s' — receiving but never replying\n",
           PRT_CELL_NAME);

    for (;;) {
        struct _msg_info info;
        char buf[1024];
        int rcvid = MsgReceive(att->chid, buf, sizeof buf, &info);
        if (rcvid == -1) {
            continue;
        }
        if (rcvid == 0) {
            /* Pulse.  Handle UNBLOCK cooperatively so a client whose bounded
             * send+reply timeout fires (e.g. the bridge after the fix) is
             * actually released — this models a slow-but-cooperative peer
             * (the real cell/manager handle _PULSE_CODE_UNBLOCK the same way). */
            struct _pulse *pp = (struct _pulse *)buf;
            if (pp->code == _PULSE_CODE_UNBLOCK) {
                int crcvid = (int)pp->value.sival_int;
                MsgError(crcvid, ETIMEDOUT);
                printf("[hung] unblock rcvid=%d -> ETIMEDOUT\n", crcvid);
            }
            continue;
        }
        printf("[hung] rcvid=%d pid=%d msg=%u bytes — absorbed (no reply)\n",
               rcvid, info.pid, info.msglen);
        /* intentionally NO MsgReply(): the sender's send+reply timeout must fire */
    }

    return 0;
}

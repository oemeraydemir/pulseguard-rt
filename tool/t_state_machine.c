/*
 * t_state_machine.c — deterministic STATE-MACHINE ordering test for
 * safe_state_manager (Sprint 1.5.1).
 *
 * It drives a running safe_state_manager entirely over its named channel
 * (PROTECT / CLEAR pulses, carrying a fault sequence number) plus SIGUSR1
 * for RESET.  The caller (shell driver) inspects the manager's log for the
 * RESET ACCEPTED / RESET REJECTED verdict.
 *
 * Usage:  t_state_machine <manager_pid> <case 1..4>
 *
 *   case 1 : PROTECT A(seq1) -> CLEAR A(seq1) -> PROTECT B(seq2) -> RESET
 *            (expect REJECTED: the CLEAR A observation must be invalidated
 *             by the newer PROTECT B)
 *   case 2 : PROTECT B(seq2) -> CLEAR B(seq2) -> RESET
 *            (expect ACCEPTED: CLEAR associated with the active fault)
 *   case 3 : PROTECT B(seq2) -> stale CLEAR A(seq1) -> RESET
 *            (expect REJECTED: stale CLEAR must not authorize RESET)
 *   case 4 : CLEAR(seq1) with NO active fault -> PROTECT B(seq2) -> RESET
 *            (expect REJECTED: the orphan CLEAR must not authorize a future
 *             RESET)
 *
 * Post-RESET (Sprint 1.5.2) cases — verify the persistent high-water mark
 * survives RESET:
 *   case 7 : PROTECT 13 -> CLEAR 13 -> RESET(ACCEPTED) -> stale PROTECT 12
 *            -> RESET => REJECTED (stale pre-RESET seq must NOT be re-
 *            accepted after RESET)
 *   case 8 : PROTECT 13 -> CLEAR 13 -> RESET(ACCEPTED) -> duplicate
 *            PROTECT 13 -> RESET => REJECTED (duplicate of the pre-RESET
 *            high-water mark must NOT be re-accepted)
 *   case 9 : PROTECT 13 -> CLEAR 13 -> RESET(ACCEPTED) -> PROTECT 14
 *            -> CLEAR 14 -> RESET => ACCEPTED (a genuinely NEWER seq is
 *            still accepted after RESET)
 *
 * BUILD (host cross-compile):  qcc -O2 -o t_state_machine t_state_machine.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <errno.h>
#include <time.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "../src/prt_proto.h"

static void nap_ms(long ms)
{
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}

static void send_pulse(int coid, int code, uint32_t fseq, uint8_t reason)
{
    long v = (long)prt_fault_pack(fseq, reason);
    int rc = MsgSendPulse(coid, -1, code, v);
    printf("[t] %s fault_seq=%u reason=%u -> rc=%d errno=%d\n",
           (code == PRT_PULSE_PROTECT) ? "PROTECT" : "CLEAR",
           fseq, reason, rc, rc == -1 ? errno : 0);
}

static void do_reset(pid_t mgr_pid)
{
    int rc = kill(mgr_pid, SIGUSR1);
    printf("[t] RESET(SIGUSR1) -> rc=%d\n", rc);
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);   /* unbuffered transcript */
    if (argc < 3) {
        fprintf(stderr, "usage: %s <manager_pid> <case 1..9>\n", argv[0]);
        return EXIT_FAILURE;
    }
    pid_t mgr_pid = (pid_t)atoi(argv[1]);
    int tc = atoi(argv[2]);

    int coid = name_open(PRT_SAFE_NAME, 0);
    if (coid == -1) {
        fprintf(stderr, "[t] name_open(%s) failed: %s\n",
                PRT_SAFE_NAME, strerror(errno));
        return EXIT_FAILURE;
    }
    printf("[t] connected to '%s' coid=%d; mgr pid=%d; case=%d\n",
           PRT_SAFE_NAME, coid, (int)mgr_pid, tc);

    switch (tc) {
    case 1: /* PROTECT A -> CLEAR A -> PROTECT B -> RESET => REJECTED */
        send_pulse(coid, PRT_PULSE_PROTECT, 1, PRT_REASON_MISSED_HB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 1, PRT_REASON_MISSED_HB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_PROTECT, 2, PRT_REASON_OOB);
        nap_ms(300);
        do_reset(mgr_pid);
        break;
    case 2: /* PROTECT B -> CLEAR B -> RESET => ACCEPTED */
        send_pulse(coid, PRT_PULSE_PROTECT, 2, PRT_REASON_OOB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 2, PRT_REASON_OOB);
        nap_ms(300);
        do_reset(mgr_pid);
        break;
    case 3: /* PROTECT B -> stale CLEAR A -> RESET => REJECTED */
        send_pulse(coid, PRT_PULSE_PROTECT, 2, PRT_REASON_OOB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 1, PRT_REASON_MISSED_HB);
        nap_ms(300);
        do_reset(mgr_pid);
        break;
    case 4: /* orphan CLEAR (no fault) -> PROTECT B -> RESET => REJECTED */
        send_pulse(coid, PRT_PULSE_CLEAR, 1, PRT_REASON_MISSED_HB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_PROTECT, 2, PRT_REASON_OOB);
        nap_ms(300);
        do_reset(mgr_pid);
        break;
    case 5: /* PROTECT 12 -> CLEAR 12 -> PROTECT 13 -> stale PROTECT 12
              * -> RESET => REJECTED (stale seq 12 must not replace active 13;
              * CLEAR 12 was already invalidated by PROTECT 13) */
        send_pulse(coid, PRT_PULSE_PROTECT, 12, PRT_REASON_MISSED_HB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 12, PRT_REASON_MISSED_HB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_PROTECT, 13, PRT_REASON_OOB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_PROTECT, 12, PRT_REASON_MISSED_HB); /* stale */
        nap_ms(300);
        do_reset(mgr_pid);
        break;
    case 6: /* PROTECT 13 -> duplicate PROTECT 13 -> CLEAR 13 -> RESET
              * => ACCEPTED (duplicate is ignored, does not disturb the valid
              * observation path) */
        send_pulse(coid, PRT_PULSE_PROTECT, 13, PRT_REASON_OOB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_PROTECT, 13, PRT_REASON_OOB); /* duplicate */
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 13, PRT_REASON_OOB);
        nap_ms(300);
        do_reset(mgr_pid);
        break;
    case 7: /* PROTECT 13 -> CLEAR 13 -> RESET(ACCEPTED) -> stale PROTECT 12
              * -> RESET => REJECTED (high-water 13 persists across RESET) */
        send_pulse(coid, PRT_PULSE_PROTECT, 13, PRT_REASON_OOB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 13, PRT_REASON_OOB);
        nap_ms(300);
        do_reset(mgr_pid);            /* ACCEPTED -> NORMAL, high-water stays 13 */
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_PROTECT, 12, PRT_REASON_MISSED_HB); /* stale */
        nap_ms(300);
        do_reset(mgr_pid);            /* REJECTED (no active fault) */
        break;
    case 8: /* PROTECT 13 -> CLEAR 13 -> RESET(ACCEPTED) -> duplicate PROTECT 13
              * -> RESET => REJECTED (duplicate of pre-RESET high-water) */
        send_pulse(coid, PRT_PULSE_PROTECT, 13, PRT_REASON_OOB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 13, PRT_REASON_OOB);
        nap_ms(300);
        do_reset(mgr_pid);            /* ACCEPTED -> NORMAL, high-water stays 13 */
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_PROTECT, 13, PRT_REASON_OOB); /* duplicate */
        nap_ms(300);
        do_reset(mgr_pid);            /* REJECTED (no active fault) */
        break;
    case 9: /* PROTECT 13 -> CLEAR 13 -> RESET(ACCEPTED) -> PROTECT 14
              * -> CLEAR 14 -> RESET => ACCEPTED (newer 14 accepted) */
        send_pulse(coid, PRT_PULSE_PROTECT, 13, PRT_REASON_OOB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 13, PRT_REASON_OOB);
        nap_ms(300);
        do_reset(mgr_pid);            /* ACCEPTED -> NORMAL, high-water stays 13 */
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_PROTECT, 14, PRT_REASON_OOB);
        nap_ms(300);
        send_pulse(coid, PRT_PULSE_CLEAR, 14, PRT_REASON_OOB);
        nap_ms(300);
        do_reset(mgr_pid);            /* ACCEPTED (14 > 13, valid clear) */
        break;
    default:
        fprintf(stderr, "[t] unknown case %d\n", tc);
        name_close(coid);
        return EXIT_FAILURE;
    }

    nap_ms(200);
    name_close(coid);
    printf("[t] case %d done\n", tc);
    return EXIT_SUCCESS;
}

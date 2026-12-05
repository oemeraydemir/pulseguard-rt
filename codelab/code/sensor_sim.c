/*
 * sensor_sim.c — PulseGuard RT Codelab: periodic sensor / heartbeat generator.
 * ============================================================================
 *   sensor_sim  --heartbeat pulses-->  rt_controller
 *
 * Behavior
 *   - Opens the controller's named channel (prt_ctl) and, every period, sends
 *     a NON-BLOCKING heartbeat pulse (MsgSendPulse) carrying a packed 32-bit
 *     payload: sequence | status | sensor value (see prt_proto.h).
 *   - Deterministic fault injection (command-line, so the demo needs no manual
 *     typing at an unpredictable moment):
 *       -f MS : stop sending heartbeats after MS ms (sensor dropout).
 *       -o MS : send an out-of-bounds sensor value after MS ms (0xFF, valid
 *               bit cleared).
 *       -r MS : restore normal heartbeats after MS ms (used to show that the
 *               safe state stays LATCHED after the sensor recovers).
 *       -d MS : auto-stop after MS ms (clean shutdown).
 *   - Clean termination: SIGTERM/SIGINT, or -d auto-stop.
 *
 * BUILD (host cross-compile)
 *   qcc -O2 -o sensor_sim sensor_sim.c
 *
 * This is an educational adaptation of the production sensor_sim.c.  It is
 * standalone: it depends only on prt_proto.h in this directory.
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
#include "prt_proto.h"

static volatile sig_atomic_t g_stop = 0;
static void on_signal(int sig) { (void)sig; g_stop = 1; }

static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s [options]\n"
        "  -n NAME         controller named channel (default %s)\n"
        "  -p MS           heartbeat period in ms (default %d)\n"
        "  -f MS           fault-after-ms: stop sending heartbeats after MS\n"
        "  -o MS           out-of-bounds-after-ms: send bad value after MS\n"
        "  -r MS           resume-after-ms: restore normal heartbeats after MS\n"
        "  -d MS           duration-ms: auto-stop after MS (default 0 = run until killed)\n"
        "  -h              this help\n",
        prog, PRT_CTL_NAME, PRT_DEFAULT_PERIOD_MS);
}

int main(int argc, char **argv)
{
    /* Unbuffered stdout: log lines are visible in real time even when the
     * process is killed (slay) with its output redirected to a file. */
    setvbuf(stdout, NULL, _IONBF, 0);

    const char *ctl_name = PRT_CTL_NAME;
    long period_ms = PRT_DEFAULT_PERIOD_MS;
    long fault_after_ms = -1, oob_after_ms = -1, resume_after_ms = -1;
    long duration_ms = 0;
    int opt;

    while ((opt = getopt(argc, argv, "n:p:f:o:r:d:h")) != -1) {
        switch (opt) {
        case 'n': ctl_name = optarg; break;
        case 'p': period_ms = atol(optarg); break;
        case 'f': fault_after_ms = atol(optarg); break;
        case 'o': oob_after_ms = atol(optarg); break;
        case 'r': resume_after_ms = atol(optarg); break;
        case 'd': duration_ms = atol(optarg); break;
        default: usage(argv[0]); return EXIT_FAILURE;
        }
    }
    if (period_ms <= 0) { fprintf(stderr, "period must be > 0\n"); return EXIT_FAILURE; }

    {
        struct sigaction sa; memset(&sa, 0, sizeof sa);
        sa.sa_handler = on_signal;
        sigaction(SIGTERM, &sa, NULL);
        sigaction(SIGINT,  &sa, NULL);
    }

    int coid = name_open(ctl_name, 0);
    if (coid == -1) {
        fprintf(stderr, "[sim] name_open(%s) failed: %s\n",
                ctl_name, strerror(errno));
        return EXIT_FAILURE;
    }
    printf("[sim] connected to controller '%s' coid=%d; period=%ldms\n",
           ctl_name, coid, period_ms);
    printf("[sim] fault_after=%ldms oob_after=%ldms resume_after=%ldms duration=%ldms\n",
           fault_after_ms, oob_after_ms, resume_after_ms, duration_ms);

    struct timespec target;
    if (clock_gettime(CLOCK_MONOTONIC, &target) == -1) {
        perror("clock_gettime"); return EXIT_FAILURE;
    }
    uint64_t start_ms = prt_now_ms();

    uint16_t seq = 0;
    int dropped = 0, oob = 0, sent = 0;
    int injected_fault = 0, injected_oob = 0;   /* one-shot injection flags */
    uint64_t last_print = 0;

    for (;;) {
        if (g_stop) break;

        uint64_t now_ms = prt_now_ms();
        uint64_t elapsed_ms = now_ms - start_ms;

        if (duration_ms > 0 && elapsed_ms >= (uint64_t)duration_ms) {
            printf("[sim] duration reached, stopping cleanly\n");
            break;
        }

        /* --- deterministic fault injection transitions -------------------- */
        /* Each injection fires exactly once.  `resume` permanently clears the
         * injected condition (so it never re-fires). */
        if (!injected_fault && fault_after_ms >= 0 &&
            elapsed_ms >= (uint64_t)fault_after_ms) {
            injected_fault = 1;
            dropped = 1;
            printf("[sim] *** FAULT INJECT: sensor dropout at %llu ms\n",
                   (unsigned long long)elapsed_ms);
        }
        if (!injected_oob && oob_after_ms >= 0 &&
            elapsed_ms >= (uint64_t)oob_after_ms) {
            injected_oob = 1;
            oob = 1;
            printf("[sim] *** FAULT INJECT: out-of-bounds value at %llu ms\n",
                   (unsigned long long)elapsed_ms);
        }
        if (resume_after_ms >= 0 && elapsed_ms >= (uint64_t)resume_after_ms) {
            if (dropped || oob) {
                printf("[sim] *** resume: sensor healthy again at %llu ms\n",
                       (unsigned long long)elapsed_ms);
            }
            dropped = 0;
            oob = 0;
        }

        /* --- send the heartbeat ------------------------------------------ */
        if (dropped) {
            /* simulate trip: send nothing.  seq does NOT advance. */
            if (elapsed_ms - last_print >= 500) {
                printf("[sim] (no heartbeat sent — dropout active)\n");
                last_print = elapsed_ms;
            }
        } else {
            uint8_t val = (oob) ? (uint8_t)PRT_SENSOR_OOB
                                 : (uint8_t)(seq % (PRT_SENSOR_VALUE_MAX + 1));
            uint8_t status = (oob) ? 0u : PRT_STATUS_VALID;
            if (!prt_hb_valid(seq, status, val)) {
                fprintf(stderr, "[sim] WARNING: prt_hb_valid failed — seq=%u "
                        "status=%u val=%u; heartbeat not sent\n",
                        seq, status, val);
            } else {
                uint32_t packed = prt_hb_pack(seq, status, val);
                if (MsgSendPulse(coid, -1, PRT_PULSE_HEARTBEAT,
                                 (long)packed) == -1) {
                    fprintf(stderr, "[sim] MsgSendPulse failed: %s\n",
                            strerror(errno));
                    break;
                }
                sent++;
                if (oob)
                    printf("[sim] hb seq=%u t=%llums val=OOB(0x%02X)\n",
                           seq, (unsigned long long)elapsed_ms, val);
                else
                    printf("[sim] hb seq=%u t=%llums val=%u\n",
                           seq, (unsigned long long)elapsed_ms, val);
                if (seq == 0x7FFF) {
                    fprintf(stderr, "[sim] WARNING: seq exhausted (0x7FFF); "
                            "not wrapping. Heartbeats will be rejected as "
                            "duplicates until restart.\n");
                } else {
                    seq++;             /* monotonic sequence advance */
                }
            }
        }

        /* --- absolute periodic schedule -------------------------------- */
        target.tv_nsec += (long)(period_ms * 1000000L);
        while (target.tv_nsec >= 1000000000L) {
            target.tv_nsec -= 1000000000L;
            target.tv_sec++;
        }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
    }

    printf("[sim] done: sent=%d heartbeat pulses\n", sent);
    name_close(coid);
    return EXIT_SUCCESS;
}

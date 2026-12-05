/*
 * safe_state_manager.c — PulseGuard RT Codelab: independent safe-state
 * authority for the protective path.
 * ============================================================================
 *   rt_controller --PROTECT/CLEAR pulses--> safe_state_manager
 *
 * State machine (explicit, latched):
 *   NORMAL  ->  SAFE_STATE_ACTIVE   (on first valid PROTECT pulse)
 *             ->  RESET_REJECTED     (a RESET attempted while the fault
 *                                     condition is still active)
 *
 * Observation vs. action (strict separation + freshness):
 *   - CLEAR pulses are OBSERVATION only.  They set the internal
 *     `condition_cleared` flag (the controller has seen the cause go away)
 *     and refresh `last_clear_ms`.  They NEVER change the state machine.
 *   - Each fault event carries a fault sequence number (see prt_proto.h).
 *     A CLEAR is accepted as an observation ONLY when its fault sequence
 *     matches the currently active fault; a stale/duplicate/mismatched CLEAR
 *     is ignored and cannot authorize RESET.
 *   - Every newly accepted PROTECT (a first fault, or a NEWER fault) resets
 *     `condition_cleared` and `last_clear_ms` so a previously CLEAR can never
 *     authorize RESET for the newer fault.
 *   - A PROTECT is accepted as a new fault only when its fault seq is
 *     STRICTLY greater than the manager's persistent high-water mark
 *     `highest_fault_seq` (monotonic check).  The high-water mark is NEVER
 *     reset by RESET: it survives the RESET for the lifetime of the manager
 *     process, so a stale/duplicate PROTECT from a previous fault episode is
 *     still rejected AFTER a RESET, while a genuinely newer fault is
 *     accepted.  Equal => duplicate (ignored); lower => stale (rejected,
 *     state unchanged).
 *   - RESET is the ONLY ACTION that may transition out of the latched safe
 *     state, and only when the observation confirms the clear:
 *     `state == SAFE_STATE_ACTIVE && condition_cleared`.  Otherwise it is
 *     rejected and the state remains latched.
 *
 * Simplification vs production: the production manager also commands a
 * virtual actuator (SAFE_STOP / RESUME) and waits for the actuator's ACK
 * before releasing the latch.  This educational version OMITS the actuator
 * handshake: RESET returns to NORMAL directly once the clear is observed.
 * This is a deliberate, documented simplification — it does NOT model the
 * actuator acknowledgement and must never be read as proof of a physical
 * stop.  See codelab/README.md for the full simplification list.
 *
 * BUILD (host cross-compile)
 *   qcc -O2 -o safe_state_manager safe_state_manager.c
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

typedef enum {
    ST_NORMAL = 0,
    ST_SAFE_ACTIVE,
    ST_RESET_REJECTED      /* event/response; the machine never persists here */
} state_t;

static volatile sig_atomic_t g_reset_requested = 0;
static void on_reset(int sig) { (void)sig; g_reset_requested = 1; }

static const char *reason_str(long code)
{
    switch (code) {
    case PRT_REASON_MISSED_HB: return "MISSED_HEARTBEAT";
    case PRT_REASON_OOB:       return "OUT_OF_BOUNDS_SENSOR";
    default:                   return "UNKNOWN";
    }
}

static const char *state_str(state_t s)
{
    switch (s) {
    case ST_NORMAL:         return "NORMAL";
    case ST_SAFE_ACTIVE:    return "SAFE_STATE_ACTIVE";
    case ST_RESET_REJECTED: return "RESET_REJECTED";
    }
    return "?";
}

static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s [options]\n"
        "  -n NAME   our named channel (default %s)\n"
        "  -p MS     poll period in ms (default 50)\n"
        "  -h        this help\n",
        prog, PRT_SAFE_NAME);
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);   /* unbuffered: robust log capture */

    const char *safe_name = PRT_SAFE_NAME;
    long period_ms = 50;
    int opt;
    while ((opt = getopt(argc, argv, "n:p:h")) != -1) {
        switch (opt) {
        case 'n': safe_name = optarg; break;
        case 'p': period_ms = atol(optarg); break;
        default: usage(argv[0]); return EXIT_FAILURE;
        }
    }
    if (period_ms <= 0) { fprintf(stderr, "period must be > 0\n"); return EXIT_FAILURE; }

    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_reset;
    sigaction(SIGUSR1, &sa, NULL);      /* EXPLICIT RESET trigger: kill -USR1 */

    name_attach_t *attach = name_attach(NULL, safe_name, 0);
    if (!attach) { perror("name_attach"); return EXIT_FAILURE; }
    printf("[safe] attached '%s' chid=%d; state machine armed\n", safe_name, attach->chid);

    /* non-blocking receive */
    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t zero = 0;

    state_t state = ST_NORMAL;
    int fault_active = 0;        /* a protective fault is latched (set on PROTECT) */
    int condition_cleared = 0;   /* OBSERVATION: controller saw the cause clear (CLEAR) */
    uint64_t last_clear_ms = 0;  /* timestamp of the most recent CLEAR observation */
    long last_reason = 0;
    uint32_t active_fault_seq = 0; /* fault id of the currently active fault (0=none) */
    uint32_t highest_fault_seq = 0; /* persistent high-water mark; survives RESET */
    uint64_t start_ms = prt_now_ms();
    unsigned long tick = 0;

    struct timespec target;
    if (clock_gettime(CLOCK_MONOTONIC, &target) == -1) {
        perror("clock_gettime"); return EXIT_FAILURE;
    }

    for (;;) {
        uint64_t elapsed_ms = prt_now_ms() - start_ms;
        tick++;

        /* Handle a pending explicit RESET at the TOP of the iteration so it
         * gets its own fresh timestamp, independent of any pulse that may
         * have arrived in the previous iteration. */
        if (g_reset_requested) {
            g_reset_requested = 0;
            printf("[safe] RESET requested at %llu ms (tick %lu; state=%s; "
                   "last_CLEAR_obs=%llu ms)\n",
                   (unsigned long long)elapsed_ms, tick, state_str(state),
                   (unsigned long long)last_clear_ms);
            if (state == ST_NORMAL) {
                printf("[safe] reset: already NORMAL, nothing to clear\n");
            } else {
                /* RESET is the ONLY trigger permitted to attempt a transition
                 * out of the latched safe state.  It succeeds ONLY if the
                 * controller has first OBSERVED the cause as clear
                 * (condition_cleared == true).  A CLEAR pulse alone never
                 * changes the state machine. */
                if (condition_cleared) {
                    state = ST_NORMAL;
                    fault_active = 0;
                    condition_cleared = 0;
                    last_clear_ms = 0;
                    active_fault_seq = 0;
                    /* NOTE: highest_fault_seq is INTENTIONALLY preserved here.
                     * It survives RESET for the manager's lifetime, so
                     * post-RESET stale/duplicate PROTECTs are still rejected. */
                    printf("[safe] RESET ACCEPTED -> NORMAL (condition cleared; "
                           "high-water %u unchanged)\n", highest_fault_seq);
                } else {
                    printf("[safe] RESET REJECTED: condition still active (%s) "
                           "- staying latched in %s (fault seq %u)\n",
                           reason_str(last_reason), state_str(ST_SAFE_ACTIVE),
                           active_fault_seq);
                    state = ST_RESET_REJECTED;
                    state = ST_SAFE_ACTIVE;   /* remain latched */
                }
            }
        }

        /* Drain all currently-queued pulses.  The receive timeout is RE-ARMED
         * before EVERY receive so we never block indefinitely between sparse
         * pulses; and each pulse is stamped with its OWN arrival time (honest
         * evidence) rather than the loop's single top-of-iteration value. */
        for (;;) {
            if (TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                             &ublk, &zero, NULL) == -1) {
                perror("TimerTimeout(receive)"); goto out;
            }
            struct _pulse p; int rcvid;
            rcvid = MsgReceive(attach->chid, &p, sizeof(p), NULL);
            if (rcvid == -1) break;         /* no (more) queued pulse -> done */
            uint64_t el = prt_now_ms() - start_ms;
            if (rcvid == 0) {
                if (p.code == _PULSE_CODE_DISCONNECT) {
                    ConnectDetach(p.scoid);
                    continue;
                }
                if (p.code == PRT_PULSE_PROTECT) {
                    uint32_t fseq; uint8_t freason;
                    if (prt_fault_unpack((uint32_t)p.value.sival_int,
                                         &fseq, &freason) != 0) {
                        fprintf(stderr, "[safe] WARNING: invalid PROTECT/CLEAR "
                                "wire value 0x%08X — ignored\n",
                                (unsigned)p.value.sival_int);
                    } else {
                        /* Monotonic freshness check.  A PROTECT is accepted as
                         * a NEW fault only when its seq is STRICTLY greater
                         * than the manager's persistent high-water mark
                         * `highest_fault_seq`.  The high-water mark is NOT
                         * reset by RESET, so post-RESET stale/duplicate
                         * PROTECTs from an earlier fault episode are still
                         * rejected, while a genuinely newer fault is accepted.
                         * Equal => duplicate (ignored); lower => stale
                         * (rejected, state unchanged). */
                        if (fseq > highest_fault_seq) {
                            /* Newly accepted fault event: invalidate any
                             * previous CLEAR observation so it can never
                             * authorize RESET for this newer fault.  Advance
                             * the high-water mark. */
                            state = ST_SAFE_ACTIVE;
                            fault_active = 1;
                            condition_cleared = 0;
                            last_clear_ms = 0;
                            active_fault_seq = fseq;
                            highest_fault_seq = fseq;
                            last_reason = (long)freason;
                            printf("[safe] *** SAFE STATE ACTIVATED: %s (fault "
                                   "seq %u; high-water %u) at %llu ms (tick %lu)\n",
                                   reason_str(last_reason), fseq,
                                   highest_fault_seq,
                                   (unsigned long long)el, tick);
                        } else if (fseq == highest_fault_seq) {
                            printf("[safe] duplicate PROTECT ignored (fault seq "
                                   "%u; high-water %u; state=%s)\n",
                                   fseq, highest_fault_seq, state_str(state));
                        } else {
                            printf("[safe] REJECTED: stale PROTECT seq %u at %llu "
                                   "ms (tick %lu) - high-water mark %u; state "
                                   "unchanged (%s)\n",
                                   fseq, (unsigned long long)el, tick,
                                   highest_fault_seq, state_str(state));
                        }
                    }
                } else if (p.code == PRT_PULSE_CLEAR) {
                    /* CLEAR is an OBSERVATION only.  It records that the
                     * controller saw the condition clear, and only when it is
                     * demonstrably associated with the CURRENTLY ACTIVE fault
                     * (fault seq matches).  It NEVER changes the state machine.
                     * Stale/duplicate/mismatched CLEAR pulses are ignored. */
                    uint32_t fseq; uint8_t freason;
                    if (prt_fault_unpack((uint32_t)p.value.sival_int,
                                         &fseq, &freason) != 0) {
                        fprintf(stderr, "[safe] WARNING: invalid PROTECT/CLEAR "
                                "wire value 0x%08X — ignored\n",
                                (unsigned)p.value.sival_int);
                    } else if (state != ST_NORMAL && fault_active &&
                               fseq == active_fault_seq) {
                        condition_cleared = 1;
                        last_clear_ms = el;
                        printf("[safe] CLEAR observed at %llu ms (tick %lu) "
                               "- fault seq %u matches active fault; "
                               "condition_cleared=true; state UNCHANGED (%s)\n",
                               (unsigned long long)el, tick, fseq,
                               state_str(state));
                    } else {
                        printf("[safe] CLEAR ignored (tick %lu): no active "
                               "fault or stale/mismatched fault seq %u "
                               "(active %u; state=%s)\n",
                               tick, fseq, active_fault_seq, state_str(state));
                    }
                } else {
                    printf("[safe] unknown pulse code=%d\n", p.code);
                }
            }
        }

        target.tv_nsec += (long)(period_ms * 1000000L);
        while (target.tv_nsec >= 1000000000L) {
            target.tv_nsec -= 1000000000L;
            target.tv_sec++;
        }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
    }

out:
    printf("[safe] exiting\n");
    name_detach(attach, 0);
    return EXIT_SUCCESS;
}

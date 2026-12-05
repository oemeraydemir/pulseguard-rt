/*
 * rt_controller.c — PulseGuard RT Codelab: periodic watchdog and fault
 * detector for the protective path.
 * ============================================================================
 *   sensor_sim --heartbeat pulses--> rt_controller --PROTECT pulse-->
 *                                                safe_state_manager
 *
 * Architecture (two threads):
 *   - A RECEIVER thread does a BOUNDED MsgReceive() (TimerTimeout, refreshed
 *     every RECEIVER_LIVE_PERIOD_MS) and records the latest raw sensor sample
 *     into a small mutex-protected structure.  Blocking MsgReceive is the
 *     pulse-delivery mechanism; the receive is bounded so the thread also
 *     refreshes a liveness timestamp even when no heartbeats are arriving.
 *   - The MAIN thread runs the required ABSOLUTE periodic loop
 *     (clock_nanosleep + TIMER_ABSTIME + CLOCK_MONOTONIC), copies the WHOLE
 *     shared struct in one locked snapshot (so it can never read a
 *     half-updated sample), validates it, checks receiver-thread liveness,
 *     runs the watchdog, and (on fault) sends a NON-BLOCKING PROTECT pulse
 *     to safe_state_manager.
 *
 * Watchdog (no false positives):
 *   - Arms only after the FIRST valid heartbeat (avoids a startup race).
 *   - Counts CONSECUTIVE ticks with no new valid heartbeat; only when this
 *     reaches `watchdog_miss` (default 3) is a missed-heartbeat fault
 *     declared.  A single delayed scheduling interval never triggers it.
 *   - Duplicate/stale sequence numbers are rejected (not counted as valid).
 *
 * Latching:
 *   - On fault the controller latches its OWN fault state and stays latched
 *     even if the sensor recovers.  When healthy heartbeats resume it sends
 *     a CLEAR pulse so safe_state_manager knows the *condition* is clear
 *     (the manager still requires an explicit RESET).
 *   - If safe_state_manager is unavailable, the controller still latches
 *     locally and reports the failed notification.
 *
 * BUILD (host cross-compile):  qcc -O2 -o rt_controller rt_controller.c
 *
 * Educational adaptation of the production rt_controller.c; standalone, it
 * depends only on prt_proto.h in this directory.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <time.h>
#include <pthread.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "prt_proto.h"

/* --- shared receiver state ---------------------------------------------- */
/* All fields are written by the receiver thread and read by the watchdog
 * (main) thread, always under `lock`.  The watchdog copies the whole struct
 * in one locked snapshot, so it can never observe a half-updated state. */
typedef struct {
    pthread_mutex_t lock;
    unsigned   sample_pending;   /* 1 when a new raw sample is available     */
    uint16_t   seq;              /* raw sequence of latest sample            */
    uint8_t    val;              /* raw sensor value of latest sample        */
    uint8_t    status;           /* raw status byte of latest sample         */
    uint64_t   arrival_ms;       /* monotonic ms when it arrived             */
    uint64_t   last_live_ms;     /* receiver liveness: refreshed each cycle  */
} hb_state_t;

/* Receiver-thread liveness thresholds.  The receiver refreshes last_live_ms
 * at least every RECEIVER_LIVE_PERIOD_MS; the watchdog declares the receiver
 * dead if no refresh is seen within RECEIVER_DEAD_MS. */
#define RECEIVER_LIVE_PERIOD_MS   500
#define RECEIVER_DEAD_MS          1500

static hb_state_t g_hb;

static void hb_init(void)
{
    pthread_mutex_init(&g_hb.lock, NULL);
    g_hb.sample_pending = 0;
}

/* Receiver thread: bounded MsgReceive, stash the latest raw sample.  The
 * receive is bounded (RECEIVER_LIVE_PERIOD_MS) so the thread wakes up
 * periodically even when no heartbeats are arriving and refreshes its
 * liveness timestamp for the watchdog.  Heartbeat pulses still wake it
 * early and are processed normally. */
static void *receiver_thread(void *arg)
{
    int chid = *(int *)arg;
    struct _pulse p;
    int rcvid;
    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t rcv_timeout_ns = (uint64_t)RECEIVER_LIVE_PERIOD_MS * 1000000u;
    for (;;) {
        /* Refresh liveness unconditionally each cycle. */
        pthread_mutex_lock(&g_hb.lock);
        g_hb.last_live_ms = prt_now_ms();
        pthread_mutex_unlock(&g_hb.lock);

        if (TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE,
                         &ublk, &rcv_timeout_ns, NULL) == -1) {
            perror("TimerTimeout(receive)"); break;
        }
        rcvid = MsgReceive(chid, &p, sizeof(p), NULL);
        if (rcvid == -1) continue;   /* timed out: no message this interval */

        if (rcvid != 0) { MsgReply(rcvid, ENOSYS, NULL, 0); continue; }
        if (p.code == _PULSE_CODE_DISCONNECT) {
            ConnectDetach(p.scoid);
            printf("[ctl] sensor disconnected (DISCONNECT pulse)\n");
            continue;
        }
        if (p.code != PRT_PULSE_HEARTBEAT) continue;

        uint16_t seq; uint8_t status, val;
        prt_hb_unpack((uint32_t)p.value.sival_int, &seq, &status, &val);
        pthread_mutex_lock(&g_hb.lock);
        g_hb.seq = seq;
        g_hb.status = status;
        g_hb.val = val;
        g_hb.arrival_ms = prt_now_ms();
        g_hb.sample_pending = 1;
        pthread_mutex_unlock(&g_hb.lock);
    }
    return NULL;
}

static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s [options]\n"
        "  -n NAME   our named channel (default %s)\n"
        "  -s NAME   safe_state_manager named channel (default %s)\n"
        "  -p MS     loop period in ms (default 50)\n"
        "  -m N      watchdog: consecutive empty polls to fault (default %d)\n"
        "  -h        this help\n",
        prog, PRT_CTL_NAME, PRT_SAFE_NAME, PRT_DEFAULT_WATCHDOG_MISS);
}

/* Send a PROTECT/CLEAR pulse to safe_state_manager; retries the connection.
 * Never blocks.  Returns 0 on success, -1 on failure (caller keeps its
 * local latch either way). */
static int notify(int *safe_coid, const char *safe_name,
                  int code, long val, const char *what)
{
    if (*safe_coid == -1) {
        *safe_coid = name_open(safe_name, 0);
        if (*safe_coid == -1) {
            printf("[ctl] %s FAILED: safe_state_manager unavailable (%s) — "
                   "protection remains latched locally\n",
                   what, strerror(errno));
            return -1;
        }
        printf("[ctl] (re)connected to safe_state_manager coid=%d\n", *safe_coid);
    }
    if (MsgSendPulse(*safe_coid, -1, code, val) == -1) {
        printf("[ctl] %s FAILED: MsgSendPulse errno=%d (%s) — "
               "protection remains latched locally\n", what, errno, strerror(errno));
        return -1;
    }
    printf("[ctl] sent %s pulse\n", what);
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);   /* unbuffered: robust log capture */

    const char *ctl_name = PRT_CTL_NAME;
    const char *safe_name = PRT_SAFE_NAME;
    long period_ms = 50;
    long watchdog_miss = PRT_DEFAULT_WATCHDOG_MISS;
    int opt;
    while ((opt = getopt(argc, argv, "n:s:p:m:h")) != -1) {
        switch (opt) {
        case 'n': ctl_name = optarg; break;
        case 's': safe_name = optarg; break;
        case 'p': period_ms = atol(optarg); break;
        case 'm': watchdog_miss = atol(optarg); break;
        default: usage(argv[0]); return EXIT_FAILURE;
        }
    }
    if (period_ms <= 0 || watchdog_miss <= 0) {
        fprintf(stderr, "period and watchdog_miss must be > 0\n");
        return EXIT_FAILURE;
    }

    name_attach_t *attach = name_attach(NULL, ctl_name, 0);
    if (!attach) { perror("name_attach"); return EXIT_FAILURE; }
    printf("[ctl] attached '%s' chid=%d; period=%ldms watchdog_miss=%ld\n",
           ctl_name, attach->chid, period_ms, watchdog_miss);

    hb_init();

    pthread_t th;
    if (pthread_create(&th, NULL, receiver_thread, &attach->chid) != 0) {
        perror("pthread_create"); return EXIT_FAILURE;
    }

    int safe_coid = name_open(safe_name, 0);
    if (safe_coid == -1)
        printf("[ctl] WARN: safe_state_manager '%s' not present yet (%s); "
               "will retry on each notify\n", safe_name, strerror(errno));

    uint16_t expected_seq = 0;
    int misses = 0;
    int fault_latched = 0;
    int condition_clear = 0;
    int first_hb_seen = 0;
    uint32_t fault_seq = 0;      /* per-fault-instance id (for PROTECT/CLEAR) */
    uint8_t latched_reason = 0;  /* reason of the currently latched fault    */
    uint64_t start_ms = prt_now_ms();

    struct timespec target;
    if (clock_gettime(CLOCK_MONOTONIC, &target) == -1) {
        perror("clock_gettime"); return EXIT_FAILURE;
    }

    for (;;) {
        uint64_t elapsed_ms = prt_now_ms() - start_ms;
        int got_valid_this_tick = 0;

        /* Read a consistent ATOMIC snapshot of the receiver's state under the
         * mutex (a single copy -> the watchdog can never see a half-updated
         * struct).  Then consume the pending sample, if any. */
        uint16_t sseq = 0; uint8_t sval = 0, sstatus = 0;
        int have = 0;
        uint64_t last_live = 0;
        pthread_mutex_lock(&g_hb.lock);
        {
            hb_state_t snap = g_hb;   /* one consistent snapshot */
            have = snap.sample_pending;
            sseq = snap.seq; sval = snap.val; sstatus = snap.status;
            last_live = snap.last_live_ms;
            g_hb.sample_pending = 0;
        }
        pthread_mutex_unlock(&g_hb.lock);

        /* --- receiver-thread liveness ------------------------------------ */
        /* Detects whether the receiver thread has died/crashed: it refreshes
         * last_live_ms at least every RECEIVER_LIVE_PERIOD_MS; if it goes
         * silent beyond RECEIVER_DEAD_MS it is presumed dead. */
        {
            static int rec_dead_reported = 0;
            uint64_t now_ms = prt_now_ms();
            int dead = (last_live != 0) &&
                       (now_ms - last_live) > RECEIVER_DEAD_MS;
            if (dead && !rec_dead_reported) {
                printf("[ctl] WARN: receiver thread appears DEAD "
                       "(no live update for %llu ms)\n",
                       (unsigned long long)(now_ms - last_live));
                rec_dead_reported = 1;
            } else if (!dead) {
                rec_dead_reported = 0;
            }
        }

        if (have) {
            if (sseq != expected_seq) {
                printf("[ctl] reject heartbeat seq=%u (expected %u) — "
                       "duplicate/stale\n", sseq, expected_seq);
            } else {
                int oob = (sval > PRT_SENSOR_VALUE_MAX) ||
                          !(sstatus & PRT_STATUS_VALID);
                if (oob) {
                    printf("[ctl] FAULT DETECTED: out-of-bounds value=%u "
                           "seq=%u at %llu ms\n", sval, sseq,
                           (unsigned long long)elapsed_ms);
                    expected_seq = sseq + 1;
                    if (!fault_latched) {
                        fault_latched = 1;
                        condition_clear = 0;
                        if (fault_seq == 0x00FFFFFF) {
                            fprintf(stderr, "[ctl] WARNING: fault_seq exhausted "
                                    "(0x00FFFFFF); not wrapping. New faults will "
                                    "be rejected until restart.\n");
                        } else {
                            fault_seq++;
                        }
                        latched_reason = PRT_REASON_OOB;
                        uint32_t packed = prt_fault_pack(fault_seq, latched_reason);
                        if (packed == PRT_FAULT_PACK_INVALID) {
                            fprintf(stderr, "[ctl] BUG: prt_fault_pack returned "
                                    "invalid — fault_seq=%u reason=%u\n",
                                    fault_seq, latched_reason);
                        } else {
                            notify(&safe_coid, safe_name, PRT_PULSE_PROTECT,
                                   (long)packed, "PROTECT(OOB)");
                        }
                    }
                } else {
                    expected_seq = sseq + 1;
                    got_valid_this_tick = 1;
                    first_hb_seen = 1;
                    printf("[ctl] hb ok seq=%u val=%u at %llu ms\n",
                           sseq, sval, (unsigned long long)elapsed_ms);
                    if (fault_latched && !condition_clear) {
                        condition_clear = 1;
                        printf("[ctl] Local fault remains latched despite "
                               "sensor recovery - sending CLEAR "
                               "(independence; not returning to normal)\n");
                        uint32_t packed = prt_fault_pack(fault_seq, latched_reason);
                        if (packed == PRT_FAULT_PACK_INVALID) {
                            fprintf(stderr, "[ctl] BUG: prt_fault_pack returned "
                                    "invalid — fault_seq=%u reason=%u\n",
                                    fault_seq, latched_reason);
                        } else {
                            notify(&safe_coid, safe_name, PRT_PULSE_CLEAR,
                                   (long)packed, "CLEAR");
                        }
                    }
                }
            }
        }

        /* --- watchdog accounting ------------------------------------------ */
        /* Arms only after the first heartbeat; a delayed scheduling interval
         * never triggers a fault — only `watchdog_miss` CONSECUTIVE empty
         * polls do. */
        if (!got_valid_this_tick && !fault_latched && first_hb_seen) {
            misses++;
            if (misses >= watchdog_miss) {
                printf("[ctl] FAULT DETECTED: missed %ld consecutive heartbeats "
                       "(watchdog) at %llu ms\n", watchdog_miss,
                       (unsigned long long)elapsed_ms);
                fault_latched = 1;
                condition_clear = 0;
                if (fault_seq == 0x00FFFFFF) {
                    fprintf(stderr, "[ctl] WARNING: fault_seq exhausted "
                            "(0x00FFFFFF); not wrapping. New faults will "
                            "be rejected until restart.\n");
                } else {
                    fault_seq++;
                }
                latched_reason = PRT_REASON_MISSED_HB;
                {
                    uint32_t packed = prt_fault_pack(fault_seq, latched_reason);
                    if (packed == PRT_FAULT_PACK_INVALID) {
                        fprintf(stderr, "[ctl] BUG: prt_fault_pack returned "
                                "invalid — fault_seq=%u reason=%u\n",
                                fault_seq, latched_reason);
                    } else {
                        notify(&safe_coid, safe_name, PRT_PULSE_PROTECT,
                               (long)packed, "PROTECT(missed-hb)");
                    }
                }
            }
        } else if (got_valid_this_tick) {
            misses = 0;
        }

        /* --- absolute periodic schedule ----------------------------------- */
        target.tv_nsec += (long)(period_ms * 1000000L);
        while (target.tv_nsec >= 1000000000L) {
            target.tv_nsec -= 1000000000L;
            target.tv_sec++;
        }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
    }

    /* unreachable in practice (runs until killed) */
    return EXIT_SUCCESS;
}

/*
 * sensor_sim.c  —  PulseGuard RT · Sprint 1 · TASK 1
 * ============================================================================
 * Periodic sensor/heartbeat generator for the protective path.
 *
 *   sensor_sim  --heartbeat pulses-->  rt_controller
 *
 * Behavior
 *   - Opens the controller's named channel (prt_ctl) and, every period,
 *     sends a NON-BLOCKING heartbeat pulse (MsgSendPulse) carrying a packed
 *     32-bit payload: sequence number (16 bits) | status (8 bits) |
 *     sensor value (8 bits).  See prt_proto.h for the layout.
 *   - Deterministic fault injection (command-line, so the demo needs no
 *     manual typing at an unpredictable moment):
 *       --fault-after-ms N        : stop sending heartbeats after N ms
 *                                   (simulate sensor dropout).
 *       --out-of-bounds-after-ms N: send an out-of-bounds sensor value
 *                                   after N ms (value = 0xFF, valid bit
 *                                   cleared).
 *       --resume-after-ms N       : restore normal heartbeats after N ms
 *                                   (used to demonstrate that the safe
 *                                   state stays LATCHED after the sensor
 *                                   recovers).
 *   - Clean termination: SIGTERM/SIGINT, or --duration-ms auto-stop.
 *
 * BUILD (host cross-compile)
 *   qcc -O2 -o sensor_sim sensor_sim.c
 *
 * STATUS: Sprint 0-proven IPC (pulses, name_open) + new application logic.
 */

#include <stdio.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <errno.h>
#include <time.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "prt_proto.h"
#include "prt_hb_session.h"
#include "prt_rt.h"

static volatile sig_atomic_t g_stop = 0;
static void on_signal(int sig) { (void)sig; g_stop = 1; }

/* Minimum interval between per-heartbeat status log lines.  The heartbeat
 * itself is sent every period (default 100 ms); only the LOGGING is throttled,
 * so the periodic send path stays RT-safe.  1000 ms keeps observability while
 * removing ~10 blocking writes/sec from the critical loop. */
#define HB_LOG_PERIOD_MS 1000u

static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s [options]\n"
        "  -n NAME         controller named channel (default %s)\n"
        "  -p MS           heartbeat period in ms (default %d)\n"
        "  -e N           session epoch (0..31; default = pid & 0x1F)\n"
        "  -f MS           fault-after-ms: stop sending heartbeats after MS\n"
        "  -o MS           out-of-bounds-after-ms: send bad value after MS\n"
        "  -r MS           resume-after-ms: restore normal heartbeats after MS\n"
        "  -d MS           duration-ms: auto-stop after MS (default 0 = run until killed)\n"
        "  -h              this help\n",
        prog, PRT_CTL_NAME, PRT_DEFAULT_PERIOD_MS);
}

/* ---- epoch persistence helpers (node-local; see the comment at the call site for the limits) ----------------------- */
/* Parses exactly "<1-2 digits>\n" (or without the newline) with a value in 0..31.  Returns 1 ok, 0 missing, -1 corrupt. */
static int epoch_read(const char *path, int *out)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) return (errno == ENOENT) ? 0 : -1;
    char buf[16];
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return -1;                       /* empty file (e.g. interrupted write) */
    buf[n] = 0;
    int i = 0, v = 0, digits = 0;
    while (buf[i] >= '0' && buf[i] <= '9' && digits < 3) { v = v * 10 + (buf[i] - '0'); i++; digits++; }
    if (digits < 1 || digits > 2) return -1;
    if (buf[i] == '\n') i++;
    if (buf[i] != 0 || v > 31) return -1;
    *out = v;
    return 1;
}

/* Atomic replace: write <path>.tmp.<pid>, fsync, rename over <path>.  A crash leaves either the old or the new file. */
static int epoch_store(const char *path, uint8_t v)
{
    char tmp[300];
    snprintf(tmp, sizeof tmp, "%s.tmp.%ld", path, (long)getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return -1;
    char line[8];
    int len = snprintf(line, sizeof line, "%u\n", (unsigned)v);
    int ok = (write(fd, line, (size_t)len) == len) && (fsync(fd) == 0);
    if (close(fd) != 0) ok = 0;
    if (!ok || rename(tmp, path) != 0) { unlink(tmp); return -1; }
    return 0;
}

/* Serialises concurrent starts with an fcntl write lock on <path>.lock (released automatically if the holder dies, so a
 * crash cannot leave a stale lock).  Chooses and stores the epoch under the lock.  `keep` = 1: store *chosen as given
 * (explicit -e); keep = 0: chosen = (last+1) mod 32 when a valid last exists, else `fallback`.  Returns 1 if stored. */
static int epoch_update(const char *path, uint8_t fallback, int keep, uint8_t *chosen, const char **why)
{
    char lockp[300];
    snprintf(lockp, sizeof lockp, "%s.lock", path);
    int lfd = open(lockp, O_RDWR | O_CREAT, 0600);
    if (lfd < 0) { *why = "cannot open the epoch lock file"; if (!keep) *chosen = fallback; return 0; }
    struct flock fl;
    memset(&fl, 0, sizeof fl);
    fl.l_type = F_WRLCK; fl.l_whence = SEEK_SET;
    int locked = 0, tries;
    for (tries = 0; tries < 50 && !locked; tries++) {
        if (fcntl(lfd, F_SETLK, &fl) == 0) locked = 1; else usleep(20 * 1000);
    }
    if (!locked) { close(lfd); *why = "epoch lock busy for 1 s (concurrent start?); not persisting"; if (!keep) *chosen = fallback; return 0; }
    int last = -1;
    int rc = epoch_read(path, &last);
    if (rc < 0) *why = "epoch file is corrupt or unreadable (empty/partial/invalid value): ignored and rewritten";
    if (!keep) *chosen = (rc == 1) ? (uint8_t)((last + 1) & 0x1F) : fallback;
    int stored = (epoch_store(path, *chosen) == 0);
    if (!stored && !*why) *why = "epoch file could not be written";
    fl.l_type = F_UNLCK;
    (void)fcntl(lfd, F_SETLK, &fl);
    close(lfd);
    return stored;
}

int main(int argc, char **argv)
{
    /* Unbuffered stdout: log lines are visible in real time even when the
     * process is killed (slay) with its output redirected to a file. */
    setvbuf(stdout, NULL, _IONBF, 0);

    /* Opt-in real-time hardening (PRT_RT=1): mlockall + SCHED_FIFO at the
     * documented default priority for the sensor path (38).  Fail-soft: if
     * unset or refused, the process runs with baseline scheduling. */
    prt_rt_setup("sensor_sim", 38);

    const char *ctl_name = PRT_CTL_NAME;
    long period_ms = PRT_DEFAULT_PERIOD_MS;
    long epoch_override = -1;
    long fault_after_ms = -1, oob_after_ms = -1, resume_after_ms = -1;
    long duration_ms = 0;
    int opt;

    while ((opt = getopt(argc, argv, "n:p:e:f:o:r:d:h")) != -1) {
        switch (opt) {
        case 'n': ctl_name = optarg; break;
        case 'p': period_ms = atol(optarg); break;
        case 'e': epoch_override = atol(optarg); break;
        case 'f': fault_after_ms = atol(optarg); break;
        case 'o': oob_after_ms = atol(optarg); break;
        case 'r': resume_after_ms = atol(optarg); break;
        case 'd': duration_ms = atol(optarg); break;
        default: usage(argv[0]); return EXIT_FAILURE;
        }
    }
    if (period_ms <= 0) { fprintf(stderr, "period must be > 0\n"); return EXIT_FAILURE; }
    if (epoch_override > 31) {
        fprintf(stderr, "epoch must be 0..31\n"); return EXIT_FAILURE;
    }

    /* Session epoch: each process start is a new producer session.  Default
     * derives from the PID (so a legitimate restart almost always yields a
     * different epoch); -e forces a specific epoch for deterministic tests. */
    uint8_t sess_epoch = (epoch_override >= 0)
                            ? (uint8_t)epoch_override
                            : (uint8_t)(getpid() & 0x1F);
    /* Epoch collision avoidance WITHIN the existing heartbeat protocol (5-bit epoch; no wire change).  A restarted
     * producer that re-used the previous producer's epoch would look like a stale continuation of the old session.
     * The last epoch used on this node is remembered (see epoch_* helpers) and the next start takes (last+1) mod 32.
     * Limits, stated plainly: this is a node-local file, NOT a globally unique or permanent epoch (a reboot that clears
     * /tmp, a different node, or an unavailable file falls back to the PID-derived epoch).  Every fallback still fails
     * SAFE: a colliding epoch makes the controller see stale heartbeats -> missed-heartbeat latch, never silent success. */
    const char *epoch_file = NULL;          /* set only while persistence is active */
    {
        const char *ef = getenv("PRT_EPOCH_FILE");
        if (!ef || !ef[0]) ef = "/tmp/prt_sensor_epoch";
        uint8_t chosen = sess_epoch;
        int persisted = 0;
        const char *why = NULL;
        if (epoch_override >= 0) {
            /* explicit -e: honoured as is, but recorded so a following default start continues from it */
            persisted = epoch_update(ef, sess_epoch, 1, &chosen, &why);
        } else {
            persisted = epoch_update(ef, sess_epoch, 0, &chosen, &why);
            sess_epoch = chosen;
        }
        if (persisted) epoch_file = ef;
        if (why) fprintf(stderr, "[sim] epoch persistence note: %s\n", why);
        if (!persisted)
            fprintf(stderr, "[sim] WARNING: epoch persistence unavailable: residual 1/32 epoch collision with a previous "
                    "session is possible (fails safe: stale -> missed heartbeats -> latch)\n");
    }

    { /* block SIGPIPE so a dying controller doesn't kill us silently */
      struct sigaction sa; memset(&sa, 0, sizeof sa);
      sa.sa_handler = on_signal;
      sigaction(SIGTERM, &sa, NULL);
      sigaction(SIGINT,  &sa, NULL);
    }

    /* Lazy/deferred connection: the controller may not be up yet, or may be
     * restarted later; we connect on first send and re-connect on send
     * failure so the sensor survives controller (re)starts.  The connection
     * is treated as invalid on any send error (never reuses a dead coid). */
    int coid = -1;
    int conn_warned = 0;
    printf("[sim] session_epoch=%u fault_after=%ldms oob_after=%ldms "
           "resume_after=%ldms duration=%ldms\n",
           sess_epoch, fault_after_ms, oob_after_ms, resume_after_ms, duration_ms);

    struct timespec target;
    if (clock_gettime(CLOCK_MONOTONIC, &target) == -1) {
        perror("clock_gettime"); return EXIT_FAILURE;
    }
    uint64_t start_ms = prt_now_ms();

    uint16_t seq = 0;
    int dropped = 0, oob = 0, sent = 0;
    int injected_fault = 0, injected_oob = 0;   /* one-shot injection flags */
    int resumed = 0;                            /* one-shot resume transition */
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
        /* Resume is a ONE-SHOT transition: it clears whichever injected fault
         * is active AT the resume instant.  Using a `resumed` flag (rather
         * than re-clearing every iteration past resume) lets a LATER injected
         * fault (e.g. OOB after a dropout recovery) fire without being
         * clobbered by the previous resume. */
        if (!resumed && resume_after_ms >= 0 &&
            elapsed_ms >= (uint64_t)resume_after_ms) {
            resumed = 1;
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
            if (!prt_hb_valid(seq, status, val, sess_epoch)) {
                fprintf(stderr, "[sim] WARNING: prt_hb_valid failed — seq=%u "
                        "status=%u val=%u epoch=%u; heartbeat not sent\n",
                        seq, status, val, sess_epoch);
            } else {
                uint32_t packed = prt_hb_pack(seq, status, val, sess_epoch);
                if (coid == -1) {   /* deferred/lazy connect + reconnect */
                    coid = name_open(ctl_name, 0);
                    if (coid == -1) {
                        if (!conn_warned) {
                            fprintf(stderr, "[sim] name_open(%s) failed: %s "
                                    "(will keep retrying)\n",
                                    ctl_name, strerror(errno));
                            conn_warned = 1;
                        }
                        continue;   /* controller not up yet; try next tick */
                    }
                    conn_warned = 0;
                    printf("[sim] connected to controller '%s' coid=%d; "
                           "period=%ldms\n", ctl_name, coid, period_ms);
                }
                if (MsgSendPulse(coid, -1, PRT_PULSE_HEARTBEAT,
                                 (long)packed) == -1) {
                    fprintf(stderr, "[sim] MsgSendPulse failed: %s — "
                            "invalidating connection; will re-connect\n",
                            strerror(errno));
                    name_close(coid);
                    coid = -1;
                    continue;
                }
                sent++;
                /* Per-heartbeat logging is RATE-LIMITED.  Writing one unbuffered
                 * line per beat is a blocking syscall on the critical periodic
                 * path: on the live target it stretched beats (observed 157 ms
                 * against a 100 ms period) and produced catch-up bursts, one of
                 * which was coalesced away by the pulse queue and tripped the
                 * controller watchdog.  The heartbeat itself is never delayed by
                 * logging; a status line is emitted at most every HB_LOG_PERIOD_MS. */
                if (elapsed_ms - last_print >= HB_LOG_PERIOD_MS) {
                    last_print = elapsed_ms;
                    if (oob)
                        printf("[sim] hb epoch=%u seq=%u t=%llums val=OOB(0x%02X) (log throttled)\n",
                               sess_epoch, seq, (unsigned long long)elapsed_ms, val);
                    else
                        printf("[sim] hb epoch=%u seq=%u t=%llums val=%u (log throttled)\n",
                               sess_epoch, seq, (unsigned long long)elapsed_ms, val);
                }
                /* At seq exhaustion open a NEW session (epoch+1, seq=0) instead
                 * of freezing at 0x7FFF; see prt_hb_producer_advance(). */
                {
                    uint8_t prev_epoch = sess_epoch;
                    prt_hb_producer_advance(&sess_epoch, &seq);
                    if (sess_epoch != prev_epoch) {
                        printf("[sim] seq exhausted; new session epoch=%u "
                               "(was %u)\n", sess_epoch, prev_epoch);
                        if (epoch_file) {       /* keep the remembered epoch current so the NEXT start cannot collide */
                            uint8_t keep_v = sess_epoch;
                            const char *w2 = NULL;
                            if (!epoch_update(epoch_file, sess_epoch, 1, &keep_v, &w2))
                                fprintf(stderr, "[sim] WARNING: could not update the remembered epoch (%s)\n", w2 ? w2 : "write failed");
                        }
                    }
                }
            }
        }

        /* --- absolute periodic schedule (see Sprint 0 D1) ---------------- */
        /* If this iteration overran its slot (slow I/O, scheduling delay), the
         * absolute target is already in the past.  Advancing it by one period
         * would make clock_nanosleep return immediately and fire a CATCH-UP
         * BURST of beats a few ms apart.  QNX pulse queues keep at most one
         * pending pulse per (coid, code), so such a burst is coalesced into a
         * single delivery and the controller sees a gap -> false watchdog trip.
         * Resynchronise to "now" instead: missed beats are SKIPPED (not
         * replayed), so the cadence stays one beat per period. */
        target.tv_nsec += (long)(period_ms * 1000000L);
        while (target.tv_nsec >= 1000000000L) {
            target.tv_nsec -= 1000000000L;
            target.tv_sec++;
        }
        {
            struct timespec now_ts;
            if (clock_gettime(CLOCK_MONOTONIC, &now_ts) == 0 &&
                (now_ts.tv_sec > target.tv_sec ||
                 (now_ts.tv_sec == target.tv_sec && now_ts.tv_nsec > target.tv_nsec))) {
                target = now_ts;      /* dropped behind: resync, never burst */
            }
        }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
    }

    printf("[sim] done: sent=%d heartbeat pulses\n", sent);
    if (coid != -1) name_close(coid);
    return EXIT_SUCCESS;
}

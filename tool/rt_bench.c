/*
 * rt_bench.c — PulseGuard RT · real-time evidence tool (v2, component 4)
 * ============================================================================
 *   1. JITTER  : how late does a periodic task wake up?  (clock_nanosleep with TIMER_ABSTIME on CLOCK_MONOTONIC — the same
 *                primitive the watchdog loops in rt_controller / sensor_sim use)
 *   2. LOAD    : optional, BOUNDED background load (see below)
 *   3. IPC RTT : (QNX only) MsgSend/MsgReceive/MsgReply round-trip time (-i)
 *
 * Usage:   rt_bench [-r hz=1000] [-d sec=10] [-L busy_threads=0] [-D duty_pct=0] [-m miss_us=500] [-i ipc_iters=0]
 *                   [-A abort_us=500000] [-W grace_s=10] [-o result.json] [-J]
 *   Unloaded, scheduling NOT requested (the historical 100 Hz run):   ./rt_bench -r 100 -d 10 -L 0
 *   Unloaded, SCHED_FIFO requested (root on QNX):                      PRT_RT=1 PRT_RT_PRIO=56 ./rt_bench -r 100 -d 10
 *   Bounded duty-cycle load (explicit opt-in, see below):              PRT_BENCH_ALLOW_LOAD=1 PRT_RT=1 ./rt_bench -r 100 -d 10 -D 30
 *   -J prints the complete JSON as one stdout line prefixed "RTJSON " (so an orchestrator needs no file transfer).
 *
 * WHY "SCHED_FIFO=no" appeared in the unloaded evidence: the unloaded run was started WITHOUT PRT_RT=1, i.e. scheduling was never
 * requested (prt_rt_setup() returns 0 silently then).  v2 reports requested / state / errno separately, so "not requested",
 * "refused (EPERM)" and "active (read back)" can no longer be confused.
 *
 * LOAD PROFILES (nothing here disables or touches any watchdog):
 *   -L N   historical CPU-saturating busy threads.  Previously destabilised the guest.  Still refused unless
 *          PRT_BENCH_ALLOW_LOAD=1, and marked LOADED_SATURATING_UNAPPROVED.
 *   -D P   bounded duty-cycle profile: ONE load thread at the LOWEST priority (explicit scheduling attributes, never inherited
 *          from the measuring thread), burning P % (1..50) of every 10 ms and sleeping the rest.  Requires PRT_BENCH_ALLOW_LOAD=1.
 *          Guards: (a) SIGALRM watchdog = duration + grace: terminates the whole process with exit 124 even if a thread hangs;
 *          (b) hard abort: a single wake-up later than -A us stops the load and ends the run (status ABORTED, exit 3);
 *          (c) the load thread polls the stop flag every iteration; (d) duration is bounded by -d.
 *
 * OUTPUT: human summary + optional JSON (schema "prt_rt_bench/2"; all v1 keys are kept).  Units: latency in us, time in ns.
 * Portable: builds with qcc (QNX 8.0) and gcc (Linux) — a host run validates the tool only; it is NOT QNX evidence.
 *
 * Exit status: 0 complete and usable | 2 bad arguments / refused | 3 ABORTED by the hard-abort guard | 4 measurement INVALID
 *              (any invalid sample, or no valid sample) | 5 result file could not be written | 124 watchdog.
 *
 * BUILD:   qcc -O2 -Wall -Wextra -o rt_bench rt_bench.c -lm
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <unistd.h>
#include <signal.h>
#include <time.h>
#include <math.h>
#include <pthread.h>
#include "../src/prt_rt.h"
#include "../src/prt_rt_stats.h"
#ifdef __QNX__
#include <sys/neutrino.h>
#endif

static volatile int g_stop = 0;

static uint64_t now_ns_checked(void)           /* 0 = failed read (never substituted by another clock) */
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0 || ts.tv_sec < 0 || ts.tv_nsec < 0 || ts.tv_nsec >= 1000000000L) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void on_alarm(int sig)
{
    (void)sig;
    static const char m[] = "rt_bench: WATCHDOG expired - terminating (load stopped by process exit)\n";
    g_stop = 1;
    (void)!write(2, m, sizeof m - 1);
    _exit(124);
}

/* ---------------------------------------------------------------------------------------------------------------------
 * WINDOWS-HOST COMPATIBILITY (guarded: compiled ONLY when the toolchain is not POSIX).
 *
 * This file is documented as portable between qcc (QNX 8.0) and gcc (Linux), and a host build validates the TOOL only -
 * it is never RT evidence (see the header).  MinGW supplies clock_gettime/nanosleep/clock_nanosleep/SCHED_FIFO but not the
 * four symbols below, so without this block the tool cannot be built at all on a Windows host and the PGRT suite's RT
 * cases stay BLOCKED.  Each replacement preserves the CONTRACT of the call it stands in for; none of them fabricates a
 * measurement or a scheduling success:
 *
 *   getuid()/geteuid()  - report 0.  The only use is printing "uid= euid=" so a reader can see whether the run had root
 *                         (which is what makes SCHED_FIFO possible on QNX).  On Windows that concept does not exist; the
 *                         printed line is host diagnostics only and no decision depends on it.
 *   alarm()/SIGALRM     - a real watchdog thread that calls the SAME on_alarm() the POSIX path calls, so the documented
 *                         guarantee (process terminates with 124 even if a thread hangs) holds identically.  It is not a
 *                         no-op fallback.
 *
 * Deliberately NOT shimmed: mlockall().  That already comes from the project's documented host_shim/sys/mman.h, which
 * reports FAILURE (ENOSYS) so the fail-soft "mlock NOT ACTIVE" path is exercised honestly rather than pretended.
 * ------------------------------------------------------------------------------------------------------------------- */
#if defined(_WIN32) && !defined(__CYGWIN__)
#include <windows.h>
#ifndef SIGALRM
#define SIGALRM 14                      /* value only labels the callback; Windows has no such signal */
#endif
static void (*g_win_alarm_cb)(int) = 0;

static DWORD WINAPI win_alarm_thread(LPVOID p)
{
    DWORD ms = (DWORD)(ULONG_PTR)p;
    Sleep(ms);
    if (g_win_alarm_cb) g_win_alarm_cb(SIGALRM);       /* returns only if the callback does not _exit() */
    return 0;
}

/* Behaves like POSIX alarm(): (re)arms a one-shot timer that fires after `secs` seconds.  A previous timer is replaced;
 * this tool arms exactly once, but replacing rather than stacking keeps the POSIX contract exact. */
static unsigned win_alarm(unsigned secs)
{
    static HANDLE h = NULL;
    unsigned prev = 0;
    if (h) { (void)TerminateThread(h, 0); (void)CloseHandle(h); h = NULL; }
    h = CreateThread(NULL, 0, win_alarm_thread, (LPVOID)(ULONG_PTR)((DWORD)secs * 1000u), 0, NULL);
    return prev;
}

static int win_signal(int sig, void (*fn)(int))
{
    if (sig == SIGALRM) { g_win_alarm_cb = fn; return 0; }
    return -1;
}

static unsigned long win_getuid(void)  { return 0; }
static unsigned long win_geteuid(void) { return 0; }

/* clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, ...) - the primitive the whole measurement rests on.
 *
 * MinGW's winpthreads implementation accepts CLOCK_REALTIME but REJECTS CLOCK_MONOTONIC/CLOCK_MONOTONIC_RAW with EINVAL
 * (verified on the shipped libwinpthread: rc=-1, errno=22 for every monotonic id, rc=0 for id 0).  It cannot be used.
 *
 * Substituting CLOCK_REALTIME would be WRONG, not merely imprecise: a wall-clock adjustment during the run would turn
 * into a fabricated latency (or an invalid sample that looks like a fault).  So the contract is implemented directly on
 * the monotonic domain this file already reads via clock_gettime(CLOCK_MONOTONIC):
 *
 *   - returns 0 only once the ABSOLUTE monotonic deadline has actually passed, so the caller's
 *     `latency = now() - target` keeps its meaning;
 *   - sleeps for the bulk of the wait and then spin-waits the last WIN_SPIN_NS, which is what a real-time benchmark
 *     does anyway to avoid depending on timer granularity;
 *   - returns EINTR (never a silent false success) if the monotonic clock fails to read.
 *
 * This is host-only plumbing for a tool whose header states a host build validates the TOOL and is NOT RT evidence;
 * it does not make Windows a real-time platform, and the run still reports scheduling=NOT_REQUESTED and SCHED_FIFO=no. */
#define WIN_SPIN_NS 2000000LL        /* spin the final 2 ms */

static const char *win_why = NULL;   /* set once if the absolute wait cannot be honoured */

static int win_clock_nanosleep_abs(clockid_t clk, int flags, const struct timespec *req)
{
    if (!req) return EINVAL;
    /* Relative request: keep the ordinary meaning (sleep for the interval). */
    uint64_t deadline_ns;
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return EINTR;
    uint64_t now_ns = (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
    if (flags & TIMER_ABSTIME) {
        deadline_ns = (uint64_t)req->tv_sec * 1000000000ull + (uint64_t)req->tv_nsec;
    } else {
        deadline_ns = now_ns + (uint64_t)req->tv_sec * 1000000000ull + (uint64_t)req->tv_nsec;
    }
    (void)clk;                                  /* only the monotonic domain is supported, by construction */
    for (;;) {
        if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return EINTR;
        now_ns = (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
        if (now_ns >= deadline_ns) return 0;
        uint64_t rem = deadline_ns - now_ns;
        if (rem > (uint64_t)WIN_SPIN_NS) {
            struct timespec rel;
            uint64_t s = rem - (uint64_t)WIN_SPIN_NS;
            rel.tv_sec  = (time_t)(s / 1000000000ull);
            rel.tv_nsec = (long)(s % 1000000000ull);
            if (nanosleep(&rel, NULL) != 0) {
                /* Do not spin forever on a broken sleep; fall through and re-read the clock.  The deadline check above
                 * still ends the loop, so the contract is kept. */
                if (errno == EINVAL || errno == ENOSYS) { win_why = "nanosleep unsupported; spin-only wait"; }
            }
        } else {
            while (now_ns < deadline_ns) {
                if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return EINTR;
                now_ns = (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
            }
            return 0;
        }
    }
}

static int win_clock_nanosleep(clockid_t clk, int flags, const struct timespec *req, struct timespec *rem)
{
    (void)rem;                                  /* TIMER_ABSTIME never reports a remainder */
    return win_clock_nanosleep_abs(clk, flags, req);
}

#define alarm   win_alarm
#define signal  win_signal
#define getuid  win_getuid
#define geteuid win_geteuid
#define clock_nanosleep win_clock_nanosleep
#endif /* _WIN32 && !__CYGWIN__ */

static void *busy(void *arg)                   /* historical saturating load (-L) */
{
    (void)arg;
    volatile uint64_t x = 0;
    while (!g_stop) { x += 1; }
    return NULL;
}

typedef struct { int duty_pct; } duty_arg_t;
static void *duty_load(void *arg)              /* bounded load (-D): duty_pct % of every 10 ms */
{
    const int duty = ((duty_arg_t *)arg)->duty_pct;
    const uint64_t cycle_ns = 10ull * 1000000ull;
    const uint64_t burn_ns = cycle_ns / 100ull * (uint64_t)duty;
    volatile uint64_t x = 0;
    while (!g_stop) {
        uint64_t t0 = now_ns_checked();
        if (t0 == 0) break;                    /* no clock -> no load */
        for (;;) {
            uint64_t t = now_ns_checked();
            if (g_stop || t == 0 || t - t0 >= burn_ns) break;
            x += 1;
        }
        struct timespec rest;
        rest.tv_sec = 0; rest.tv_nsec = (long)(cycle_ns - burn_ns);
        nanosleep(&rest, NULL);
    }
    return NULL;
}

#ifdef __QNX__
/* --- IPC round-trip (QNX native message passing) --------------------------- */
static int g_chid;
static void *ipc_server(void *arg)
{
    (void)arg;
    for (;;) {
        char buf[16];
        int rcvid = MsgReceive(g_chid, buf, sizeof buf, NULL);
        if (rcvid > 0) MsgReply(rcvid, 0, buf, 8);
        else if (g_stop) break;
    }
    return NULL;
}
static int ipc_bench(long iters, prt_lat_stats_t *out)
{
    g_chid = ChannelCreate(0);
    if (g_chid == -1) { perror("ChannelCreate"); return -1; }
    pthread_t th; pthread_create(&th, NULL, ipc_server, NULL);
    int coid = ConnectAttach(0, 0, g_chid, _NTO_SIDE_CHANNEL, 0);
    if (coid == -1) { perror("ConnectAttach"); return -1; }
    uint64_t *v = malloc(sizeof(uint64_t) * (size_t)iters);
    if (!v) return -1;
    char out_b[16] = "ping", in_b[16];
    for (long i = 0; i < iters; i++) {
        uint64_t t0 = now_ns_checked();
        int rc = MsgSend(coid, out_b, 8, in_b, 8);
        uint64_t t1 = now_ns_checked();
        v[i] = (rc == -1 || t0 == 0 || t1 == 0 || t1 < t0) ? PRT_LAT_INVALID : (t1 - t0);
    }
    prt_lat_summarize(v, (uint64_t)iters, 0, out);
    free(v);
    return 0;
}
#endif

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    double hz = 1000.0; int secs = 10; int load = 0; int duty = 0; long miss_us = 500; long ipc_iters = 0;
    long abort_us = 500000; int grace = 10; int print_json = 0;
    const char *json_path = NULL;
    int opt;
    while ((opt = getopt(argc, argv, "r:d:L:D:m:i:A:W:o:Jh")) != -1) {
        switch (opt) {
        case 'r': hz = atof(optarg); break;
        case 'd': secs = atoi(optarg); break;
        case 'L': load = atoi(optarg); break;
        case 'D': duty = atoi(optarg); break;
        case 'm': miss_us = atol(optarg); break;
        case 'i': ipc_iters = atol(optarg); break;
        case 'A': abort_us = atol(optarg); break;
        case 'W': grace = atoi(optarg); break;
        case 'o': json_path = optarg; break;
        case 'J': print_json = 1; break;
        default:
            fprintf(stderr, "usage: %s [-r hz] [-d sec] [-L busy] [-D duty_pct] [-m miss_us] [-i ipc_iters] [-A abort_us] [-W grace_s] [-o json] [-J]\n", argv[0]);
            return 2;
        }
    }
    if (hz < 1.0 || hz > 100000.0 || secs < 1 || secs > 3600 || load < 0 || load > 64 || duty < 0 || duty > 50 ||
        miss_us < 0 || abort_us < 1000 || grace < 1 || grace > 600 || (double)secs * hz > 20e6) {
        fprintf(stderr, "invalid arguments (hz 1..100000, d 1..3600, L 0..64, D 0..50, A >= 1000 us, W 1..600, <= 20M samples)\n");
        return 2;
    }
    if (load > 0 && duty > 0) { fprintf(stderr, "refusing: -L and -D are mutually exclusive\n"); return 2; }
    if ((load > 0 || duty > 0) && getenv("PRT_BENCH_ALLOW_LOAD") == NULL) {
        fprintf(stderr, "refusing %s: a load profile needs PRT_BENCH_ALLOW_LOAD=1 (CPU-saturating load previously destabilised the QNX guest).\n"
                        "Set it only on a host/VM you can afford to hang.\n", load > 0 ? "-L" : "-D");
        return 2;
    }

    /* Watchdog independent of every thread: even a hung load/measuring thread cannot outlive duration + grace. */
    signal(SIGALRM, on_alarm);
    alarm((unsigned)(secs + grace + 2));

    const char *load_profile = load > 0 ? "LOADED_SATURATING_UNAPPROVED" : duty > 0 ? "LOADED_BOUNDED_DUTY" : "UNLOADED";
    pthread_t bt[64]; int nload = 0;
    duty_arg_t darg; darg.duty_pct = duty;
    /* Load threads are created BEFORE the measuring thread requests FIFO, and the duty thread gets EXPLICIT lowest-priority
     * scheduling attributes: it must never inherit the measuring thread's priority. */
    for (int i = 0; i < load; i++) { if (pthread_create(&bt[nload], NULL, busy, NULL) == 0) nload++; }
    if (duty > 0) {
        pthread_attr_t at; struct sched_param sp; memset(&sp, 0, sizeof sp);
#ifdef __QNX__
        sp.sched_priority = 1;
#else
        sp.sched_priority = 0;
#endif
        if (pthread_attr_init(&at) != 0 || pthread_attr_setinheritsched(&at, PTHREAD_EXPLICIT_SCHED) != 0 ||
            pthread_attr_setschedpolicy(&at, SCHED_OTHER) != 0 || pthread_attr_setschedparam(&at, &sp) != 0 ||
            pthread_create(&bt[nload], &at, duty_load, &darg) != 0) {
            fprintf(stderr, "refusing: could not start the load thread with explicit lowest-priority attributes (fail closed)\n");
            g_stop = 1; for (int i = 0; i < nload; i++) pthread_join(bt[i], NULL);
            return 2;
        }
        nload++;
    }

    prt_rt_status_t rts;
    int mask = prt_rt_setup_ex("rt_bench", 56, &rts);
    int rt = (mask & PRT_RT_FEATURE_FIFO) != 0;

    const uint64_t period = (uint64_t)(1e9 / hz);
    uint64_t want = (uint64_t)(hz * secs);
    uint64_t *late = malloc(want * sizeof *late);
    if (!late) { perror("malloc"); g_stop = 1; return 1; }

    struct timespec res_ts; long res_ns = -1;
    if (clock_getres(CLOCK_MONOTONIC, &res_ts) == 0) res_ns = res_ts.tv_sec * 1000000000L + res_ts.tv_nsec;
    long tick_ns = -1;
#ifdef __QNX__
    { struct _clockperiod ci; if (ClockPeriod(CLOCK_REALTIME, NULL, &ci, 0) == 0) tick_ns = (long)ci.nsec; }
#endif

    const uint64_t max_step = (period * 100ull > 1000000000ull) ? period * 100ull : 1000000000ull;
    const uint64_t abort_ns = (uint64_t)abort_us * 1000ull;
    uint64_t started_ns = now_ns_checked();
    uint64_t prev_t = 0, clk_invalid = 0, clk_back = 0, clk_jump = 0, sleep_err = 0, early = 0, over100 = 0, done = 0;
    int aborted = 0; const char *abort_reason = "";

    struct timespec next;
    if (clock_gettime(CLOCK_MONOTONIC, &next) != 0) {
        fprintf(stderr, "clock_gettime(CLOCK_MONOTONIC) failed: no measurement possible\n");
        g_stop = 1; for (int i = 0; i < nload; i++) pthread_join(bt[i], NULL);
        free(late); return 4;
    }
    for (uint64_t i = 0; i < want; i++) {
        next.tv_nsec += (long)period;
        while (next.tv_nsec >= 1000000000L) { next.tv_nsec -= 1000000000L; next.tv_sec++; }
        int nrc = clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
        uint64_t t = now_ns_checked();
        uint64_t target = (uint64_t)next.tv_sec * 1000000000ull + (uint64_t)next.tv_nsec;
        prt_ts_check_t chk = prt_ts_check(prev_t, t, max_step);
        uint64_t s;
        if (nrc != 0)                         { s = PRT_LAT_INVALID; sleep_err++; }
        else if (chk == PRT_TS_INVALID)       { s = PRT_LAT_INVALID; clk_invalid++; }
        else if (chk == PRT_TS_BACKWARDS)     { s = PRT_LAT_INVALID; clk_back++; }
        else {
            if (chk == PRT_TS_DISCONTINUITY) clk_jump++;           /* a real stall: kept as a (large) valid sample, and counted */
            s = prt_lat_sample_ns(target, t);
            if (s == PRT_LAT_INVALID) early++;                     /* early wake-up: excluded, never clamped to 0 */
            else if (s > 100000ull) over100++;
        }
        if (t != 0 && chk != PRT_TS_BACKWARDS) prev_t = t;
        late[i] = s; done = i + 1;
        if ((load > 0 || duty > 0) && s != PRT_LAT_INVALID && s > abort_ns) {
            aborted = 1; abort_reason = "single wake-up latency exceeded the hard-abort threshold under load"; g_stop = 1; break;
        }
    }
    g_stop = 1;
    for (int i = 0; i < nload; i++) pthread_join(bt[i], NULL);
    uint64_t ended_ns = now_ns_checked();

    prt_lat_stats_t s;
    prt_lat_summarize(late, done, (uint64_t)miss_us * 1000ull, &s);
    uint64_t overruns = s.misses;
    int clock_valid = (clk_invalid == 0 && clk_back == 0);
    const char *status = aborted ? "ABORTED" : (!s.usable ? "INVALID" : "COMPLETE");

    printf("=== rt_bench: %.0f Hz x %d s, %d busy thread(s), SCHED_FIFO=%s ===\n", hz, secs, load, rt ? "yes" : "no");
    printf("scheduling: requested=%s state=%s policy=%s prio=%d set_errno=%d mlock=%s uid=%ld euid=%ld\n",
           rts.requested ? "yes" : "no", prt_rt_fifo_state_name(rts.fifo_state), prt_rt_policy_name(rts.policy_observed),
           rts.prio_observed, rts.set_errno, rts.mlock_active ? "active" : (rts.mlock_requested ? "NOT_ACTIVE" : "not_requested"),
           (long)getuid(), (long)geteuid());
    printf("clock: CLOCK_MONOTONIC res_ns=%ld timer_tick_ns=%ld valid=%s backwards=%llu invalid_reads=%llu discontinuities=%llu\n",
           res_ns, tick_ns, clock_valid ? "yes" : "NO", (unsigned long long)clk_back, (unsigned long long)clk_invalid, (unsigned long long)clk_jump);
    printf("load: profile=%s threads=%d duty_pct=%d\n", load_profile, nload, duty);
    printf("wake-up latency (us): min %.1f  mean %.1f  p50 %.1f  p99 %.1f  p99.9 %.1f  MAX %.1f\n",
           s.min_us, s.mean_us, s.p50_us, s.p99_us, s.p999_us, s.max_us);
    printf("p95 %.1f us | stddev (jitter) %.1f us | max-min %.1f us\n", s.p95_us, s.stddev_us, s.max_us - s.min_us);
    printf("samples %llu | > %ld us: %llu | > 100 us: %llu\n", (unsigned long long)s.n_valid, miss_us, (unsigned long long)overruns, (unsigned long long)over100);
    printf("samples_total %llu invalid %llu (early %llu, sleep_errors %llu) | status=%s%s%s\n", (unsigned long long)s.n_total,
           (unsigned long long)s.n_invalid, (unsigned long long)early, (unsigned long long)sleep_err, status, aborted ? " reason=" : "", abort_reason);

    prt_lat_stats_t ipc; memset(&ipc, 0, sizeof ipc);
#ifdef __QNX__
    if (ipc_iters > 0 && ipc_bench(ipc_iters, &ipc) == 0)
        printf("IPC MsgSend RTT (us): min %.2f  mean %.2f  p50 %.2f  p99 %.2f  MAX %.2f (n=%llu)\n",
               ipc.min_us, ipc.mean_us, ipc.p50_us, ipc.p99_us, ipc.max_us, (unsigned long long)ipc.n_valid);
#else
    if (ipc_iters > 0) printf("IPC RTT: QNX-only (MsgSend) — skipped on this host\n");
#endif

#ifdef __QNX__
    const char *plat = "qnx";
#else
    const char *plat = "host-not-qnx-evidence";
#endif
    static char js[6144];
    size_t L = 0;
#define JADD(...) do { if (L < sizeof js) { int w_ = snprintf(js + L, sizeof js - L, __VA_ARGS__); if (w_ > 0) L += (size_t)w_; } } while (0)
    char tickb[32];
    if (tick_ns >= 0) snprintf(tickb, sizeof tickb, "%ld", tick_ns); else snprintf(tickb, sizeof tickb, "null");
    JADD("{\"schema\":\"prt_rt_bench/2\",\"platform\":\"%s\",\"status\":\"%s\",\"evidence_class\":\"%s\",", plat, status, load_profile);
    JADD("\"rate_hz\":%.0f,\"seconds\":%d,\"busy_threads\":%d,\"sched_fifo\":%s,", hz, secs, load, rt ? "true" : "false");
    JADD("\"units\":{\"latency\":\"us\",\"time\":\"ns\"},");
    JADD("\"measurement_boundary\":\"latency = CLOCK_MONOTONIC read after clock_nanosleep(TIMER_ABSTIME) returns minus the absolute target; "
         "includes timer-tick granularity, scheduler delay and one clock read; excludes IPC and application work\",");
    JADD("\"percentile_method\":\"nearest-rank over valid samples\",");
    JADD("\"clock\":{\"id\":\"CLOCK_MONOTONIC\",\"res_ns\":%ld,\"timer_tick_ns\":%s,\"valid\":%s,\"backwards\":%llu,\"invalid_reads\":%llu,\"discontinuities\":%llu},",
         res_ns, tickb, clock_valid ? "true" : "false", (unsigned long long)clk_back, (unsigned long long)clk_invalid, (unsigned long long)clk_jump);
    JADD("\"sched\":{\"requested\":%s,\"priority_requested\":%d,\"state\":\"%s\",\"set_errno\":%d,\"policy_observed\":\"%s\",\"priority_observed\":%d,"
         "\"fifo_active\":%s,\"mlock_active\":%s,\"uid\":%ld,\"euid\":%ld},",
         rts.requested ? "true" : "false", rts.prio_requested, prt_rt_fifo_state_name(rts.fifo_state), rts.set_errno,
         prt_rt_policy_name(rts.policy_observed), rts.prio_observed, rts.fifo_active ? "true" : "false",
         rts.mlock_active ? "true" : "false", (long)getuid(), (long)geteuid());
    JADD("\"load\":{\"profile\":\"%s\",\"threads\":%d,\"duty_pct\":%d,\"aborted\":%s,\"abort_reason\":\"%s\",\"abort_us\":%ld},",
         load_profile, nload, duty, aborted ? "true" : "false", abort_reason, abort_us);
    JADD("\"samples\":%llu,\"samples_total\":%llu,\"samples_valid\":%llu,\"samples_invalid\":%llu,\"samples_early\":%llu,\"sleep_errors\":%llu,",
         (unsigned long long)s.n_valid, (unsigned long long)s.n_total, (unsigned long long)s.n_valid, (unsigned long long)s.n_invalid,
         (unsigned long long)early, (unsigned long long)sleep_err);
    JADD("\"latency_us\":{\"min\":%.1f,\"mean\":%.1f,\"p50\":%.1f,\"p95\":%.1f,\"p99\":%.1f,\"p999\":%.1f,\"max\":%.1f},",
         s.min_us, s.mean_us, s.p50_us, s.p95_us, s.p99_us, s.p999_us, s.max_us);
    JADD("\"jitter_us\":{\"stddev\":%.1f,\"max_minus_min\":%.1f},", s.stddev_us, s.max_us - s.min_us);
    JADD("\"deadline\":{\"miss_us\":%ld,\"misses\":%llu},\"over_miss_us\":%llu,\"miss_us\":%ld,", miss_us, (unsigned long long)overruns, (unsigned long long)overruns, miss_us);
    JADD("\"started_mono_ns\":%llu,\"ended_mono_ns\":%llu,", (unsigned long long)started_ns, (unsigned long long)ended_ns);
    JADD("\"ipc_rtt_us\":{\"n\":%llu,\"mean\":%.2f,\"p99\":%.2f,\"max\":%.2f}}",
         (unsigned long long)ipc.n_valid, ipc.mean_us, ipc.p99_us, ipc.max_us);
#undef JADD
    int rc = aborted ? 3 : (!s.usable ? 4 : 0);
    if (L >= sizeof js) { fprintf(stderr, "rt_bench: internal error: JSON buffer too small\n"); rc = rc ? rc : 5; }
    else {
        if (json_path) {
            FILE *f = fopen(json_path, "w");
            if (!f || fprintf(f, "%s\n", js) < 0 || fclose(f) != 0) { fprintf(stderr, "rt_bench: cannot write %s: %s\n", json_path, strerror(errno)); rc = rc ? rc : 5; }
            else printf("wrote %s\n", json_path);
        }
        if (print_json) printf("RTJSON %s\n", js);
    }
    free(late);
    (void)ended_ns;
    return rc;
}

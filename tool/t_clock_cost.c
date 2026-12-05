/* t_clock_cost.c — is the RT measurement itself biased by clock read cost?
 *
 * Model/target probe (no IPC).  Run ON the QNX target.
 *
 * Motivation: rt_bench measures wake-up latency as
 *
 *     clock_nanosleep(TIMER_ABSTIME, target); t = clock_gettime(); lat = t - target
 *
 * If clock_gettime() is expensive on this platform (e.g. an emulated TSC or a
 * VM exit under a hypervisor), then `lat` includes the cost of reading the clock
 * AFTER waking, and the reported "latency" is not pure scheduling delay.  The
 * observed bimodal shape (min 0.4 us, median 2.6 ms) is consistent with that.
 *
 * This probe separates the two costs:
 *   A) clock_gettime() call cost, measured back-to-back
 *   B) clock_nanosleep() wake accuracy measured with a FIXED number of clock
 *      reads, so the read cost cannot masquerade as overshoot
 *
 * It makes no real-time performance claim of its own; it only quantifies how
 * much of rt_bench's number is measurement overhead.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

static uint64_t now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static int cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

static void pct(const char *label, uint64_t *v, long n)
{
    if (n <= 0) return;
    qsort(v, (size_t)n, sizeof v[0], cmp_u64);
    double sum = 0;
    for (long i = 0; i < n; i++) sum += (double)v[i];
    printf("  %-22s n=%-6ld min %8.3f  p50 %8.3f  p99 %8.3f  max %8.3f  (us)\n",
           label, n, v[0] / 1000.0, v[n / 2] / 1000.0,
           v[(long)(n * 0.99)] / 1000.0, v[n - 1] / 1000.0);
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    long n = (argc > 1) ? atol(argv[1]) : 20000;
    printf("clock cost / wake accuracy probe  (n=%ld)\n\n", n);

    /* ---- A) back-to-back clock_gettime cost ---- */
    uint64_t *cost = malloc(sizeof(uint64_t) * (size_t)n);
    if (!cost) return 1;
    for (long i = 0; i < n; i++) {
        uint64_t a = now_ns();
        uint64_t b = now_ns();
        cost[i] = b - a;
    }
    printf("A) clock_gettime(CLOCK_MONOTONIC) call-to-call cost:\n");
    pct("read cost", cost, n);

    /* ---- B) wake accuracy at the controller's real 50 ms period ---- */
    const long periods = (n < 400) ? n : 400;      /* 400 x 50 ms = 20 s */
    uint64_t *late = malloc(sizeof(uint64_t) * (size_t)periods);
    if (!late) return 1;
    struct timespec next;
    clock_gettime(CLOCK_MONOTONIC, &next);
    for (long i = 0; i < periods; i++) {
        next.tv_nsec += 50000000L;
        while (next.tv_nsec >= 1000000000L) { next.tv_nsec -= 1000000000L; next.tv_sec++; }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
        uint64_t target = (uint64_t)next.tv_sec * 1000000000ull + (uint64_t)next.tv_nsec;
        uint64_t t = now_ns();
        late[i] = (t > target) ? (t - target) : 0;
    }
    printf("\nB) 50 ms absolute-deadline wake overshoot (same method as rt_bench):\n");
    pct("overshoot", late, periods);

    /* ---- C) subtract the measured read cost to show the corrected figure ---- */
    /* A single clock read happens AFTER the wake; that read's cost is included in
     * the overshoot.  Subtracting the MEDIAN read cost gives an order-of-magnitude
     * corrected value (not an exact correction: the distribution is not constant). */
    uint64_t *c2 = malloc(sizeof(uint64_t) * (size_t)n);
    if (!c2) return 1;
    memcpy(c2, cost, sizeof(uint64_t) * (size_t)n);
    qsort(c2, (size_t)n, sizeof c2[0], cmp_u64);
    double med = (double)c2[n / 2];
    uint64_t *adj = malloc(sizeof(uint64_t) * (size_t)periods);
    if (!adj) return 1;
    for (long i = 0; i < periods; i++)
        adj[i] = (late[i] > (uint64_t)med) ? late[i] - (uint64_t)med : 0;
    printf("\nC) overshoot with the median clock-read cost (%.3f us) subtracted:\n", med / 1000.0);
    pct("corrected", adj, periods);

    free(cost); free(c2); free(late); free(adj);
    return 0;
}

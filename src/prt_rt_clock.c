/*
 * prt_rt_clock.c — minimal QNX-native monotonic-clock helper.
 *
 * Runs ON the QNX guest. Prints the current value of CLOCK_MONOTONIC
 * (nanoseconds, int64) in a documented, unambiguous, machine-readable format.
 *
 * Output contract (single line on stdout):
 *   OK <mono_ns>        success; <mono_ns> is the CLOCK_MONOTONIC reading
 *   ERROR <message>     failure; the message names the failing step
 *
 * Exit status: 0 on success, non-zero on any failure. The caller (the guest
 * lifecycle script) MUST check the exit status and the leading token; it must
 * NEVER parse a partial or failed line as a timestamp, and it must NEVER fall
 * back to a wall clock, a shell-invented value, or a host timestamp when this
 * helper fails.
 *
 * This helper is cross-compiled for QNX and is BUILD-verified on the host. It
 * is RUNTIME-verified only when executed on a real QNX target. No value printed
 * by this helper is ever claimed unless it was actually read from
 * CLOCK_MONOTONIC on that target in the same execution.
 */
#include <stdio.h>
#include <stdint.h>
#include <time.h>
#include <errno.h>

int main(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        fprintf(stderr, "prt_rt_clock: clock_gettime(CLOCK_MONOTONIC) failed, errno=%d\n",
                errno);
        printf("ERROR clock_gettime_failed errno=%d\n", errno);
        return 1;
    }
    if (ts.tv_sec < 0 || ts.tv_nsec < 0 || ts.tv_nsec >= 1000000000L) {
        fprintf(stderr, "prt_rt_clock: invalid timespec %lld.%09ld\n",
                (long long)ts.tv_sec, (long)ts.tv_nsec);
        printf("ERROR invalid_timespec\n");
        return 2;
    }
    int64_t mono_ns = (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
    printf("OK %lld\n", (long long)mono_ns);
    return 0;
}

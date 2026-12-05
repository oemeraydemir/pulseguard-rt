/* Host-only shim so protocol/wire-format unit tests can run in CI on Linux.
 * NOT QNX. Provides only the constants prt_proto.h needs. */
#ifndef HOST_SHIM_NEUTRINO_H
#define HOST_SHIM_NEUTRINO_H
#include <stdint.h>
#include <time.h>
#ifndef _PULSE_CODE_MINAVAIL
#define _PULSE_CODE_MINAVAIL 0
#define _PULSE_CODE_MAXAVAIL 127
#endif

/* MSVC has no POSIX clock_gettime()/CLOCK_MONOTONIC. This test-only shim
 * supplies a real monotonic clock (QueryPerformanceCounter) so that the
 * timestamp helper in prt_proto.h compiles on the Windows host. Guarded by
 * _MSC_VER: Linux CI and QNX builds keep their native POSIX implementation.
 * No protocol constants, wire encodings or safety behavior are changed. */
#ifdef _MSC_VER
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#ifndef CLOCK_MONOTONIC
#define CLOCK_MONOTONIC 1
#endif
static inline int pg_host_clock_gettime(int clk_id, struct timespec *tp)
{
    static LARGE_INTEGER freq;
    LARGE_INTEGER cnt;
    if (clk_id != CLOCK_MONOTONIC || tp == NULL) return -1;
    if (freq.QuadPart == 0) QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&cnt);
    tp->tv_sec = (time_t)(cnt.QuadPart / freq.QuadPart);
    tp->tv_nsec = (long)(((cnt.QuadPart % freq.QuadPart) * 1000000000LL) / freq.QuadPart);
    return 0;
}
#define clock_gettime pg_host_clock_gettime
#endif

#endif

/* HOST-ONLY shim (NOT QNX): telemetry_bridge.c includes <sys/mman.h>.
 * The host JSON test never calls mlockall; provide a harmless fail-closed stub
 * so prt_rt.h's optional hardening path compiles on MinGW-w64.
 */
#ifndef HOSTB_MMAN_H
#define HOSTB_MMAN_H
#if defined(__linux__)
#include_next <sys/mman.h>   /* Linux has the real header (mlockall/MCL_*): forward to it instead of shadowing it */
#elif defined(_WIN32)
#ifndef MCL_CURRENT
#define MCL_CURRENT 1
#endif
#ifndef MCL_FUTURE
#define MCL_FUTURE 2
#endif
static __inline int mlockall(int flags) { (void)flags; return -1; }
#endif
#endif

/* HOST-ONLY shim (NOT QNX) for compiling the RT-opt-in header (prt_rt.h) on
 * Windows.  Windows has no POSIX memory-locking API.  This provides ONLY the
 * mlockall contract and reports FAILURE (ENOSYS) — never success — so the
 * production fail-soft path ("mlockall NOT ACTIVE", graceful degradation) is
 * exercised honestly.  No memory mapping is performed or faked. */
#ifndef HOST_SHIM_MMAN_H
#define HOST_SHIM_MMAN_H

#include <errno.h>

#define MCL_CURRENT 1
#define MCL_FUTURE 2

static inline int mlockall(int flags)
{
    (void)flags;
    errno = ENOSYS;
    return -1;
}

#endif

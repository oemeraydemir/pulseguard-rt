/* HOST-ONLY shim (NOT QNX): telemetry_bridge.c includes <sys/mman.h> but never
 * calls any mmap / mprotect / munmap API, so no memory-mapping semantics are
 * required and none are emulated. This empty header exists only so the include
 * resolves on the Windows host. */
#ifndef HOSTB_MMAN_H
#define HOSTB_MMAN_H
#if defined(__linux__)
#include_next <sys/mman.h>   /* Linux has the real header (mlockall/MCL_*): forward to it instead of shadowing it */
#endif
#endif

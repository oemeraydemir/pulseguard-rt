/* HOST-POSIX EMULATION of the parts of <signal.h> that MinGW-w64 does not implement (NOT QNX).
 *
 * WHY THIS FILE EXISTS
 * MinGW-w64 targets Windows, not POSIX.  Its <signal.h> provides signal() but has neither
 * `struct sigaction`/sigaction()` nor `sigset_t`/sigemptyset()/sigaddset() (the latter only
 * appears when the CRT is built with _POSIX defined, which the mingw-w64 binaries here are not).
 * The QNX-targeted sources in codelab/ use the normal POSIX form:
 *
 *     struct sigaction sa; memset(&sa, 0, sizeof sa);
 *     sa.sa_handler = on_signal;
 *     sigaction(SIGUSR1, &sa, NULL);
 *
 * On a QNX target that is correct and this header is never used.  On a Windows host it lets
 * tool/check_codelab_builds.py type-check those same sources instead of failing on a platform
 * gap that has nothing to do with the code.
 *
 * WHAT IT IS NOT
 * This is not a signal implementation.  sigaction() below forwards the handler to signal(), so
 * sa_mask and sa_flags are accepted and ignored.  That is sufficient for SIGTERM/SIGINT/SIGUSR1
 * handlers that only set a `volatile sig_atomic_t` flag, which is what the Codelab does.  It does
 * NOT emulate QNX signal semantics, signal delivery to a blocked thread, or sigwaitinfo().
 *
 * This header is host-only: nothing under tool/posix_qnx_shim is passed to qcc.
 */
#ifndef PRT_POSIX_SIGNAL_H
#define PRT_POSIX_SIGNAL_H

#include_next <signal.h>            /* the real <signal.h>, searched after this directory */

#ifdef _WIN32
#include <sys/types.h>             /* MinGW-w64 declares _sigset_t here */
#include <string.h>

#ifndef _POSIX
/* MinGW-w64 only exports the name `sigset_t` when the CRT is built with _POSIX.  `_sigset_t` is
 * the same integer type, so aliasing it keeps the emulation ABI-identical to what the sources
 * expect (an integer bit set) without redefining anything on a real POSIX system. */
typedef _sigset_t sigset_t;
#endif

static __inline int prt_sigemptyset(sigset_t *s)
{
    if (!s) return -1;
    *s = 0;
    return 0;
}

static __inline int prt_sigaddset(sigset_t *s, int sig)
{
    if (!s || sig < 1 || sig > 63) return -1;
    *s |= (_sigset_t)1 << (sig - 1);
    return 0;
}

#ifndef PRT_POSIX_SIGACTION_DEFINED
#define PRT_POSIX_SIGACTION_DEFINED
struct sigaction {
    void (*sa_handler)(int);
    sigset_t sa_mask;
    int sa_flags;
};
#endif

/* MinGW-w64 defines neither SIGUSR1 nor SIGUSR2, and it has no spare signal numbers to give them:
 * the CRT already claims 1..22 for the C signals plus SIGBREAK/SIGABRT2/SIGABRT3.  The Codelab uses
 * SIGUSR1 only as an operator-triggered "reset" and never relies on the number reaching a handler
 * through the Windows CRT, so mapping both to SIGINT is enough for a host type-check.  On a QNX
 * target these macros do not exist because the real <signal.h> already declares them. */
#ifndef SIGUSR1
#define SIGUSR1 SIGINT
#endif
#ifndef SIGUSR2
#define SIGUSR2 SIGINT
#endif

/* POSIX puts `union sigval` and `struct sigevent` in <signal.h>; glibc follows that, MinGW-w64 does
 * not.  The field order below follows QNX Neutrino's <signal.h> so code that fills sigev_notify /
 * sigev_value / sigev_code compiles unchanged.  Only layout matters here: SIGEV_UNBLOCK_INIT() is a
 * no-op and the struct is never filled in for a host run, it is only declared and passed by address. */
#ifndef PRT_POSIX_SIGVAL_DEFINED
#define PRT_POSIX_SIGVAL_DEFINED
union sigval {
    int sival_int;
    void *sival_ptr;
};
#endif

#ifndef PRT_POSIX_SIGEVENT_DEFINED
#define PRT_POSIX_SIGEVENT_DEFINED
struct sigevent {
    int sigev_notify;                                /* SIGEV_SIGNAL, SIGEV_PULSE, ... */
    int sigev_signo;                                 /* signal number, or -1 */
    union sigval sigev_value;                        /* value delivered with the event */
    int sigev_code;                                  /* pulse code */
    int sigev_priority;                              /* pulse priority */
    int sigev_unused1;
    void (*sigev_notify_function)(union sigval);
    void *sigev_notify_attributes;
};
#define SIGEV_SIGNAL 0
#define SIGEV_NONE 1
#define SIGEV_THREAD 2
#define SIGEV_PULSE 4
#endif

static __inline int prt_sigaction(int sig, const struct sigaction *act, struct sigaction *old)
{
    if (old) memset(old, 0, sizeof *old);
    if (act) signal(sig, act->sa_handler);   /* mask and flags are accepted but have no effect */
    return 0;
}

#define sigemptyset(s) prt_sigemptyset(s)
#define sigaddset(s, sig) prt_sigaddset((s), (sig))
#define sigaction(sig, act, old) prt_sigaction((sig), (act), (old))
#endif /* _WIN32 */

#endif /* PRT_POSIX_SIGNAL_H */

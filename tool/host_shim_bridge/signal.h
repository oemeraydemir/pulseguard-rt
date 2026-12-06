/* HOST-ONLY shim for MinGW-w64: provide POSIX signal helpers used by the
 * bridge host JSON test.  This is NOT QNX code and is not used in qcc builds.
 */
#ifndef HOSTB_SIGNAL_H
#define HOSTB_SIGNAL_H
#include_next <signal.h>
#ifdef _WIN32
#include <sys/types.h>       /* defines _sigset_t on MinGW-w64 */
#include <string.h>
#ifndef _POSIX
typedef _sigset_t sigset_t;  /* MinGW only exports this name under _POSIX */
#endif
static __inline int pg_host_sigemptyset(sigset_t *s)
{
    if (!s) return -1;
    *s = 0;
    return 0;
}
static __inline int pg_host_sigaddset(sigset_t *s, int sig)
{
    if (!s || sig < 1 || sig > 63) return -1;
    *s |= (_sigset_t)1 << (sig - 1);
    return 0;
}
struct sigaction {
    void (*sa_handler)(int);
    sigset_t sa_mask;
    int sa_flags;
};
static __inline int pg_host_sigaction(int sig, const struct sigaction *act,
                                      struct sigaction *old)
{
    if (old) memset(old, 0, sizeof *old);
    if (act) signal(sig, act->sa_handler);
    return 0;
}
#define sigemptyset(s) pg_host_sigemptyset(s)
#define sigaddset(s, sig) pg_host_sigaddset((s), (sig))
#define sigaction(sig, act, old) pg_host_sigaction((sig), (act), (old))
#endif
#endif

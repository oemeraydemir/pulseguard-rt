/* HOST-ONLY SIMULATED-IPC shim (NOT QNX).  Same as ../host_shim_bridge, except MsgSend / name_open / ConnectDetach are forwarded
 * to a scripted in-process peer defined by tool/t_bridge_poll_lifecycle.c.  This exercises the REAL poll_thread / query_*
 * / build_json logic of src/telemetry_bridge.c against a simulated IPC boundary.  It proves NOTHING about QNX name_open(),
 * ConnectDetach(), MsgSend() or TimerTimeout() semantics or about a real manager restart. */
#ifndef HOSTB_NEUTRINO_H
#define HOSTB_NEUTRINO_H
#include <stdint.h>
#include <time.h>
#include <signal.h>
#include <errno.h>

/* Minimal POSIX definitions that the Windows/MinGW host lacks (host-only shim).
 * These provide only the types the bridge source references; nothing is faked
 * — no IPC runs, no memory mapping, no signal delivery. */
#if !defined(__linux__)   /* glibc <signal.h> already provides union sigval / struct sigevent: redefining them is a hard error there */
#ifndef _HOSTB_SIGVAL_DEFINED
#define _HOSTB_SIGVAL_DEFINED
typedef union sigval { int sival_int; void *sival_ptr; } sigval;
#endif
struct sigevent { union sigval sigev_value; int sigev_signo; int sigev_code; };
#endif

#define _PULSE_CODE_MINAVAIL 0
#define _PULSE_CODE_MAXAVAIL 127
#define EOK 0
#define _NTO_TIMEOUT_SEND 1
#define _NTO_TIMEOUT_REPLY 2
#define _NTO_TIMEOUT_RECEIVE 4
#define _PULSE_CODE_UNBLOCK (-32)
#define _PULSE_CODE_DISCONNECT (-33)
#define _PULSE_CODE_COIDDEATH (-35)
#define SIGEV_UNBLOCK_INIT(e) ((void)(e))
static inline int TimerTimeout(clockid_t i, int f, const struct sigevent *e, const uint64_t *n, uint64_t *o)
{ (void)i;(void)f;(void)e;(void)n;(void)o; return 0; }
extern int sim_MsgSend(int c, const void *m, int n, void *r, int rn);   /* defined by the test (SIMULATED peer) */
static inline int MsgSend(int c, const void *m, int n, void *r, int rn) { return sim_MsgSend(c, m, n, r, rn); }
#endif

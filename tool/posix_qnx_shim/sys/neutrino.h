/* HOST-POSIX EMULATION of the QNX Neutrino messaging API (NOT QNX). Lets the REAL five PulseGuard processes run together on
 * a Linux host over Unix-domain sockets.  Proves protocol/integration logic only; says NOTHING about QNX kernel IPC semantics,
 * scheduling, priority inheritance or timing. */
#ifndef PRT_POSIX_NEUTRINO_H
#define PRT_POSIX_NEUTRINO_H
#include <stdint.h>
#include <time.h>
#include <signal.h>
#include <errno.h>
#include <sys/types.h>
#ifndef EOK
#define EOK 0
#endif
#define _PULSE_CODE_MINAVAIL 0
#define _PULSE_CODE_MAXAVAIL 127
#define _PULSE_CODE_UNBLOCK (-32)
#define _PULSE_CODE_DISCONNECT (-33)
#define _PULSE_CODE_COIDDEATH (-35)
#define _NTO_TIMEOUT_SEND 1
#define _NTO_TIMEOUT_REPLY 2
#define _NTO_TIMEOUT_RECEIVE 4
#define _NTO_TCTL_IO 1
#define SIGEV_UNBLOCK_INIT(e) ((void)(e))
/* glibc defines struct sigevent in <signal.h>; MinGW does not.  Declaring the tag here keeps the
 * prototype below from introducing it inside a parameter list, which compilers warn about because
 * the type is then not visible outside this declaration. */
struct sigevent;
#ifdef __cplusplus
extern "C" {
#endif
int TimerTimeout(clockid_t id, int flags, const struct sigevent *ev, const uint64_t *ntime, uint64_t *otime);
int ThreadCtl(int cmd, void *data);
int MsgSend(int coid, const void *smsg, int sbytes, void *rmsg, int rbytes);
int MsgSendPulse(int coid, int priority, int code, int value);
int MsgReceive(int chid, void *msg, int bytes, void *info);
int MsgReply(int rcvid, int status, const void *msg, int bytes);
int MsgError(int rcvid, int err);
int MsgRead(int rcvid, void *msg, int bytes, int offset);
int ConnectDetach(int coid);
struct _server_info { int32_t pid; int32_t chid; int32_t tid; int32_t nd; int32_t scoid; uint32_t flags; };
int ConnectServerInfo(pid_t pid, int coid, struct _server_info *info);
#ifdef __cplusplus
}
#endif
#endif

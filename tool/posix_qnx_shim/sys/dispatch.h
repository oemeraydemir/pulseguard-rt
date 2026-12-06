/* HOST-POSIX EMULATION (NOT QNX) — see neutrino.h in this directory. */
#ifndef PRT_POSIX_DISPATCH_H
#define PRT_POSIX_DISPATCH_H
#include <sys/neutrino.h>
/* glibc provides union sigval via <signal.h>; MinGW does not, so the pulse layout below would have an
 * incomplete member and fail to compile.  Provide the POSIX-identical union only where it is missing. */
#ifndef __GLIBC__
#ifndef PRT_POSIX_SIGVAL_DEFINED
#define PRT_POSIX_SIGVAL_DEFINED
union sigval { int sival_int; void *sival_ptr; };
#endif
#endif
struct _pulse { uint16_t type; uint16_t subtype; int8_t code; uint8_t zero[3]; union sigval value; int32_t scoid; };
typedef struct { int chid; void *dpp; } name_attach_t;
#ifdef __cplusplus
extern "C" {
#endif
name_attach_t *name_attach(void *dpp, const char *path, unsigned flags);
int name_detach(name_attach_t *attach, unsigned flags);
int name_open(const char *name, int flags);
int name_close(int coid);
#ifdef __cplusplus
}
#endif
#endif

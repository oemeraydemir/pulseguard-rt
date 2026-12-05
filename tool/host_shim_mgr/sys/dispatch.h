/* HOST-ONLY shim (NOT QNX): same as host_shim_bridge/sys/dispatch.h, but the transport functions are EXTERN so a test can provide a MOCK cell. */
#ifndef HOSTM_DISPATCH_H
#define HOSTM_DISPATCH_H
#include <sys/neutrino.h>
struct _pulse { uint16_t type; uint16_t subtype; int8_t code; uint8_t zero[3]; union sigval value; int32_t scoid; };
typedef struct { int chid; } name_attach_t;
name_attach_t *name_attach(void *d, const char *p, unsigned f);
int name_detach(name_attach_t *a, unsigned f);
int name_open(const char *n, int f);
int MsgSendPulse(int c, int p, int cd, int v);
int MsgReceive(int c, void *m, int n, void *i);
int MsgError(int rcvid, int err);
int MsgRead(int rcvid, void *msg, int n, int off);
static inline int MsgReply(int r,int s,const void *m,int n){(void)r;(void)s;(void)m;(void)n;return -1;}
static inline int name_close(int c){(void)c;return -1;}
static inline int ConnectDetach(int c){(void)c;return -1;}
#endif

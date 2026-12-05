/* HOST-ONLY SIMULATED-IPC shim (NOT QNX) — see neutrino.h in this directory. */
#ifndef HOSTB_DISPATCH_H
#define HOSTB_DISPATCH_H
#include <sys/neutrino.h>
struct _pulse { uint16_t type; uint16_t subtype; int8_t code; uint8_t zero[3]; union sigval value; int32_t scoid; };
typedef struct { int chid; } name_attach_t;
static inline name_attach_t *name_attach(void *d, const char *p, unsigned f){(void)d;(void)p;(void)f;return 0;}
static inline int name_detach(name_attach_t *a, unsigned f){(void)a;(void)f;return -1;}
extern int sim_name_open(const char *n);
extern int sim_ConnectDetach(int c);
static inline int name_open(const char *n, int f){(void)f;return sim_name_open(n);}
static inline int MsgSendPulse(int c,int p,int cd,int v){(void)c;(void)p;(void)cd;(void)v;return -1;}
static inline int MsgReceive(int c, void *m, int n, void *i){(void)c;(void)m;(void)n;(void)i;return -1;}
static inline int MsgReply(int r,int s,const void *m,int n){(void)r;(void)s;(void)m;(void)n;return -1;}
static inline int name_close(int c){return sim_ConnectDetach(c);}
static inline int ConnectDetach(int c){return sim_ConnectDetach(c);}
#endif

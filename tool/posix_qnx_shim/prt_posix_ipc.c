/* HOST-POSIX EMULATION of QNX name_attach/name_open/Msg* over AF_UNIX stream sockets (NOT QNX).
 * Names live in $PRT_IPC_DIR (default /tmp/prt_ipc).  Semantics kept: bounded receive/send via TimerTimeout (one-shot,
 * per thread), pulses vs messages (rcvid==0 for pulses), DISCONNECT pulse when a client goes away, COIDDEATH pulse when a
 * server a process had opened goes away, ESRCH on dead connections, stale replies of timed-out sends are discarded. */
#define _GNU_SOURCE
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>

#define MAXCH 64
#define MAXCONN 512
#define K_PULSE 1
#define K_MSG 2
typedef struct { uint32_t magic; uint8_t kind; int8_t code; uint16_t pad; uint32_t seq; int32_t value; uint32_t len; } req_hdr_t;
typedef struct { uint32_t magic; uint32_t seq; int32_t status; uint32_t is_err; uint32_t len; } rep_hdr_t;
#define MAGIC 0x50525449u

typedef struct ev { struct ev *next; int is_pulse; int8_t code; int32_t value; int32_t scoid; int rcvid; } ev_t;
typedef struct { int active; int id; int fd; pthread_mutex_t wlock; } conn_t;   /* server-side accepted connection */
typedef struct { int rcvid; int chid; int conn; uint32_t seq; void *payload; uint32_t len; } pend_t;
typedef struct {
    int used; int lfd; char path[256]; pthread_mutex_t m; pthread_cond_t cv; ev_t *head, *tail; int closing;
} chan_t;
typedef struct { int used; int id; int fd; pthread_mutex_t lock; uint32_t seq; int32_t srv_pid; int32_t srv_chid; } cli_t;

static pthread_mutex_t G = PTHREAD_MUTEX_INITIALIZER;
static chan_t chans[MAXCH]; static conn_t conns[MAXCONN]; static cli_t clis[MAXCONN];
static pend_t pend[MAXCONN]; static int next_id = 100, next_rcvid = 1;
static __thread struct { int armed; int flags; uint64_t ns; } tmo;

static const char *dir(void) { const char *d = getenv("PRT_IPC_DIR"); return d && *d ? d : "/tmp/prt_ipc"; }
static void mkpath(char *o, size_t n, const char *name) { snprintf(o, n, "%s/%s", dir(), name); }
static void abs_deadline(struct timespec *ts, uint64_t ns) {
    clock_gettime(CLOCK_MONOTONIC, ts); uint64_t t = (uint64_t)ts->tv_nsec + ns;
    ts->tv_sec += (time_t)(t / 1000000000ull); ts->tv_nsec = (long)(t % 1000000000ull);
}
static int rd_full(int fd, void *b, size_t n) { size_t o = 0; while (o < n) { ssize_t r = read(fd, (char *)b + o, n - o); if (r <= 0) return -1; o += (size_t)r; } return 0; }
static int wr_full(int fd, const void *b, size_t n) { size_t o = 0; while (o < n) { ssize_t r = send(fd, (const char *)b + o, n - o, MSG_NOSIGNAL); if (r <= 0) return -1; o += (size_t)r; } return 0; }

int TimerTimeout(clockid_t id, int flags, const struct sigevent *ev, const uint64_t *nt, uint64_t *ot) {
    (void)id; (void)ev; (void)ot; if (!nt) { errno = EINVAL; return -1; }
    tmo.armed = 1; tmo.flags = flags; tmo.ns = *nt; return 0;
}
int ThreadCtl(int c, void *d) { (void)c; (void)d; return 0; }

static void push(chan_t *c, ev_t *e) {
    pthread_mutex_lock(&c->m); e->next = NULL; if (c->tail) c->tail->next = e; else c->head = e; c->tail = e;
    pthread_cond_signal(&c->cv); pthread_mutex_unlock(&c->m);
}
static void push_pulse(int chid, int8_t code, int32_t value, int32_t scoid) {
    ev_t *e = calloc(1, sizeof *e); if (!e) return; e->is_pulse = 1; e->code = code; e->value = value; e->scoid = scoid;
    push(&chans[chid], e);
}
typedef struct { int chid; int connidx; } rdarg_t;
static void *reader(void *a) {
    rdarg_t ra = *(rdarg_t *)a; free(a); conn_t *cn = &conns[ra.connidx]; int fd = cn->fd;
    for (;;) {
        req_hdr_t h; if (rd_full(fd, &h, sizeof h) || h.magic != MAGIC) break;
        void *pl = NULL; if (h.len) { pl = malloc(h.len); if (!pl || rd_full(fd, pl, h.len)) { free(pl); break; } }
        if (h.kind == K_PULSE) { push_pulse(ra.chid, h.code, h.value, cn->id); free(pl); continue; }
        ev_t *e = calloc(1, sizeof *e); pthread_mutex_lock(&G);
        int slot = -1; for (int i = 0; i < MAXCONN; i++) if (!pend[i].rcvid) { slot = i; break; }
        if (slot < 0) { pthread_mutex_unlock(&G); free(e); free(pl); continue; }
        int rid = next_rcvid++; if (next_rcvid > 0x3fffffff) next_rcvid = 1;
        pend[slot] = (pend_t){ rid, ra.chid, ra.connidx, h.seq, pl, h.len }; pthread_mutex_unlock(&G);
        e->rcvid = rid; push(&chans[ra.chid], e);
    }
    pthread_mutex_lock(&conns[ra.connidx].wlock); if (cn->fd >= 0) { close(cn->fd); cn->fd = -1; } pthread_mutex_unlock(&conns[ra.connidx].wlock);
    push_pulse(ra.chid, _PULSE_CODE_DISCONNECT, 0, cn->id);
    return NULL;
}
static void *acceptor(void *a) {
    int chid = (int)(intptr_t)a;
    for (;;) {
        int fd = accept(chans[chid].lfd, NULL, NULL); if (fd < 0) { if (chans[chid].closing) break; continue; }
        { int32_t hs = chid; if (wr_full(fd, &hs, sizeof hs)) { close(fd); continue; } }
        pthread_mutex_lock(&G); int slot = -1; for (int i = 0; i < MAXCONN; i++) if (!conns[i].active) { slot = i; break; }
        if (slot < 0) { pthread_mutex_unlock(&G); close(fd); continue; }
        conns[slot].active = 1; conns[slot].id = next_id++; conns[slot].fd = fd; pthread_mutex_init(&conns[slot].wlock, NULL);
        pthread_mutex_unlock(&G);
        rdarg_t *ra = malloc(sizeof *ra); ra->chid = chid; ra->connidx = slot; pthread_t t; pthread_create(&t, NULL, reader, ra); pthread_detach(t);
    }
    return NULL;
}
name_attach_t *name_attach(void *dpp, const char *name, unsigned flags) {
    (void)dpp; (void)flags; mkdir(dir(), 0777);
    char p[256]; mkpath(p, sizeof p, name); struct sockaddr_un sa = { .sun_family = AF_UNIX }; snprintf(sa.sun_path, sizeof sa.sun_path, "%s", p);
    int t = socket(AF_UNIX, SOCK_STREAM, 0);
    if (t >= 0 && connect(t, (struct sockaddr *)&sa, sizeof sa) == 0) { close(t); errno = EEXIST; return NULL; }   /* live owner */
    if (t >= 0) close(t);
    unlink(p); int l = socket(AF_UNIX, SOCK_STREAM, 0); if (l < 0) return NULL;
    if (bind(l, (struct sockaddr *)&sa, sizeof sa) || listen(l, 16)) { int e = errno; close(l); errno = e; return NULL; }
    pthread_mutex_lock(&G); int ch = -1; for (int i = 0; i < MAXCH; i++) if (!chans[i].used) { ch = i; break; }
    if (ch < 0) { pthread_mutex_unlock(&G); close(l); errno = ENOMEM; return NULL; }
    chan_t *c = &chans[ch]; memset(c, 0, sizeof *c); c->used = 1; c->lfd = l; snprintf(c->path, sizeof c->path, "%s", p);
    pthread_mutex_init(&c->m, NULL); pthread_condattr_t ca; pthread_condattr_init(&ca); pthread_condattr_setclock(&ca, CLOCK_MONOTONIC); pthread_cond_init(&c->cv, &ca);
    pthread_mutex_unlock(&G);
    pthread_t th; pthread_create(&th, NULL, acceptor, (void *)(intptr_t)ch); pthread_detach(th);
    name_attach_t *a = calloc(1, sizeof *a); a->chid = ch; return a;
}
int name_detach(name_attach_t *a, unsigned f) {
    (void)f; if (!a) { errno = EINVAL; return -1; } chan_t *c = &chans[a->chid]; c->closing = 1; shutdown(c->lfd, SHUT_RDWR); close(c->lfd); unlink(c->path);
    pthread_mutex_lock(&G); for (int i = 0; i < MAXCONN; i++) if (conns[i].active && conns[i].fd >= 0) shutdown(conns[i].fd, SHUT_RDWR); pthread_mutex_unlock(&G);
    c->used = 0; free(a); return 0;
}
/* ---- client side: coid death watcher -> COIDDEATH pulse to this process's channels ---- */
static pthread_once_t wonce = PTHREAD_ONCE_INIT;
static void *watcher(void *a) {
    (void)a;
    for (;;) {
        usleep(50000);
        for (int i = 0; i < MAXCONN; i++) {
            pthread_mutex_lock(&G); int fd = clis[i].used ? clis[i].fd : -1; int id = clis[i].id; pthread_mutex_unlock(&G);
            if (fd < 0) continue; char b; ssize_t r = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT);
            if (r == 0) {
                pthread_mutex_lock(&G); if (clis[i].used && clis[i].id == id && clis[i].fd == fd) clis[i].fd = -2; pthread_mutex_unlock(&G);   /* -2: dead, id still valid */
                for (int c = 0; c < MAXCH; c++) if (chans[c].used) push_pulse(c, _PULSE_CODE_COIDDEATH, id, 0);
            }
        }
    }
    return NULL;
}
static void start_watcher(void) { pthread_t t; pthread_create(&t, NULL, watcher, NULL); pthread_detach(t); }
int name_open(const char *name, int flags) {
    (void)flags; char p[256]; mkpath(p, sizeof p, name); struct sockaddr_un sa = { .sun_family = AF_UNIX }; snprintf(sa.sun_path, sizeof sa.sun_path, "%s", p);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0); if (fd < 0) return -1;
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa)) { close(fd); errno = ENOENT; return -1; }
    int32_t srv_chid = -1; struct ucred uc; socklen_t ul = sizeof uc;
    if (rd_full(fd, &srv_chid, sizeof srv_chid)) { close(fd); errno = ECONNREFUSED; return -1; }
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &uc, &ul)) uc.pid = -1;
    pthread_once(&wonce, start_watcher);
    pthread_mutex_lock(&G); for (int i = 0; i < MAXCONN; i++) if (!clis[i].used) {
        clis[i].srv_pid = uc.pid; clis[i].srv_chid = srv_chid;
        clis[i].used = 1; clis[i].id = next_id++; clis[i].fd = fd; clis[i].seq = 0; pthread_mutex_init(&clis[i].lock, NULL);
        int id = clis[i].id; pthread_mutex_unlock(&G); return id; }
    pthread_mutex_unlock(&G); close(fd); errno = EMFILE; return -1;
}
static cli_t *cli_by_id(int id) { for (int i = 0; i < MAXCONN; i++) if (clis[i].used && clis[i].id == id) return &clis[i]; return NULL; }
int name_close(int c) { return ConnectDetach(c); }
int ConnectDetach(int id) {
    pthread_mutex_lock(&G); cli_t *c = cli_by_id(id);
    if (c) { if (c->fd >= 0) close(c->fd); c->used = 0; pthread_mutex_unlock(&G); return 0; }
    for (int i = 0; i < MAXCONN; i++) if (conns[i].active && conns[i].id == id) {      /* server-side scoid: release the slot */
        pthread_mutex_lock(&conns[i].wlock); if (conns[i].fd >= 0) { close(conns[i].fd); conns[i].fd = -1; } pthread_mutex_unlock(&conns[i].wlock);
        conns[i].active = 0; pthread_mutex_unlock(&G); return 0; }
    pthread_mutex_unlock(&G); errno = EBADF; return -1;
}
int MsgSendPulse(int coid, int prio, int code, int value) {
    (void)prio; pthread_mutex_lock(&G); cli_t *c = cli_by_id(coid); int fd = c ? c->fd : -1; pthread_mutex_unlock(&G);
    if (!c) { errno = EBADF; return -1; } if (fd < 0) { errno = ESRCH; return -1; }
    req_hdr_t h = { MAGIC, K_PULSE, (int8_t)code, 0, 0, value, 0 };
    pthread_mutex_lock(&c->lock); int r = wr_full(fd, &h, sizeof h); pthread_mutex_unlock(&c->lock);
    if (r) { errno = ESRCH; return -1; } return 0;
}
int MsgSend(int coid, const void *sm, int sb, void *rm, int rb) {
    pthread_mutex_lock(&G); cli_t *c = cli_by_id(coid); int fd = c ? c->fd : -1; pthread_mutex_unlock(&G);
    int armed = tmo.armed, fl = tmo.flags; uint64_t ns = tmo.ns; tmo.armed = 0;
    if (!c) { errno = EBADF; return -1; } if (fd < 0) { errno = ESRCH; return -1; }
    pthread_mutex_lock(&c->lock); uint32_t seq = ++c->seq;
    req_hdr_t h = { MAGIC, K_MSG, 0, 0, seq, 0, (uint32_t)sb };
    if (wr_full(fd, &h, sizeof h) || (sb > 0 && wr_full(fd, sm, (size_t)sb))) { pthread_mutex_unlock(&c->lock); errno = ESRCH; return -1; }
    struct timespec dl; int use = armed && (fl & (_NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY)); if (use) abs_deadline(&dl, ns);
    for (;;) {
        int to = -1; if (use) { struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
            long long ms = (long long)(dl.tv_sec - now.tv_sec) * 1000 + (dl.tv_nsec - now.tv_nsec) / 1000000; if (ms < 0) ms = 0; to = (int)ms; }
        struct pollfd pf = { fd, POLLIN, 0 }; int pr = poll(&pf, 1, to);
        if (pr == 0) { pthread_mutex_unlock(&c->lock); errno = ETIMEDOUT; return -1; }
        if (pr < 0) { if (errno == EINTR) continue; pthread_mutex_unlock(&c->lock); return -1; }
        rep_hdr_t r; if (rd_full(fd, &r, sizeof r) || r.magic != MAGIC) { pthread_mutex_unlock(&c->lock); errno = ESRCH; return -1; }
        char *pl = NULL; if (r.len) { pl = malloc(r.len); if (!pl || rd_full(fd, pl, r.len)) { free(pl); pthread_mutex_unlock(&c->lock); errno = ESRCH; return -1; } }
        if (r.seq != seq) { free(pl); continue; }          /* late reply to an earlier, timed-out send */
        pthread_mutex_unlock(&c->lock);
        if (r.is_err) { free(pl); errno = r.status; return -1; }
        if (pl && rm && rb > 0) memcpy(rm, pl, r.len < (uint32_t)rb ? r.len : (uint32_t)rb);
        free(pl); return r.status;
    }
}
int MsgReceive(int chid, void *msg, int bytes, void *info) {
    (void)info; if (chid < 0 || chid >= MAXCH || !chans[chid].used) { errno = EBADF; return -1; } chan_t *c = &chans[chid];
    int armed = tmo.armed, fl = tmo.flags; uint64_t ns = tmo.ns; tmo.armed = 0; struct timespec dl; int use = armed && (fl & _NTO_TIMEOUT_RECEIVE); if (use) abs_deadline(&dl, ns);
    pthread_mutex_lock(&c->m);
    while (!c->head) {
        if (c->closing) { pthread_mutex_unlock(&c->m); errno = EBADF; return -1; }
        int rc = use ? pthread_cond_timedwait(&c->cv, &c->m, &dl) : pthread_cond_wait(&c->cv, &c->m);
        if (rc == ETIMEDOUT && !c->head) { pthread_mutex_unlock(&c->m); errno = ETIMEDOUT; return -1; }
    }
    ev_t *e = c->head; c->head = e->next; if (!c->head) c->tail = NULL; pthread_mutex_unlock(&c->m);
    int ret;
    if (e->is_pulse) {
        struct _pulse p; memset(&p, 0, sizeof p); p.code = e->code; p.value.sival_int = e->value; p.scoid = e->scoid;
        memcpy(msg, &p, (size_t)bytes < sizeof p ? (size_t)bytes : sizeof p); ret = 0;
    } else {
        ret = e->rcvid; pthread_mutex_lock(&G); for (int i = 0; i < MAXCONN; i++) if (pend[i].rcvid == ret) {
            uint32_t n = pend[i].len < (uint32_t)bytes ? pend[i].len : (uint32_t)bytes; if (n) memcpy(msg, pend[i].payload, n); break; }
        pthread_mutex_unlock(&G);
    }
    free(e); return ret;
}
static int take_pend(int rcvid, pend_t *out) {
    pthread_mutex_lock(&G); for (int i = 0; i < MAXCONN; i++) if (pend[i].rcvid == rcvid) { *out = pend[i]; pend[i].rcvid = 0; pthread_mutex_unlock(&G); return 0; }
    pthread_mutex_unlock(&G); return -1;
}
static int reply_common(int rcvid, int status, int is_err, const void *msg, int bytes) {
    pend_t p; if (take_pend(rcvid, &p)) { errno = ESRCH; return -1; }
    conn_t *cn = &conns[p.conn]; rep_hdr_t r = { MAGIC, p.seq, status, (uint32_t)is_err, (uint32_t)(bytes > 0 ? bytes : 0) }; int rc = 0;
    pthread_mutex_lock(&cn->wlock);
    if (cn->fd < 0 || wr_full(cn->fd, &r, sizeof r) || (bytes > 0 && wr_full(cn->fd, msg, (size_t)bytes))) { rc = -1; errno = ESRCH; }
    pthread_mutex_unlock(&cn->wlock); free(p.payload); return rc;
}
int MsgReply(int rcvid, int status, const void *msg, int bytes) { return reply_common(rcvid, status, 0, msg, bytes); }
int MsgError(int rcvid, int err) { return reply_common(rcvid, err, 1, NULL, 0); }
int MsgRead(int rcvid, void *msg, int bytes, int off) {
    int r = -1; pthread_mutex_lock(&G); for (int i = 0; i < MAXCONN; i++) if (pend[i].rcvid == rcvid) {
        if ((uint32_t)off > pend[i].len) { r = 0; break; } uint32_t n = pend[i].len - (uint32_t)off; if (n > (uint32_t)bytes) n = (uint32_t)bytes;
        if (n) memcpy(msg, (char *)pend[i].payload + off, n); r = (int)n; break; }
    pthread_mutex_unlock(&G); if (r < 0) errno = ESRCH; return r;
}

int ConnectServerInfo(pid_t pid, int coid, struct _server_info *info) {
    (void)pid; pthread_mutex_lock(&G); cli_t *c = cli_by_id(coid);
    if (!c) { pthread_mutex_unlock(&G); errno = EBADF; return -1; }
    int fd = c->fd; int32_t sp = c->srv_pid, sc = c->srv_chid; pthread_mutex_unlock(&G);
    if (fd < 0) { errno = ESRCH; return -1; }
    char b; if (recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT) == 0) { errno = ESRCH; return -1; }   /* server already gone */
    if (info) { memset(info, 0, sizeof *info); info->pid = sp; info->chid = sc; }
    return coid;
}

/* HOST test of the REAL poll_thread / query_manager / query_cell / build_json logic of src/telemetry_bridge.c against a
 * SIMULATED IPC peer (tool/host_shim_bridge_sim).  SIMULATED IPC BOUNDARY - NOT QNX EVIDENCE:
 *   name_open(), MsgSend(), ConnectDetach() and TimerTimeout() are replaced by an in-process scripted peer.  This validates the
 *   bridge's own decisions (drop dead connection, forced reconnect, request_id correlation, stale transitions, counters,
 *   watchdog, locking).  It does NOT prove QNX IPC semantics or a real safe_state_manager / virtual_cell restart.
 * build: gcc -O2 -Wall -Wextra -Wno-type-limits -pthread -DBR_POLL_WATCHDOG_MS=150 -Itool/host_shim_bridge_sim -Isrc \
 *            -Dmain=bridge_main -o /tmp/t_bridge_poll_lifecycle tool/t_bridge_poll_lifecycle.c                      */
#ifndef BR_POLL_WATCHDOG_MS
#define BR_POLL_WATCHDOG_MS 150u
#endif
#include "../src/telemetry_bridge.c"
#undef main

static int pass, fail;
#define CK(c, m) do { if (c) { pass++; printf("PASS: %s\n", m); } else { fail++; printf("FAIL: %s  (line %d)\n", m, __LINE__); } } while (0)

/* ------------------------------------------------------------ simulated peer */
enum { M_OK = 0, M_TIMEOUT, M_WRONG_ID, M_BAD_MAGIC };
static pthread_mutex_t sim_lk = PTHREAD_MUTEX_INITIALIZER;
static struct {
    int mgr_up, mgr_gen, mgr_mode; uint32_t mgr_state;
    int cell_up, cell_gen, cell_mode;
    int opens_mgr, opens_cell, detaches, q_mgr, q_cell;
} sim;
#define MGR_COID(g)  (100 + (g))
#define CELL_COID(g) (200 + (g))

int sim_name_open(const char *n)
{
    int r = -1;
    pthread_mutex_lock(&sim_lk);
    if (!strcmp(n, "mgr"))  { if (sim.mgr_up)  { r = MGR_COID(sim.mgr_gen);   sim.opens_mgr++; } else errno = ENOENT; }
    if (!strcmp(n, "cell")) { if (sim.cell_up) { r = CELL_COID(sim.cell_gen); sim.opens_cell++; } else errno = ENOENT; }
    if (r == -1 && errno != ENOENT) errno = ENOENT;
    pthread_mutex_unlock(&sim_lk);
    return r;
}
int sim_ConnectDetach(int c) { (void)c; pthread_mutex_lock(&sim_lk); sim.detaches++; pthread_mutex_unlock(&sim_lk); return 0; }

int sim_MsgSend(int c, const void *m, int n, void *r, int rn)
{
    const prt_state_query_t *q = m; int rc = 0, e = 0;
    (void)n;
    pthread_mutex_lock(&sim_lk);
    int is_mgr = (c >= 100 && c < 200), is_cell = (c >= 200);
    int alive = (is_mgr && sim.mgr_up && c == MGR_COID(sim.mgr_gen)) || (is_cell && sim.cell_up && c == CELL_COID(sim.cell_gen));
    int mode = is_mgr ? sim.mgr_mode : sim.cell_mode;
    if (!alive) { e = ESRCH; rc = -1; }                              /* the peer instance this coid referred to is gone */
    else if (mode == M_TIMEOUT) { e = ETIMEDOUT; rc = -1; }
    else if (q->magic != PRT_QUERY_MAGIC) { e = EBADMSG; rc = -1; }
    else if (is_mgr && q->query_type == PRT_QUERY_MANAGER_STATE) {
        prt_state_snapshot_t s; memset(&s, 0, sizeof s); sim.q_mgr++;
        s.magic = (mode == M_BAD_MAGIC) ? 0xDEADBEEFu : PRT_QUERY_MAGIC;
        s.request_id = (mode == M_WRONG_ID) ? q->request_id + 7u : q->request_id;
        s.state = sim.mgr_state; s.uptime_ms = 1000;
        memcpy(r, &s, (size_t)rn < sizeof s ? (size_t)rn : sizeof s);
    } else if (is_cell && q->query_type == PRT_QUERY_CELL_STATE) {
        prt_cell_snapshot_t s; memset(&s, 0, sizeof s); sim.q_cell++;
        s.magic = (mode == M_BAD_MAGIC) ? 0xDEADBEEFu : PRT_QUERY_MAGIC;
        s.request_id = (mode == M_WRONG_ID) ? q->request_id + 7u : q->request_id;
        s.completed_cycles = 3; s.current_cycle = 4;
        memcpy(r, &s, (size_t)rn < sizeof s ? (size_t)rn : sizeof s);
    } else if (is_cell && q->query_type == PRT_QUERY_CELL_FOUR_ARM) {
        rc = ENOSYS;                                                  /* simulated legacy cell: no four-arm support */
    } else { e = EBADMSG; rc = -1; }
    pthread_mutex_unlock(&sim_lk);
    if (e) errno = e;
    return rc;
}

/* ------------------------------------------------------------------ helpers */
static bridge_state_t bs;
static pthread_t pt; static struct poll_arg pa;

static void snap(int *stale, uint32_t *tot, uint32_t *con, uint32_t *rec, int *err, int *valid, uint64_t *lvm, uint32_t *state, int *plc)
{
    pthread_mutex_lock(&bs.lock);
    if (stale) { *stale = bs.stale; }
    if (tot) { *tot = bs.mq_fail_total; }
    if (con) { *con = bs.mq_fail_consec; }
    if (rec) { *rec = bs.mq_reconnects; }
    if (err) { *err = bs.mq_last_errno; }
    if (valid) { *valid = bs.have_valid; }
    if (lvm) { *lvm = bs.last_valid_ms; }
    if (state) { *state = bs.state; }
    if (plc) { *plc = bs.plc_data_available; }
    pthread_mutex_unlock(&bs.lock);
}
static int wait_for(int (*pred)(void), int ms)
{
    for (int i = 0; i < ms; i++) { if (pred()) return 1; usleep(1000); }
    return pred();
}
static int p_fresh(void)   { int st, v, pl; snap(&st, 0, 0, 0, 0, &v, 0, 0, &pl); return v && !st && pl; }
static int p_stale(void)   { int st; snap(&st, 0, 0, 0, 0, 0, 0, 0, 0); return st; }
static int p_plc_off(void) { int pl; snap(0, 0, 0, 0, 0, 0, 0, 0, &pl); return !pl; }
static void set(int *f, int v) { pthread_mutex_lock(&sim_lk); *f = v; pthread_mutex_unlock(&sim_lk); }
static int simget(int *f) { pthread_mutex_lock(&sim_lk); int v = *f; pthread_mutex_unlock(&sim_lk); return v; }

/* concurrent readers: every emitted line must be ONE complete JSON line */
static int rd_stop, rd_bad; static long rd_lines;   /* accessed only through __atomic_* builtins */
static void *reader(void *a)
{
    (void)a; char out[BRIDGE_TX_BUF];
    while (!__atomic_load_n(&rd_stop, __ATOMIC_RELAXED)) {
        pthread_mutex_lock(&bs.lock); size_t n = build_json(&bs, out, sizeof out); pthread_mutex_unlock(&bs.lock);
        if (n < 10 || out[0] != '{' || out[n - 1] != '\n' || out[n - 2] != '}' || strchr(out, '\n') != out + n - 1) __atomic_fetch_add(&rd_bad, 1, __ATOMIC_RELAXED);
        __atomic_fetch_add(&rd_lines, 1, __ATOMIC_RELAXED);
    }
    return NULL;
}

int main(void)
{
    char out[BRIDGE_TX_BUF]; size_t n;
    printf("t_bridge_poll_lifecycle: REAL telemetry_bridge.c poll logic vs SIMULATED IPC peer (host shim) - NOT QNX evidence\n");

    /* ---- pure helpers (no thread) ---- */
    {
        uint32_t t = UINT32_MAX - 1, c = 0, r = UINT32_MAX, ctr = 0xFFFFFFFFu; int le = 0, d;
        d = br_q_failure(&t, &c, &r, &le, ESRCH);
        CK(d == 1 && t == UINT32_MAX && r == UINT32_MAX && le == ESRCH, "dead connection (ESRCH) -> drop; cumulative counters saturate at UINT32_MAX");
        d = br_q_failure(&t, &c, &r, &le, ETIMEDOUT);
        CK(t == UINT32_MAX && r == UINT32_MAX && c == 2, "saturated cumulative counters never wrap to 0 (history is not erased)");
        uint32_t t2 = 0, c2 = 0, r2 = 0; int le2 = 0, drops = 0;
        for (int i = 1; i <= 4; i++) drops += br_q_failure(&t2, &c2, &r2, &le2, ETIMEDOUT);
        CK(drops == 0 && r2 == 0 && c2 == 4, "4 consecutive timeouts: connection kept, no reconnect counted");
        d = br_q_failure(&t2, &c2, &r2, &le2, ETIMEDOUT);
        CK(d == 1 && r2 == 1 && c2 == 5 && t2 == 5 && le2 == ETIMEDOUT, "5th consecutive timeout forces a reconnect");
        CK(br_next_request_id(&ctr) == 0xFFFFFFFFu && ctr == 0 && br_next_request_id(&ctr) == 1 && ctr == 2, "request_id wraps past 0 (0 is never issued)");
    }

    /* ---- build_json: watchdog marks a never-updated-for-too-long snapshot stale ---- */
    {
        bridge_state_t t; memset(&t, 0, sizeof t); t.stale = 0; t.plc_data_available = 1;
        t.timestamp_ms = prt_now_ms();
        pthread_mutex_init(&t.lock, NULL);
        n = build_json(&t, out, sizeof out);
        CK(n && strstr(out, "\"stale\":false") && strstr(out, "\"poll_stalled\":false"), "recent poll attempt: stale:false, poll_stalled:false");
        t.timestamp_ms = prt_now_ms() - (BR_POLL_WATCHDOG_MS + 100);
        n = build_json(&t, out, sizeof out);
        CK(n && strstr(out, "\"stale\":true") && strstr(out, "\"poll_stalled\":true"), "poll thread silent beyond the watchdog -> stale:true + poll_stalled:true");
        CK(!strstr(out, "\"pipeline3\":{"), "stalled snapshot emits NO live pipeline3 block");
        t.timestamp_ms = 0;
        n = build_json(&t, out, sizeof out);
        CK(n && strstr(out, "\"poll_stalled\":false"), "poll thread never started (hand-built state): watchdog rule not applied");
        t.stale = 1; t.timestamp_ms = prt_now_ms();
        n = build_json(&t, out, sizeof out);
        CK(strstr(out, "\"stale\":true"), "the poll thread's own stale verdict is never overridden to fresh");
        t.mq_fail_total = UINT32_MAX; t.cq_fail_total = UINT32_MAX;
        n = build_json(&t, out, sizeof out);
        CK(strstr(out, "\"fail_total\":4294967295"), "saturated counter is emitted as 4294967295, not 0");
    }

    /* ---- live poll thread vs the simulated peer ---- */
    memset(&bs, 0, sizeof bs); pthread_mutex_init(&bs.lock, NULL); bs.stale = 1;
    sim.mgr_up = 1; sim.cell_up = 1; sim.mgr_state = 0;
    pa.mgr_name = "mgr"; pa.cell_name = "cell"; pa.poll_ms = 5; pa.bs = &bs; g_quit = 0;
    pthread_t rd[3];
    CK(pthread_create(&pt, NULL, poll_thread, &pa) == 0, "poll thread started");
    for (int i = 0; i < 3; i++) pthread_create(&rd[i], NULL, reader, NULL);

    CK(wait_for(p_fresh, 2000), "manager + cell reachable -> valid snapshot, stale cleared");
    { uint32_t tot, con, rec; snap(0, &tot, &con, &rec, 0, 0, 0, 0, 0);
      CK(tot == 0 && con == 0 && rec == 0, "healthy: all failure counters zero"); }

    /* manager restart: the old coid is dead (ESRCH) and name_open() finds the new instance */
    { uint64_t lv0; uint32_t st0; snap(0, 0, 0, 0, 0, 0, &lv0, &st0, 0);
      pthread_mutex_lock(&sim_lk); sim.mgr_up = 0; pthread_mutex_unlock(&sim_lk);
      CK(wait_for(p_stale, 2000), "manager gone -> snapshot STALE (never kept fresh)");
      uint64_t lv1; uint32_t st1; int valid; snap(0, 0, 0, 0, 0, &valid, &lv1, &st1, 0);
      CK(valid && lv1 == lv0 && st1 == st0, "last valid values preserved, last_valid_ms NOT advanced while stale");
      pthread_mutex_lock(&bs.lock); n = build_json(&bs, out, sizeof out); pthread_mutex_unlock(&bs.lock);
      CK(strstr(out, "\"stale\":true") != NULL, "stale is on the wire while the manager is down");
      pthread_mutex_lock(&sim_lk); sim.mgr_gen++; sim.mgr_state = 1; sim.mgr_up = 1; pthread_mutex_unlock(&sim_lk);   /* NEW instance, new coid */
      CK(wait_for(p_fresh, 3000), "manager restarted -> bridge reconnects by name and the snapshot becomes fresh again");
      uint32_t tot, con, rec, st; int err; snap(0, &tot, &con, &rec, &err, 0, 0, &st, 0);
      CK(tot >= 1 && rec >= 1 && err == ESRCH, "restart recorded: fail_total>=1, reconnects>=1, last_errno=ESRCH");
      CK(con == 0, "consecutive reset by a valid reply");
      CK(tot >= 1, "cumulative fail_total NOT reset by recovery (history kept)");
      CK(st == 1, "post-restart value comes from the NEW instance (no stale connection reuse)");
      CK(simget(&sim.opens_mgr) >= 2 && simget(&sim.detaches) >= 1, "dead connection was detached and name_open() re-run");
    }

    /* timeouts: connection kept until 5 consecutive, then forced reconnect */
    { uint32_t rec0, tot0; snap(0, &tot0, 0, &rec0, 0, 0, 0, 0, 0); int o0 = simget(&sim.opens_mgr);
      set(&sim.mgr_mode, M_TIMEOUT);
      CK(wait_for(p_stale, 2000), "manager reply timeouts -> STALE");
      usleep(120 * 1000);
      uint32_t tot, rec; int err; snap(0, &tot, 0, &rec, &err, 0, 0, 0, 0);
      CK(tot >= tot0 + 5 && err == ETIMEDOUT && rec > rec0, "after >=5 consecutive timeouts a reconnect is forced (last_errno=ETIMEDOUT)");
      CK(simget(&sim.opens_mgr) > o0, "forced reconnect re-ran name_open()");
      set(&sim.mgr_mode, M_OK);
      CK(wait_for(p_fresh, 2000), "reply returns -> fresh again");
    }

    /* reply correlation: a reply for ANOTHER request must never become state */
    { uint32_t st0; snap(0, 0, 0, 0, 0, 0, 0, &st0, 0);
      pthread_mutex_lock(&sim_lk); sim.mgr_state = 2; sim.mgr_mode = M_WRONG_ID; pthread_mutex_unlock(&sim_lk);
      CK(wait_for(p_stale, 2000), "reply with a foreign request_id -> STALE");
      usleep(60 * 1000);
      uint32_t st; int err; snap(0, 0, 0, 0, &err, 0, 0, &st, 0);
      CK(err == EPROTO && st == st0, "foreign request_id rejected (EPROTO); its payload (state=2) never published");
      pthread_mutex_lock(&sim_lk); sim.mgr_mode = M_BAD_MAGIC; pthread_mutex_unlock(&sim_lk);
      usleep(60 * 1000); snap(0, 0, 0, 0, 0, 0, 0, &st, 0);
      CK(st == st0, "bad-magic reply never published");
      pthread_mutex_lock(&sim_lk); sim.mgr_mode = M_OK; sim.mgr_state = 1; pthread_mutex_unlock(&sim_lk);
      CK(wait_for(p_fresh, 2000), "correct replies resume -> fresh");
    }

    /* cell restart: same lifecycle as the manager (previously the cell connection was never re-opened) */
    { pthread_mutex_lock(&sim_lk); sim.cell_up = 0; pthread_mutex_unlock(&sim_lk);
      CK(wait_for(p_plc_off, 2000), "cell gone -> plc_data_available=0 (a previous PLC value is never reused as current)");
      pthread_mutex_lock(&sim_lk); sim.cell_gen++; sim.cell_up = 1; pthread_mutex_unlock(&sim_lk);
      CK(wait_for(p_fresh, 3000), "cell restarted -> bridge re-opens the cell by name; PLC telemetry available again");
      pthread_mutex_lock(&bs.lock); uint32_t ct = bs.cq_fail_total, cr = bs.cq_reconnects; int ce = bs.cq_last_errno; uint32_t cc = bs.cq_fail_consec; pthread_mutex_unlock(&bs.lock);
      CK(ct >= 1 && cr >= 1 && ce == ESRCH && cc == 0, "cell restart recorded in cumulative counters; consecutive reset");
      set(&sim.cell_mode, M_WRONG_ID);
      CK(wait_for(p_plc_off, 2000), "cell reply with a foreign request_id rejected -> PLC unavailable");
      set(&sim.cell_mode, M_OK);
      CK(wait_for(p_fresh, 3000), "cell recovers");
    }

    /* concurrency: restart storm while readers hammer build_json */
    for (int i = 0; i < 20; i++) {
        pthread_mutex_lock(&sim_lk); sim.mgr_up = 0; sim.cell_up = 0; pthread_mutex_unlock(&sim_lk); usleep(8000);
        pthread_mutex_lock(&sim_lk); sim.mgr_gen++; sim.cell_gen++; sim.mgr_up = 1; sim.cell_up = 1; pthread_mutex_unlock(&sim_lk); usleep(12000);
    }
    CK(wait_for(p_fresh, 3000), "after a restart storm the bridge converges to fresh");
    __atomic_store_n(&rd_stop, 1, __ATOMIC_RELAXED); for (int i = 0; i < 3; i++) pthread_join(rd[i], NULL);
    CK(rd_lines > 100 && rd_bad == 0, "3 concurrent readers: every line complete, single-line, newline-terminated");

    /* watchdog end-to-end: stop the poll thread while the last verdict was fresh */
    g_quit = 1; pthread_join(pt, NULL);
    pthread_mutex_lock(&bs.lock); int last_stale = bs.stale; n = build_json(&bs, out, sizeof out); pthread_mutex_unlock(&bs.lock);
    CK(last_stale == 0 && strstr(out, "\"stale\":false") && strstr(out, "\"poll_stalled\":false"), "just after the last poll: stale:false (the poll thread's final verdict)");
    usleep((BR_POLL_WATCHDOG_MS + 80) * 1000);
    pthread_mutex_lock(&bs.lock); n = build_json(&bs, out, sizeof out); pthread_mutex_unlock(&bs.lock);
    CK(strstr(out, "\"stale\":true") && strstr(out, "\"poll_stalled\":true"), "poll thread dead: the wire now says stale:true / poll_stalled:true");
    CK(strstr(out, "\"bridge_health\":{") && strstr(out, "\"cell_query\":{"), "additive bridge_health block present");

    printf("\nSUMMARY: %d passed, %d failed  (SIMULATED IPC; not QNX evidence)\n", pass, fail);
    return fail ? 1 : 0;
}

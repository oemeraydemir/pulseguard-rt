/*
 * t_manager_reassert.c - HOST test of src/safe_state_manager.c (the REAL source, included) for the RESUME-ACK reassertion ("Option A").
 *
 *   * The cell is a MOCK (tool-local): it records the commands it receives and models what virtual_cell does - it applies RESUME to its model
 *     BEFORE the receipt is sent.  This is NOT virtual_cell, NOT the guest, NOT QNX, NOT physical equipment.  A PASS here proves the manager's
 *     ack controller + RESET decision logic on the host; it is not real-cell or target evidence.
 *   * What is real: send_cmd / handle_ack / check_timeout / reset_try_resume are the production functions.  What is mirrored by the harness:
 *     the PROTECT / CLEAR / ACK-finalize bookkeeping that lives inside main() (mirror_protect, mirror_clear, finalize) - copied from main's branches.
 *   * Two builds: default (feature OFF: original behaviour, incl. the documented pre-existing divergence) and -DPRT_REASSERT_STOP_ON_REJECTED_RESET (Option A).
 *
 * build (default): gcc -O2 -Wall -pthread -Itool/host_shim_mgr -Itool/host_shim_bridge -Isrc -Dmain=manager_main -o t_mgr_default tool/t_manager_reassert.c
 * build (Option A): same + -DPRT_REASSERT_STOP_ON_REJECTED_RESET
 */
#define _GNU_SOURCE
#include "../src/safe_state_manager.c"
#undef main                                  /* -Dmain=manager_main renamed the manager's main(); the test has its own */
#include <unistd.h>

#ifdef PRT_REASSERT_STOP_ON_REJECTED_RESET
#define OPT_A 1
#else
#define OPT_A 0
#endif

/* ------------------------------ mock cell (transport) ------------------------------ */
typedef struct { uint8_t type; uint32_t seq; } mcmd_t;
static struct { int reachable, send_fails, stopped; int n; mcmd_t cmd[64]; } M;   /* stopped = the mock plant model is stopped */
name_attach_t *name_attach(void *d, const char *p, unsigned f) { (void)d; (void)p; (void)f; return NULL; }
int name_detach(name_attach_t *a, unsigned f) { (void)a; (void)f; return -1; }
int name_open(const char *n, int f) { (void)n; (void)f; return M.reachable ? 7 : -1; }
int MsgReceive(int c, void *m, int n, void *i) { (void)c; (void)m; (void)n; (void)i; return -1; }
int MsgError(int r, int e) { (void)r; (void)e; return -1; }
int MsgRead(int r, void *m, int n, int o) { (void)r; (void)m; (void)n; (void)o; return -1; }
int MsgSendPulse(int coid, int prio, int code, int val)
{
    (void)coid; (void)prio; (void)code;
    if (M.send_fails) return -1;
    uint8_t t; uint32_t s;
    if (prt_cell_unpack((uint32_t)val, &t, &s) != 0 || M.n >= 64) return -1;
    M.cmd[M.n].type = t; M.cmd[M.n].seq = s; M.n++;
    M.stopped = (t == PRT_CELL_CMD_SAFE_STOP) ? 1 : 0;        /* RESUME is applied to the model BEFORE any receipt (as virtual_cell does) */
    return 0;
}
static int count_cmds(uint8_t type) { int c = 0; for (int i = 0; i < M.n; i++) if (M.cmd[i].type == type) c++; return c; }

/* ------------------------------ harness manager state (mirror of main()'s locals) ------------------------------ */
static ack_ctrl_t A;
static state_t st;
static int fault_active, cleared;
static uint32_t act_seq, high;
static int checks, fails;
#define CK(c, m) do { checks++; if (c) printf("PASS  %s\n", m); else { fails++; printf("FAIL  %s\n", m); } } while (0)

static void reset_world(void)
{
    memset(&M, 0, sizeof M); M.reachable = 1;
    ack_ctrl_init(&A, "mock_cell", 0);
    if (A.obs) fclose(A.obs);
    A.obs = tmpfile();                                     /* portable (no /tmp: native Windows and MSYS resolve it differently) */
    st = ST_NORMAL; fault_active = 0; cleared = 0; act_seq = 0; high = 0;
}
/* mirror of main()'s PROTECT branch for a NEWER fault (fseq > high) */
static void mirror_protect(uint32_t fseq)
{
    if (fseq <= high) return;
    if (A.reset_pending_finalize) { A.reset_pending_finalize = 0; A.pending_active = 0; A.actuator_result = 0; }
    st = ST_SAFE_ACTIVE; fault_active = 1; cleared = 0; act_seq = fseq; high = fseq;
    send_cmd(&A, PRT_CELL_CMD_SAFE_STOP, "SAFE_STOP");
}
static void mirror_clear(uint32_t fseq) { if (st != ST_NORMAL && fault_active && fseq == act_seq) cleared = 1; }
static void ack(uint8_t state, uint8_t zero, uint32_t seq)       /* mirror of ack_rx_drain -> handle_ack; finalize like main() */
{
    uint32_t raw = prt_ack_pack(state, zero, seq);
    if (handle_ack(&A, raw, 1)) { st = ST_NORMAL; fault_active = 0; cleared = 0; act_seq = 0; }
}
static void tick_timeout(void) { check_timeout(&A, 1, st); }
static void wait_deadline(void) { usleep((PRT_CELL_ACK_TIMEOUT_MS + 60) * 1000); }
static void reset_request(void) { reset_try_resume(&A, st, act_seq, high); }       /* production function; main() calls it iff state != NORMAL && condition_cleared */
static int obs_has(const char *needle)
{
    fflush(A.obs); rewind(A.obs); char ln[1024];
    while (fgets(ln, sizeof ln, A.obs)) if (strstr(ln, needle)) return 1;
    return 0;
}
/* count LINES containing `needle`; a whole-stream "is it anywhere" check is too weak to prove that a SPECIFIC episode
 * (e.g. the failed RESUME, as opposed to the reasserted SAFE_STOP) produced its own record. */
static int obs_count(const char *needle)
{
    int n = 0; fflush(A.obs); rewind(A.obs); char ln[1024];
    while (fgets(ln, sizeof ln, A.obs)) if (strstr(ln, needle)) n++;
    return n;
}
/* common precondition: latched fault 1, cell stopped + ACKed (zero motion), CLEAR observed -> a RESET is permitted */
static void latched_stopped_cleared(void)
{
    reset_world();
    mirror_protect(1);
    ack(PRT_ACK_STATE_SAFE_STOPPED, 1, A.pending_seq);
    mirror_clear(1);
}
#define LATCH_INTACT() (st == ST_SAFE_ACTIVE && fault_active && act_seq == 1 && high == 1)

/* ------------------------------ scenarios ------------------------------ */
static void s1_lost_resume_ack(void)
{
    printf("-- S1 lost RESUME ACK (cell applied RESUME, receipt dropped)\n");
    latched_stopped_cleared();
    CK(M.stopped && A.actuator_result == PRT_ACK_STATE_SAFE_STOPPED, "precondition: cell STOPPED, manager actuator SAFE_STOPPED");
    reset_request();
    CK(A.reset_pending_finalize && A.pending_type == PRT_CELL_CMD_RESUME && !M.stopped, "RESUME sent; cell model is RUNNING (applied before the lost receipt)");
    {   /* wrong-type answers to a pending RESUME must not finalize the RESET (and must not leave the latch) */
        uint32_t rseq = A.pending_seq;
        ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rseq);
        CK(st == ST_SAFE_ACTIVE && A.reset_pending_finalize && A.pending_active && A.actuator_result == 0, "SAFE_STOPPED answering a pending RESUME: rejected, no NORMAL, RESET still pending");
        ack(PRT_ACK_STATE_STOP_RECEIVED, 0, rseq);
        CK(st == ST_SAFE_ACTIVE && A.reset_pending_finalize && A.pending_active && A.actuator_result == 0, "STOP_RECEIVED answering a pending RESUME: rejected, no NORMAL");
    }
    wait_deadline(); tick_timeout();
    CK(LATCH_INTACT(), "manager still latched SAFE_STATE_ACTIVE, fault latch + high-water untouched");
    CK(count_cmds(PRT_CELL_CMD_RESUME) == 1, "exactly one RESUME was ever sent: no automatic RESUME retry");
    CK(!A.reset_pending_finalize, "RESET rejected (RESUME ACK timeout), no finalize");
#if OPT_A
    CK(count_cmds(PRT_CELL_CMD_SAFE_STOP) == 2 && M.stopped, "Option A: exactly ONE fresh SAFE_STOP episode; cell model STOPPED again");
    CK(A.reassert_attempted && A.reassert_seq_valid && A.pending_active && A.pending_type == PRT_CELL_CMD_SAFE_STOP && A.pending_seq == A.reassert_seq, "reassertion recorded; its own pending episode armed (new sequence)");
    CK(A.actuator_result == 0, "actuator UNKNOWN until the reasserted STOP is ACKed (no fabricated SAFE_STOPPED)");
    int before = M.n;
    wait_deadline(); tick_timeout(); tick_timeout(); wait_deadline(); tick_timeout();
    CK(M.n == before && count_cmds(PRT_CELL_CMD_SAFE_STOP) == 2, "bounded: no further command after the reasserted STOP times out");
    CK(A.actuator_result == 0 && !A.pending_active && LATCH_INTACT(), "reasserted STOP unacknowledged -> UNKNOWN, latch intact");
    /* THE FAILED RESUME KEEPS ITS OWN UNKNOWN ROW.  When the reasserted STOP times out, the FAILED RESUME's deadline has also
     * passed, but it expired *into* a new pending episode rather than into pending_active == 0.  A check that only tested
     * "!pending_active" would therefore skip this observation and the RESUME would silently lose its UNKNOWN -- the ledger would
     * show a RESUME that never timed out.  Asserted here so that fix cannot be undone unnoticed. */
    CK(obs_has("command_timeout_unknown"), "the failed RESUME still records command_timeout_unknown (its own UNKNOWN row)");
    /* Counted, not merely present: the whole-stream "is it anywhere" form stays green even when the RESUME's UNKNOWN is
     * dropped, because the reasserted SAFE_STOP's own timeout still matches.  The failed RESUME must contribute its OWN row
     * with command="RESUME" and cmd_seq = the reasserted seq (the RESUME's episode was re-armed by send_cmd(SAFE_STOP), so
     * the observed seq is the reassert sequence, not retroactively the RESUME's).  Exactly one such row must exist. */
    CK(obs_count("\"what\":\"command_timeout_unknown\",\"command\":\"RESUME\"") == 1,
       "exactly one command_timeout_unknown row carries the failed RESUME (counted, not merely present)");
#else
    CK(count_cmds(PRT_CELL_CMD_SAFE_STOP) == 1 && !M.stopped, "DEFAULT build: no reassertion; cell stays RUNNING while manager is latched (the documented pre-existing divergence)");
    CK(A.actuator_result == 0, "DEFAULT build: actuator UNKNOWN");
#endif
}

static void s2_reasserted_stop_acked(void)
{
#if OPT_A
    printf("-- S2 reasserted STOP is ACKed\n");
    latched_stopped_cleared(); reset_request(); wait_deadline(); tick_timeout();
    uint32_t rs = A.reassert_seq; int n0 = M.n;
    ack(PRT_ACK_STATE_STOP_RECEIVED, 0, rs);
    CK(A.pending_active && A.actuator_result == PRT_ACK_STATE_STOP_RECEIVED, "STOP_RECEIVED is a receipt only: episode stays pending");
    ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs);
    CK(!A.pending_active && A.actuator_result == PRT_ACK_STATE_SAFE_STOPPED && M.stopped, "valid SAFE_STOPPED completes the episode; cell STOPPED");
    CK(LATCH_INTACT() && M.n == n0 && count_cmds(PRT_CELL_CMD_RESUME) == 1, "still latched; no command sent by the ACK; no automatic RESUME");
#endif
}

static void s3_reasserted_stop_ack_lost(void)
{
#if OPT_A
    printf("-- S3 reasserted STOP, ACK lost\n");
    latched_stopped_cleared(); reset_request(); wait_deadline(); tick_timeout();
    uint32_t rs = A.reassert_seq; wait_deadline(); tick_timeout();
    CK(A.actuator_result == 0 && !A.pending_active && LATCH_INTACT(), "ACK lost -> actuator UNKNOWN, latch intact");
    ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs);                       /* late ACK after the deadline */
    CK(A.actuator_result == 0, "late SAFE_STOPPED after the timeout never retroactively establishes SAFE_STOPPED");
    CK(count_cmds(PRT_CELL_CMD_SAFE_STOP) == 2 && count_cmds(PRT_CELL_CMD_RESUME) == 1, "no extra STOP, no RESUME");
#endif
}

static void s4_ack_abuse(void)
{
#if OPT_A
    printf("-- S4 late / duplicate / wrong-sequence / wrong-type / malformed ACKs on the reasserted STOP\n");
    latched_stopped_cleared(); reset_request();
    uint32_t resume_seq = A.pending_seq; wait_deadline(); tick_timeout();
    uint32_t rs = A.reassert_seq;
    ack(PRT_ACK_STATE_RESUME_RECEIVED, 0, resume_seq);            /* late receipt of the OLD resume */
    CK(A.pending_active && A.pending_seq == rs && A.actuator_result == 0 && st == ST_SAFE_ACTIVE, "late RESUME_RECEIVED for the old seq: rejected, state unchanged, no NORMAL");
    ack(PRT_ACK_STATE_RESUME_RECEIVED, 0, rs);                    /* right seq, wrong type for a SAFE_STOP */
    CK(A.pending_active && A.actuator_result == 0, "wrong-type ACK (RESUME_RECEIVED for a SAFE_STOP) rejected");
    ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs + 5);                   /* wrong sequence */
    CK(A.pending_active && A.actuator_result == 0, "wrong-sequence SAFE_STOPPED rejected");
    handle_ack(&A, UINT32_C(0xFFFFFFFF), 1);                      /* malformed wire value */
    CK(A.pending_active && A.actuator_result == 0, "malformed ACK rejected");
    ack(PRT_ACK_STATE_STOP_RECEIVED, 0, rs);
    ack(PRT_ACK_STATE_STOP_RECEIVED, 0, rs);                      /* duplicate receipt */
    CK(A.pending_active && A.actuator_result == PRT_ACK_STATE_STOP_RECEIVED, "duplicate STOP_RECEIVED rejected; still only a receipt");
    ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs);
    CK(!A.pending_active && A.actuator_result == PRT_ACK_STATE_SAFE_STOPPED && LATCH_INTACT(), "only the valid matching SAFE_STOPPED completes it");
    ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs);                       /* duplicate after completion */
    CK(A.actuator_result == PRT_ACK_STATE_SAFE_STOPPED && !A.pending_active && count_cmds(PRT_CELL_CMD_SAFE_STOP) == 2, "duplicate ACK after completion ignored");
#endif
}

static void s5_reset_vs_pending_stop(void)
{
    printf("-- S5 RESET while a SAFE_STOP is pending\n");
#if OPT_A
    latched_stopped_cleared(); reset_request(); wait_deadline(); tick_timeout();
    uint32_t rs = A.reassert_seq; int n0 = M.n;
    reset_request();
    CK(M.n == n0 && A.pending_active && A.pending_seq == rs && A.pending_type == PRT_CELL_CMD_SAFE_STOP, "RESET while the reasserted STOP is unacknowledged: NO RESUME sent, STOP episode untouched");
    CK(M.stopped && LATCH_INTACT() && !A.reset_pending_finalize, "cell stays STOPPED; latch intact; no RESET pending");
    /* The refusal must be recorded under its OWN name.  Reporting it as reset_ignored_previous_pending would be wrong:
     * nothing was IGNORED (it was REFUSED for a different reason) and pgrt's reset_decision stage could not tell the two
     * apart, so a real refusal would render as an "ignored" duplicate.  Asserted by NAME + detail, and asserted NOT to be
     * mislabelled as the duplicate-RESET case. */
    CK(obs_has("\"reset_rejected_reassert_pending\""), "the refusal is recorded in the observation stream under its own name");
    CK(!obs_has("reset_ignored_previous_pending"), "the refusal is NOT mislabelled as an ignored duplicate RESET");
    CK(obs_has("latch_kept"), "the observation records that the latch was kept");
    ack(PRT_ACK_STATE_SAFE_STOPPED, 1, rs);
    reset_request();                                              /* a NEW operator RESET after the STOP was ACKed is a new transaction */
    CK(A.pending_type == PRT_CELL_CMD_RESUME && A.reset_pending_finalize && count_cmds(PRT_CELL_CMD_RESUME) == 2, "after the STOP is ACKed a NEW operator RESET starts a fresh RESUME transaction");
#else
    /* DOCUMENTED PRE-EXISTING BEHAVIOUR (finding F1), not introduced by Option A: reset_try_resume() does not look at a pending SAFE_STOP;
     * arm_episode() overwrites it.  Recorded so that a later change is noticed, not as an endorsement. */
    latched_stopped_cleared();
    mirror_protect(2);                                            /* newer fault: SAFE_STOP pending */
    cleared = 1; act_seq = 2;                                     /* controller observed the cause clear very quickly */
    uint32_t stop_seq = A.pending_seq;
    reset_request();
    CK(A.pending_type == PRT_CELL_CMD_RESUME && A.pending_seq != stop_seq, "DEFAULT build (F1): a RESET can overtake a pending SAFE_STOP (the STOP episode is abandoned)");
#endif
}

static void s6_new_transaction_is_bounded_per_transaction(void)
{
#if OPT_A
    printf("-- S6 a second failed RESUME transaction gets its own single reassertion\n");
    latched_stopped_cleared(); reset_request(); wait_deadline(); tick_timeout();      /* txn 1 fails -> STOP #2 */
    ack(PRT_ACK_STATE_SAFE_STOPPED, 1, A.reassert_seq);
    reset_request(); wait_deadline(); tick_timeout();                                 /* operator RESET -> txn 2 fails -> STOP #3 */
    CK(count_cmds(PRT_CELL_CMD_RESUME) == 2 && count_cmds(PRT_CELL_CMD_SAFE_STOP) == 3, "each operator-initiated failed RESUME transaction yields exactly one reassertion (2 RESUME, 3 STOP in total)");
    int n0 = M.n; wait_deadline(); tick_timeout(); tick_timeout();
    CK(M.n == n0 && LATCH_INTACT(), "no unbounded loop; latch intact");
#endif
}

static void s7_new_protect_during_resume(void)
{
    printf("-- S7 newer PROTECT while a RESUME is pending\n");
    latched_stopped_cleared(); reset_request();
    CK(A.reset_pending_finalize, "precondition: RESUME pending");
    mirror_protect(2);
    CK(!A.reset_pending_finalize && A.pending_type == PRT_CELL_CMD_SAFE_STOP && st == ST_SAFE_ACTIVE && act_seq == 2 && high == 2 && M.stopped, "newer PROTECT cancels the pending RESET, latches fault 2 and commands a new SAFE_STOP");
    int n0 = M.n; wait_deadline(); tick_timeout();
    CK(count_cmds(PRT_CELL_CMD_RESUME) == 1 && M.n == n0, "the abandoned RESUME's timeout fires no reassertion (it is no longer pending): STOP count unchanged");
    CK(A.actuator_result == 0 && st == ST_SAFE_ACTIVE, "the new STOP times out unacknowledged -> UNKNOWN, still latched");
}

static void s8_cell_disappears(void)
{
    printf("-- S8 cell disappears / send failures\n");
    latched_stopped_cleared(); reset_request();
    M.reachable = 0; A.cell_coid = -1;                            /* the cell process is gone: name_open fails */
    wait_deadline(); tick_timeout();
    CK(LATCH_INTACT() && A.actuator_result == 0 && !A.pending_active, "RESUME timeout with the cell gone: latch intact, actuator UNKNOWN");
#if OPT_A
    CK(A.reassert_attempted && !A.reassert_seq_valid, "the reassertion attempt was RECORDED before sending even though the send failed");
    int n0 = M.n; M.reachable = 1;                                 /* cell comes back */
    for (int i = 0; i < 5; i++) { wait_deadline(); tick_timeout(); }
    CK(M.n == n0 && count_cmds(PRT_CELL_CMD_SAFE_STOP) == 1, "no retry after the failed attempt, even when the cell returns (no command until a new operator RESET)");
    CK(obs_has("command_not_sent"), "the failed reassertion is recorded as command_not_sent");
#endif
    /* a RESET while the cell is unreachable is REJECTED fail-closed */
    latched_stopped_cleared(); M.reachable = 0; A.cell_coid = -1; reset_request();
    CK(!A.reset_pending_finalize && LATCH_INTACT() && A.actuator_result == 0, "RESET with the cell unreachable: rejected, latch kept, UNKNOWN");
    /* MsgSendPulse failure on the reassertion */
    latched_stopped_cleared(); reset_request(); M.send_fails = 1; wait_deadline(); tick_timeout();
    CK(LATCH_INTACT() && A.actuator_result == 0 && !A.pending_active, "send failure on the reassertion: latch intact, UNKNOWN, nothing pending (no fabricated STOP)");
#if OPT_A
    CK(A.reassert_attempted, "send-failure attempt recorded: no second attempt");
#endif
}

static void s9_manager_restart(void)
{
    printf("-- S9 manager restart (what a fresh manager does in this harness; NOT a recovery claim)\n");
    latched_stopped_cleared();
    ack_ctrl_t old = A; (void)old;
    ack_ctrl_init(&A, "mock_cell", 0);                             /* a new manager process: volatile state is gone */
    st = ST_NORMAL; fault_active = 0; cleared = 0; act_seq = 0; high = 0;
    CK(st == ST_NORMAL && high == 0 && !A.pending_active && A.actuator_result == 0, "restarted manager: NORMAL, high-water 0, nothing pending: the latch is NOT inherited (volatile)");
#if OPT_A
    CK(!A.reassert_attempted && !A.reassert_seq_valid, "no reassertion state survives a restart");
#endif
    CK(M.n == 2 || M.n >= 1, "(information) the mock cell kept the commands of the previous manager session; the new manager issued none");
    /* main() only reaches reset_try_resume() when state != NORMAL; a fresh NORMAL manager therefore cannot send RESUME.  That guard is in main():
     * verified here by reading the source, not by running main. */
    char srcp[1024]; snprintf(srcp, sizeof srcp, "%s", __FILE__);                      /* path of THIS file as given to the compiler */
    { char *sl = strrchr(srcp, '/'); char *bs = strrchr(srcp, '\\'); if (bs && (!sl || bs > sl)) sl = bs; if (sl) *sl = 0; else strcpy(srcp, "."); }
    strncat(srcp, "/../src/safe_state_manager.c", sizeof srcp - strlen(srcp) - 1);
    FILE *f = fopen(srcp, "r");
    int guard = 0;
    if (f) { char ln[512]; int seen_normal = 0; while (fgets(ln, sizeof ln, f)) { if (strstr(ln, "if (state == ST_NORMAL) {")) seen_normal = 1; if (seen_normal && strstr(ln, "reset_try_resume(&actl")) { guard = 1; break; } } fclose(f); }
    CK(f != NULL, "source file for the structural check was found");
    CK(guard, "source check: main() calls reset_try_resume only in the non-NORMAL branch (RESET in NORMAL is a no-op)");
}

int main(void)
{
    printf("t_manager_reassert: build=%s  (MOCK cell, HOST, real safe_state_manager.c ack controller)\n", OPT_A ? "OPTION_A (-DPRT_REASSERT_STOP_ON_REJECTED_RESET)" : "DEFAULT (feature off)");
    s1_lost_resume_ack(); s2_reasserted_stop_acked(); s3_reasserted_stop_ack_lost(); s4_ack_abuse(); s5_reset_vs_pending_stop();
    s6_new_transaction_is_bounded_per_transaction(); s7_new_protect_during_resume(); s8_cell_disappears(); s9_manager_restart();
    printf("SUMMARY: %d checks, %d failed (build=%s)\n", checks, fails, OPT_A ? "OPTION_A" : "DEFAULT");
    return fails ? 1 : 0;
}

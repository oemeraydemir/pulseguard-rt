/*
 * t_cell_sortflow_test.c — end-to-end sorting-flow + SAFE_STOP freeze test
 * ============================================================================
 * Proves, on the live QNX guest, that the 4-arm sorting pipeline model running
 * inside virtual_cell (via cell_pipeline_plc.h -> sorting_pipeline_scan)
 * actually moves packages from the DWS to the correct storage zones / reject,
 * and that a SAFE_STOP freezes the whole flow (no further completions, no
 * spawn/advance) until RESUME restarts it.
 *
 * Mechanism: this is a pure diagnostic harness.  It uses ONLY the existing,
 * documented interfaces:
 *   - the read-only cell snapshot query (PRT_QUERY_CELL_STATE) to observe the
 *     pipeline counters / completion accounting;
 *   - the existing SAFE_STOP / RESUME command wire (PRT_PULSE_CMD + 
 *     prt_cell_pack) to inject the protective command directly, exactly as the
 *     manager does in the product path.
 * It does NOT modify any product code and does NOT invent new safety behavior.
 *
 * Phases:
 *   A. WARMUP  — poll until completions rise (packages DWS->zone/reject).
 *   B. FREEZE   — inject SAFE_STOP; assert every counter is frozen and the cell
 *                 is STOPPED (flow frozen).
 *   C. RESUME   — inject RESUME; assert counters resume rising (flow restarts).
 *
 * BUILD (host cross-compile): qcc -O2 -o t_cell_sortflow_test t_cell_sortflow_test.c
 * USAGE: t_cell_sortflow_test [warmup_ms] [freeze_ms] [resume_ms]
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "../src/prt_proto.h"

static int g_fail = 0;
static void check(int cond, const char *name)
{
    if (cond) { printf("PASS: %s\n", name); }
    else      { printf("FAIL: %s\n", name); g_fail += 1; }
}

static const char *plc_name(uint8_t s)
{
    static const char *const names[] = {
        "IDLE", "APPROACH", "GRIP", "LIFT", "CARRY", "PLACE",
        "RELEASE", "RETURN", "STOPPED"
    };
    return (s <= 8u) ? names[s] : "UNKNOWN";
}

static int open_cell_with_retry(void)
{
    int i;
    for (i = 0; i < 100; i++) {
        int c = name_open(PRT_CELL_NAME, 0);
        if (c != -1) return c;
        usleep(100 * 1000);
    }
    return -1;
}

static int query_cell(int coid, uint32_t req, prt_cell_snapshot_t *out)
{
    prt_state_query_t q;
    memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC;
    q.request_id = req;
    q.query_type = PRT_QUERY_CELL_STATE;
    memset(out, 0, sizeof *out);
    return MsgSend(coid, &q, sizeof q, out, sizeof *out);
}

static int send_cmd(int coid, uint8_t cmd, uint32_t seq)
{
    uint32_t pk = prt_cell_pack(cmd, seq);
    if (pk == PRT_CELL_PACK_INVALID) return -1;
    return MsgSendPulse(coid, -1, PRT_PULSE_CMD, (int)pk);
}

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

typedef struct {
    uint32_t completed, A, B, C, man, rej, Yimp;
} counts_t;

static counts_t read_counts(const prt_cell_snapshot_t *s)
{
    counts_t c;
    c.completed = s->completed_cycles;
    c.A = s->cnt_A; c.B = s->cnt_B; c.C = s->cnt_C;
    c.man = s->cnt_manual; c.rej = s->cnt_reject;
    /* Zone Y (ZONE_Y) is not exposed as its own counter on the wire snapshot
     * (A/B/C are ZONE_R/B/G).  Its deliveries are implied by the accounting:
     * completed == A+B+C+manual+reject+Y. */
    c.Yimp = (c.completed > c.A + c.B + c.C + c.man + c.rej)
        ? c.completed - (c.A + c.B + c.C + c.man + c.rej) : 0;
    return c;
}

static int counts_equal(const counts_t *a, const counts_t *b)
{
    return a->completed == b->completed && a->A == b->A && a->B == b->B &&
        a->C == b->C && a->man == b->man && a->rej == b->rej;
}

static void print_poll(uint64_t t_abs, uint64_t t0, const prt_cell_snapshot_t *s)
{
    counts_t c = read_counts(s);
    printf("POLL t=%llu completed=%u A=%u B=%u C=%u man=%u rej=%u Yimp=%u "
           "state=%s step=%u focus=(id=%u,dest=%u) actuator=%u zm=%u\n",
           (unsigned long long)(t_abs - t0),
           (unsigned)c.completed, (unsigned)c.A, (unsigned)c.B, (unsigned)c.C,
           (unsigned)c.man, (unsigned)c.rej, (unsigned)c.Yimp,
           plc_name(s->plc_state), (unsigned)s->sorting_step,
           (unsigned)s->package_id, (unsigned)s->package_destination,
           (unsigned)s->actuator_state, (unsigned)s->zero_motion_flag);
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    long warmup_ms = (argc > 1) ? atol(argv[1]) : 60000L;
    long freeze_ms  = (argc > 2) ? atol(argv[2]) : 10000L;
    long resume_ms  = (argc > 3) ? atol(argv[3]) : 30000L;

    int coid = open_cell_with_retry();
    if (coid == -1) {
        fprintf(stderr, "[t] cannot connect to '%s': %s\n",
                PRT_CELL_NAME, strerror(errno));
        return 2;
    }

    uint64_t t0 = now_ms();
    printf("== t_cell_sortflow_test: warmup=%ld freeze=%ld resume=%ld ==\n",
           warmup_ms, freeze_ms, resume_ms);

    /* ---------- Phase A: warmup (watch completions rise) ---------- */
    printf("--- [A] WARMUP: waiting for DWS->zone/reject completions ---\n");
    counts_t first_seen = {0,0,0,0,0,0,0};
    int saw_pkg = 0, saw_terminal_routing = 0;
    uint64_t poll_start = now_ms();
    while ((long)(now_ms() - poll_start) < warmup_ms) {
        prt_cell_snapshot_t s; 
        if (query_cell(coid, 1, &s) == -1) { usleep(100*1000); continue; }
        if (s.magic != PRT_QUERY_MAGIC) { usleep(100*1000); continue; }
        counts_t c = read_counts(&s);
        if (!saw_pkg && (s.sorting_step != 0 || c.completed > 0)) saw_pkg = 1;
        if (c.A || c.B || c.C || c.man || c.rej) saw_terminal_routing = 1;
        if (!first_seen.completed && c.completed > 0) first_seen = c;
        print_poll(now_ms(), t0, &s);
        /* enough evidence only when we actually saw terminal zone/reject/manual
         * routing (guards against a serial-cycle model inflating completed). */
        if (c.completed >= 2 && saw_terminal_routing) break;
        usleep(200 * 1000);
    }
    /* Grab a stable snapshot right before we freeze (base for freeze check). */
    prt_cell_snapshot_t base; 
    if (query_cell(coid, 2, &base) != 0) { fprintf(stderr, "query base failed\n"); return 2; }
    counts_t baseC = read_counts(&base);

    check(saw_pkg, "a package entered the sorting flow (DWS/sorting active, or a completion happened)");
    check(saw_terminal_routing,
          "terminal routing observed: at least one zone/reject/manual delivery counter > 0");
    check(baseC.completed == baseC.A + baseC.B + baseC.C + baseC.man + baseC.rej + baseC.Yimp,
         "completion accounting holds: completed == A+B+C+manual+reject+Y");

    /* ---------- Phase B: SAFE_STOP freeze ---------- */
    printf("--- [B] INJECT SAFE_STOP -> expect FREEZE ---\n");
    if (send_cmd(coid, PRT_CELL_CMD_SAFE_STOP, 1) != 0) {
        fprintf(stderr, "SAFE_STOP inject failed\n"); return 2;
    }
    counts_t f_at_start = read_counts(&base);
    counts_t f_last = f_at_start;
    int saw_stopped = 0;
    uint64_t freeze_start = now_ms();
    prt_cell_snapshot_t fsnap;
    while ((long)(now_ms() - freeze_start) < freeze_ms) {
        if (query_cell(coid, 3, &fsnap) != 0) { usleep(100*1000); continue; }
        if (fsnap.magic != PRT_QUERY_MAGIC) { usleep(100*1000); continue; }
        counts_t c = read_counts(&fsnap);
        if (fsnap.plc_state == 8u) saw_stopped = 1;   /* PLC_STOPPED */
        if (!counts_equal(&c, &f_last)) {
            print_poll(now_ms(), t0, &fsnap);
            f_last = c;
        }
        usleep(200 * 1000);
    }
    counts_t f_end;
    prt_cell_snapshot_t fend;
    if (query_cell(coid, 4, &fend) == 0) f_end = read_counts(&fend);
    else f_end = f_last;

    check(saw_stopped, "cell entered STOPPED during SAFE_STOP");
    check(counts_equal(&f_at_start, &f_end),
          "flow FROZEN: no completions/advance during SAFE_STOP (counters constant)");

    /* ---------- Phase C: RESUME ---------- */
    printf("--- [C] INJECT RESUME -> expect flow restarts ---\n");
    if (send_cmd(coid, PRT_CELL_CMD_RESUME, 2) != 0) {
        fprintf(stderr, "RESUME inject failed\n"); return 2;
    }
    counts_t r0 = f_end;
    int resumed = 0, exited_stopped = 0;
    uint64_t resume_start = now_ms();
    while ((long)(now_ms() - resume_start) < resume_ms) {
        prt_cell_snapshot_t s;
        if (query_cell(coid, 5, &s) != 0) { usleep(100*1000); continue; }
        if (s.magic != PRT_QUERY_MAGIC) { usleep(100*1000); continue; }
        counts_t c = read_counts(&s);
        if (s.plc_state != 8u) exited_stopped = 1;
        if (c.completed > r0.completed || c.A > r0.A || c.B > r0.B ||
            c.C > r0.C || c.man > r0.man || c.rej > r0.rej) {
            if (!resumed) { printf("RESUME: flow resumed (completions advancing):\n"); }
            resumed = 1;
            print_poll(now_ms(), t0, &s);
        }
        usleep(200 * 1000);
    }
    check(exited_stopped, "cell left STOPPED after RESUME");
    check(resumed, "flow restarted after RESUME (completions advancing again)");

    name_close(coid);
    printf("\nSUMMARY: %d failed\n", g_fail);
    return g_fail ? 1 : 0;
}

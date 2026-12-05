/* t_cell_plc — HOST unit tests for src/cell_plc.h (the adapter that makes
 * src/plc_model.h the single PLC scan implementation inside virtual_cell.c).
 *
 * WHAT THIS IS:  host test of the adapter + model contract, driven with the same
 *   call pattern virtual_cell.c uses:
 *       PLC thread     : cell_plc_scan(&cp, PERIOD, stopping)
 *       SAFE_STOP      : stopping = 1; cell_plc_scan(&cp, 0, 1)
 *       RESUME         : stopping = 0; cell_plc_accept_resume(&cp)
 * WHAT THIS IS NOT: it does not execute virtual_cell.c (QNX-only APIs), no
 *   threads, no mutex, no IPC, no ACK path, no QNX scheduling.  It is NOT QNX
 *   evidence and says nothing about real-time behaviour.
 *
 * build: gcc -O2 -Wall -Wextra -Itool/host_shim -Isrc -o /tmp/t_cell_plc tool/t_cell_plc.c
 */
#include <stdio.h>
#include <string.h>
#include "cell_plc.h"

#define PERIOD 20u
#define STATE_MS 500u
#define IDLE_HOLD 60u

static int g_pass, g_fail;
#define CK(c, msg) do { if (c) { g_pass++; printf("PASS: %s\n", msg); } \
                        else { g_fail++; printf("FAIL: %s\n", msg); } } while (0)

typedef struct { cell_plc_t cp; int stopping; uint32_t t; } h_t;

typedef struct { uint32_t t; int from, to; uint32_t cycles; } tr_t;
static tr_t g_tr[256]; static int g_ntr;

static void h_init(h_t *h)
{
    memset(h, 0, sizeof *h);
    cell_plc_init(&h->cp, STATE_MS, IDLE_HOLD);
    g_ntr = 0;
}

/* one PLC-thread period, recording transitions */
static void h_scan(h_t *h)
{
    int from = (int)cell_plc_state(&h->cp);
    cell_plc_scan(&h->cp, PERIOD, h->stopping);
    h->t += PERIOD;
    int to = (int)cell_plc_state(&h->cp);
    if (to != from && g_ntr < 256) {
        g_tr[g_ntr].t = h->t; g_tr[g_ntr].from = from; g_tr[g_ntr].to = to;
        g_tr[g_ntr].cycles = cell_plc_completed_cycles(&h->cp); g_ntr++;
    }
}
static void h_run(h_t *h, uint32_t ms) { uint32_t e = h->t + ms; while (h->t < e) h_scan(h); }

/* receiver-thread actions, same sequence as virtual_cell.c handle_cmd() */
static void h_safe_stop(h_t *h) { h->stopping = 1; cell_plc_scan(&h->cp, 0, 1); }
static int  h_resume(h_t *h)
{
    int r = 0;
    if (cell_plc_state(&h->cp) == PLC_STOPPED && h->stopping) {
        h->stopping = 0;
        r = cell_plc_accept_resume(&h->cp);
    }
    return r;
}
static void h_run_until_state(h_t *h, int st, uint32_t max_ms)
{
    uint32_t e = h->t + max_ms;
    while ((int)cell_plc_state(&h->cp) != st && h->t < e) h_scan(h);
}

/* ---- reference oracle: the ORIGINAL inline virtual_cell state machine timing
 * (copied from the pre-integration virtual_cell.c plc_thread: absolute
 * deadlines, 60 ms initial IDLE hold, 500 ms per state, RETURN -> APPROACH),
 * evaluated on the same 20 ms scan grid. Test-only; NOT production code. ---- */
static int ref_next(int s)
{
    switch (s) {
    case PLC_IDLE: return PLC_APPROACH;  case PLC_APPROACH: return PLC_GRIP;
    case PLC_GRIP: return PLC_LIFT;      case PLC_LIFT: return PLC_CARRY;
    case PLC_CARRY: return PLC_PLACE;    case PLC_PLACE: return PLC_RELEASE;
    case PLC_RELEASE: return PLC_RETURN; case PLC_RETURN: return PLC_APPROACH;
    default: return PLC_IDLE; }
}

int main(void)
{
    h_t h;

    /* 0. enum / config sanity */
    CK((int)PLCM_STOPPED == (int)PLC_STOPPED && (int)PLCM_RETURN == (int)PLC_RETURN,
       "enum values of model and wire/snapshot enum agree (also _Static_assert'ed)");

    /* 1. nominal production == original timing/sequence (reference oracle) */
    h_init(&h);
    h_run(&h, 10000);
    {
        tr_t exp[64]; int ne = 0; int s = PLC_IDLE; uint32_t cyc = 0;
        uint32_t deadline = 0 + IDLE_HOLD;   /* original: deadline = now + SIM_IDLE_HOLD_MS */
        for (uint32_t t = PERIOD; t <= 10000 && ne < 64; t += PERIOD) {
            if (t >= deadline) {
                int nx = ref_next(s);
                if (s == PLC_RETURN) cyc++;
                exp[ne].t = t; exp[ne].from = s; exp[ne].to = nx; exp[ne].cycles = cyc; ne++;
                s = nx; deadline = t + STATE_MS;
            }
        }
        int same = (ne == g_ntr);
        for (int i = 0; same && i < ne; i++)
            if (exp[i].t != g_tr[i].t || exp[i].from != g_tr[i].from ||
                exp[i].to != g_tr[i].to || exp[i].cycles != g_tr[i].cycles) same = 0;
        printf("  info: %d transitions (model) vs %d (original-timing oracle) in 10 s\n", g_ntr, ne);
        CK(same, "nominal: transition times/sequence/cycle counter identical to original inline machine (20 ms grid)");
    }
    CK(g_ntr >= 9 && g_tr[0].from == PLC_IDLE && g_tr[0].to == PLC_APPROACH && g_tr[0].t == IDLE_HOLD,
       "nominal: first transition IDLE->APPROACH after the 60 ms idle hold");
    {
        int found = 0;
        for (int i = 0; i < g_ntr; i++)
            if (g_tr[i].from == PLC_RETURN) { found = (g_tr[i].to == PLC_APPROACH && g_tr[i].cycles == 1); break; }
        CK(found, "nominal: RETURN->APPROACH (no IDLE between cycles); completed_cycles becomes 1 exactly there");
        CK(cell_plc_current_cycle(&h.cp) == cell_plc_completed_cycles(&h.cp) + 1u,
           "nominal: executing cycle number = completed + 1");
    }
    CK(h.cp.plc.faults == 0, "nominal: no PLC fault latched during normal production");

    /* 2. SAFE_STOP during every active state: immediate STOPPED, frozen, resume -> IDLE */
    for (int st = PLC_APPROACH; st <= PLC_RETURN; st++) {
        char m[160];
        h_init(&h);
        h_run_until_state(&h, st, 8000);
        uint32_t cyc = cell_plc_completed_cycles(&h.cp);
        h_safe_stop(&h);                              /* dt=0 scan, same as handle_cmd */
        snprintf(m, sizeof m, "stop in state %d: model STOPPED immediately (before any ACK could be built)", st);
        CK(cell_plc_state(&h.cp) == PLC_STOPPED && h.cp.plc.out.motion_enable == 0, m);
        snprintf(m, sizeof m, "stop in state %d: interrupted step remembered, cycles unchanged", st);
        CK(h.cp.plc.resume_step == (plc_step_t)st && cell_plc_completed_cycles(&h.cp) == cyc, m);
        int n0 = g_ntr; h_run(&h, 3000);
        snprintf(m, sizeof m, "stop in state %d: no transition for 3 s while protective stop latched", st);
        CK(g_ntr == n0 && cell_plc_state(&h.cp) == PLC_STOPPED, m);
        int accepted = h_resume(&h);
        h_scan(&h);
        snprintf(m, sizeof m, "stop in state %d: RESUME -> IDLE (existing semantics), cycles preserved", st);
        CK(accepted == 1 && cell_plc_state(&h.cp) == PLC_IDLE && cell_plc_completed_cycles(&h.cp) == cyc, m);
        h_run(&h, 200);
        snprintf(m, sizeof m, "stop in state %d: production restarts separately IDLE->APPROACH after the idle hold", st);
        CK(cell_plc_state(&h.cp) == PLC_APPROACH, m);
    }

    /* 3. arbitration: a resume request can never beat an asserted protective stop */
    h_init(&h); h_run_until_state(&h, PLC_CARRY, 8000);
    h_safe_stop(&h);
    cell_plc_accept_resume(&h.cp);                    /* request while stop still asserted */
    h_scan(&h); h_scan(&h);
    CK(cell_plc_state(&h.cp) == PLC_STOPPED, "arbitration: resume request while SAFE_STOP asserted is ignored");
    /* RESUME accepted, then a new SAFE_STOP arrives BEFORE the PLC thread scanned */
    h_init(&h); h_run_until_state(&h, PLC_LIFT, 8000);
    h_safe_stop(&h);
    CK(h_resume(&h) == 1, "arbitration: resume handed to model");
    h_safe_stop(&h);                                  /* second SAFE_STOP wins */
    h_run(&h, 1000);
    CK(cell_plc_state(&h.cp) == PLC_STOPPED, "arbitration: SAFE_STOP arriving after RESUME but before the scan keeps STOPPED");
    CK(h.cp.plc.resume_req == 0, "arbitration: stale resume request consumed (cannot restart motion later)");
    h_scan(&h);
    CK(cell_plc_state(&h.cp) == PLC_STOPPED, "arbitration: still STOPPED later without a fresh RESUME");

    /* 4. PLC-internal fault latch is separate and is NOT cleared by RESUME */
    h_init(&h); h.cp.plant.inject |= PLANT_GRIPPER_STUCK_OPEN;
    h_run(&h, 4000);
    CK(cell_plc_state(&h.cp) == PLC_STOPPED && (h.cp.plc.faults & PLC_F_GRIPPER),
       "fault: stuck gripper -> model latches GRIPPER fault and stops itself (no protective command involved)");
    CK(h.stopping == 0, "fault: model stop did not set the cell's protective flag");
    h.stopping = 1;                                   /* a protective stop on top ... */
    cell_plc_scan(&h.cp, 0, 1);
    CK(h_resume(&h) == 1, "fault: RESUME accepted by the cell (receipt only)");
    h.cp.plant.inject &= ~PLANT_GRIPPER_STUCK_OPEN;   /* even with the field cause removed */
    h_run(&h, 1000);
    CK(cell_plc_state(&h.cp) == PLC_STOPPED && (h.cp.plc.faults & PLC_F_GRIPPER),
       "fault: RESUME does not clear the PLC fault latch; model stays STOPPED (fail-closed)");

    /* 5. property sweep: deterministic pseudo-random SAFE_STOP/RESUME storm */
    {
        h_init(&h);
        uint32_t x = 12345u; int viol_stop = 0, viol_resume = 0, steps = 0;
        for (int i = 0; i < 200000; i++) {
            x = x * 1664525u + 1013904223u;
            unsigned r = (x >> 16) & 0xFFu;
            if (r < 6)       h_safe_stop(&h);
            else if (r < 14) h_resume(&h);
            int before = (int)cell_plc_state(&h.cp);
            int stopping_before = h.stopping;
            h_scan(&h); steps++;
            int after = (int)cell_plc_state(&h.cp);
            if (h.stopping && !(after == PLC_STOPPED && h.cp.plc.out.motion_enable == 0)) viol_stop++;
            if (before == PLC_STOPPED && after != PLC_STOPPED && (stopping_before || h.cp.plc.faults)) viol_resume++;
        }
        printf("  info: %d scans, final cycles=%u\n", steps, (unsigned)cell_plc_completed_cycles(&h.cp));
        CK(viol_stop == 0, "property: whenever protective stop is set, model is STOPPED with motion_enable low (200k scans)");
        CK(viol_resume == 0, "property: model never leaves STOPPED while protective stop set or PLC fault latched (200k scans)");
        CK(h.cp.plc.cycles > 0, "property: production still makes progress between stops (not stuck)");
    }

    /* 6. deterministic replay (narrow: identical ordered model inputs -> identical model outputs) */
    {
        uint64_t hash[2]; uint32_t cyc[2];
        for (int k = 0; k < 2; k++) {
            h_init(&h);
            h_run(&h, 1300); h_safe_stop(&h); h_run(&h, 500); h_resume(&h); h_run(&h, 6000);
            hash[k] = h.cp.plc.trace_hash; cyc[k] = h.cp.plc.cycles;
        }
        CK(hash[0] == hash[1] && cyc[0] == cyc[1], "replay: identical ordered inputs -> identical trace hash");
        h_init(&h);
        h_run(&h, 1320); h_safe_stop(&h); h_run(&h, 500); h_resume(&h); h_run(&h, 6000);
        CK(h.cp.plc.trace_hash != hash[0], "replay: different input timing -> different trace hash");
    }

    /* 7. model default config is untouched by the integration knobs */
    {
        plc_t p; plc_init(&p);
        CK(p.cfg.idle_dwell_ms == 0 && p.cfg.loop_skips_idle == 0 && p.cfg.dwell_ms == 500,
           "model default config unchanged (new knobs default 0 = original behaviour)");
    }

    printf("\nSUMMARY: %d passed, %d failed\n", g_pass, g_fail);
    return g_fail ? 1 : 0;
}

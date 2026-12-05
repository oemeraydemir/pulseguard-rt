/* t_plc_model — host unit tests for src/plc_model.h (scan cycle, I/O image,
 * interlocks, fault injection, deterministic replay).  NOT QNX evidence. */
#include <stdio.h>
#include <string.h>
#include "../src/plc_model.h"

static int g_pass, g_fail;
#define CK(c, msg) do { if (c) { g_pass++; printf("PASS: %s\n", msg); } else { g_fail++; printf("FAIL: %s\n", msg); } } while (0)

typedef struct { uint32_t at_ms; uint32_t set, clr; int resume, reset; } ev_t;

typedef struct { plc_t p; plant_t q; uint32_t t; int seq[64]; int nseq; int lift_without_grip; } sim_t;

static void sim_init(sim_t *s) { plc_init(&s->p); plant_init(&s->q); s->t = 0; s->nseq = 0; s->lift_without_grip = 0; }

static void sim_run(sim_t *s, uint32_t ms, const ev_t *ev, int nev)
{
    uint32_t end = s->t + ms;
    while (s->t < end) {
        for (int i = 0; i < nev; i++) if (ev[i].at_ms == s->t) {
            s->q.inject |= ev[i].set; s->q.inject &= ~ev[i].clr;
            if (ev[i].reset) plc_reset_faults(&s->p);
            if (ev[i].resume) plc_request_resume(&s->p);
        }
        plc_in_t in = plant_step(&s->q, &s->p, 10);
        plc_step_t before = s->p.step;
        plc_scan(&s->p, &in, 10);
        if (s->p.step != before && s->nseq < 64) s->seq[s->nseq++] = (int)s->p.step;
        if (s->p.step == PLC_LIFT && !(in.gripper_closed && in.part_detected) && before == PLC_GRIP)
            s->lift_without_grip = 1;                          /* interlock property */
        s->t += 10;
    }
}

static int seq_has(const sim_t *s, int step) { for (int i = 0; i < s->nseq; i++) if (s->seq[i] == step) return 1; return 0; }

int main(void)
{
    sim_t s;

    /* 1. normal production cycle */
    sim_init(&s); sim_run(&s, 6000, NULL, 0);
    CK(s.p.cycles >= 1, "normal: at least one full cycle completes in 6 s");
    int order_ok = 1, expect[] = { PLC_APPROACH, PLC_GRIP, PLC_LIFT, PLC_CARRY, PLC_PLACE, PLC_RELEASE, PLC_RETURN, PLC_IDLE };
    for (int i = 0; i < 8; i++) if (s.seq[i] != expect[i]) order_ok = 0;
    CK(order_ok, "normal: steps occur in order APPROACH..RETURN..IDLE");
    CK(s.p.faults == 0 && !s.lift_without_grip, "normal: no faults, no LIFT without grip confirmation");

    /* 2. gripper failure -> interlock holds GRIP, then latched fault + stop */
    sim_init(&s); ev_t e2[] = { { 0, PLANT_GRIPPER_STUCK_OPEN, 0, 0, 0 } };
    sim_run(&s, 5000, e2, 1);
    CK(!seq_has(&s, PLC_LIFT), "gripper stuck open: LIFT never starts (interlock)");
    CK(s.p.step == PLC_STOPPED && (s.p.faults & PLC_F_GRIPPER), "gripper stuck open: latched GRIPPER fault, STOPPED");
    CK(s.p.out.motion_enable == 0, "gripper stuck open: motion_enable low");

    /* 3. part sensor failure */
    sim_init(&s); ev_t e3[] = { { 0, PLANT_PART_SENSOR_FAIL, 0, 0, 0 } };
    sim_run(&s, 5000, e3, 1);
    CK(!seq_has(&s, PLC_LIFT) && (s.p.faults & PLC_F_SENSOR), "part sensor fail: GRIP cannot complete, SENSOR fault");

    /* 4. SAFE_STOP command mid-carry: stop, hold gripper, no new motion, explicit resume */
    sim_init(&s); ev_t e4[] = { { 2300, PLANT_SAFE_STOP, 0, 0, 0 }, { 4000, 0, PLANT_SAFE_STOP, 0, 0 } };
    sim_run(&s, 2310, e4, 2);
    CK(s.p.step == PLC_STOPPED, "safe_stop_cmd: PLC enters STOPPED");
    uint32_t nseq_at_stop = (uint32_t)s.nseq;
    int hold = s.p.out.gripper_close_cmd;
    sim_run(&s, 2000, e4, 2);               /* t=4310: condition cleared at 4000, no resume requested yet */
    CK((uint32_t)s.nseq == nseq_at_stop, "safe_stop: no new motion command while stopped / after clear without resume");
    CK(hold == 1 && s.p.out.gripper_close_cmd == 1, "safe_stop mid-carry: gripper command held (part not dropped)");
    CK(s.p.step == PLC_STOPPED, "safe_stop cleared but no resume request: stays STOPPED");
    plc_request_resume(&s.p); sim_run(&s, 200, NULL, 0);
    CK(s.p.step != PLC_STOPPED, "explicit resume after condition cleared: motion continues");

    /* 5. safety gate violation during motion latches GATE fault */
    sim_init(&s); ev_t e5[] = { { 1200, PLANT_GATE_OPEN, 0, 0, 0 } };
    sim_run(&s, 1500, e5, 1);
    CK(s.p.step == PLC_STOPPED && (s.p.faults & PLC_F_GATE), "gate opened in motion: GATE fault, STOPPED");
    ev_t e5b[] = { { 1500, 0, PLANT_GATE_OPEN, 1, 0 } };
    sim_run(&s, 300, e5b, 1);
    CK(s.p.step == PLC_STOPPED, "gate closed again: still STOPPED (latched fault blocks resume)");
    plc_reset_faults(&s.p); plc_request_resume(&s.p); sim_run(&s, 100, NULL, 0);
    CK(s.p.step != PLC_STOPPED, "after fault reset + explicit resume: runs again");

    /* 6. gate open while IDLE: held stopped (condition), no fault */
    sim_init(&s); ev_t e6[] = { { 0, PLANT_GATE_OPEN, 0, 0, 0 } };
    sim_run(&s, 1000, e6, 1);
    CK(s.p.step == PLC_STOPPED && s.p.faults == 0, "gate open before start: held STOPPED without latched fault");

    /* 7. emergency stop */
    sim_init(&s); ev_t e7[] = { { 1100, PLANT_ESTOP, 0, 0, 0 } };
    sim_run(&s, 1300, e7, 1);
    CK(s.p.step == PLC_STOPPED && (s.p.faults & PLC_F_ESTOP), "E-stop in motion: ESTOP fault, STOPPED");

    /* 8. protective-core heartbeat lost => fail-closed */
    sim_init(&s); ev_t e8[] = { { 1000, PLANT_CORE_SILENT, 0, 0, 0 } };
    sim_run(&s, 1500, e8, 1);
    CK(s.p.step == PLC_STOPPED && (s.p.faults & PLC_F_COMM), "core heartbeat lost: COMM fault, fail-closed STOPPED");
    CK(s.p.out.motion_enable == 0, "core heartbeat lost: motion disabled");

    /* 9. deterministic replay */
    sim_t a, b; ev_t sc[] = { { 1300, PLANT_GATE_OPEN, 0, 0, 0 }, { 1600, 0, PLANT_GATE_OPEN, 0, 1 },
                              { 1700, 0, 0, 1, 0 }, { 4200, PLANT_SAFE_STOP, 0, 0, 0 }, { 4600, 0, PLANT_SAFE_STOP, 1, 0 } };
    sim_init(&a); sim_run(&a, 9000, sc, 5);
    sim_init(&b); sim_run(&b, 9000, sc, 5);
    CK(a.p.trace_hash == b.p.trace_hash && a.nseq == b.nseq, "replay: identical scenario -> identical trace hash");
    sc[3].at_ms = 4300;
    sim_init(&b); sim_run(&b, 9000, sc, 5);
    CK(a.p.trace_hash != b.p.trace_hash, "replay: changed scenario -> different trace hash");

    printf("\nSUMMARY: %d passed, %d failed\n", g_pass, g_fail);
    return g_fail ? 1 : 0;
}

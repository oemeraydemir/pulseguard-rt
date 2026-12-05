/*
 * plc_model.h — PulseGuard RT · Virtual PLC model (pure C, no OS dependency)
 * ============================================================================
 * A deterministic PLC scan-cycle model:  READ input image -> RUN logic ->
 * WRITE output image.  It adds what a toy "state timer" lacks:
 *   - digital I/O image (part sensor, gripper feedback, safety gate, E-stop,
 *     protective-core heartbeat, SAFE_STOP command)
 *   - interlocks:   no GRIP->LIFT without (part_detected && gripper_closed);
 *                   no RELEASE->RETURN without gripper_open feedback;
 *                   a lost gripper during LIFT/CARRY/PLACE = fault (part dropped);
 *                   no new motion while SAFE_STOP / gate open / E-stop / fault;
 *                   protective-core heartbeat lost => fail-closed stop (latched)
 *   - step timeouts (an interlock that never clears becomes a latched fault)
 *   - fault injection hooks (plant side) and a deterministic trace hash
 *
 * It has NO time source and NO randomness: callers pass dt, so the same
 * scenario always yields the same trace (replay).  Host-testable; designed to
 * be driven from virtual_cell.c on QNX.
 *
 * EVIDENCE LABEL: IMPLEMENTED + host-unit-tested (tool/t_plc_model.c).
 * Integrated into virtual_cell.c through src/cell_plc.h (thin adapter).
 * Two backward-compatible cfg fields (idle_dwell_ms, loop_skips_idle) were added
 * for that integration; with both 0 the scan is identical to the previously
 * QNX-tested version.  The modified header has NOT been re-run on QNX.
 */
#ifndef PLC_MODEL_H
#define PLC_MODEL_H
#include <stdint.h>
#include <string.h>

typedef enum { PLC_IDLE = 0, PLC_APPROACH, PLC_GRIP, PLC_LIFT, PLC_CARRY,
               PLC_PLACE, PLC_RELEASE, PLC_RETURN, PLC_STOPPED, PLC_NSTEPS } plc_step_t;

/* latched faults (cleared only by plc_reset_faults) */
#define PLC_F_SENSOR   0x01u  /* part sensor never confirmed during GRIP        */
#define PLC_F_GRIPPER  0x02u  /* gripper feedback missing / part dropped        */
#define PLC_F_GATE     0x04u  /* safety gate opened during motion               */
#define PLC_F_COMM     0x08u  /* protective-core heartbeat timeout (fail-closed) */
#define PLC_F_CYCLE    0x10u  /* step exceeded its time budget                  */
#define PLC_F_ESTOP    0x20u  /* E-stop pressed during motion                   */

typedef struct {            /* INPUT image (what the field delivers)            */
    unsigned part_detected, gripper_closed, gripper_open;
    unsigned gate_closed, estop_ok;       /* 1 = healthy                          */
    unsigned core_alive;                  /* protective core heartbeat seen       */
    unsigned safe_stop_cmd;               /* protective core demands SAFE_STOP    */
} plc_in_t;

typedef struct {            /* OUTPUT image (what the PLC drives)               */
    unsigned gripper_close_cmd, motion_enable, conveyor_run;
} plc_out_t;

typedef struct {
    uint32_t dwell_ms, interlock_timeout_ms, comm_timeout_ms;
    /* Optional integration knobs (added for virtual_cell integration).  Both
     * default to 0 (plc_init memset) = ORIGINAL model behaviour, so existing
     * host/QNX evidence of the model (tool/t_plc_model.c) is unchanged.
     *   idle_dwell_ms   : IDLE hold time; 0 = use dwell_ms.
     *   loop_skips_idle : 1 = RETURN completes the cycle and goes directly to
     *                     APPROACH (no IDLE between cycles); 0 = RETURN -> IDLE. */
    uint32_t idle_dwell_ms, loop_skips_idle;
} plc_cfg_t;

typedef struct {
    plc_cfg_t cfg;
    plc_step_t step, resume_step;
    uint32_t step_ms, comm_ms, faults, cycles, scan_count;
    unsigned resume_req;
    plc_in_t in_img;
    plc_out_t out;
    uint64_t trace_hash;     /* FNV-1a over (step, out, faults) each scan      */
} plc_t;

static inline void plc_init(plc_t *p)
{
    memset(p, 0, sizeof *p);
    p->cfg.dwell_ms = 500; p->cfg.interlock_timeout_ms = 2000; p->cfg.comm_timeout_ms = 300;
    p->step = PLC_IDLE; p->resume_step = PLC_IDLE;
    p->trace_hash = 1469598103934665603ull;
}

static inline void plc_reset_faults(plc_t *p) { p->faults = 0; }
static inline void plc_request_resume(plc_t *p) { p->resume_req = 1; }

static inline void plc_hash(plc_t *p)
{
    uint64_t v[4] = { p->step, (uint64_t)p->out.gripper_close_cmd | (p->out.motion_enable << 1) |
                      (p->out.conveyor_run << 2), p->faults, p->cycles };
    for (int i = 0; i < 4; i++) { p->trace_hash ^= v[i]; p->trace_hash *= 1099511628211ull; }
}

static inline int plc_in_motion(const plc_t *p) { return p->step != PLC_IDLE && p->step != PLC_STOPPED; }

static inline void plc_goto(plc_t *p, plc_step_t s) { p->step = s; p->step_ms = 0; }

/* One scan.  `in` = freshly sampled field inputs, dt_ms = scan period. */
static inline void plc_scan(plc_t *p, const plc_in_t *in, uint32_t dt_ms)
{
    p->in_img = *in;                                   /* 1) READ inputs        */
    p->scan_count++;

    /* protective-core heartbeat supervision (fail-closed, latched) */
    if (in->core_alive) p->comm_ms = 0;
    else if ((p->comm_ms += dt_ms) > p->cfg.comm_timeout_ms) p->faults |= PLC_F_COMM;

    /* events that happen DURING motion latch a fault */
    if (plc_in_motion(p)) {
        if (!in->gate_closed) p->faults |= PLC_F_GATE;
        if (!in->estop_ok)    p->faults |= PLC_F_ESTOP;
    }
    int stop_cond = in->safe_stop_cmd || !in->gate_closed || !in->estop_ok;

    if ((stop_cond || p->faults) && p->step != PLC_STOPPED) {   /* 2) LOGIC: stop  */
        p->resume_step = p->step;
        plc_goto(p, PLC_STOPPED);
    }

    if (p->step == PLC_STOPPED) {
        if (p->resume_req && !stop_cond && !p->faults) {        /* explicit resume */
            plc_goto(p, p->resume_step);
        }
        p->resume_req = 0;
    } else {
        p->step_ms += dt_ms;
        uint32_t dwell_lim = (p->step == PLC_IDLE && p->cfg.idle_dwell_ms) ? p->cfg.idle_dwell_ms
                                                                         : p->cfg.dwell_ms;
        int dwell = p->step_ms >= dwell_lim;
        int tmo = p->step_ms >= p->cfg.interlock_timeout_ms;
        switch (p->step) {
        case PLC_IDLE:     if (dwell) plc_goto(p, PLC_APPROACH); break;
        case PLC_APPROACH: if (dwell) plc_goto(p, PLC_GRIP); break;
        case PLC_GRIP:
            if (dwell && in->gripper_closed && in->part_detected) plc_goto(p, PLC_LIFT);
            else if (tmo) { p->faults |= in->part_detected ? PLC_F_GRIPPER : PLC_F_SENSOR; }
            break;
        case PLC_LIFT: case PLC_CARRY: case PLC_PLACE:
            if (!in->gripper_closed) { p->faults |= PLC_F_GRIPPER; break; }   /* part dropped */
            if (dwell) plc_goto(p, (plc_step_t)(p->step + 1));
            break;
        case PLC_RELEASE:
            if (dwell && in->gripper_open) plc_goto(p, PLC_RETURN);
            else if (tmo) p->faults |= PLC_F_GRIPPER;
            break;
        case PLC_RETURN:
            if (dwell) { p->cycles++; plc_goto(p, p->cfg.loop_skips_idle ? PLC_APPROACH : PLC_IDLE); }
            break;
        default: break;
        }
        if (p->faults && p->step != PLC_STOPPED) {              /* fault raised this scan */
            p->resume_step = p->step; plc_goto(p, PLC_STOPPED);
        }
    }

    /* 3) WRITE outputs */
    p->out.motion_enable = p->step != PLC_STOPPED;
    p->out.conveyor_run = p->step == PLC_IDLE || p->step == PLC_APPROACH;
    if (p->step == PLC_GRIP || p->step == PLC_LIFT || p->step == PLC_CARRY || p->step == PLC_PLACE)
        p->out.gripper_close_cmd = 1;
    else if (p->step == PLC_RELEASE || p->step == PLC_IDLE || p->step == PLC_APPROACH || p->step == PLC_RETURN)
        p->out.gripper_close_cmd = 0;
    /* STOPPED: gripper command is HELD (never drops a carried part on stop) */
    plc_hash(p);
}

/* ---- plant model for tests / host simulation (field side, with fault injection) ---- */
#define PLANT_GRIPPER_STUCK_OPEN   0x01u
#define PLANT_PART_SENSOR_FAIL     0x02u
#define PLANT_GATE_OPEN            0x04u
#define PLANT_ESTOP                0x08u
#define PLANT_CORE_SILENT          0x10u
#define PLANT_SAFE_STOP            0x20u

typedef struct { uint32_t inject; uint32_t grip_ms; int closed; } plant_t;

static inline void plant_init(plant_t *q) { memset(q, 0, sizeof *q); }

static inline plc_in_t plant_step(plant_t *q, const plc_t *p, uint32_t dt_ms)
{
    if (p->out.gripper_close_cmd && !(q->inject & PLANT_GRIPPER_STUCK_OPEN)) {
        if (q->grip_ms < 100) q->grip_ms += dt_ms;
        if (q->grip_ms >= 100) q->closed = 1;
    } else if (!p->out.gripper_close_cmd) {
        q->closed = 0; q->grip_ms = 0;
    }
    plc_in_t in;
    in.gripper_closed = (unsigned)q->closed;
    in.gripper_open = (unsigned)!q->closed;
    in.part_detected = (p->step == PLC_IDLE || p->step == PLC_APPROACH || p->step == PLC_GRIP) &&
                       !(q->inject & PLANT_PART_SENSOR_FAIL);
    in.gate_closed = !(q->inject & PLANT_GATE_OPEN);
    in.estop_ok = !(q->inject & PLANT_ESTOP);
    in.core_alive = !(q->inject & PLANT_CORE_SILENT);
    in.safe_stop_cmd = !!(q->inject & PLANT_SAFE_STOP);
    return in;
}
#endif /* PLC_MODEL_H */

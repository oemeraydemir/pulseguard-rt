/*
 * cell_plc.h — PulseGuard RT · thin adapter: virtual_cell  <->  canonical PLC model
 * ============================================================================
 * virtual_cell.c used to contain its own inline production state machine.  The
 * canonical PLC scan implementation is src/plc_model.h.  This header makes the
 * model the ONLY production-sequence implementation by wrapping it with the
 * few things virtual_cell needs.  It contains NO state machine of its own:
 * every step transition happens inside plc_scan().
 *
 * Pure C, no OS calls, no locking and no time source -> host-testable
 * (tool/t_cell_plc.c).  The CALLER (virtual_cell.c) owns synchronisation: every
 * function here must be called with the cell world mutex held.
 *
 * PROTECTIVE ARBITRATION (mandatory design rule)
 *   The protective path (SAFE_STOP / RESUME pulses handled by virtual_cell's
 *   receiver thread) has precedence over every PLC output-image command:
 *     - the cell's `stopping` flag (SAFE_STOP pending OR latched) is fed to the
 *       model as the safe_stop_cmd INPUT on every scan, so the model cannot
 *       leave STOPPED and cannot command motion while it is set;
 *     - cell_plc_scan() is also called with dt=0 from the receiver thread the
 *       moment SAFE_STOP arrives (same mutex), so the model is already STOPPED
 *       before any SAFE_STOPPED ACK can be generated;
 *     - the adapter NEVER clears the model's own fault latch (plc_reset_faults
 *       is intentionally not called anywhere): RESUME does not clear PLC faults.
 *   The PLC model's internal fault latch (plc.faults) is separate from the
 *   manager's protective latch, which this process never sees or modifies.
 *
 * KNOWN SIMULATION LIMITS (see docs/PLC_INTEGRATION.md)
 *   - core_alive is hard-wired to 1: the cell protocol carries no protective-
 *     core heartbeat to the cell, so PLC_F_COMM supervision is INACTIVE here.
 *   - The field side is the model's SIMULATED plant (plant_t) with no fault
 *     injection enabled in production.
 */
#ifndef CELL_PLC_H
#define CELL_PLC_H

#include "prt_proto.h"          /* cell_plc_state_t (wire/snapshot enum) */

/* plc_model.h declares enumerators with the same names as cell_plc_state_t
 * (PLC_IDLE ... PLC_STOPPED).  Give the model's copies a PLCM_ prefix for the
 * duration of that include; neither header is modified for this and the
 * numeric values are asserted equal below. */
#define PLC_IDLE     PLCM_IDLE
#define PLC_APPROACH PLCM_APPROACH
#define PLC_GRIP     PLCM_GRIP
#define PLC_LIFT     PLCM_LIFT
#define PLC_CARRY    PLCM_CARRY
#define PLC_PLACE    PLCM_PLACE
#define PLC_RELEASE  PLCM_RELEASE
#define PLC_RETURN   PLCM_RETURN
#define PLC_STOPPED  PLCM_STOPPED
#define PLC_NSTEPS   PLCM_NSTEPS
#include "plc_model.h"
#undef PLC_IDLE
#undef PLC_APPROACH
#undef PLC_GRIP
#undef PLC_LIFT
#undef PLC_CARRY
#undef PLC_PLACE
#undef PLC_RELEASE
#undef PLC_RETURN
#undef PLC_STOPPED
#undef PLC_NSTEPS

/* The telemetry/snapshot enum and the model enum must agree numerically. */
_Static_assert((int)PLCM_IDLE     == (int)PLC_IDLE,     "enum mismatch IDLE");
_Static_assert((int)PLCM_APPROACH == (int)PLC_APPROACH, "enum mismatch APPROACH");
_Static_assert((int)PLCM_GRIP     == (int)PLC_GRIP,     "enum mismatch GRIP");
_Static_assert((int)PLCM_LIFT     == (int)PLC_LIFT,     "enum mismatch LIFT");
_Static_assert((int)PLCM_CARRY    == (int)PLC_CARRY,    "enum mismatch CARRY");
_Static_assert((int)PLCM_PLACE    == (int)PLC_PLACE,    "enum mismatch PLACE");
_Static_assert((int)PLCM_RELEASE  == (int)PLC_RELEASE,  "enum mismatch RELEASE");
_Static_assert((int)PLCM_RETURN   == (int)PLC_RETURN,   "enum mismatch RETURN");
_Static_assert((int)PLCM_STOPPED  == (int)PLC_STOPPED,  "enum mismatch STOPPED");

typedef struct {
    plc_t   plc;     /* canonical PLC model: sole owner of the production sequence */
    plant_t plant;   /* SIMULATED field side (gripper, part sensor, gate, E-stop)  */
} cell_plc_t;

/* state_ms     : per-step dwell (PRT_CELL_PLC_STATE_DURATION_MS)
 * idle_hold_ms : IDLE hold before (re)starting production (unchanged 60 ms) */
static inline void cell_plc_init(cell_plc_t *c, uint32_t state_ms, uint32_t idle_hold_ms)
{
    plc_init(&c->plc);
    plant_init(&c->plant);
    c->plc.cfg.dwell_ms = state_ms;
    c->plc.cfg.idle_dwell_ms = idle_hold_ms;
    c->plc.cfg.loop_skips_idle = 1;   /* keep existing RETURN -> APPROACH cycle boundary */
}

/* Current PLC step as the wire/snapshot enum. */
static inline cell_plc_state_t cell_plc_state(const cell_plc_t *c)
{
    return (cell_plc_state_t)c->plc.step;
}

static inline uint32_t cell_plc_completed_cycles(const cell_plc_t *c) { return c->plc.cycles; }
/* 1-based number of the executing cycle (log label / snapshot current_cycle) */
static inline uint32_t cell_plc_current_cycle(const cell_plc_t *c) { return c->plc.cycles + 1u; }

/* One PLC scan.  `protective_stop` = SAFE_STOP pending or latched in the cell
 * (world->stopping).  dt_ms == 0 is a valid "apply protective input now" scan:
 * no time elapses, step timers do not advance, but the model's own stop logic
 * runs (single implementation).  Caller holds the world mutex. */
static inline void cell_plc_scan(cell_plc_t *c, uint32_t dt_ms, int protective_stop)
{
    plc_in_t in = plant_step(&c->plant, &c->plc, dt_ms);   /* READ field */
    in.core_alive = 1u;                                    /* see header: COMM supervision inactive */
    if (protective_stop) in.safe_stop_cmd = 1u;            /* protective path wins (OR, never cleared) */
    plc_scan(&c->plc, &in, dt_ms);
}

/* Accept a manager RESUME.  Existing cell semantics (documented in
 * prt_proto.h): RESUME from STOPPED returns to IDLE and production restarts
 * separately.  Only honoured while the model is STOPPED.  This does NOT clear
 * the model's fault latch: if plc.faults != 0 the model stays STOPPED.
 * Returns 1 if a resume request was handed to the model. */
static inline int cell_plc_accept_resume(cell_plc_t *c)
{
    if (c->plc.step != PLCM_STOPPED) return 0;
    c->plc.resume_step = PLCM_IDLE;      /* model's own resume target -> IDLE */
    plc_request_resume(&c->plc);
    return 1;
}

/* Motion is permitted only when the model's output image enables it AND no
 * protective stop is pending/latched.  virtual_cell drives its simulated
 * velocity from this predicate. */
static inline int cell_plc_motion_permitted(const cell_plc_t *c, int protective_stop)
{
    return c->plc.out.motion_enable && !protective_stop;
}

#endif /* CELL_PLC_H */

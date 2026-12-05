/*
 * cell_sorting_plc.h — PulseGuard RT · bridge: virtual_cell <-> sorting_plc.h
 * ============================================================================
 * Bridges the canonical 27-state sorting_plc.h model to the existing 9-state
 * virtual_cell.c structure for minimal disruption to protective path.
 */
#ifndef CELL_SORTING_PLC_H
#define CELL_SORTING_PLC_H

#include "sorting_plc.h"
#include "prt_proto.h"

typedef struct {
    sorting_cell_t cell;
} cell_sorting_plc_t;

static inline void cell_plc_init(cell_sorting_plc_t *c, uint32_t dwell_ms, uint32_t idle_hold_ms)
{
    (void)idle_hold_ms;
    sorting_cell_init(&c->cell, 20261115); /* fixed seed for demo repeatability */
    c->cell.recipe.step_dwell_ms = dwell_ms;
}

/* Map 27-state internal model to the 9-state wire representation. */
static inline cell_plc_state_t cell_plc_state(const cell_sorting_plc_t *c)
{
    switch(c->cell.step) {
        case SS_IDLE: return PLC_IDLE;
        case SS_INFEED: case SS_PACKAGE_DETECTED: case SS_IDENTIFICATION: return PLC_APPROACH;
        case SS_WEIGHING: case SS_WEIGHT_STABLE: case SS_CLASSIFICATION: case SS_ROUTE_SELECTION: return PLC_GRIP;
        case SS_CONVEYOR_INDEXING: case SS_ROBOT_APPROACH: case SS_ROBOT_GRIP: return PLC_LIFT;
        case SS_ROBOT_LIFT: case SS_ROBOT_TRANSFER: return PLC_CARRY;
        case SS_ROBOT_PLACE: case SS_DESTINATION_VERIFY: return PLC_PLACE;
        case SS_PACKAGE_COMPLETE: case SS_REJECT_ROUTE: case SS_MANUAL_INSPECTION: return PLC_RELEASE;
        case SS_PROCESS_FAULT: case SS_SAFE_STOPPED: return PLC_STOPPED;
        default: return PLC_STOPPED;
    }
}

static inline uint32_t cell_plc_completed_cycles(const cell_sorting_plc_t *c) { return c->cell.completed_cycles; }
static inline uint32_t cell_plc_current_cycle(const cell_sorting_plc_t *c) { return c->cell.completed_cycles + 1u; }

static inline void cell_plc_scan(cell_sorting_plc_t *c, uint32_t dt_ms, int protective_stop)
{
    sorting_cell_scan(&c->cell, dt_ms, protective_stop);
}

static inline int cell_plc_accept_resume(cell_sorting_plc_t *c)
{
    if (c->cell.step != SS_SAFE_STOPPED) return 0;
    sorting_cell_reset_after_resume(&c->cell);
    return 1;
}

static inline int cell_plc_motion_permitted(const cell_sorting_plc_t *c, int protective_stop)
{
    return !protective_stop && c->cell.step >= SS_INFEED && c->cell.step < SS_PACKAGE_COMPLETE;
}

static inline uint32_t cell_plc_fault_mask(const cell_sorting_plc_t *c) { return c->cell.fault_flags; }

#endif

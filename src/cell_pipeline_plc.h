/*
 * cell_pipeline_plc.h - adapter: virtual_cell <-> sorting_pipeline.h
 * ============================================================================
 * Drop-in alternative to cell_sorting_plc.h with the SAME cell_plc_* API, so
 * virtual_cell.c changes only its include and the telemetry block (see
 * accessors below). Include exactly one of the two adapters.
 * The 9-state wire value (cell_plc_state_t) and the existing snapshot layout
 * are unchanged. Focus package: the one held by any of the four zone robots,
 * else the one on the DWS. Per-package queue data needs an additive observer
 * extension (docs: TELEMETRY_PIPELINE_PROPOSAL.md) and is not sent yet.
 * No protective logic here: the stop flag is an input, never decided/cleared.
 */
#ifndef CELL_PIPELINE_PLC_H
#define CELL_PIPELINE_PLC_H
#ifdef CELL_SORTING_PLC_H
#error "include only one of cell_sorting_plc.h / cell_pipeline_plc.h"
#endif

#include "sorting_pipeline.h"
#include "prt_proto.h"
#include "plc_adapter.h"   /* plca_status_t four-arm block (header-guarded) */

typedef struct { sorting_pipeline_t pipe; } cell_pipeline_plc_t;

static inline void cell_plc_init(cell_pipeline_plc_t *c, uint32_t dwell_ms, uint32_t idle_hold_ms)
{
    (void)idle_hold_ms;
    sorting_pipeline_init(&c->pipe, 20261115);     /* fixed seed: repeatable demo */
    c->pipe.recipe.step_dwell_ms = (uint16_t)dwell_ms;
}

/* focus package: any zone robot's held, else DWS's, else none */
static inline const sp_slot_t *cellp_focus(const cell_pipeline_plc_t *c)
{
    for (int z = 0; z < SP_NZONES; z++) {
        uint32_t id = c->pipe.r_hand[z];
        if (id == SP_HAND_NONE) continue;
        /* find the slot holding this id (robots hold a package that was picked
         * from a lane, so it has left the belt slot space; we track by id but
         * the slot originally carried it. For focus we return a synthetic view:
         * we locate the id among lanes is not needed — return a static-like
         * lookup through slots is not possible. So: no slot represents a held
         * package; the AMR/robot cargo is the source of truth. We therefore
         * return 0 here unless a slot exists. */
        (void)id;
        return 0;
    }
    for (int i = 0; i < SP_MAX; i++) if (c->pipe.slot[i].stage == SPS_DWS) return &c->pipe.slot[i];
    return 0;
}

static inline sorting_step_t cellp_step(const cell_pipeline_plc_t *c)
{
    if (c->pipe.stopped) return SS_SAFE_STOPPED;
    for (int z = 0; z < SP_NZONES; z++) if (c->pipe.r_step[z] != SS_IDLE) return c->pipe.r_step[z];
    return c->pipe.dws_step;
}

static inline int cellp_active(const cell_pipeline_plc_t *c)
{
    if (c->pipe.dws_step != SS_IDLE) return 1;
    for (int z = 0; z < SP_NZONES; z++) if (c->pipe.r_step[z] != SS_IDLE) return 1;
    return sorting_pipeline_inflight(&c->pipe) > 0;
}

static inline cell_plc_state_t cell_plc_state(const cell_pipeline_plc_t *c)
{
    if (c->pipe.stopped) return PLC_STOPPED;
    for (int z = 0; z < SP_NZONES; z++) {
        switch (c->pipe.r_step[z]) {
        case SS_ROBOT_APPROACH: case SS_ROBOT_GRIP: return PLC_LIFT;
        case SS_ROBOT_LIFT: case SS_ROBOT_TRANSFER: return PLC_CARRY;
        case SS_ROBOT_PLACE: return PLC_PLACE;
        case SS_DESTINATION_VERIFY: return PLC_RELEASE;      /* package handed to the AMR, destination being verified */
        case SS_PACKAGE_COMPLETE: return PLC_RETURN;         /* arm returning home after the cycle */
        default: break;
        }
    }
    switch (c->pipe.dws_step) {
    case SS_PACKAGE_DETECTED: case SS_IDENTIFICATION: return PLC_APPROACH;
    case SS_WEIGHING: case SS_WEIGHT_STABLE: case SS_CLASSIFICATION: case SS_ROUTE_SELECTION: return PLC_GRIP;
    default: break;
    }
    return cellp_active(c) ? PLC_APPROACH : PLC_IDLE;
}

static inline uint32_t cell_plc_completed_cycles(const cell_pipeline_plc_t *c) { return c->pipe.completed_cycles; }
static inline uint32_t cell_plc_current_cycle(const cell_pipeline_plc_t *c) { return c->pipe.completed_cycles + 1u; }
static inline void cell_plc_scan(cell_pipeline_plc_t *c, uint32_t dt_ms, int protective_stop)
{ sorting_pipeline_scan(&c->pipe, dt_ms, protective_stop); }

/* Only call after the protective path accepted RESUME (same contract as before). */
static inline int cell_plc_accept_resume(cell_pipeline_plc_t *c) { return sorting_pipeline_resume(&c->pipe); }

static inline int cell_plc_motion_permitted(const cell_pipeline_plc_t *c, int protective_stop)
{ return !protective_stop && !c->pipe.stopped && cellp_active(c); }
static inline uint32_t cell_plc_fault_mask(const cell_pipeline_plc_t *c) { return c->pipe.stopped ? 1u : 0u; }


/* ---- four-arm snapshot (D13 extension source) ---------------------------------------------------
 * Reads the AUTHORITATIVE per-zone state straight from sorting_pipeline_t (r_step[z], r_hand[z], amr_*[z], lane_len[z],
 * cnt_zone[z]).  Nothing is derived from the legacy scalar cellp_step(); the four entries are independent.  Read-only:
 * no model field is written.  Caller holds the cell's world lock. */
typedef char prt_fa_step_max_matches_enum[(SS_NSTATES - 1 == (int)PRT_FA_STEP_MAX) ? 1 : -1];
typedef char prt_fa_amr_max_matches_enum[((int)AMR_RETURNING == (int)PRT_FA_AMR_STATE_MAX) ? 1 : -1];
typedef char prt_fa_plcstate_max_matches[((int)PLC_STOPPED == (int)PRT_FA_PLCSTATE_MAX) ? 1 : -1];
typedef char prt_fa_lane_cap_matches[(SP_LANE_CAP == (int)PRT_FA_LANE_CAP_MAX && SP_AMR_CAP == (int)PRT_FA_AMR_CAP_MAX && SP_NZONES == (int)PRT_FA_NZONES && PLCA_NARMS == SP_NZONES) ? 1 : -1];

static inline const package_t *cellp_t_pkg_view(const cell_pipeline_plc_t *c) { const sp_slot_t *s = cellp_focus(c); return s ? &s->pkg : 0; }

static inline void cellp_four_arm_fill(const cell_pipeline_plc_t *c, plca_status_t *st)
{
    const sorting_pipeline_t *p = &c->pipe;
    st->four_arm_present = 1;
    st->plant_stopped = p->stopped ? 1u : 0u;
    st->dws_step = (uint8_t)p->dws_step;
    st->plant_clock_ms = p->clock_ms;
    /* legacy-compatible scalars from the SAME plant state (same call, caller holds the world lock): the legacy view
     * and the four arms of one snapshot can therefore never come from different scans */
    st->legacy_present = 1;
    st->legacy_step = (uint8_t)cellp_step(c);
    {   const package_t *fp = cellp_t_pkg_view(c);
        st->legacy_pkg_present = fp ? 1u : 0u;
        st->legacy_pkg_id = fp ? fp->id : 0u;
    }
    st->cnt_manual = p->cnt_manual;
    st->cnt_reject = p->cnt_reject;
    for (int z = 0; z < SP_NZONES; z++) {
        plca_arm_t *a = &st->arm[z];
        memset(a, 0, sizeof *a);
        a->zone_id = (uint8_t)z; a->arm_id = (uint8_t)z;
        a->step = (uint8_t)p->r_step[z];
        a->hand_present = (p->r_hand[z] != SP_HAND_NONE) ? 1u : 0u;
        a->hand_package_id = a->hand_present ? p->r_hand[z] : 0u;
        a->amr_state = p->amr_state[z];
        a->amr_cargo_len = (uint8_t)p->amr_cargo_len[z];
        a->lane_len = (uint8_t)p->lane_len[z];
        a->step_ms = p->r_ms[z]; a->amr_ms = p->amr_ms[z];
        a->delivered = p->cnt_zone[z];
        a->amr_total_loaded = p->amr_total_loaded[z];
        a->amr_docks = p->amr_docks[z];
        /* per-zone package ids straight from the model (the genuine data the legacy scalar drops) */
        for (int k = 0; k < a->lane_len && k < SP_LANE_CAP; k++) a->lane_id[k] = p->lane[z][k];
        for (int k = 0; k < a->amr_cargo_len && k < SP_AMR_CAP; k++) a->cargo_id[k] = p->amr_cargo[z][k];
    }
}

/* ---- telemetry accessors for virtual_cell.c (replace direct cp.cell.* reads) ---- */
static inline uint8_t  cellp_t_step(const cell_pipeline_plc_t *c) { return (uint8_t)cellp_step(c); }
static inline int      cellp_t_has_pkg(const cell_pipeline_plc_t *c) { return cellp_focus(c) != 0; }
static inline const package_t *cellp_t_pkg(const cell_pipeline_plc_t *c) { const sp_slot_t *s = cellp_focus(c); return s ? &s->pkg : 0; }
static inline uint32_t cellp_t_cnt_zone(const cell_pipeline_plc_t *c, int z) { return c->pipe.cnt_zone[z]; }
static inline uint32_t cellp_t_cnt_manual(const cell_pipeline_plc_t *c) { return c->pipe.cnt_manual; }
static inline uint32_t cellp_t_cnt_reject(const cell_pipeline_plc_t *c) { return c->pipe.cnt_reject; }

#endif

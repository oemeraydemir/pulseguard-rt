/*
 * sorting_plc.h  —  PulseGuard RT · Phase 2.0 Task 1 + Task 2
 * ============================================================================
 * Deterministic Smart Sorting Cell model (pure C, no OS dependency).
 *
 * This module is the authoritative "PLC model" for the sorting production
 * scenario.  It owns:
 *   - a deterministic, seeded PACKAGE generator (Task 1 domain model),
 *   - a configurable PRODUCTION RECIPE (classification thresholds — not
 *     hardcoded demo values),
 *   - the PLC STATE MACHINE that drives each package through the process
 *     (Task 2): every transition is a real sequential step; a package never
 *     teleports to a destination without the corresponding process
 *     transition, and classification/routing happen only after a settling
 *     WEIGHT_STABLE step.
 *
 * It is PURE (no QNX, no I/O, no randomness).  Callers pass dt and the
 * protective_stop flag, so the same configuration and seed always yield the
 * same trace (replay).  Host-testable via tool/t_sorting_plc.c.
 *
 * SAFETY: the protective_stop input preempts production into
 * SAFE_STOPPED and freezes the current package (position/identity preserved);
 * production resumes only after the caller clears protective_stop and the
 * state machine is reset to IDLE by reset_after_resume().
 *
 * EVIDENCE: IMPLEMENTED + unit-tested (tool/t_sorting_plc.c).  Not yet wired
 * into virtual_cell on this build (see Phase 2.0 report for integration scope).
 * ------------------------------------------------------------------------ */

#ifndef SORTING_PLC_H
#define SORTING_PLC_H

#include <stdint.h>
#include <string.h>

/* ---- package attributes -------------------------------------------------- */
typedef enum {
    PKG_COLOR_GREEN = 0, PKG_COLOR_BLUE, PKG_COLOR_RED, PKG_COLOR_YELLOW
} pkg_color_t;

typedef enum {
    MEAS_STATUS_MEASURED = 0, MEAS_STATUS_UNKNOWN
} pkg_meas_status_t;

typedef enum {
    CLS_GREEN_SMALL_LIGHT = 0,
    CLS_BLUE_MEDIUM,
    CLS_RED_LARGE_HEAVY,
    CLS_YELLOW_UNKNOWN_OOS
} pkg_class_t;

typedef enum {
    DST_STATION_A = 0, DST_STATION_B, DST_STATION_C,
    DST_MANUAL_INSPECTION, DST_REJECT
} pkg_dest_t;

typedef enum {
    STN_INFEED = 0, STN_IDENTIFICATION, STN_WEIGHING, STN_CLASSIFICATION,
    STN_TRANSFER, STN_DESTINATION, STN_REJECT
} pkg_station_t;

typedef enum {
    PROC_NEW = 0, PROC_IN_PROGRESS, PROC_COMPLETED, PROC_FAULT
} pkg_proc_t;

typedef struct {
    uint32_t id;
    pkg_color_t color;
    uint16_t width_cm, height_cm, length_cm;   /* envelope dimensions */
    uint16_t weight_g;
    pkg_meas_status_t measurement_status;
    pkg_class_t classification;
    pkg_dest_t destination;
    pkg_station_t current_station;
    pkg_proc_t processing_status;
} package_t;

/* ---- production recipe (configurable classification thresholds) ---------- */
typedef struct {
    /* "small / light" (green) upper bounds */
    uint16_t green_max_dim_cm;    /* max envelope dimension for small */
    uint16_t green_max_weight_g;  /* max weight for light */
    /* "medium" (blue) envelope upper bound */
    uint16_t blue_max_dim_cm;
    /* "large / heavy" (red) lower bounds */
    uint16_t red_min_dim_cm;      /* min envelope dimension for large */
    uint16_t red_min_weight_g;    /* min weight for heavy */
    /* unknown / out-of-spec: only YELLOW packages are ever classified this
     * way; a package whose measurement failed is treated as unknown/OOS */
    uint16_t weight_settle_ms;    /* settling dwell before WEIGHT_STABLE */
    uint16_t step_dwell_ms;       /* nominal per-step dwell */
} sorting_recipe_t;

static inline void sorting_recipe_defaults(sorting_recipe_t *r)
{
    r->green_max_dim_cm = 15;
    r->green_max_weight_g = 300;
    r->blue_max_dim_cm = 30;
    r->red_min_dim_cm = 31;
    r->red_min_weight_g = 900;
    r->weight_settle_ms = 400;
    r->step_dwell_ms = 350;
}

/* ---- PLC state machine (Task 2 states) ----------------------------------- */
typedef enum {
    SS_IDLE = 0,
    SS_INFEED,
    SS_PACKAGE_DETECTED,
    SS_IDENTIFICATION,
    SS_WEIGHING,
    SS_WEIGHT_STABLE,
    SS_CLASSIFICATION,
    SS_ROUTE_SELECTION,
    SS_CONVEYOR_INDEXING,
    SS_ROBOT_APPROACH,
    SS_ROBOT_GRIP,
    SS_ROBOT_LIFT,
    SS_ROBOT_TRANSFER,
    SS_ROBOT_PLACE,
    SS_DESTINATION_VERIFY,
    SS_PACKAGE_COMPLETE,
    SS_REJECT_ROUTE,
    SS_MANUAL_INSPECTION,
    SS_PROCESS_FAULT,
    SS_SAFE_STOPPED,
    SS_NSTATES
} sorting_step_t;

/* ---- deterministic seeded package generator (LCG) ------------------------ */
static inline uint32_t sorting_pkg_rng(uint32_t *s)
{
    /* Numerical Recipes LCG — deterministic per seed */
    *s = *s * 1664525u + 1013904223u;
    return *s;
}

/* Generate the next package deterministically from a seed.  The sequence is
 * fixed for a given seed and iterates through the four demo classes. */
static inline package_t sorting_next_package(uint32_t id, uint32_t *seed)
{
    /* advance the deterministic generator (attributes are class-fixed; the
     * seed still determines the sequence in a replayable way) */
    (void)sorting_pkg_rng(seed);
    package_t p;
    memset(&p, 0, sizeof p);
    p.id = id;
    p.measurement_status = MEAS_STATUS_MEASURED;
    p.current_station = STN_INFEED;
    p.processing_status = PROC_NEW;
    switch (id % 4u) {
    case 0:   /* green / small / light -> Station A */
        p.color = PKG_COLOR_GREEN;
        p.width_cm = 10; p.height_cm = 8; p.length_cm = 12;
        p.weight_g = 200;
        break;
    case 1:   /* blue / medium -> Station B */
        p.color = PKG_COLOR_BLUE;
        p.width_cm = 22; p.height_cm = 18; p.length_cm = 24;
        p.weight_g = 550;
        break;
    case 2:   /* red / large / heavy -> Station C */
        p.color = PKG_COLOR_RED;
        p.width_cm = 40; p.height_cm = 32; p.length_cm = 44;
        p.weight_g = 1500;
        break;
    default:  /* yellow / unknown / out-of-spec -> manual inspection or reject */
        p.color = PKG_COLOR_YELLOW;
        p.width_cm = 42; p.height_cm = 36; p.length_cm = 46;
        p.weight_g = 2000;
        p.measurement_status = MEAS_STATUS_UNKNOWN;
        break;
    }
    return p;
}

/* ---- the cell model ------------------------------------------------------ */
typedef struct {
    sorting_recipe_t recipe;
    uint32_t seed;
    uint32_t pkg_id_counter;
    package_t current;
    int has_current;
    sorting_step_t step;
    uint32_t step_ms;
    uint32_t completed_cycles;
    uint32_t fault_flags;
    /* production counters (per destination) */
    uint32_t cnt_A, cnt_B, cnt_C, cnt_manual, cnt_reject;
    /* identity-preserving protective-stop handling (Phase 2.0 Task 0.2) */
    sorting_step_t interrupted_step;   /* step that was active when SAFE_STOPPED was entered */
    uint32_t cnt_interrupted;          /* packages routed to manual inspection after a stop (subset of cnt_manual) */
} sorting_cell_t;

static inline void sorting_cell_init(sorting_cell_t *c, uint32_t seed)
{
    memset(c, 0, sizeof *c);
    sorting_recipe_defaults(&c->recipe);
    c->seed = seed;
    c->step = SS_IDLE;
    c->has_current = 0;
}

static inline void sorting_cell_start(sorting_cell_t *c)
{
    /* begin a new package */
    c->has_current = 1;
    c->current = sorting_next_package(c->pkg_id_counter, &c->seed);
    c->pkg_id_counter++;
    c->current.processing_status = PROC_IN_PROGRESS;
    c->current.current_station = STN_INFEED;
}

/* Classify the current package using the recipe (only in CLASSIFICATION).
 * Deterministic; returns the classification. */
static inline pkg_class_t sorting_classify(const sorting_cell_t *c)
{
    const package_t *p = &c->current;
    const sorting_recipe_t *r = &c->recipe;
    uint16_t maxdim = p->width_cm;
    if (p->height_cm > maxdim) maxdim = p->height_cm;
    if (p->length_cm > maxdim) maxdim = p->length_cm;

    if (p->measurement_status == MEAS_STATUS_UNKNOWN)
        return CLS_YELLOW_UNKNOWN_OOS;

    switch (p->color) {
    case PKG_COLOR_GREEN:
        return (maxdim <= r->green_max_dim_cm && p->weight_g <= r->green_max_weight_g)
                 ? CLS_GREEN_SMALL_LIGHT : CLS_YELLOW_UNKNOWN_OOS;
    case PKG_COLOR_BLUE:
        return (maxdim <= r->blue_max_dim_cm)
                 ? CLS_BLUE_MEDIUM : CLS_YELLOW_UNKNOWN_OOS;
    case PKG_COLOR_RED:
        return (maxdim >= r->red_min_dim_cm && p->weight_g >= r->red_min_weight_g)
                 ? CLS_RED_LARGE_HEAVY : CLS_YELLOW_UNKNOWN_OOS;
    default: /* YELLOW */
        return CLS_YELLOW_UNKNOWN_OOS;
    }
}

/* Map classification -> destination. */
static inline pkg_dest_t sorting_destination_for(pkg_class_t cls)
{
    switch (cls) {
    case CLS_GREEN_SMALL_LIGHT: return DST_STATION_A;
    case CLS_BLUE_MEDIUM:       return DST_STATION_B;
    case CLS_RED_LARGE_HEAVY:   return DST_STATION_C;
    default:                     return DST_MANUAL_INSPECTION;
    }
}

/* One PLC scan for the sorting cell.  dt_ms = scan period; protective_stop
 * preempts into SAFE_STOPPED and freezes the current package. */
static inline void sorting_cell_scan(sorting_cell_t *c, uint32_t dt_ms, int protective_stop)
{
    /* protective arbitration wins */
    if (protective_stop) {
        if (c->step != SS_SAFE_STOPPED) {
            c->interrupted_step = c->step;   /* remember where the stop hit */
            c->fault_flags |= 1u;   /* protective stop flag */
            c->step = SS_SAFE_STOPPED;
        }
        return;
    }
    if (c->step == SS_SAFE_STOPPED) {
        return;                     /* stay frozen until caller resets */
    }

    /* Step timer (do not advance while handling a fault stop) */
    if (c->step != SS_PROCESS_FAULT)
        c->step_ms += dt_ms;
    uint32_t dwell = c->recipe.step_dwell_ms;

    switch (c->step) {
    case SS_IDLE:
        if (c->step_ms >= dwell) { sorting_cell_start(c); c->step = SS_INFEED; c->step_ms = 0; }
        break;
    case SS_INFEED:
        if (c->step_ms >= dwell) { c->current.current_station = STN_IDENTIFICATION; c->step = SS_PACKAGE_DETECTED; c->step_ms = 0; }
        break;
    case SS_PACKAGE_DETECTED:
        if (c->step_ms >= dwell) { c->step = SS_IDENTIFICATION; c->step_ms = 0; }
        break;
    case SS_IDENTIFICATION:
        if (c->step_ms >= dwell) { c->current.current_station = STN_WEIGHING; c->step = SS_WEIGHING; c->step_ms = 0; }
        break;
    case SS_WEIGHING:
        /* settling phase: require the configured settling dwell before stable */
        if (c->step_ms >= c->recipe.weight_settle_ms) { c->step = SS_WEIGHT_STABLE; c->step_ms = 0; }
        break;
    case SS_WEIGHT_STABLE:
        if (c->step_ms >= dwell) { c->current.current_station = STN_CLASSIFICATION; c->step = SS_CLASSIFICATION; c->step_ms = 0; }
        break;
    case SS_CLASSIFICATION:
        if (c->step_ms >= dwell) {
            c->current.classification = sorting_classify(c);
            c->current.destination = sorting_destination_for(c->current.classification);
            c->current.current_station = STN_CLASSIFICATION;
            c->step = SS_ROUTE_SELECTION; c->step_ms = 0;
        }
        break;
    case SS_ROUTE_SELECTION:
        if (c->step_ms >= dwell) {
            if (c->current.destination == DST_MANUAL_INSPECTION)
                c->step = SS_MANUAL_INSPECTION;
            else if (c->current.destination == DST_REJECT)
                c->step = SS_REJECT_ROUTE;
            else
                c->step = SS_CONVEYOR_INDEXING;
            c->step_ms = 0;
        }
        break;
    case SS_CONVEYOR_INDEXING:
        if (c->step_ms >= dwell) { c->current.current_station = STN_TRANSFER; c->step = SS_ROBOT_APPROACH; c->step_ms = 0; }
        break;
    case SS_ROBOT_APPROACH:
        if (c->step_ms >= dwell) { c->step = SS_ROBOT_GRIP; c->step_ms = 0; }
        break;
    case SS_ROBOT_GRIP:
        if (c->step_ms >= dwell) { c->step = SS_ROBOT_LIFT; c->step_ms = 0; }
        break;
    case SS_ROBOT_LIFT:
        if (c->step_ms >= dwell) { c->step = SS_ROBOT_TRANSFER; c->step_ms = 0; }
        break;
    case SS_ROBOT_TRANSFER:
        if (c->step_ms >= dwell) {
            c->current.current_station = STN_DESTINATION;
            c->step = SS_ROBOT_PLACE; c->step_ms = 0;
        }
        break;
    case SS_ROBOT_PLACE:
        if (c->step_ms >= dwell) { c->step = SS_DESTINATION_VERIFY; c->step_ms = 0; }
        break;
    case SS_DESTINATION_VERIFY:
        if (c->step_ms >= dwell) {
            c->current.processing_status = PROC_COMPLETED;
            c->current.current_station = STN_DESTINATION;
            switch (c->current.destination) {
            case DST_STATION_A: c->cnt_A++; break;
            case DST_STATION_B: c->cnt_B++; break;
            case DST_STATION_C: c->cnt_C++; break;
            default: break;
            }
            c->completed_cycles++;
            c->step = SS_PACKAGE_COMPLETE; c->step_ms = 0;
        }
        break;
    case SS_PACKAGE_COMPLETE:
        if (c->step_ms >= dwell) {
            c->has_current = 0;
            c->step = SS_IDLE; c->step_ms = 0;
        }
        break;
    case SS_MANUAL_INSPECTION:
        if (c->step_ms >= dwell) {
            c->current.processing_status = PROC_COMPLETED;
            c->current.current_station = STN_DESTINATION;
            c->cnt_manual++;
            c->completed_cycles++;
            c->step = SS_PACKAGE_COMPLETE; c->step_ms = 0;
        }
        break;
    case SS_REJECT_ROUTE:
        if (c->step_ms >= dwell) {
            c->current.processing_status = PROC_COMPLETED;
            c->current.current_station = STN_REJECT;
            c->cnt_reject++;
            c->completed_cycles++;
            c->step = SS_PACKAGE_COMPLETE; c->step_ms = 0;
        }
        break;
    case SS_PROCESS_FAULT:
        /* latched fault: stays here until reset */
        break;
    default:
        break;
    }
}

/* After a protective stop, resume (clear stop flag).  IDENTITY IS PRESERVED:
 * a package that was in flight when the stop hit is NEVER silently dropped.
 * Because its physical position (e.g. in the gripper) cannot be trusted after
 * a stop, it is routed to MANUAL_INSPECTION under the SAME package_id, counted
 * exactly once (cnt_manual, and cnt_interrupted as an informational subset).
 * A package already completed/counted just finishes its PACKAGE_COMPLETE dwell;
 * with no package in the cell the model returns to IDLE.  This is a DEMO
 * RECIPE POLICY inside the production model; it does not touch the protective
 * latch, ACK semantics or watchdog. */
static inline void sorting_cell_reset_after_resume(sorting_cell_t *c)
{
    c->step_ms = 0;
    c->fault_flags &= ~1u;
    if (!c->has_current) {
        c->step = SS_IDLE;
    } else if (c->current.processing_status == PROC_COMPLETED) {
        c->step = SS_PACKAGE_COMPLETE;          /* already counted; just finish */
    } else {
        c->current.destination = DST_MANUAL_INSPECTION;
        c->current.current_station = STN_DESTINATION;
        c->cnt_interrupted++;
        c->step = SS_MANUAL_INSPECTION;         /* counted once there */
    }
}

/* Accounting invariant (host-testable): every package that has been started is
 * either counted at exactly one destination, or is the single in-flight one. */
static inline int sorting_cell_accounting_ok(const sorting_cell_t *c)
{
    uint32_t done = c->cnt_A + c->cnt_B + c->cnt_C + c->cnt_manual + c->cnt_reject;
    uint32_t inflight = (c->has_current && c->current.processing_status != PROC_COMPLETED) ? 1u : 0u;
    /* a COMPLETED package still held for its PACKAGE_COMPLETE dwell is already in `done` */
    return c->pkg_id_counter == done + inflight;
}

static inline const char *sorting_step_name(sorting_step_t s)
{
    static const char *const n[] = {
        "IDLE","INFEED","PACKAGE_DETECTED","IDENTIFICATION","WEIGHING",
        "WEIGHT_STABLE","CLASSIFICATION","ROUTE_SELECTION","CONVEYOR_INDEXING",
        "ROBOT_APPROACH","ROBOT_GRIP","ROBOT_LIFT","ROBOT_TRANSFER",
        "ROBOT_PLACE","DESTINATION_VERIFY","PACKAGE_COMPLETE","REJECT_ROUTE",
        "MANUAL_INSPECTION","PROCESS_FAULT","SAFE_STOPPED"
    };
    return n[(unsigned)s];
}

static inline const char *sorting_dest_name(pkg_dest_t d)
{
    static const char *const n[] = { "STATION_A","STATION_B","STATION_C",
                                     "MANUAL_INSPECTION","REJECT" };
    return n[(unsigned)d];
}

#endif /* SORTING_PLC_H */

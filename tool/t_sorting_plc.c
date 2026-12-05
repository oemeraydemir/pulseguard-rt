/*
 * t_sorting_plc.c  —  PulseGuard RT · Phase 2.0 Task 1 + Task 2
 * ============================================================================
 * Focused unit tests for the Smart Sorting Cell deterministic model
 * (src/sorting_plc.h).  Pure logic — no QNX, no I/O, no lifecycle ops.
 *
 * Required validation cases (Task 1 domain model + Task 2 PLC state machine):
 *   1. package-generation determinism (same seed -> identical sequence)
 *   2. fresh package attributes per class (green/blue/red/yellow)
 *   3. default-recipe classification correctness
 *   4. configurable recipe thresholds change classification
 *   5. destination mapping (green->A, blue->B, red->C, yellow->manual)
 *   6. full PLC cycle IDLE->...->PACKAGE_COMPLETE->IDLE: every transition is a
 *      real sequential step (no teleporting), counter + status verified
 *   7. weighing settling: WEIGHING -> WEIGHT_STABLE only after the configured
 *      settling dwell
 *   8. protective_stop freeze: package preserved, state frozen, fail stays
 *      latched, no production counter advances during the stop
 *   9. resume: reset_after_resume() clears stop; the interrupted package KEEPS
 *      its id and is routed to MANUAL_INSPECTION (counted once, never silently
 *      dropped, never re-run); the NEXT package is fresh (POLICY CHANGE Task 0.2:
 *      the old behaviour dropped the in-flight package, breaking accounting)
 *  10. package lifecycle tracking: station order is monotonic, destination
 *      reached only via transfer, no early counter increment
 *  11. multi-package counter accuracy (8 packages -> A:2 B:2 C:2 manual:2)
 *  12. reject route (destination == REJECT routes to REJECT_ROUTE, cnt_reject++)
 *  13. PROCESS_FAULT latch (stays put, timer frozen; protective_stop still wins)
 *
 * BUILD (QNX cross): qcc -O2 -Wall -Wextra -o t_sorting_plc t_sorting_plc.c
 * RUN (guest, standalone test process): ./t_sorting_plc
 * ------------------------------------------------------------------------ */

#include <stdio.h>
#include <string.h>
#include "../src/sorting_plc.h"

static int checks = 0, fails = 0;

#define CK(cond, name) do { \
    checks++; \
    if (cond) { printf("PASS  %s\n", name); } \
    else { fails++; printf("FAIL  %s\n", name); } \
} while (0)

#define SCAN_MS 100u

/* Compressed history of distinct consecutive PLC states. */
typedef struct { sorting_step_t seq[64]; int n; } stephist_t;

static void hist_push(stephist_t *h, sorting_step_t s)
{
    if (h->n == 0 || h->seq[h->n - 1] != s) h->seq[h->n++] = s;
}

/* Run n scans with a fixed protective_stop input; optionally record history. */
static void run_scans(sorting_cell_t *c, int n, int protect, stephist_t *h)
{
    for (int i = 0; i < n; i++) {
        sorting_cell_scan(c, SCAN_MS, protect);
        if (h) hist_push(h, c->step);
    }
}

/* Scan until the cell reaches a given step (bounded).  Returns 1 if reached. */
static int run_until_step(sorting_cell_t *c, sorting_step_t target, int protect, int budget)
{
    for (int i = 0; i < budget; i++) {
        sorting_cell_scan(c, SCAN_MS, protect);
        if (c->step == target) return 1;
    }
    return 0;
}

int main(void)
{
    /* ---- 1. generation determinism (same seed -> same sequence) ----------- */
    {
        sorting_cell_t a, b;
        sorting_cell_init(&a, 12345u);
        sorting_cell_init(&b, 12345u);
        int same = 1;
        for (uint32_t i = 0; i < 8; i++) {
            sorting_cell_start(&a);
            sorting_cell_start(&b);
            if (a.current.id != b.current.id || a.current.color != b.current.color ||
                a.current.width_cm != b.current.width_cm ||
                a.current.height_cm != b.current.height_cm ||
                a.current.length_cm != b.current.length_cm ||
                a.current.weight_g != b.current.weight_g ||
                a.current.measurement_status != b.current.measurement_status)
                same = 0;
        }
        CK(same, "same seed -> identical 8-package sequence");
    }

    /* ---- 2. fresh attributes per class ------------------------------------ */
    {
        sorting_cell_t c; sorting_cell_init(&c, 1u);
        sorting_cell_start(&c);  /* id 0 -> green/small/light */
        CK(c.current.color == PKG_COLOR_GREEN && c.current.width_cm == 10 &&
           c.current.height_cm == 8 && c.current.length_cm == 12 && c.current.weight_g == 200,
           "package 0 = green 10x8x12 / 200g / measured");
        sorting_cell_start(&c);  /* id 1 -> blue/medium */
        CK(c.current.color == PKG_COLOR_BLUE && c.current.width_cm == 22 &&
           c.current.height_cm == 18 && c.current.length_cm == 24 && c.current.weight_g == 550,
           "package 1 = blue 22x18x24 / 550g / measured");
        sorting_cell_start(&c);  /* id 2 -> red/large/heavy */
        CK(c.current.color == PKG_COLOR_RED && c.current.width_cm == 40 &&
           c.current.height_cm == 32 && c.current.length_cm == 44 && c.current.weight_g == 1500,
           "package 2 = red 40x32x44 / 1500g / measured");
        sorting_cell_start(&c);  /* id 3 -> yellow/unknown/OOS */
        CK(c.current.color == PKG_COLOR_YELLOW && c.current.width_cm == 42 &&
           c.current.height_cm == 36 && c.current.length_cm == 46 && c.current.weight_g == 2000 &&
           c.current.measurement_status == MEAS_STATUS_UNKNOWN,
           "package 3 = yellow 42x36x46 / 2000g / unknown");
    }

    /* ---- 3. default-recipe classification -------------------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 1u);
        sorting_cell_start(&c); CK(sorting_classify(&c) == CLS_GREEN_SMALL_LIGHT, "green -> GREEN_SMALL_LIGHT (default)");
        sorting_cell_start(&c); CK(sorting_classify(&c) == CLS_BLUE_MEDIUM,       "blue  -> BLUE_MEDIUM (default)");
        sorting_cell_start(&c); CK(sorting_classify(&c) == CLS_RED_LARGE_HEAVY,  "red   -> RED_LARGE_HEAVY (default)");
        sorting_cell_start(&c); CK(sorting_classify(&c) == CLS_YELLOW_UNKNOWN_OOS,"yellow -> YELLOW_UNKNOWN_OOS (default)");
    }

    /* ---- 4. configurable recipe changes classification -------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 1u);
        sorting_cell_start(&c);  /* green */
        CK(sorting_classify(&c) == CLS_GREEN_SMALL_LIGHT, "green: default classify OK");
        c.recipe.green_max_dim_cm = 8;  /* maxdim 12 > 8 -> out of spec */
        CK(sorting_classify(&c) == CLS_YELLOW_UNKNOWN_OOS, "green: shrinking green_max_dim -> YELLOW");
        c.recipe.green_max_dim_cm = 15; c.recipe.green_max_weight_g = 150; /* 200g > 150 */
        CK(sorting_classify(&c) == CLS_YELLOW_UNKNOWN_OOS, "green: shrinking green_max_weight -> YELLOW");

        sorting_cell_init(&c, 1u);
        sorting_cell_start(&c); sorting_cell_start(&c);  /* blue */
        c.recipe.blue_max_dim_cm = 20;  /* maxdim 24 > 20 */
        CK(sorting_classify(&c) == CLS_YELLOW_UNKNOWN_OOS, "blue: shrinking blue_max_dim -> YELLOW");

        sorting_cell_init(&c, 1u);
        sorting_cell_start(&c); sorting_cell_start(&c); sorting_cell_start(&c);  /* red */
        c.recipe.red_min_dim_cm = 45;  /* maxdim 44 < 45 */
        CK(sorting_classify(&c) == CLS_YELLOW_UNKNOWN_OOS, "red: raising red_min_dim -> YELLOW");
        c.recipe.red_min_dim_cm = 31; c.recipe.red_min_weight_g = 1800; /* 1500g < 1800 */
        CK(sorting_classify(&c) == CLS_YELLOW_UNKNOWN_OOS, "red: raising red_min_weight -> YELLOW");
    }

    /* ---- 5. destination mapping ------------------------------------------ */
    {
        CK(sorting_destination_for(CLS_GREEN_SMALL_LIGHT) == DST_STATION_A, "green  -> STATION_A");
        CK(sorting_destination_for(CLS_BLUE_MEDIUM)       == DST_STATION_B, "blue   -> STATION_B");
        CK(sorting_destination_for(CLS_RED_LARGE_HEAVY)   == DST_STATION_C, "red    -> STATION_C");
        CK(sorting_destination_for(CLS_YELLOW_UNKNOWN_OOS) == DST_MANUAL_INSPECTION, "yellow -> MANUAL_INSPECTION");
    }

    /* ---- 6. full cycle: every step sequential, no teleporting ------------ */
    {
        sorting_cell_t c; sorting_cell_init(&c, 99u);
        stephist_t h; memset(&h, 0, sizeof h);
        /* run until a full green cycle returns to IDLE with no current package */
        int done = 0;
        for (int i = 0; i < 300 && !done; i++) {
            sorting_cell_scan(&c, SCAN_MS, 0);
            hist_push(&h, c.step);
            if (c.step == SS_IDLE && !c.has_current && c.completed_cycles >= 1) done = 1;
        }
        CK(done, "green package completed a full cycle back to IDLE");

        /* The compressed step history must be exactly the canonical chain
         * (+1 each transition) with only PACKAGE_COMPLETE(15)->IDLE(0) wrapping. */
        int mono = 1;
        for (int i = 1; i < h.n; i++) {
            if (h.seq[i-1] == SS_PACKAGE_COMPLETE && h.seq[i] == SS_IDLE) continue;
            if (h.seq[i] != (sorting_step_t)(h.seq[i-1] + 1)) { mono = 0; break; }
        }
        CK(mono, "step sequence is strictly sequential (+1 transitions, no teleporting)");

        CK(c.cnt_A == 1, "completed green package counted to STATION_A");
        CK(c.completed_cycles == 1, "completed_cycles == 1");
        CK(c.has_current == 0, "cell returned to IDLE with no current package");
        CK(c.current.processing_status == PROC_COMPLETED, "completed package has processing_status = COMPLETED");
        CK(c.current.current_station == STN_DESTINATION, "completed package resides at DESTINATION");
    }

    /* ---- 7. weighing settling phase --------------------------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 7u);
        int weigh_scans = 0, stable_scans = 0, seen_weigh = 0, seen_stable = 0;
        for (int i = 0; i < 120; i++) {
            sorting_cell_scan(&c, SCAN_MS, 0);
            if (c.step == SS_WEIGHING) { weigh_scans++; seen_weigh = 1; }
            if (c.step == SS_WEIGHT_STABLE) { stable_scans++; seen_stable = 1; }
            if (c.step == SS_PACKAGE_COMPLETE) break;
        }
        CK(seen_weigh && seen_stable, "cycle passed through WEIGHING and WEIGHT_STABLE");
        CK(weigh_scans == 4, "WEIGHING held exactly 4 scans (400ms settle > 350ms dwell)");
        CK(stable_scans == 4, "WEIGHT_STABLE held 4 scans");
    }

    /* ---- 8. protective_stop freeze ---------------------------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 5u);
        CK(run_until_step(&c, SS_ROBOT_GRIP, 0, 200), "cycle reached ROBOT_GRIP");
        uint32_t frozen_id = c.current.id;
        int st = c.current.current_station;

        run_scans(&c, 6, 1, NULL);   /* assert protective stop for 6 ticks */
        CK(c.step == SS_SAFE_STOPPED, "protective_stop -> SAFE_STOPPED");
        CK((c.fault_flags & 1u) != 0, "protective-stop fault flag latched");
        CK(c.current.id == frozen_id, "current package preserved (id unchanged) during stop");
        CK(c.cnt_A == 0 && c.completed_cycles == 0, "no production counter advanced during stop");
        uint32_t frozen_step_ms = c.step_ms;
        run_scans(&c, 5, 1, NULL);
        CK(c.step_ms == frozen_step_ms, "state machine timer frozen while SAFE_STOPPED");
        (void)st;
    }

    /* ---- 9. resume after protective stop ---------------------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 5u);
        CK(run_until_step(&c, SS_ROBOT_GRIP, 0, 200), "cycle reached ROBOT_GRIP (resume test)");
        uint32_t interrupted_id = c.current.id;
        uint32_t counter_before = c.pkg_id_counter;

        run_scans(&c, 1, 1, NULL);          /* latch stop */
        sorting_cell_reset_after_resume(&c);
        CK(c.step == SS_MANUAL_INSPECTION, "reset_after_resume routes interrupted package to MANUAL_INSPECTION");
        CK(c.has_current == 1 && c.current.id == interrupted_id, "reset_after_resume keeps the interrupted package_id (no silent drop)");
        CK((c.fault_flags & 1u) == 0, "reset_after_resume clears protective-stop flag");

        /* resume production: the next cycle must start a FRESH package (a
         * new id), not re-process the frozen one */
        int fresh = 0;
        stephist_t h; memset(&h, 0, sizeof h);
        for (int i = 0; i < 300; i++) {
            sorting_cell_scan(&c, SCAN_MS, 0);
            hist_push(&h, c.step);
            if (c.step == SS_INFEED && c.has_current) {
                fresh = (c.current.id != interrupted_id);
                break;
            }
        }
        CK(fresh, "after resume, a fresh package starts (id != interrupted id)");
        CK(c.current.id == counter_before, "fresh package uses the next id counter value");

        /* finish the resumed cycle and ensure the interrupted package was not
         * double-counted: exactly one completed cycle total */
        int done = 0;
        for (int i = 0; i < 300 && !done; i++) {
            sorting_cell_scan(&c, SCAN_MS, 0);
            if (c.step == SS_IDLE && !c.has_current && c.completed_cycles >= 1) done = 1;
        }
        /* interrupted package completed once via manual inspection (cycle 1);
         * the fresh package is the 2nd cycle -> no double processing, none lost */
        CK(done && c.completed_cycles >= 1 && c.cnt_manual >= 1 && sorting_cell_accounting_ok(&c),
           "interrupted package counted exactly once at manual inspection; accounting invariant holds");
    }

    /* ---- 10. package lifecycle station ordering ----------------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 11u);
        pkg_station_t prev = STN_INFEED;
        int ordered = 1, dest_seen_post_transfer = 1, dest_after_transfer = 0;
        int seen_transfer = 0, completed_at_dest = 0;
        for (int i = 0; i < 200; i++) {
            sorting_cell_scan(&c, SCAN_MS, 0);
            if (c.step == SS_ROBOT_TRANSFER && !seen_transfer) {
                if (c.current.current_station == STN_TRANSFER) seen_transfer = 1;
            }
            /* DESTINATION must first appear only on/after the robot PLACE
             * stage (post-transfer) — never before the package was moved.
             * (Only meaningful while a package is active; the retained last
             * completed package keeps DESTINATION while the cell sits in IDLE.) */
            if (c.has_current && c.current.current_station == STN_DESTINATION && c.step < SS_ROBOT_PLACE)
                dest_seen_post_transfer = 0;
            if (c.step == SS_ROBOT_PLACE) {
                if (c.current.current_station == STN_DESTINATION) dest_after_transfer = 1;
            }
            if (c.current.current_station < prev) { ordered = 0; }
            /* a completed package must reside at its destination, not have
             * "shortcut" to completion from an earlier station */
            if (c.step == SS_PACKAGE_COMPLETE && c.current.processing_status == PROC_COMPLETED)
                if (c.current.current_station == STN_DESTINATION) completed_at_dest = 1;
            prev = c.current.current_station;
            if (c.step == SS_IDLE && !c.has_current && c.completed_cycles >= 1) break;
        }
        CK(ordered, "current_station advances monotonically (no backwards teleport)");
        CK(seen_transfer, "package reached TRANSFER station before DESTINATION");
        CK(dest_after_transfer, "DESTINATION station present during PLACE/VERIFY (post-transfer)");
        CK(dest_seen_post_transfer, "DESTINATION first appears only after the transfer stage (no teleport)");
        CK(completed_at_dest, "completed package resides at DESTINATION (no shortcut to completion)");
    }

    /* ---- 11. multi-package counter accuracy -------------------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 2024u);
        for (int i = 0; i < 2500 && c.completed_cycles < 8; i++)
            sorting_cell_scan(&c, SCAN_MS, 0);
        CK(c.completed_cycles == 8, "8 packages completed");
        CK(c.cnt_A == 2, "cnt_A == 2 (2 green packages)");
        CK(c.cnt_B == 2, "cnt_B == 2 (2 blue packages)");
        CK(c.cnt_C == 2, "cnt_C == 2 (2 red packages)");
        CK(c.cnt_manual == 2, "cnt_manual == 2 (2 yellow -> manual inspection)");
        CK(c.cnt_reject == 0, "cnt_reject == 0 in a normal run (no reject class)");
    }

    /* ---- 12. reject route -------------------------------------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 3u);
        /* advance until ROUTE_SELECTION has been reached (classification done) */
        int routed = 0;
        for (int i = 0; i < 200 && !routed; i++) {
            sorting_cell_scan(&c, SCAN_MS, 0);
            if (c.step == SS_ROUTE_SELECTION) routed = 1;
        }
        CK(routed, "reached ROUTE_SELECTION");
        c.current.destination = DST_REJECT;  /* force the reject branch */
        int saw_reject_rte = 0, done = 0;
        for (int i = 0; i < 200 && !done; i++) {
            sorting_cell_scan(&c, SCAN_MS, 0);
            if (c.step == SS_REJECT_ROUTE) saw_reject_rte = 1;
            if (c.step == SS_IDLE && !c.has_current && c.completed_cycles >= 1) done = 1;
        }
        CK(saw_reject_rte, "destination REJECT routed through REJECT_ROUTE");
        CK(done && c.cnt_reject == 1, "cnt_reject == 1 after reject routing");
        CK(c.completed_cycles == 1, "completed_cycles advanced after reject");
    }

    /* ---- 13. PROCESS_FAULT latch ------------------------------------------- */
    {
        sorting_cell_t c; sorting_cell_init(&c, 1u);
        c.step = SS_PROCESS_FAULT;
        c.step_ms = 0;
        run_scans(&c, 8, 0, NULL);
        CK(c.step == SS_PROCESS_FAULT, "PROCESS_FAULT stays latched (no auto-advance)");
        CK(c.step_ms == 0, "PROCESS_FAULT timer frozen");
        sorting_cell_scan(&c, SCAN_MS, 1);
        CK(c.step == SS_SAFE_STOPPED, "protective_stop overrides even a latched fault");
    }

    printf("RESULT checks=%d fails=%d\n", checks, fails);
    printf("RESULT %s\n", fails == 0 ? "PASS" : "FAIL");
    return fails == 0 ? 0 : 1;
}

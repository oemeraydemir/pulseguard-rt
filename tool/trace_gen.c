/*
 * trace_gen.c — PulseGuard RT · host trace generator for the Godot FIXTURE mode
 * ============================================================================
 * Runs the AUTHORITATIVE C production model (src/sorting_plc.h) on the host and
 * prints one JSON line per model transition (step change, protective-stop
 * change, counter change).  Godot's fixture mode only PLAYS BACK this trace;
 * there is no second production state machine in GDScript.
 *
 * Scenario (deterministic, fixed seed, 20 ms scans):
 *   - runs N_PACKAGES packages;
 *   - a protective stop is injected while package index STOP_PKG is in
 *     ROBOT_LIFT, held for STOP_HOLD_MS, then resume (Phase B policy:
 *     in-flight package -> MANUAL_INSPECTION, same package_id).
 * The protective stop here is a SCENARIO INPUT to the production model, not a
 * simulation of the QNX protective core.
 *
 * BUILD (host):  gcc -O2 -Wall -Wextra -Isrc -o trace_gen tool/trace_gen.c
 * RUN:           ./trace_gen > godot/fixtures/sorting_fixture.jsonl
 */
#include <stdio.h>
#include <string.h>
#include "../src/sorting_plc.h"

#define SCAN_MS        20u
#define N_PACKAGES     14u
#define STOP_PKG       4u
#define STOP_HOLD_MS   3000u

static const char *const COLORS[]   = { "GREEN", "BLUE", "RED", "YELLOW" };
static const char *const CLASSES[]  = { "GREEN_SMALL_LIGHT", "BLUE_MEDIUM", "RED_LARGE_HEAVY", "YELLOW_UNKNOWN_OOS" };
static const char *const STATIONS[] = { "INFEED", "IDENTIFICATION", "WEIGHING", "CLASSIFICATION", "TRANSFER", "DESTINATION", "REJECT" };
static const char *const PROCS[]    = { "NEW", "IN_PROGRESS", "COMPLETED", "FAULT" };

static void emit(const sorting_cell_t *c, uint32_t t_ms, int stop)
{
    printf("{\"t_ms\":%u,\"step\":\"%s\",\"step_ms\":%u,\"protective_stop\":%s,"
           "\"has_current\":%s,\"completed_cycles\":%u,\"fault_flags\":%u,"
           "\"cnt\":{\"A\":%u,\"B\":%u,\"C\":%u,\"manual\":%u,\"reject\":%u,\"interrupted\":%u},"
           "\"accounting_ok\":%s",
           t_ms, sorting_step_name(c->step), c->step_ms, stop ? "true" : "false",
           c->has_current ? "true" : "false", c->completed_cycles, c->fault_flags,
           c->cnt_A, c->cnt_B, c->cnt_C, c->cnt_manual, c->cnt_reject, c->cnt_interrupted,
           sorting_cell_accounting_ok(c) ? "true" : "false");
    if (c->has_current) {
        const package_t *p = &c->current;
        printf(",\"pkg\":{\"id\":%u,\"color\":\"%s\",\"w_cm\":%u,\"h_cm\":%u,\"l_cm\":%u,"
               "\"weight_g\":%u,\"meas\":\"%s\",\"class\":\"%s\",\"dest\":\"%s\","
               "\"station\":\"%s\",\"proc\":\"%s\"}",
               p->id, COLORS[p->color], p->width_cm, p->height_cm, p->length_cm,
               p->weight_g,
               p->measurement_status == MEAS_STATUS_MEASURED ? "MEASURED" : "UNKNOWN",
               CLASSES[p->classification], sorting_dest_name(p->destination),
               STATIONS[p->current_station], PROCS[p->processing_status]);
    }
    printf("}\n");
}

int main(void)
{
    sorting_cell_t c;
    sorting_cell_init(&c, 20261115u);
    uint32_t t = 0, hold = 0;
    int stop = 0, stop_done = 0;
    sorting_step_t last_step = (sorting_step_t)-1;
    int last_stop = -1;
    uint32_t last_done = 0xFFFFFFFFu;

    emit(&c, t, 0);
    while (c.pkg_id_counter < N_PACKAGES + 1u || c.has_current) {
        if (!stop_done && !stop && c.has_current && c.current.id == STOP_PKG &&
            c.step == SS_ROBOT_LIFT && c.step_ms >= 100u) {
            stop = 1; hold = 0;
        }
        sorting_cell_scan(&c, SCAN_MS, stop);
        t += SCAN_MS;
        if (stop) {
            hold += SCAN_MS;
            if (hold >= STOP_HOLD_MS) {
                stop = 0; stop_done = 1;
                sorting_cell_reset_after_resume(&c);
            }
        }
        uint32_t done = c.cnt_A + c.cnt_B + c.cnt_C + c.cnt_manual + c.cnt_reject;
        if (c.step != last_step || stop != last_stop || done != last_done) {
            emit(&c, t, stop);
            last_step = c.step; last_stop = stop; last_done = done;
        }
        if (t > 600000u) break;               /* hard safety bound */
    }
    return 0;
}

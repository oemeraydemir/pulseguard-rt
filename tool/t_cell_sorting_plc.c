/*
 * t_cell_sorting_plc.c — PulseGuard RT · adapter unit tests
 * ============================================================================
 * Tests the cell_sorting_plc.h adapter.
 */
#include <stdio.h>
#include <string.h>
#include "../src/cell_sorting_plc.h"

static int checks = 0, fails = 0;
#define CK(cond, name) do { \
    checks++; \
    if (cond) { printf("PASS  %s\n", name); } \
    else { fails++; printf("FAIL  %s\n", name); } \
} while (0)

int main(void)
{
    cell_sorting_plc_t adapter;
    cell_plc_init(&adapter, 100, 100);

    CK(cell_plc_state(&adapter) == PLC_IDLE, "initial state is IDLE");
    CK(cell_plc_completed_cycles(&adapter) == 0, "initial cycles is 0");

    /* test state mapping */
    adapter.cell.step = SS_INFEED;
    CK(cell_plc_state(&adapter) == PLC_APPROACH, "SS_INFEED -> PLC_APPROACH");

    adapter.cell.step = SS_WEIGHING;
    CK(cell_plc_state(&adapter) == PLC_GRIP, "SS_WEIGHING -> PLC_GRIP");

    adapter.cell.step = SS_ROBOT_GRIP;
    CK(cell_plc_state(&adapter) == PLC_LIFT, "SS_ROBOT_GRIP -> PLC_LIFT");

    adapter.cell.step = SS_ROBOT_TRANSFER;
    CK(cell_plc_state(&adapter) == PLC_CARRY, "SS_ROBOT_TRANSFER -> PLC_CARRY");

    adapter.cell.step = SS_ROBOT_PLACE;
    CK(cell_plc_state(&adapter) == PLC_PLACE, "SS_ROBOT_PLACE -> PLC_PLACE");

    adapter.cell.step = SS_PACKAGE_COMPLETE;
    CK(cell_plc_state(&adapter) == PLC_RELEASE, "SS_PACKAGE_COMPLETE -> PLC_RELEASE");

    adapter.cell.step = SS_SAFE_STOPPED;
    CK(cell_plc_state(&adapter) == PLC_STOPPED, "SS_SAFE_STOPPED -> PLC_STOPPED");

    /* test protective stop arbitration */
    cell_plc_scan(&adapter, 10, 1);
    CK(adapter.cell.step == SS_SAFE_STOPPED, "protective stop asserted SS_SAFE_STOPPED");

    printf("RESULT checks=%d fails=%d\n", checks, fails);
    return fails == 0 ? 0 : 1;
}

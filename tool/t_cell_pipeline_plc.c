/* Host test: cell_pipeline_plc.h keeps the cell_plc_* contract used by virtual_cell.c (HOST_TESTED). */
#include <stdio.h>
#include "../src/cell_pipeline_plc.h"
static int checks, fails;
#define CK(c, n) do { checks++; if (c) printf("PASS  %s\n", n); else { fails++; printf("FAIL  %s (line %d)\n", n, __LINE__); } } while (0)
int main(void)
{
    cell_pipeline_plc_t a; cell_plc_init(&a, 100, 100);
    CK(cell_plc_state(&a) == PLC_IDLE && cell_plc_completed_cycles(&a) == 0, "initial IDLE, 0 cycles");
    CK(!cell_plc_motion_permitted(&a, 0), "no motion permitted while empty");
    /* run until the pipeline reaches the adapter's active mapped phases */
    int seen[PLC_STOPPED + 1] = {0}; uint32_t ids_seen = 0;
    for (int i = 0; i < 6000; i++) {
        cell_plc_scan(&a, 20, 0); seen[cell_plc_state(&a)] = 1;
        const package_t *p = cellp_t_pkg(&a); if (p && p->id + 1 > ids_seen) ids_seen = p->id + 1;
    }
    CK(seen[PLC_APPROACH] && seen[PLC_GRIP] && seen[PLC_LIFT] && seen[PLC_CARRY] && seen[PLC_PLACE], "active mapped PLC phases reachable via pipeline");
    /* ALL NINE WIRE STATES must be reachable.  RELEASE and RETURN were unreachable
     * until the arm sequencer was routed through SS_PACKAGE_COMPLETE; this test
     * previously stopped at PLACE, so the gap it was meant to catch went unseen.
     * Mapping adopted (src/cell_pipeline_plc.h):
     *   SS_DESTINATION_VERIFY -> PLC_RELEASE  (hand released onto the AMR cargo)
     *   SS_PACKAGE_COMPLETE   -> PLC_RETURN   (arm returning home after the cycle)
     * Proven on the QNX target by tool/t_pipeline_release_return.c (28/28) and by
     * stop_during_every_state(RELEASE) / (RETURN) in tool/guest_run_task3_tests.sh. */
    CK(seen[PLC_RELEASE], "RELEASE reachable via pipeline (DESTINATION_VERIFY releases onto the AMR cargo)");
    CK(seen[PLC_RETURN],  "RETURN reachable via pipeline (arm returning after PACKAGE_COMPLETE)");
    {   int missing = 0;
        for (int st = PLC_IDLE; st <= PLC_STOPPED; st++) if (st != PLC_STOPPED && !seen[st]) missing++;
        CK(missing == 0, "every non-STOPPED wire state reachable (nine-state coverage)");
    }
    CK(cell_plc_completed_cycles(&a) >= 3 && ids_seen >= 3, "several packages completed and observed");
    CK(cell_plc_motion_permitted(&a, 0) && !cell_plc_motion_permitted(&a, 1), "motion permitted only without stop");
    /* stop arbitration (same checks virtual_cell.c performs) */
    cell_plc_scan(&a, 0, 1);
    CK(cell_plc_state(&a) == PLC_STOPPED && !cell_plc_motion_permitted(&a, 1) && cellp_t_step(&a) == SS_SAFE_STOPPED, "stop -> PLC_STOPPED, no motion, step SAFE_STOPPED");
    uint32_t cyc = cell_plc_completed_cycles(&a);
    for (int i = 0; i < 1000; i++) cell_plc_scan(&a, 20, 1);
    CK(cell_plc_completed_cycles(&a) == cyc && cell_plc_fault_mask(&a) == 1u, "frozen, fault mask reflects stop");
    for (int i = 0; i < 1000; i++) cell_plc_scan(&a, 20, 0);
    CK(cell_plc_state(&a) == PLC_STOPPED, "no self-resume when stop input drops");
    CK(cell_plc_accept_resume(&a) == 1 && cell_plc_state(&a) != PLC_STOPPED, "accept_resume restarts production");
    CK(cell_plc_accept_resume(&a) == 0, "accept_resume when not stopped is rejected");
    for (int i = 0; i < 3000; i++) cell_plc_scan(&a, 20, 0);
    CK(sorting_pipeline_check(&a.pipe) == 0 && cell_plc_completed_cycles(&a) > cyc, "consistent and producing after resume");
    printf("RESULT checks=%d fails=%d\n", checks, fails); return fails ? 1 : 0;
}

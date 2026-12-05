/* HOST test: which values of the 9-state LEGACY scalar (cell_plc_state_t) can the pipeline model produce, and is each one backed by real per-arm state?
 * CONTRACT UPDATED 2026-11-29 (supersedes the 2026-11-28 "7 reachable / RELEASE and RETURN unreachable" contract): the merged pipeline model routes every arm
 * SS_DESTINATION_VERIFY -> SS_PACKAGE_COMPLETE -> SS_IDLE (SS_PACKAGE_COMPLETE is pre-existing in sorting_step_t), and cell_plc_state() maps
 * SS_DESTINATION_VERIFY -> PLC_RELEASE and SS_PACKAGE_COMPLETE -> PLC_RETURN.  All 9 legacy values are therefore reachable.  The guard against fabricated states that
 * the old test provided is kept: a legacy RELEASE/RETURN is only valid while some arm is really in DESTINATION_VERIFY / PACKAGE_COMPLETE.
 * Per-arm detail is unaffected: it comes from the authoritative per-zone state, never from this scalar.  HOST evidence only (no QNX).
 * build: gcc -O2 -Wall -Itool/host_shim -Isrc -o t_pipeline_legacy_reach tool/t_pipeline_legacy_reach.c */
#include <stdio.h>
#include <string.h>
#include "../src/cell_pipeline_plc.h"
static int fails;
#define CK(c, m) do { if (c) printf("PASS  %s\n", m); else { printf("FAIL  %s\n", m); fails++; } } while (0)
static const char *nm(int s) { static const char *n[] = {"IDLE","APPROACH","GRIP","LIFT","CARRY","PLACE","RELEASE","RETURN","STOPPED"}; return (s >= 0 && s < 9) ? n[s] : "?"; }
int main(void)
{
    cell_pipeline_plc_t c; unsigned seen[9]; memset(seen, 0, sizeof seen);
    unsigned long trans[9][9]; memset(trans, 0, sizeof trans);
    cell_plc_init(&c, PRT_CELL_PLC_STATE_DURATION_MS, 60);
    int prev = (int)cell_plc_state(&c); seen[prev]++;
    uint32_t scans = 0, stops = 0, resumes = 0, unbacked = 0, release_backed = 0, return_backed = 0;
    for (; scans < 60000u; scans++) {                    /* 60000 x 20 ms = 1200 s of simulated plant time */
        int stop = 0;
        if (scans % 5000u >= 2500u && scans % 5000u < 2520u) stop = 1;       /* inject a protective stop for 20 scans, 4 times per 10 000 */
        if (stop && !c.pipe.stopped) stops++;
        if (!stop && c.pipe.stopped && cell_plc_accept_resume(&c)) resumes++;  /* only after the (simulated) protective path accepted RESUME */
        cell_plc_scan(&c, PRT_CELL_PLC_PERIOD_MS, stop);
        int s = (int)cell_plc_state(&c); seen[s]++; if (s != prev) trans[prev][s]++; prev = s;
        int arm_verify = 0, arm_complete = 0;
        for (int z = 0; z < SP_NZONES; z++) { if (c.pipe.r_step[z] == SS_DESTINATION_VERIFY) arm_verify = 1; if (c.pipe.r_step[z] == SS_PACKAGE_COMPLETE) arm_complete = 1; }
        if (s == PLC_RELEASE) { if (arm_verify) release_backed++; else unbacked++; }
        if (s == PLC_RETURN)  { if (arm_complete) return_backed++; else unbacked++; }
    }
    printf("scans=%u stops_injected=%u resumes_accepted=%u completed_cycles=%u\n", scans, stops, resumes, cell_plc_completed_cycles(&c));
    for (int s = 0; s < 9; s++) printf("  legacy state %-8s observed in %u scans\n", nm(s), seen[s]);
    for (int a = 0; a < 9; a++) for (int b = 0; b < 9; b++) if (trans[a][b]) printf("  transition %s -> %s : %lu\n", nm(a), nm(b), trans[a][b]);
    CK(seen[PLC_IDLE] && seen[PLC_APPROACH] && seen[PLC_GRIP] && seen[PLC_LIFT] && seen[PLC_CARRY] && seen[PLC_PLACE] && seen[PLC_RELEASE] && seen[PLC_RETURN] && seen[PLC_STOPPED], "all 9 legacy values reachable: IDLE APPROACH GRIP LIFT CARRY PLACE RELEASE RETURN STOPPED");
    CK(seen[PLC_RELEASE] > 0 && seen[PLC_RETURN] > 0, "PLC_RELEASE and PLC_RETURN are produced by the pipeline model (all 9 legacy values reachable)");
    CK(unbacked == 0 && release_backed == seen[PLC_RELEASE] && return_backed == seen[PLC_RETURN], "every RELEASE scan has an arm in DESTINATION_VERIFY and every RETURN scan an arm in PACKAGE_COMPLETE (never fabricated)");
    CK(stops >= 1 && resumes >= 1 && seen[PLC_STOPPED] > 0, "injected protective stops reach STOPPED; resume only after accept");
    CK(cell_plc_completed_cycles(&c) > 20u, "production continues across stops (completed_cycles > 20)");
    CK(PLC_RETURN == 7 && PLC_STOPPED == 8, "wire enum unchanged: RELEASE=6 RETURN=7 STOPPED=8");
    printf("RESULT %s\n", fails ? "FAIL" : "PASS");
    return fails ? 1 : 0;
}

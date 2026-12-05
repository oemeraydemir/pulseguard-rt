/* Host test: the four-arm pipeline model really emits PLC_RELEASE / PLC_RETURN (and SS_PACKAGE_COMPLETE per arm).
 * Observes the ACTUAL model (sorting_pipeline_t via cell_pipeline_plc.h); nothing here prints expected values instead of observing them.
 * Build: gcc -std=gnu11 -O2 -Wall -Wextra -Itool/host_shim -Isrc -o t_pipeline_release_return tool/t_pipeline_release_return.c */
#include <stdio.h>
#include <string.h>
#include "../src/cell_pipeline_plc.h"
static int checks, fails;
#define CK(c, n) do { checks++; if (c) printf("PASS  %s\n", n); else { fails++; printf("FAIL  %s (line %d)\n", n, __LINE__); } } while (0)

static int any_zone_step(const cell_pipeline_plc_t *a, sorting_step_t s) { for (int z = 0; z < SP_NZONES; z++) if (a->pipe.r_step[z] == s) return z; return -1; }

int main(void)
{
    /* ---- normal completion: per-arm step order, wire mapping, invariants on every scan ---- */
    cell_pipeline_plc_t a; cell_plc_init(&a, 100, 100);
    sorting_step_t prev[SP_NZONES]; for (int z = 0; z < SP_NZONES; z++) prev[z] = SS_IDLE;
    int order_ok = 1, verify_n = 0, complete_n = 0, inv_bad = 0, map_ok = 1, rel_seen = 0, ret_seen = 0, rel_to_ret = 0;
    cell_plc_state_t ps = PLC_IDLE;
    for (int i = 0; i < 20000; i++) {
        cell_plc_scan(&a, 20, 0);
        if (sorting_pipeline_check(&a.pipe) != 0) inv_bad++;
        for (int z = 0; z < SP_NZONES; z++) {
            sorting_step_t s = a.pipe.r_step[z];
            if (s != prev[z]) {
                if (s == SS_DESTINATION_VERIFY) { verify_n++; if (prev[z] != SS_ROBOT_PLACE) order_ok = 0; }
                if (s == SS_PACKAGE_COMPLETE)   { complete_n++; if (prev[z] != SS_DESTINATION_VERIFY) order_ok = 0; }
                if (prev[z] == SS_PACKAGE_COMPLETE && s != SS_IDLE) order_ok = 0;
                if (prev[z] == SS_DESTINATION_VERIFY && s != SS_PACKAGE_COMPLETE) order_ok = 0;
            }
            prev[z] = s;
        }
        cell_plc_state_t st = cell_plc_state(&a);
        if (st == PLC_RELEASE) { rel_seen = 1; if (any_zone_step(&a, SS_DESTINATION_VERIFY) < 0) map_ok = 0; }
        if (st == PLC_RETURN)  { ret_seen = 1; if (any_zone_step(&a, SS_PACKAGE_COMPLETE) < 0) map_ok = 0; }
        if (ps == PLC_RELEASE && st == PLC_RETURN) rel_to_ret = 1;
        ps = st;
    }
    CK(inv_bad == 0, "sorting_pipeline_check == 0 on every one of 20000 scans");
    CK(verify_n >= 8 && complete_n >= 8, "many packages passed DESTINATION_VERIFY and PACKAGE_COMPLETE");
    CK(order_ok, "per arm: PLACE -> DESTINATION_VERIFY -> PACKAGE_COMPLETE -> IDLE, never out of order");
    CK(complete_n == verify_n || complete_n == verify_n - 1, "every verified package completes exactly once (at most one still in flight)");
    uint32_t loaded = 0; for (int z = 0; z < SP_NZONES; z++) loaded += a.pipe.amr_total_loaded[z];
    CK(loaded >= (uint32_t)complete_n && loaded <= (uint32_t)complete_n + SP_NZONES, "AMR loading count matches completed arm cycles");
    CK(rel_seen && ret_seen, "wire states PLC_RELEASE and PLC_RETURN are now produced by the model");
    CK(map_ok, "PLC_RELEASE only while an arm is in DESTINATION_VERIFY; PLC_RETURN only while an arm is in PACKAGE_COMPLETE");
    CK(rel_to_ret, "RELEASE is followed by RETURN on the legacy wire");

    /* ---- SAFE_STOP at RELEASE and at RETURN: freeze, no self-resume, accepted resume, duplicate resume rejected ---- */
    sorting_step_t targets[2] = { SS_DESTINATION_VERIFY, SS_PACKAGE_COMPLETE };
    const char *tn[2] = { "RELEASE", "RETURN" };
    for (int t = 0; t < 2; t++) {
        cell_pipeline_plc_t b; cell_plc_init(&b, 100, 100);
        int hit = 0;
        for (int i = 0; i < 20000 && !hit; i++) { cell_plc_scan(&b, 20, 0); hit = any_zone_step(&b, targets[t]) >= 0; }
        char m[96];
        snprintf(m, sizeof m, "stop test %s: state reached", tn[t]); CK(hit, m);
        int zz = any_zone_step(&b, targets[t]);
        cell_plc_scan(&b, 0, 1);
        snprintf(m, sizeof m, "stop during %s -> PLC_STOPPED", tn[t]); CK(cell_plc_state(&b) == PLC_STOPPED, m);
        uint32_t cyc = cell_plc_completed_cycles(&b), loaded0 = b.pipe.amr_total_loaded[zz < 0 ? 0 : zz];
        sorting_step_t frozen = b.pipe.r_step[zz < 0 ? 0 : zz];
        for (int i = 0; i < 500; i++) cell_plc_scan(&b, 20, 1);
        snprintf(m, sizeof m, "stop during %s: arm step and counters frozen", tn[t]);
        CK(b.pipe.r_step[zz < 0 ? 0 : zz] == frozen && cell_plc_completed_cycles(&b) == cyc && b.pipe.amr_total_loaded[zz < 0 ? 0 : zz] == loaded0, m);
        for (int i = 0; i < 500; i++) cell_plc_scan(&b, 20, 0);
        snprintf(m, sizeof m, "stop during %s: no self-resume when the stop input drops", tn[t]); CK(cell_plc_state(&b) == PLC_STOPPED, m);
        snprintf(m, sizeof m, "stop during %s: accepted resume succeeds once", tn[t]); CK(cell_plc_accept_resume(&b) == 1, m);
        snprintf(m, sizeof m, "stop during %s: duplicate resume is rejected (no-op)", tn[t]); CK(cell_plc_accept_resume(&b) == 0, m);
        int inv = 0; for (int i = 0; i < 4000; i++) { cell_plc_scan(&b, 20, 0); if (sorting_pipeline_check(&b.pipe) != 0) inv++; }
        snprintf(m, sizeof m, "stop during %s: production recovers, invariants hold", tn[t]);
        CK(inv == 0 && cell_plc_completed_cycles(&b) > cyc, m);
    }

    /* ---- stop while the gripper still holds a package (LIFT): resume routes it to MANUAL exactly once ---- */
    { cell_pipeline_plc_t c; cell_plc_init(&c, 100, 100); int z = -1;
      for (int i = 0; i < 20000 && z < 0; i++) { cell_plc_scan(&c, 20, 0); z = any_zone_step(&c, SS_ROBOT_LIFT); }
      CK(z >= 0, "manual-route test: an arm holds a package in LIFT");
      uint32_t held = c.pipe.r_hand[z < 0 ? 0 : z], man0 = c.pipe.cnt_manual;
      cell_plc_scan(&c, 0, 1);
      CK(cell_plc_accept_resume(&c) == 1 && c.pipe.cnt_manual == man0 + 1 && c.pipe.r_hand[z] == SP_HAND_NONE && held != SP_HAND_NONE, "held package -> MANUAL_INSPECTION route, counted once, hand cleared");
      CK(sorting_pipeline_check(&c.pipe) == 0, "accounting consistent after the manual route"); }

    /* ---- invariant is still enforced (negative tests on a corrupted copy) ---- */
    { cell_pipeline_plc_t d; cell_plc_init(&d, 100, 100);
      d.pipe.r_hand[0] = SP_HAND_NONE; d.pipe.r_step[0] = SS_ROBOT_GRIP;
      CK(sorting_pipeline_check(&d.pipe) == 13, "empty hand in a motion step is still rejected (code 13)");
      cell_plc_init(&d, 100, 100); d.pipe.r_hand[0] = 7; d.pipe.r_step[0] = SS_IDLE;
      CK(sorting_pipeline_check(&d.pipe) == 3, "held package with an idle arm is still rejected (code 3)");
      cell_plc_init(&d, 100, 100); d.pipe.r_hand[0] = SP_HAND_NONE; d.pipe.r_step[0] = SS_PACKAGE_COMPLETE;
      CK(sorting_pipeline_check(&d.pipe) != 13, "PACKAGE_COMPLETE with an empty hand is the one allowed exception"); }

    printf("RESULT checks=%d fails=%d\n", checks, fails);
    return fails ? 1 : 0;
}

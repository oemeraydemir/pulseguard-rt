/* t_lane_diag.c — diagnose WHY the per-zone lane never shows non-empty.
 * Model-only probe (no IPC, no live plant claim). Prints the internal counters
 * that distinguish "lane is used but emptied inside one scan" from
 * "lane is never used at all". */
#include <stdio.h>
#include "../src/sorting_pipeline.h"

int main(void)
{
    sorting_pipeline_t p;
    sorting_pipeline_init(&p, 4242u);
    /* 60000 scans * 20 ms = 1200 s */
    int maxlane[SP_NZONES] = {0};
    long push_est = 0;
    for (long i = 0; i < 60000; i++) {
        sorting_pipeline_scan(&p, 20, 0);
        for (int z = 0; z < SP_NZONES; z++) if (p.lane_len[z] > maxlane[z]) maxlane[z] = p.lane_len[z];
    }
    printf("== after 1200s simulated ==\n");
    printf("pkg_id_counter   = %u\n", p.pkg_id_counter);
    printf("completed_cycles = %u\n", p.completed_cycles);
    printf("cnt_manual       = %u\n", p.cnt_manual);
    printf("cnt_reject       = %u\n", (unsigned)p.rej_len);
    printf("infeed_blocked   = %u\n", p.infeed_blocked);
    printf("stopped          = %d\n", p.stopped);
    printf("spawn_interval   = %u ms\n", p.spawn_interval_ms);
    printf("recipe dwell     = %u ms settle=%u ms\n", p.recipe.step_dwell_ms, p.recipe.weight_settle_ms);
    for (int z = 0; z < SP_NZONES; z++) {
        printf("Z%d zone=%u lane_now=%d lane_max=%d amr_state=%u cargo=%d total_loaded=%u docks=%u cnt_zone=%u\n",
               z, (unsigned)p.cnt_zone[z], p.lane_len[z], maxlane[z],
               (unsigned)p.amr_state[z], p.amr_cargo_len[z],
               p.amr_total_loaded[z], p.amr_docks[z], (unsigned)p.cnt_zone[z]);
    }
    (void)push_est;
    /* AMR state occupancy over the whole run */
    return 0;
}

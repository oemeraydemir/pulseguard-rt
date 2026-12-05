/* Debug: throughput + inflight breakdown + AMR state distributions */
#include <stdio.h>
#include "../src/sorting_pipeline.h"

static void dump(const char *tag, const sorting_pipeline_t *p)
{
    int slots = 0, belt = 0, dws = 0, lane = 0, hand = 0, cargo = 0;
    for (int i = 0; i < SP_MAX; i++) { if (p->slot[i].stage == SPS_BELT) belt++; else if (p->slot[i].stage == SPS_DWS) dws++; }
    for (int z = 0; z < SP_NZONES; z++) {
        lane += p->lane_len[z];
        if (p->r_hand[z] != SP_HAND_NONE) hand++;
        cargo += p->amr_cargo_len[z];
    }
    printf("%s: id=%u infl=%u slots=%d(belt=%d dws=%d) lane=%d hand=%d cargo=%d man=%d rej=%d done=%u infblocked=%u\n",
           tag, p->pkg_id_counter, sorting_pipeline_inflight(p), belt+dws, belt, dws, lane, hand, cargo,
           p->man_len, p->rej_len,
           p->cnt_zone[0]+p->cnt_zone[1]+p->cnt_zone[2]+p->cnt_zone[3]+p->cnt_manual+p->cnt_reject,
           p->infeed_blocked);
}

int main(void)
{
    {
        sorting_pipeline_t p; sorting_pipeline_init(&p, 606); p.spawn_interval_ms = 350;
        long st[SP_NZONES][8] = {{0}};
        for (int i = 0; i < 160000; i++) {
            sorting_pipeline_scan(&p, 20, 0);
            for (int z = 0; z < SP_NZONES; z++) st[z][p.amr_state[z]]++;
            if (sorting_pipeline_check(&p)) { printf("check fail %d step %d\n", sorting_pipeline_check(&p), i); break; }
        }
        dump("SEED606 end", &p);
        for (int z = 0; z < SP_NZONES; z++)
            printf("  Z%d states NP=%ld DOCKING=%ld DOCKED=%ld LOADING=%ld READY=%ld DELIVER=%ld RETURN=%ld | cntzone=%u loaded=%u docks=%u\n",
                   z, st[z][0], st[z][1], st[z][2], st[z][3], st[z][4], st[z][5], st[z][6],
                   p.cnt_zone[z], p.amr_total_loaded[z], p.amr_docks[z]);
    }
    {
        sorting_pipeline_t p; sorting_pipeline_init(&p, 707); p.spawn_interval_ms = 400;
        long st[SP_NZONES][8] = {{0}}; long blocked_total = 0; long wait_ev = 0;
        for (int i = 0; i < 80000; i++) {
            sorting_pipeline_scan(&p, 20, 0);
            for (int z = 0; z < SP_NZONES; z++) {
                st[z][p.amr_state[z]]++;
                if (p.amr_state[z] != AMR_DOCKED && p.amr_state[z] != AMR_LOADING) blocked_total++;
                if (p.lane_len[z] > 0 && p.r_hand[z] == SP_HAND_NONE &&
                    p.amr_state[z] != AMR_DOCKED && p.amr_state[z] != AMR_LOADING) wait_ev++;
            }
            if (sorting_pipeline_check(&p)) { printf("check fail %d step %d\n", sorting_pipeline_check(&p), i); break; }
        }
        dump("SEED707 end", &p);
        for (int z = 0; z < SP_NZONES; z++)
            printf("  Z%d states NP=%ld DOCKING=%ld DOCKED=%ld LOADING=%ld READY=%ld DELIVER=%ld RETURN=%ld | cntzone=%u\n",
                   z, st[z][0], st[z][1], st[z][2], st[z][3], st[z][4], st[z][5], st[z][6],
                   p.cnt_zone[z]);
        printf("  blocked_total=%ld wait_events=%ld\n", blocked_total, wait_ev);
    }
    return 0;
}

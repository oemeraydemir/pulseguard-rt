/* t_lane_backlog.c — can the per-zone LANE ever show depth>0 AT THE SCAN
 * BOUNDARY?  Model-only probe (no IPC, no live-plant claim).
 *
 * Context: with the default recipe the lane is deposited and picked inside the
 * SAME 20 ms scan (t_lane_subsample measured 48 deposits / 48 picks per 1200 s,
 * lane depth always 0 at the scan boundary).  A lane is a BUFFER: its depth only
 * grows when arrival rate > drain rate.  This probe therefore drives the drain
 * rate down (robot/AMR dwell) and reports the scan-boundary depth.
 *
 * If depth>0 appears at the boundary for a slower drain, then "lane non-empty
 * observable at PLC scan level" is a SATISFIABLE criterion under a defined load
 * regime — and the default recipe simply never enters that regime.  If depth
 * stays 0 even for a very slow drain, the lane is structurally a hand-off
 * register and the criterion itself has to change.
 *
 * Every row is the scan-boundary value (exactly what a 20 ms observer sees).
 */
#include <stdio.h>
#include "../src/sorting_pipeline.h"

#define SCAN_MS 20
#define SCANS   30000L   /* 600 s of model time per case */

typedef struct {
    int  max_lane;
    long nz;             /* (scan,zone) samples with lane>0 */
    long runs;           /* distinct 0 -> >0 intervals      */
    long maxrun_scans;   /* longest contiguous lane>0       */
    int  max_cargo;
    long delivered;
    long blocked;
} res_t;

static void run_case(uint16_t dwell_ms, uint16_t settle_ms, uint32_t spawn_ms,
                     uint32_t seed, res_t *r)
{
    sorting_pipeline_t p;
    sorting_pipeline_init(&p, seed);
    p.recipe.step_dwell_ms  = dwell_ms;
    p.recipe.weight_settle_ms = settle_ms;
    p.spawn_interval_ms = spawn_ms;

    int  prev[SP_NZONES] = {0};
    long run[SP_NZONES]  = {0};
    r->max_lane = 0; r->nz = 0; r->runs = 0; r->maxrun_scans = 0;
    r->max_cargo = 0; r->delivered = 0; r->blocked = 0;

    for (long i = 0; i < SCANS; i++) {
        sorting_pipeline_scan(&p, SCAN_MS, 0);      /* boundary sample, as before */
        for (int z = 0; z < SP_NZONES; z++) {
            const int l = p.lane_len[z];
            if (l > r->max_lane) r->max_lane = l;
            if (l > 0) {
                r->nz++;
                run[z]++;
                if (prev[z] == 0) r->runs++;
                if (run[z] > r->maxrun_scans) r->maxrun_scans = run[z];
            } else {
                run[z] = 0;
            }
            prev[z] = l;
            if (p.amr_cargo_len[z] > r->max_cargo) r->max_cargo = p.amr_cargo_len[z];
        }
    }
    for (int z = 0; z < SP_NZONES; z++) r->delivered += (long)p.cnt_zone[z];
    r->blocked = (long)p.infeed_blocked;
}

int main(void)
{
    printf("lane backlog probe — SCAN-BOUNDARY depth (model only, %ld scans x %d ms = %ld s/case)\n\n",
           SCANS, SCAN_MS, (SCANS * SCAN_MS) / 1000);
    printf("%-9s %-9s %-8s %-9s %-8s %-8s %-12s %-9s %-9s\n",
           "dwell_ms", "settle_ms", "spawn_ms", "max_lane", "lane>0", "runs",
           "max_run(ms)", "max_cargo", "delivered");

    /* default recipe first (reference), then progressively slower drains */
    const uint16_t dwells[] = { 350, 700, 1400, 2800, 5600 };
    for (unsigned i = 0; i < sizeof dwells / sizeof dwells[0]; i++) {
        res_t r;
        run_case(dwells[i], 400, 2500u, 4242u, &r);
        printf("%-9u %-9u %-8u %-9d %-8ld %-8ld %-12ld %-9d %-9ld\n",
               dwells[i], 400u, 2500u, r.max_lane, r.nz, r.runs,
               r.maxrun_scans * SCAN_MS, r.max_cargo, r.delivered);
    }

    printf("\n--- same, but with a fast infeed (spawn 300 ms) and slow drain ---\n");
    printf("%-9s %-9s %-8s %-9s %-8s %-8s %-12s %-9s %-9s\n",
           "dwell_ms", "settle_ms", "spawn_ms", "max_lane", "lane>0", "runs",
           "max_run(ms)", "max_cargo", "delivered");
    for (unsigned i = 0; i < sizeof dwells / sizeof dwells[0]; i++) {
        res_t r;
        run_case(dwells[i], 400, 300u, 4242u, &r);
        printf("%-9u %-9u %-8u %-9d %-8ld %-8ld %-12ld %-9d %-9ld\n",
               dwells[i], 400u, 300u, r.max_lane, r.nz, r.runs,
               r.maxrun_scans * SCAN_MS, r.max_cargo, r.delivered);
    }
    printf("\nLane depth at the boundary > 0 in any row => the lane buffers and the\n");
    printf("criterion is satisfiable under that load regime.  All zeros => the lane is\n");
    printf("structurally a hand-off register for this model.\n");
    return 0;
}

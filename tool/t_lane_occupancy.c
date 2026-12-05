/* t_lane_occupancy.c — HOST/TARGET probe (pure model, no IPC).
 *
 * Question it answers: under the recipe actually used in the live plant, is the
 * per-zone buffer LANE ever non-empty, and if so for how long (in PLC scans)?
 *
 * This is a MODEL measurement of sorting_pipeline.h.  It is NOT live plant
 * evidence and is never used to claim a live lane observation.  It exists so the
 * lane-acceptance criterion can be discussed against measured dynamics instead
 * of a guess about sampling cadence.
 *
 * Output per spawn_interval: max lane occupancy, number of scans with lane>0,
 * longest contiguous run of lane>0 (in scans and ms at a 20 ms scan), and the
 * same for AMR cargo.
 */
#include <stdio.h>
#include <string.h>
#include "../src/sorting_pipeline.h"

#define SCAN_MS 20

typedef struct {
    int max_lane;
    long lane_nonzero_scans;
    long lane_max_run;
    long lane_runs;         /* number of distinct intervals where lane>0 */
    int max_cargo;
    long cargo_nonzero_scans;
    long cargo_max_run;
    long delivered;
} stat_t;

static void run_case(uint32_t spawn_ms, long scans, stat_t *out)
{
    sorting_pipeline_t p;
    sorting_pipeline_init(&p, 4242u);
    p.spawn_interval_ms = spawn_ms;

    memset(out, 0, sizeof *out);
    int prev[SP_NZONES];
    long cur_run[SP_NZONES];
    long ccur_run[SP_NZONES];
    int cprev[SP_NZONES];
    for (int z = 0; z < SP_NZONES; z++) { prev[z] = 0; cur_run[z] = 0; cprev[z] = 0; ccur_run[z] = 0; }

    for (long i = 0; i < scans; i++) {
        sorting_pipeline_scan(&p, SCAN_MS, 0);

        for (int z = 0; z < SP_NZONES; z++) {
            const int ll = p.lane_len[z];
            if (ll > out->max_lane) out->max_lane = ll;
            if (ll > 0) {
                out->lane_nonzero_scans++;
                cur_run[z]++;
                if (prev[z] == 0) out->lane_runs++;
                if (cur_run[z] > out->lane_max_run) out->lane_max_run = cur_run[z];
            } else {
                cur_run[z] = 0;
            }
            prev[z] = ll;

            const int cl = p.amr_cargo_len[z];
            if (cl > out->max_cargo) out->max_cargo = cl;
            if (cl > 0) {
                out->cargo_nonzero_scans++;
                ccur_run[z]++;
                if (ccur_run[z] > out->cargo_max_run) out->cargo_max_run = ccur_run[z];
            } else {
                ccur_run[z] = 0;
            }
            cprev[z] = cl;
            (void)cprev;
        }
    }
    long d = 0;
    for (int z = 0; z < SP_NZONES; z++) d += (long)p.cnt_zone[z];
    out->delivered = d;
}

int main(void)
{
    /* Each case runs 60000 scans = 1200 s of simulated plant time. */
    const long SCANS = 60000;
    const uint32_t spawns[] = { 2500u, 1500u, 1000u, 700u, 500u, 300u };

    printf("lane_occupancy_probe: model-only measurement of sorting_pipeline.h\n");
    printf("scan=%dms run=%lds per case; LANE_CAP=%d AMR_CAP=%d\n\n",
           SCAN_MS, (SCANS * SCAN_MS) / 1000, SP_LANE_CAP, SP_AMR_CAP);
    printf("%-10s %-9s %-11s %-9s %-10s %-10s %-9s %-10s %-10s\n",
           "spawn_ms", "max_lane", "lane>0_scn", "lane_runs", "max_run_ms",
           "max_cargo", "delivered", "cargo_run", "check");

    for (unsigned k = 0; k < sizeof spawns / sizeof spawns[0]; k++) {
        stat_t s;
        run_case(spawns[k], SCANS, &s);
        /* independent invariant check on the same model, same inputs */
        sorting_pipeline_t q;
        sorting_pipeline_init(&q, 4242u);
        q.spawn_interval_ms = spawns[k];
        int bad = 0;
        for (long i = 0; i < SCANS && !bad; i++) {
            sorting_pipeline_scan(&q, SCAN_MS, 0);
            if ((bad = sorting_pipeline_check(&q)) != 0) break;
        }
        printf("%-10u %-9d %-11ld %-9ld %-10ld %-10d %-9ld %-10ld %-10d\n",
               spawns[k], s.max_lane, s.lane_nonzero_scans, s.lane_runs,
               s.lane_max_run * SCAN_MS, s.max_cargo, s.delivered,
               s.cargo_max_run * SCAN_MS, bad);
    }

    printf("\nInterpretation aid: lane>0_scn counts (scan,zone) samples with a non-empty lane.\n");
    printf("lane_runs counts DISTINCT intervals (0 -> >0 -> 0), so it is the number of\n");
    printf("times a lane actually held a package.  This is model behaviour only.\n");
    return 0;
}

/* t_lane_subsample.c — decide WHERE the lane occupancy lives: inside the scan
 * (transient, between sp_dws_scan and sp_robot_scan_z) or at the scan boundary.
 *
 * This replicates the exact body of sorting_pipeline_scan() from
 * src/sorting_pipeline.h, but samples p.lane_len[] at BOTH points in the scan:
 *
 *   A) after sp_move_belt + sp_dws_scan   (DWS has just possibly deposited)
 *   B) after sp_robot_scan_z + sp_amr_scan_z for every zone (scan boundary)
 *
 * Both A and B are inside the model.  No IPC, no live-plant claim: this measures
 * sorting_pipeline.h only.  Its purpose is to establish whether a "lane non-empty
 * at PLC scan boundary" criterion is satisfiable at all for this configuration,
 * or whether the lane is structurally transient (deposited and consumed inside
 * the SAME 20 ms scan by the per-zone robot).
 */
#include <stdio.h>
#include "../src/sorting_pipeline.h"

#define SCAN_MS 20
#define SCANS   60000L   /* 1200 s of model time */

int main(void)
{
    sorting_pipeline_t p;
    sorting_pipeline_init(&p, 4242u);

    int  maxA = 0, maxB = 0;
    long nzA = 0, nzB = 0;          /* (scan,zone) samples with lane>0 */
    long runsA = 0, runsB = 0;      /* distinct 0 -> >0 intervals           */
    long runA = 0, longrunA = 0, runB = 0, longrunB = 0;
    int  prevA[SP_NZONES] = {0}, prevB[SP_NZONES] = {0};
    long zoneRunsA[SP_NZONES] = {0}, zoneRunsB[SP_NZONES] = {0};

    for (long i = 0; i < SCANS; i++) {
        p.clock_ms += SCAN_MS;

        /* ---- replicate the scan body verbatim ---- */
        if (p.spawn_limit == 0 || p.pkg_id_counter < p.spawn_limit) {
            p.spawn_ms += SCAN_MS;
            if (p.spawn_ms >= p.spawn_interval_ms) {
                if (sp_admit_fixture_package(&p)) p.spawn_ms = 0;
            }
        }
        sp_move_belt(&p, SCAN_MS);
        sp_dws_scan(&p, SCAN_MS);

        /* ---- POINT A: DWS has deposited, robot has NOT yet run ---- */
        for (int z = 0; z < SP_NZONES; z++) {
            const int l = p.lane_len[z];
            if (l > maxA) maxA = l;
            if (l > 0) {
                nzA++; runA++;
                if (prevA[z] == 0) { runsA++; zoneRunsA[z]++; }
                if (runA > longrunA) longrunA = runA;
            } else { runA = 0; }
            prevA[z] = l;
        }

        for (int z = 0; z < SP_NZONES; z++) {
            sp_robot_scan_z(&p, z, SCAN_MS);
            sp_amr_scan_z(&p, z, SCAN_MS);
        }

        /* ---- POINT B: scan boundary (what ANY scan-rate observer sees) ---- */
        for (int z = 0; z < SP_NZONES; z++) {
            const int l = p.lane_len[z];
            if (l > maxB) maxB = l;
            if (l > 0) {
                nzB++; runB++;
                if (prevB[z] == 0) { runsB++; zoneRunsB[z]++; }
                if (runB > longrunB) longrunB = runB;
            } else { runB = 0; }
            prevB[z] = l;
        }
    }

    printf("lane subsample probe  (model only, %ld scans x %d ms = %ld s)\n\n",
           SCANS, SCAN_MS, (SCANS * SCAN_MS) / 1000);
    printf("%-46s %10s %10s\n", "measure", "A:mid-scan", "B:boundary");
    printf("%-46s %10d %10d\n", "max lane_len", maxA, maxB);
    printf("%-46s %10ld %10ld\n", "(scan,zone) samples with lane>0", nzA, nzB);
    printf("%-46s %10ld %10ld\n", "distinct 0->>0 intervals (all zones)", runsA, runsB);
    printf("%-46s %10ld %10ld\n", "longest contiguous lane>0 (scans)", longrunA, longrunB);
    printf("\nper-zone distinct 0->>0 intervals:");
    for (int z = 0; z < SP_NZONES; z++)
        printf("  Z%d A=%ld B=%ld", z, zoneRunsA[z], zoneRunsB[z]);
    printf("\n\nconclusion inputs: pkgs=%u delivered=%u inflight=%u infeed_blocked=%u\n",
           p.pkg_id_counter, p.completed_cycles,
           (unsigned)sorting_pipeline_inflight(&p), p.infeed_blocked);
    return 0;
}

/* probe_fa_snapshot.c — target-side ground-truth probe for the D13 four-arm snapshot.
 * Opens the cell named channel, issues PRT_QUERY_CELL_FOUR_ARM, and prints the sorted
 * zone fields together with the validator result.  This bypasses the bridge JSON so we
 * can see exactly what the producer (virtual_cell) puts on the wire. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <sys/neutrino.h>
#include <sys/syspage.h>
#include "prt_proto.h"
#include "prt_proto_abi_check.h"

int main(int argc, char **argv)
{
    const char *cell = (argc > 1) ? argv[1] : "prt_cell";
    int coid = name_open(cell, 0);
    if (coid == -1) { fprintf(stderr, "name_open(%s) failed errno=%d\n", cell, errno); return 2; }

    prt_state_query_t q; memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC; q.request_id = 0xFA5E; q.query_type = PRT_QUERY_CELL_FOUR_ARM;

    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t to_ns = 500ull * 1000000ull;
    if (TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY, &ublk, &to_ns, NULL) == -1) {
        fprintf(stderr, "TimerTimeout failed\n"); return 3; }

    prt_four_arm_snapshot_t r; memset(&r, 0, sizeof r);
    int rc = MsgSend(coid, &q, sizeof q, &r, sizeof r);
    printf("MsgSend rc=%d errno=%d\n", rc, errno);
    if (rc != EOK) { name_close(coid); return 4; }

    int e = prt_four_arm_validate(&r, q.request_id);
    printf("validate rc=%d (%s)\n", e, prt_four_arm_err_name(e));
    printf("magic=%08x version=%u struct_size=%u n_zones=%u provenance=%u clock=%u flags=%02x\n",
           r.magic, r.version, r.struct_size, r.n_zones, r.provenance, r.clock_id, r.flags);
    printf("cell_session=%u snapshot_rev=%u observed_ms=%llu plant_clock_ms=%llu\n",
           r.cell_session, r.snapshot_rev, (unsigned long long)r.observed_ms,
           (unsigned long long)r.plant_clock_ms);
    for (int i = 0; i < (int)PRT_FA_NZONES; i++) {
        const prt_four_arm_zone_t *z = &r.zone[i];
        printf("z[%d] validity=%u lane_len=%u amr_cargo_len=%u id_lane[0]=%u id_lane[1]=%u id_cargo[0]=%u\n",
               i, z->validity, z->lane_len, z->amr_cargo_len,
               z->lane_id[0], z->lane_id[1], z->cargo_id[0]);
    }
    name_close(coid);
    return 0;
}

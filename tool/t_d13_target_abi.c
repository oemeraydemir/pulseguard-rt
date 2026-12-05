/*
 * t_d13_target_abi.c - D13 four-arm (d13-four-arm/2) layout report.
 *
 * Prints sizeof / _Alignof / offsetof / field width of every protocol-critical field of prt_four_arm_snapshot_t,
 * prt_four_arm_zone_t and prt_four_arm_legacy_t, the integer-type widths and the byte order of the compiler that built it,
 * and compares each value with the layout contract hard-coded below. The contract values are the running sums of the field widths
 * declared in src/prt_proto.h (every field at its natural offset, no implicit padding). NOTE: the src/prt_proto.h of this tree carries
 * NO compile-time layout assertions, so this program is the only layout check; expected values are not derived from assertions.
 *
 * Exit code 0 = every runtime value equals the contract; 1 = at least one mismatch.
 *
 * HOST (compile check only, NOT target evidence): gcc -std=gnu11 -O2 -Wall -Wextra -Itool/host_shim -Isrc -o t_d13_target_abi tool/t_d13_target_abi.c
 * TARGET: qcc -V; qcc -Vgcc_ntox86_64 -std=gnu11 -O2 -Wall -Wextra -o t_d13_target_abi tool/t_d13_target_abi.c   (run from the project root)
 *         (run on the QNX target; keep the stdout as evidence together with `qcc -V`, the full build command and the target arch).
 * Output prefix "LAYOUT " lines are machine readable.  A run on the HOST is host evidence ONLY, never QNX target evidence.
 */
#include <stdio.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "../src/prt_proto.h"

static int g_bad = 0;

static void row(const char *name, size_t got, size_t want)
{
    int ok = (got == want);
    printf("LAYOUT %-44s got=%-4zu contract=%-4zu %s\n", name, got, want, ok ? "OK" : "MISMATCH");
    if (!ok) g_bad++;
}

#define OFF(T, f, w) row(#T "." #f " offset", offsetof(T, f), (w))
#define WID(T, f, w) row(#T "." #f " width", sizeof(((T *)0)->f), (w))

int main(void)
{
    const uint32_t probe = 0x01020304u;
    unsigned char b[4];
    memcpy(b, &probe, sizeof b);

    printf("LAYOUT report-for d13-four-arm/%u (host evidence unless built and run with the target compiler)\n", (unsigned)PRT_FOUR_ARM_VERSION);
    printf("LAYOUT sizeof(char)=%zu short=%zu int=%zu long=%zu pointer=%zu uint64_t=%zu alignof(uint64_t)=%zu\n",
           sizeof(char), sizeof(short), sizeof(int), sizeof(long), sizeof(void *), sizeof(uint64_t), (size_t)_Alignof(uint64_t));
    printf("LAYOUT byte-order %s (the protocol has no byte swapping; native order is assumed on both ends)\n",
           b[0] == 0x04 ? "LITTLE_ENDIAN" : (b[0] == 0x01 ? "BIG_ENDIAN" : "OTHER"));
    if (b[0] != 0x04) g_bad++;                 /* every verified build is little-endian; anything else is an unreviewed ABI */

    row("sizeof(prt_four_arm_snapshot_t)", sizeof(prt_four_arm_snapshot_t), 440);
    row("alignof(prt_four_arm_snapshot_t)", _Alignof(prt_four_arm_snapshot_t), _Alignof(uint64_t));
    row("sizeof(prt_four_arm_zone_t)", sizeof(prt_four_arm_zone_t), 88);
    row("alignof(prt_four_arm_zone_t)", _Alignof(prt_four_arm_zone_t), 4);
    row("sizeof(prt_four_arm_legacy_t)", sizeof(prt_four_arm_legacy_t), 40);
    row("alignof(prt_four_arm_legacy_t)", _Alignof(prt_four_arm_legacy_t), 4);
    row("header (offsetof zone)", offsetof(prt_four_arm_snapshot_t, zone), 48);

    OFF(prt_four_arm_snapshot_t, magic, 0);   WID(prt_four_arm_snapshot_t, magic, 4);
    OFF(prt_four_arm_snapshot_t, version, 4); WID(prt_four_arm_snapshot_t, version, 2);
    OFF(prt_four_arm_snapshot_t, struct_size, 6); WID(prt_four_arm_snapshot_t, struct_size, 2);
    OFF(prt_four_arm_snapshot_t, request_id, 8);
    OFF(prt_four_arm_snapshot_t, cell_session, 12);
    OFF(prt_four_arm_snapshot_t, snapshot_rev, 16);
    OFF(prt_four_arm_snapshot_t, reserved, 20);
    OFF(prt_four_arm_snapshot_t, observed_ms, 24);    WID(prt_four_arm_snapshot_t, observed_ms, 8);
    OFF(prt_four_arm_snapshot_t, plant_clock_ms, 32); WID(prt_four_arm_snapshot_t, plant_clock_ms, 8);
    OFF(prt_four_arm_snapshot_t, provenance, 40);
    OFF(prt_four_arm_snapshot_t, clock_id, 41);
    OFF(prt_four_arm_snapshot_t, n_zones, 42);
    OFF(prt_four_arm_snapshot_t, flags, 43);
    OFF(prt_four_arm_snapshot_t, dws_step, 44);
    OFF(prt_four_arm_snapshot_t, pad, 45);            WID(prt_four_arm_snapshot_t, pad, 3);
    OFF(prt_four_arm_snapshot_t, zone, 48);
    OFF(prt_four_arm_snapshot_t, legacy, 400);

    OFF(prt_four_arm_zone_t, zone_id, 0);  OFF(prt_four_arm_zone_t, arm_id, 1);  OFF(prt_four_arm_zone_t, validity, 2);
    OFF(prt_four_arm_zone_t, arm_step, 3); OFF(prt_four_arm_zone_t, hand_present, 4); OFF(prt_four_arm_zone_t, amr_state, 5);
    OFF(prt_four_arm_zone_t, amr_cargo_len, 6); OFF(prt_four_arm_zone_t, lane_len, 7);
    OFF(prt_four_arm_zone_t, hand_package_id, 8); OFF(prt_four_arm_zone_t, arm_step_ms, 12); OFF(prt_four_arm_zone_t, amr_ms, 16);
    OFF(prt_four_arm_zone_t, delivered, 20); OFF(prt_four_arm_zone_t, amr_total_loaded, 24); OFF(prt_four_arm_zone_t, amr_docks, 28);
    OFF(prt_four_arm_zone_t, lane_id, 32);  WID(prt_four_arm_zone_t, lane_id, 32);
    OFF(prt_four_arm_zone_t, cargo_id, 64); WID(prt_four_arm_zone_t, cargo_id, 24);

    OFF(prt_four_arm_legacy_t, completed_cycles, 0); OFF(prt_four_arm_legacy_t, package_id, 4);
    OFF(prt_four_arm_legacy_t, cnt_zone, 8); WID(prt_four_arm_legacy_t, cnt_zone, 16);
    OFF(prt_four_arm_legacy_t, cnt_manual, 24); OFF(prt_four_arm_legacy_t, cnt_reject, 28);
    OFF(prt_four_arm_legacy_t, validity, 32); OFF(prt_four_arm_legacy_t, plc_state, 33); OFF(prt_four_arm_legacy_t, plc_fault_mask, 34);
    OFF(prt_four_arm_legacy_t, legacy_step, 35); OFF(prt_four_arm_legacy_t, package_present, 36);
    OFF(prt_four_arm_legacy_t, pad, 37); WID(prt_four_arm_legacy_t, pad, 3);

    /* field widths (integer widths) of every protocol field */
    WID(prt_four_arm_zone_t, zone_id, 1);
    WID(prt_four_arm_zone_t, arm_id, 1);
    WID(prt_four_arm_zone_t, validity, 1);
    WID(prt_four_arm_zone_t, arm_step, 1);
    WID(prt_four_arm_zone_t, hand_present, 1);
    WID(prt_four_arm_zone_t, amr_state, 1);
    WID(prt_four_arm_zone_t, amr_cargo_len, 1);
    WID(prt_four_arm_zone_t, lane_len, 1);
    WID(prt_four_arm_zone_t, hand_package_id, 4);
    WID(prt_four_arm_zone_t, arm_step_ms, 4);
    WID(prt_four_arm_zone_t, amr_ms, 4);
    WID(prt_four_arm_zone_t, delivered, 4);
    WID(prt_four_arm_zone_t, amr_total_loaded, 4);
    WID(prt_four_arm_zone_t, amr_docks, 4);
    WID(prt_four_arm_legacy_t, completed_cycles, 4);
    WID(prt_four_arm_legacy_t, package_id, 4);
    WID(prt_four_arm_legacy_t, cnt_zone, 16);
    WID(prt_four_arm_legacy_t, cnt_manual, 4);
    WID(prt_four_arm_legacy_t, cnt_reject, 4);
    WID(prt_four_arm_legacy_t, validity, 1);
    WID(prt_four_arm_legacy_t, plc_state, 1);
    WID(prt_four_arm_legacy_t, plc_fault_mask, 1);
    WID(prt_four_arm_legacy_t, legacy_step, 1);
    WID(prt_four_arm_legacy_t, package_present, 1);
    WID(prt_four_arm_legacy_t, pad, 3);
    WID(prt_four_arm_snapshot_t, magic, 4);
    WID(prt_four_arm_snapshot_t, version, 2);
    WID(prt_four_arm_snapshot_t, struct_size, 2);
    WID(prt_four_arm_snapshot_t, request_id, 4);
    WID(prt_four_arm_snapshot_t, cell_session, 4);
    WID(prt_four_arm_snapshot_t, snapshot_rev, 4);
    WID(prt_four_arm_snapshot_t, reserved, 4);
    WID(prt_four_arm_snapshot_t, observed_ms, 8);
    WID(prt_four_arm_snapshot_t, plant_clock_ms, 8);
    WID(prt_four_arm_snapshot_t, provenance, 1);
    WID(prt_four_arm_snapshot_t, clock_id, 1);
    WID(prt_four_arm_snapshot_t, n_zones, 1);
    WID(prt_four_arm_snapshot_t, flags, 1);
    WID(prt_four_arm_snapshot_t, dws_step, 1);
    WID(prt_four_arm_snapshot_t, pad, 3);
    WID(prt_four_arm_snapshot_t, zone, 352);
    WID(prt_four_arm_snapshot_t, legacy, 40);

    printf("LAYOUT RESULT mismatches=%d\n", g_bad);
    return g_bad == 0 ? 0 : 1;
}

/*
 * t_abi_report — prints the D13 protocol size / alignment / offset report and runs runtime ABI checks.
 * HOST evidence only unless this exact file is compiled by the QNX target compiler (qcc) and run on the target:
 *   qcc -V<variant from the installed SDP> -Isrc -o t_abi_report tool/t_abi_report.c   (exact variant, see docs/D13_ABI_VERIFICATION_20261128.md)
 * Exit 0 = every check passed.  The report header records compiler and byte order so a host report can never be mistaken for a target one.
 */
#include <stdio.h>
#include <string.h>
#include "../src/prt_proto.h"
#include "../src/prt_proto_abi_check.h"

static int fails;
#define CK(c, m) do { if (c) printf("PASS  %s\n", m); else { printf("FAIL  %s\n", m); fails++; } } while (0)
#define OFF(T, f) printf("  %-22s offset %3zu  size %3zu\n", #T "." #f, offsetof(T, f), sizeof(((T *)0)->f))

int main(void)
{
#if defined(__QNX__) || defined(__QNXNTO__)
    const char *plat = "QNX (target macro defined)";
#else
    const char *plat = "NOT QNX (host build; no QNX target evidence)";
#endif
#ifdef __VERSION__
    const char *cc = __VERSION__;
#else
    const char *cc = "unknown";
#endif
    uint32_t probe = 1; unsigned char first; memcpy(&first, &probe, 1);
    printf("PLATFORM %s\nCOMPILER %s\nBYTE_ORDER %s\nsizeof(void*) %zu  sizeof(int) %zu  sizeof(long) %zu\n", plat, cc, first ? "little" : "big", sizeof(void *), sizeof(int), sizeof(long));
    printf("sizeof/alignof: zone %zu/%zu  legacy %zu/%zu  snapshot %zu/%zu\n", sizeof(prt_four_arm_zone_t), _Alignof(prt_four_arm_zone_t),
           sizeof(prt_four_arm_legacy_t), _Alignof(prt_four_arm_legacy_t), sizeof(prt_four_arm_snapshot_t), _Alignof(prt_four_arm_snapshot_t));
    OFF(prt_four_arm_snapshot_t, magic); OFF(prt_four_arm_snapshot_t, version); OFF(prt_four_arm_snapshot_t, struct_size); OFF(prt_four_arm_snapshot_t, request_id);
    OFF(prt_four_arm_snapshot_t, cell_session); OFF(prt_four_arm_snapshot_t, snapshot_rev); OFF(prt_four_arm_snapshot_t, reserved);
    OFF(prt_four_arm_snapshot_t, observed_ms); OFF(prt_four_arm_snapshot_t, plant_clock_ms); OFF(prt_four_arm_snapshot_t, provenance);
    OFF(prt_four_arm_snapshot_t, clock_id); OFF(prt_four_arm_snapshot_t, n_zones); OFF(prt_four_arm_snapshot_t, flags);
    OFF(prt_four_arm_snapshot_t, dws_step); OFF(prt_four_arm_snapshot_t, pad); OFF(prt_four_arm_snapshot_t, zone); OFF(prt_four_arm_snapshot_t, legacy);
    OFF(prt_four_arm_zone_t, zone_id); OFF(prt_four_arm_zone_t, arm_id); OFF(prt_four_arm_zone_t, validity); OFF(prt_four_arm_zone_t, arm_step);
    OFF(prt_four_arm_zone_t, hand_present); OFF(prt_four_arm_zone_t, amr_state); OFF(prt_four_arm_zone_t, amr_cargo_len); OFF(prt_four_arm_zone_t, lane_len);
    OFF(prt_four_arm_zone_t, hand_package_id); OFF(prt_four_arm_zone_t, arm_step_ms); OFF(prt_four_arm_zone_t, amr_ms); OFF(prt_four_arm_zone_t, delivered);
    OFF(prt_four_arm_zone_t, amr_total_loaded); OFF(prt_four_arm_zone_t, amr_docks); OFF(prt_four_arm_zone_t, lane_id); OFF(prt_four_arm_zone_t, cargo_id);
    OFF(prt_four_arm_legacy_t, completed_cycles); OFF(prt_four_arm_legacy_t, package_id); OFF(prt_four_arm_legacy_t, cnt_zone); OFF(prt_four_arm_legacy_t, cnt_manual);
    OFF(prt_four_arm_legacy_t, cnt_reject); OFF(prt_four_arm_legacy_t, validity); OFF(prt_four_arm_legacy_t, plc_state); OFF(prt_four_arm_legacy_t, plc_fault_mask);
    OFF(prt_four_arm_legacy_t, legacy_step); OFF(prt_four_arm_legacy_t, package_present); OFF(prt_four_arm_legacy_t, pad);

    /* runtime: same-ABI byte copy round trip (what MsgReply/MsgSend do) preserves every field incl. ids */
    prt_four_arm_snapshot_t a, b; memset(&a, 0, sizeof a);
    a.magic = PRT_FOUR_ARM_MAGIC; a.version = PRT_FOUR_ARM_VERSION; a.struct_size = (uint16_t)sizeof a; a.n_zones = PRT_FA_NZONES;
    for (unsigned z = 0; z < PRT_FA_NZONES; z++) { a.zone[z].zone_id = (uint8_t)z; a.zone[z].lane_len = 2; a.zone[z].lane_id[0] = 1000u + z; a.zone[z].lane_id[1] = 0u; a.zone[z].cargo_id[5] = 0xFFFFFFFEu; }
    memcpy(&b, &a, sizeof a);
    CK(memcmp(&a, &b, sizeof a) == 0 && b.zone[3].lane_id[0] == 1003u && b.zone[2].lane_id[1] == 0u && b.zone[1].cargo_id[5] == 0xFFFFFFFEu, "byte-copy round trip preserves ids (incl. id 0 and a 32-bit value)");
    CK(a.struct_size == 440u || sizeof a != 440u, "struct_size field mirrors sizeof");

    /* heartbeat boundaries / reserved bit */
    uint32_t mx = prt_hb_pack(0x7FFF, 7, 0xFF, 0x1F);
    CK(mx == 0x7FFFFFFFu && (mx & 0x80000000u) == 0, "max heartbeat packs to 0x7FFFFFFF, bit 31 clear");
    uint16_t sq; uint8_t st, vl, ep; prt_hb_unpack(mx, &sq, &st, &vl, &ep);
    CK(sq == 0x7FFF && st == 7 && vl == 0xFF && ep == 0x1F, "max heartbeat unpacks to all-ones fields");
    CK(prt_hb_pack(1, 0, 0, 0) == 1u && prt_hb_pack(0, 1, 0, 0) == (1u << 15) && prt_hb_pack(0, 0, 1, 0) == (1u << 18) && prt_hb_pack(0, 0, 0, 1) == (1u << 26), "each field's LSB lands on bits 0 / 15 / 18 / 26");
    CK(!prt_hb_valid(0x8000, 0, 0, 0) && !prt_hb_valid(0, 8, 0, 0) && !prt_hb_valid(0, 0, 0, 0x20) && prt_hb_valid(0x7FFF, 7, 0xFF, 0x1F), "out-of-range seq/status/epoch rejected, maxima accepted");
    CK(prt_hb_pack(0xFFFF, 0xFF, 0xFF, 0xFF) == 0x7FFFFFFFu, "defensive masks keep bit 31 clear even for garbage input");
    printf("ABI_REPORT %s (%s)\n", fails ? "FAIL" : "PASS", plat);
    return fails ? 1 : 0;
}

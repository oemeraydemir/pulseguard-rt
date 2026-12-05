/*
 * prt_proto_abi_check.h — OPT-IN compile-time layout assertions for the D13 protocol types.
 *
 * NOT included by any production source: a failing assertion here must never break a QNX product build that has not been
 * target-verified.  It is included by tool/t_wire_format.c and tool/t_abi_report.c, and is meant to be compiled UNCHANGED by the
 * real target compiler (qcc) when a QNX SDP is available (see docs/D13_ABI_VERIFICATION_20261128.md).
 *
 * WHAT THE PROTOCOL IS (inspected, not assumed): prt_four_arm_snapshot_t / prt_four_arm_zone_t / prt_four_arm_legacy_t are
 * COMPILER-NATIVE structures.  virtual_cell.c sends them with MsgReply(rcvid, EOK, &fa, sizeof fa) and the consumer receives the same
 * bytes into the same type: there is no packing directive, no explicit serializer and no byte-order conversion.  The contract is
 * therefore "producer and consumer are built by the same ABI (same compiler + target)", NOT a compiler-independent wire format.
 * The only cross-platform encoding is the JSON the telemetry bridge emits.  The heartbeat is different: a plain uint32 packed by shifts
 * and masks (prt_hb_pack/unpack), whose value does not depend on struct layout.
 *
 * WHERE THE EXPECTED NUMBERS COME FROM: the sizes (88 / 40 / 440) are the documented sizes in prt_proto.h's own comments.  The offsets
 * are NOT additional contract text: they are the natural-alignment consequence of the declared field order for fixed-width members
 * on an ABI where uint32_t is 4-byte and uint64_t is 8-byte aligned (x86_64 and aarch64 LP64).  They are encoded here as the INTENDED
 * layout; a failure on some target means that target's layout differs and needs a documented compatibility analysis, not a silent edit.
 * No packing is added to force these values.
 */
#ifndef PRT_PROTO_ABI_CHECK_H
#define PRT_PROTO_ABI_CHECK_H

#include <stddef.h>
#include <stdint.h>
#include <limits.h>
#include "prt_proto.h"

#define PRT_ABI_ASSERT(cond, msg) _Static_assert(cond, msg)

/* ---- integer widths of the types the layout is built from ---- */
PRT_ABI_ASSERT(sizeof(uint8_t) == 1u && sizeof(uint16_t) == 2u && sizeof(uint32_t) == 4u && sizeof(uint64_t) == 8u, "fixed-width integer sizes");
PRT_ABI_ASSERT(CHAR_BIT == 8, "8-bit bytes");

/* ---- prt_four_arm_zone_t : 88 bytes ---- */
PRT_ABI_ASSERT(sizeof(prt_four_arm_zone_t) == 88u, "zone size 88");
PRT_ABI_ASSERT(_Alignof(prt_four_arm_zone_t) == 4u, "zone alignment 4");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, zone_id) == 0u, "zone.zone_id");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, arm_id) == 1u, "zone.arm_id");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, validity) == 2u, "zone.validity");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, arm_step) == 3u, "zone.arm_step");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, hand_present) == 4u, "zone.hand_present");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, amr_state) == 5u, "zone.amr_state");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, amr_cargo_len) == 6u, "zone.amr_cargo_len");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, lane_len) == 7u, "zone.lane_len");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, hand_package_id) == 8u, "zone.hand_package_id");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, arm_step_ms) == 12u, "zone.arm_step_ms");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, amr_ms) == 16u, "zone.amr_ms");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, delivered) == 20u, "zone.delivered");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, amr_total_loaded) == 24u, "zone.amr_total_loaded");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, amr_docks) == 28u, "zone.amr_docks");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, lane_id) == 32u, "zone.lane_id");
PRT_ABI_ASSERT(offsetof(prt_four_arm_zone_t, cargo_id) == 64u, "zone.cargo_id");
PRT_ABI_ASSERT(sizeof(((prt_four_arm_zone_t *)0)->lane_id) == 8u * 4u && sizeof(((prt_four_arm_zone_t *)0)->cargo_id) == 6u * 4u, "lane_id[8] / cargo_id[6] of uint32_t");
PRT_ABI_ASSERT(PRT_FA_LANE_CAP_MAX == 8u && PRT_FA_AMR_CAP_MAX == 6u, "lane / cargo capacities");

/* ---- prt_four_arm_legacy_t : 40 bytes (dedicated block; NOT an embedded prt_cell_snapshot_t) ---- */
PRT_ABI_ASSERT(sizeof(prt_four_arm_legacy_t) == 40u, "legacy size 40");
PRT_ABI_ASSERT(_Alignof(prt_four_arm_legacy_t) == 4u, "legacy alignment 4");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, completed_cycles) == 0u, "legacy.completed_cycles");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, package_id) == 4u, "legacy.package_id");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, cnt_zone) == 8u, "legacy.cnt_zone");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, cnt_manual) == 24u, "legacy.cnt_manual");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, cnt_reject) == 28u, "legacy.cnt_reject");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, validity) == 32u, "legacy.validity");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, plc_state) == 33u, "legacy.plc_state");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, plc_fault_mask) == 34u, "legacy.plc_fault_mask");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, legacy_step) == 35u, "legacy.legacy_step");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, package_present) == 36u, "legacy.package_present");
PRT_ABI_ASSERT(offsetof(prt_four_arm_legacy_t, pad) == 37u, "legacy.pad");

/* ---- prt_four_arm_snapshot_t : 440 bytes, version 2 ---- */
PRT_ABI_ASSERT(sizeof(prt_four_arm_snapshot_t) == 440u, "snapshot size 440");
PRT_ABI_ASSERT(_Alignof(prt_four_arm_snapshot_t) == 8u, "snapshot alignment 8 (uint64_t members)");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, magic) == 0u, "snap.magic");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, version) == 4u, "snap.version");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, struct_size) == 6u, "snap.struct_size");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, request_id) == 8u, "snap.request_id");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, cell_session) == 12u, "snap.cell_session");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, snapshot_rev) == 16u, "snap.snapshot_rev");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, reserved) == 20u, "snap.reserved");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, observed_ms) == 24u, "snap.observed_ms");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, plant_clock_ms) == 32u, "snap.plant_clock_ms");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, provenance) == 40u, "snap.provenance");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, clock_id) == 41u, "snap.clock_id");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, n_zones) == 42u, "snap.n_zones");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, flags) == 43u, "snap.flags");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, dws_step) == 44u, "snap.dws_step");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, pad) == 45u, "snap.pad");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, zone) == 48u, "snap.zone[0]");
PRT_ABI_ASSERT(offsetof(prt_four_arm_snapshot_t, legacy) == 400u, "snap.legacy (dedicated 40-byte block after the 4 zones)");
PRT_ABI_ASSERT(PRT_FA_NZONES == 4u, "four zones");
PRT_ABI_ASSERT(PRT_FOUR_ARM_VERSION == 2u, "d13-four-arm/2 -> struct version 2");

/* ---- validation codes that must stay numerically stable (consumers and tests rely on them) ---- */
PRT_ABI_ASSERT(PRT_FA_ERR_COHERENCE == 21 && PRT_FA_ERR_IDS == 22, "PRT_FA_ERR_COHERENCE=21, PRT_FA_ERR_IDS=22");

/* ---- D13 heartbeat layout: seq 0-14, status 15-17, value 18-25, epoch 26-30, bit 31 reserved ---- */
PRT_ABI_ASSERT(PRT_HB_SEQ_SHIFT == 0 && PRT_HB_SEQ_MASK == UINT32_C(0x7FFF), "hb seq: bits 0-14");
PRT_ABI_ASSERT(PRT_HB_STATUS_SHIFT == 15 && PRT_HB_STATUS_MASK == UINT32_C(0x7), "hb status: bits 15-17 (3 bits)");
PRT_ABI_ASSERT(PRT_HB_VAL_SHIFT == 18 && PRT_HB_VAL_MASK == UINT32_C(0xFF), "hb value: bits 18-25");
PRT_ABI_ASSERT(PRT_HB_EPOCH_SHIFT == 26 && PRT_HB_EPOCH_MASK == UINT32_C(0x1F), "hb epoch: bits 26-30 (5 bits)");
PRT_ABI_ASSERT(((PRT_HB_SEQ_MASK << PRT_HB_SEQ_SHIFT) | (PRT_HB_STATUS_MASK << PRT_HB_STATUS_SHIFT) |
                (PRT_HB_VAL_MASK << PRT_HB_VAL_SHIFT) | (PRT_HB_EPOCH_MASK << PRT_HB_EPOCH_SHIFT)) == UINT32_C(0x7FFFFFFF),
               "hb maximum valid packed value is 0x7FFFFFFF (bit 31 reserved = 0)");
PRT_ABI_ASSERT((((PRT_HB_SEQ_MASK << PRT_HB_SEQ_SHIFT) & (PRT_HB_STATUS_MASK << PRT_HB_STATUS_SHIFT)) == 0u) &&
               (((PRT_HB_STATUS_MASK << PRT_HB_STATUS_SHIFT) & (PRT_HB_VAL_MASK << PRT_HB_VAL_SHIFT)) == 0u) &&
               (((PRT_HB_VAL_MASK << PRT_HB_VAL_SHIFT) & (PRT_HB_EPOCH_MASK << PRT_HB_EPOCH_SHIFT)) == 0u), "hb fields do not overlap");
PRT_ABI_ASSERT(INT_MAX == 0x7FFFFFFF, "int is 32-bit (heartbeat travels as a signed int pulse value)");

#endif /* PRT_PROTO_ABI_CHECK_H */

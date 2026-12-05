/*
 * t_wire_format.c — unit tests for the Decision 13 corrected wire encodings
 * (prt_fault_pack/unpack, prt_hb_valid/pack/unpack).  Authoritative wire
 * formats are INTERFACE_CONTRACTS.md §9.2 (PROTECT/CLEAR) and §9.0
 * (heartbeat).
 *
 * BUILD (host cross-compile):  qcc -O2 -Wall -Wextra -o t_wire_format t_wire_format.c
 * RUN (on the QNX guest):      ./t_wire_format
 *
 * Exit code 0 = all tests pass; 1 = one or more failures.
 */

#include <stdio.h>
#include <stdint.h>
#include <limits.h>
#include <string.h>
#include "../src/prt_proto.h"
#include "../src/prt_proto_abi_check.h"   /* compile-time layout assertions (host evidence only; NOT QNX target verification) */

static int g_pass = 0, g_fail = 0;

static void check(int cond, const char *name)
{
    if (cond) { printf("PASS: %s\n", name); g_pass += 1; }
    else      { printf("FAIL: %s\n", name); g_fail += 1; }
}

int main(void)
{
    uint32_t fseq;
    uint8_t r;

    /* ---------------- PROTECT / CLEAR (§9.2) ---------------- */
    check(prt_fault_pack(0, 1) == 0x01000000u,
          "fault pack(0,1)==0x01000000");
    check(prt_fault_pack(0x00FFFFFFu, 2) == 0x02FFFFFFu,
          "fault pack(0x00FFFFFF,2)==0x02FFFFFF");
    check(prt_fault_pack(0, 0) == PRT_FAULT_PACK_INVALID,
          "fault pack rejects reason=0");
    check(prt_fault_pack(0, 3) == PRT_FAULT_PACK_INVALID,
          "fault pack rejects reason=3");
    check(prt_fault_pack(0x01000000u, 1) == PRT_FAULT_PACK_INVALID,
          "fault pack rejects fault_seq overflow");
    check(prt_fault_pack(0, 1) <= INT_MAX &&
          prt_fault_pack(0x00FFFFFFu, 2) <= INT_MAX,
          "fault pack values <= INT_MAX");
    {
        static const struct { uint32_t seq; uint8_t reason; } samples[] = {
            { 0,          1 },
            { 1,          2 },
            { 12345,      1 },
            { 0x00FFFF,   2 },
            { 0x00FFFFFF, 2 }
        };
        int ok = 1;
        unsigned i;
        for (i = 0; i < sizeof samples / sizeof samples[0]; i++) {
            uint32_t p = prt_fault_pack(samples[i].seq, samples[i].reason);
            if (p == PRT_FAULT_PACK_INVALID ||
                prt_fault_unpack(p, &fseq, &r) != 0 ||
                fseq != samples[i].seq || r != samples[i].reason) {
                ok = 0;
                break;
            }
        }
        check(ok, "fault round-trip (sample)");
    }
    check(prt_fault_unpack(0x03000000u, &fseq, &r) == -1,
          "fault unpack rejects reason=3");

    /* ---------------- Heartbeat (§9.0 + Phase 2.0 epoch) ---------------- */
    /* Corrected layout (source fix): the 5-bit session epoch is carried in
     * bits 26..30 and bit 31 is reserved = 0, so every valid packed value is
     * <= INT_MAX (0x7FFFFFFF).  The status field is 3 bits (bit 0 =
     * PRT_STATUS_VALID); the sequence (15 bits) and sensor value (8 bits)
     * widths are unchanged.  This satisfies the signed-int contract in
     * INTERFACE_CONTRACTS.md §9.0. */
    check(prt_hb_pack(0, 0, 0, 0) == 0,
          "hb pack(0,0,0,epoch0)==0");
    check(prt_hb_pack(0x7FFF, 0x07, 0xFF, 0x1F) == 0x7FFFFFFFu,
          "hb pack(max,max,max,epoch31)==0x7FFFFFFF (INT_MAX)");
    check(prt_hb_pack(0x7FFF, 0x07, 0xFF, 0x1F) <= INT_MAX,
          "hb pack max value <= INT_MAX");
    check(prt_hb_pack(0, 0, 0, 1) == 0x04000000u,
          "hb pack(0,0,0,epoch1) sets epoch bit 26");
    check(prt_hb_valid(0x8000, 0, 0, 0) == 0,
          "hb invalid: seq overflow");
    check(prt_hb_valid(0, 0x08, 0, 0) == 0,
          "hb invalid: status overflow (> 3-bit field)");
    check(prt_hb_valid(0, 0, 0, 0x20) == 0,
          "hb invalid: epoch overflow (bit 32)");
    {
        static const struct { uint16_t seq; uint8_t st, v, e; } hb[] = {
            { 0,      0x00, 0x00, 0x00 },
            { 1,      0x01, 0x00, 0x00 },
            { 200,    0x01, 0x64, 0x05 },
            { 777,    0x05, 0x2A, 0x11 },
            { 0x7FFF, 0x07, 0xFF, 0x1F }
        };
        int ok = 1;
        unsigned i;
        for (i = 0; i < sizeof hb / sizeof hb[0]; i++) {
            uint16_t s;
            uint8_t st, v, e;
            uint32_t p = prt_hb_pack(hb[i].seq, hb[i].st, hb[i].v, hb[i].e);
            prt_hb_unpack(p, &s, &st, &v, &e);
            if (s != hb[i].seq || st != hb[i].st ||
                v != hb[i].v || e != hb[i].e) {
                ok = 0;
                break;
            }
        }
        check(ok, "hb round-trip with epoch (sample)");
    }

    /* ---------------- SAFE_STOP / RESUME command (§9.1) ---------------- */
    check(prt_cell_pack(PRT_CELL_CMD_SAFE_STOP, 0) == 0x10000000u,
          "cell pack(SAFE_STOP,0)==0x10000000");
    check(prt_cell_pack(PRT_CELL_CMD_RESUME, 0x07FFFFFFu) == 0x27FFFFFFu,
          "cell pack(RESUME,max)==0x27FFFFFF");
    check(prt_cell_pack(0, 0) == PRT_CELL_PACK_INVALID,
          "cell pack rejects cmd=0");
    check(prt_cell_pack(3, 0) == PRT_CELL_PACK_INVALID,
          "cell pack rejects cmd=3");
    check(prt_cell_pack(PRT_CELL_CMD_SAFE_STOP, 0x08000000u) == PRT_CELL_PACK_INVALID,
          "cell pack rejects cmd_seq overflow");
    check(prt_cell_pack(PRT_CELL_CMD_SAFE_STOP, 0) <= INT_MAX &&
          prt_cell_pack(PRT_CELL_CMD_RESUME, 0x07FFFFFFu) <= INT_MAX,
          "cell pack values <= INT_MAX");
    {
        uint8_t c;
        uint32_t cs;
        /* reserved bit 27 set -> reject */
        check(prt_cell_unpack(0x18000000u, &c, &cs) == -1,
              "cell unpack rejects reserved bit 27");
        /* > INT_MAX (bit 31 set, cmd=8) -> reject */
        check(prt_cell_unpack(0x80000000u, &c, &cs) == -1,
              "cell unpack rejects >INT_MAX value");
        /* cmd=3 (bits 28..31) -> reject */
        check(prt_cell_unpack(0x30000000u, &c, &cs) == -1,
              "cell unpack rejects cmd=3");
        {
            static const struct { uint8_t cmd; uint32_t seq; } csamples[] = {
                { PRT_CELL_CMD_SAFE_STOP, 0 },
                { PRT_CELL_CMD_RESUME,     0 },
                { PRT_CELL_CMD_SAFE_STOP, 12345 },
                { PRT_CELL_CMD_RESUME,     0x07FFFF }
            };
            int ok = 1;
            unsigned i;
            for (i = 0; i < sizeof csamples / sizeof csamples[0]; i++) {
                uint32_t p = prt_cell_pack(csamples[i].cmd, csamples[i].seq);
                if (p == PRT_CELL_PACK_INVALID ||
                    prt_cell_unpack(p, &c, &cs) != 0 ||
                    c != csamples[i].cmd || cs != csamples[i].seq) {
                    ok = 0;
                    break;
                }
            }
            check(ok, "cell round-trip (sample)");
        }
    }

    /* ---------------- Actuator ACK (§9.3) ---------------- */
    check(prt_ack_pack(PRT_ACK_STATE_STOP_RECEIVED, 0, 0) == 0x08000000u,
          "ack pack(STOP_RECV,0,0)==0x08000000");
    check(prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 0x07FFFFFFu) == 0x37FFFFFFu,
          "ack pack(SAFE_STOPPED,1,max)==0x37FFFFFF");
    check(prt_ack_pack(PRT_ACK_STATE_RESUME_RECEIVED, 0, 0) == 0x18000000u,
          "ack pack(RESUME_RECV,0,0)==0x18000000");
    check(prt_ack_pack(0, 0, 0) == PRT_ACK_PACK_INVALID,
          "ack pack rejects state=0");
    check(prt_ack_pack(4, 0, 0) == PRT_ACK_PACK_INVALID,
          "ack pack rejects state=4");
    check(prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 0, 0) == PRT_ACK_PACK_INVALID,
          "ack pack rejects SAFE_STOPPED with zero flag=0");
    check(prt_ack_pack(PRT_ACK_STATE_STOP_RECEIVED, 1, 0) == PRT_ACK_PACK_INVALID,
          "ack pack rejects STOP_RECV with zero flag=1");
    check(prt_ack_pack(PRT_ACK_STATE_RESUME_RECEIVED, 1, 0) == PRT_ACK_PACK_INVALID,
          "ack pack rejects RESUME_RECV with zero flag=1");
    check(prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 0x08000000u) == PRT_ACK_PACK_INVALID,
          "ack pack rejects cmd_seq overflow");
    check(prt_ack_pack(PRT_ACK_STATE_SAFE_STOPPED, 1, 0x07FFFFFFu) <= INT_MAX,
          "ack pack value <= INT_MAX");
    {
        uint8_t st, zf;
        uint32_t cs;
        /* reserved bit 30 */
        check(prt_ack_unpack(0x40000000u, &st, &zf, &cs) == -1,
              "ack unpack rejects reserved bit 30");
        /* reserved bit 31 (also > INT_MAX) */
        check(prt_ack_unpack(0x80000000u, &st, &zf, &cs) == -1,
              "ack unpack rejects reserved bit 31 (>INT_MAX)");
        /* reserved bits 30 + 31 */
        check(prt_ack_unpack(0xC0000000u, &st, &zf, &cs) == -1,
              "ack unpack rejects reserved bits 30+31");
        /* state=0 */
        check(prt_ack_unpack(0x00000000u, &st, &zf, &cs) == -1,
              "ack unpack rejects state=0");
        /* SAFE_STOPPED with zero flag=0 */
        check(prt_ack_unpack(0x10000000u, &st, &zf, &cs) == -1,
              "ack unpack rejects SAFE_STOPPED with zero flag=0");
        /* RESUME with zero flag=1 */
        check(prt_ack_unpack(0x38000000u, &st, &zf, &cs) == -1,
              "ack unpack rejects RESUME_RECV with zero flag=1");
        {
            static const struct { uint8_t st, zf; uint32_t seq; } asamples[] = {
                { PRT_ACK_STATE_STOP_RECEIVED,  0, 0 },
                { PRT_ACK_STATE_SAFE_STOPPED,   1, 0 },
                { PRT_ACK_STATE_RESUME_RECEIVED, 0, 12345 },
                { PRT_ACK_STATE_SAFE_STOPPED,   1, 0x07FFFF }
            };
            int ok = 1;
            unsigned i;
            for (i = 0; i < sizeof asamples / sizeof asamples[0]; i++) {
                uint32_t p = prt_ack_pack(asamples[i].st, asamples[i].zf, asamples[i].seq);
                if (p == PRT_ACK_PACK_INVALID ||
                    prt_ack_unpack(p, &st, &zf, &cs) != 0 ||
                    st != asamples[i].st || zf != asamples[i].zf || cs != asamples[i].seq) {
                    ok = 0;
                    break;
                }
            }
            check(ok, "ack round-trip (sample)");
        }
    }

    /* ---- D13 four-arm extension d13-four-arm/2: self-describing layout, coherent legacy block, strict validation (source-level checks;
     *      NOT run by the task that wrote them) ---- */
    {
        prt_four_arm_snapshot_t fa;
        unsigned i;
        memset(&fa, 0, sizeof fa);
        fa.magic = PRT_FOUR_ARM_MAGIC; fa.version = (uint16_t)PRT_FOUR_ARM_VERSION; fa.struct_size = (uint16_t)sizeof fa;
        fa.request_id = 7u; fa.cell_session = 42u; fa.snapshot_rev = 1u;
        fa.provenance = PRT_FA_PROV_SIMULATED_NATIVE; fa.clock_id = PRT_FA_CLOCK_CELL_MONOTONIC_MS; fa.n_zones = (uint8_t)PRT_FA_NZONES;
        fa.flags = PRT_FA_F_COMPLETE; fa.dws_step = 0;
        for (i = 0; i < PRT_FA_NZONES; i++) { fa.zone[i].zone_id = (uint8_t)i; fa.zone[i].arm_id = (uint8_t)i; fa.zone[i].validity = PRT_FA_ZV_OBSERVED; }
        fa.zone[1].arm_step = 10;   /* BLUE: ROBOT_GRIP; the other arms idle -> legacy scalar step is the first non-idle arm */
        fa.zone[2].delivered = 3; fa.legacy.cnt_zone[2] = 3;
        fa.legacy.validity = PRT_FA_LV_OBSERVED; fa.legacy.plc_state = 2; fa.legacy.legacy_step = 10;
        /* lane/cargo package ids: zone 0 carries 2 lane ids and 1 cargo id (within counts) */
        fa.zone[0].lane_len = 2; fa.zone[0].lane_id[0] = 101u; fa.zone[0].lane_id[1] = 102u;
        fa.zone[0].amr_cargo_len = 1; fa.zone[0].cargo_id[0] = 201u;
        check(sizeof fa == 440u && PRT_FOUR_ARM_VERSION == 2u, "four-arm v2 snapshot is 440 bytes, version 2 (zones carry lane/cargo package ids)");
        check(prt_four_arm_validate(&fa, 7u) == PRT_FA_OK, "four-arm: coherent snapshot (arms + same-snapshot legacy block + lane/cargo ids) validates");
        check(prt_four_arm_validate(&fa, 8u) == PRT_FA_ERR_REQUEST, "four-arm: request-id mismatch rejected");
        { prt_four_arm_snapshot_t b = fa; b.version = 1u; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_VERSION, "four-arm: v1 reply rejected as UNSUPPORTED_VERSION (never read as an arm state)"); }
        { prt_four_arm_snapshot_t b = fa; b.legacy.legacy_step = 11; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_COHERENCE, "four-arm: legacy step contradicting the arms of the SAME snapshot rejected"); }
        { prt_four_arm_snapshot_t b = fa; b.legacy.cnt_zone[2] = 4; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_COHERENCE, "four-arm: legacy counters differing from the zones rejected"); }
        { prt_four_arm_snapshot_t b = fa; b.legacy.plc_state = PRT_FA_PLCSTATE_MAX; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_COHERENCE, "four-arm: legacy STOPPED without the plant stop flag rejected"); }
        { prt_four_arm_snapshot_t b = fa; b.legacy.plc_state = 99; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_LEGACY, "four-arm: legacy plc_state out of range rejected"); }
        { prt_four_arm_snapshot_t b = fa; memset(&b.legacy, 0, sizeof b.legacy); check(prt_four_arm_validate(&b, 7u) == PRT_FA_OK && b.legacy.validity == PRT_FA_LV_NOT_RECORDED,
              "four-arm: an all-zero legacy block is NOT_RECORDED (valid, but carries no observation)"); }
        { prt_four_arm_snapshot_t b = fa; b.legacy.validity = PRT_FA_LV_NOT_RECORDED; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_LEGACY, "four-arm: NOT_RECORDED legacy block carrying data rejected"); }
        { prt_four_arm_snapshot_t b = fa; b.zone[3].validity = PRT_FA_ZV_NOT_AVAILABLE; check(prt_four_arm_validate(&b, 7u) != PRT_FA_OK, "four-arm: COMPLETE flag with a non-observed zone rejected"); }
        { prt_four_arm_snapshot_t b = fa; b.zone[0].lane_id[2] = 999u; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_IDS, "four-arm: lane id beyond lane_len rejected"); }
        { prt_four_arm_snapshot_t b = fa; b.zone[0].cargo_id[2] = 999u; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_IDS, "four-arm: cargo id beyond amr_cargo_len rejected"); }
        { prt_four_arm_snapshot_t b = fa; b.zone[3].validity = PRT_FA_ZV_NOT_AVAILABLE; b.zone[3].lane_id[0] = 5u; check(prt_four_arm_validate(&b, 7u) == PRT_FA_ERR_NOT_OBSERVED_PAYLOAD, "four-arm: non-observed zone carrying lane ids rejected"); }
        { prt_four_arm_snapshot_t z; memset(&z, 0, sizeof z); check(prt_four_arm_validate(&z, 0u) == PRT_FA_ERR_MAGIC, "four-arm: zero-filled memory is never an observation"); }
    }

    printf("\nSUMMARY: %d passed, %d failed\n", g_pass, g_fail);
    return (g_fail == 0) ? 0 : 1;
}

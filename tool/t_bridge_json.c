/* HOST test of telemetry_bridge.c build_json(): additive fields, nulls when
 * data is unavailable, size bound.  Includes the production .c (main renamed)
 * with HOST-ONLY shims; no IPC runs.  Not QNX evidence.
 * build: gcc -O2 -Wall -Wextra -Wno-type-limits -Itool/host_shim_bridge -Isrc \
 *            -Dmain=bridge_main -o /tmp/t_bridge_json tool/t_bridge_json.c            */
#include "../src/telemetry_bridge.c"
#undef main
static int pass, fail;
#define CK(c,m) do{ if(c){pass++;printf("PASS: %s\n",m);}else{fail++;printf("FAIL: %s\n",m);} }while(0)
int main(int argc, char **argv)
{
    (void)argc; (void)argv;
    bridge_state_t bs; char out[BRIDGE_TX_BUF]; size_t n;
    memset(&bs, 0, sizeof bs);
    bs.stale = 1;
    n = build_json(&bs, out, sizeof out);
    CK(n > 0 && out[n-1] == '\n' && strchr(out, '\n') == out + n - 1, "single newline-terminated line");
    CK(strstr(out, "\"plc_fault_mask\":null"), "PLC unavailable -> plc_fault_mask null");
    CK(strstr(out, "\"manager_last_reason\":null") && strstr(out, "\"manager_uptime_ms\":null"),
       "no valid manager snapshot yet -> manager_* null (never fabricated)");
    CK(strstr(out, "\"plc_data_available\":false") && strstr(out, "\"plc_snapshot_timestamp\":null"),
       "existing PLC null semantics unchanged");
    memset(&bs, 0, sizeof bs);
    bs.plc_data_available = 1; bs.plc_state = 8; bs.plc_fault_mask = 0x12;
    bs.mgr_valid = 1; bs.mgr_last_reason = PRT_REASON_MISSED_HB; bs.mgr_uptime_ms = 123456;
    n = build_json(&bs, out, sizeof out);
    CK(strstr(out, "\"plc_fault_mask\":18"), "PLC available -> mask emitted (0x12 = 18)");
    CK(strstr(out, "\"manager_last_reason\":\"MISSED_HEARTBEAT\""), "manager_last_reason name");
    CK(strstr(out, "\"manager_uptime_ms\":123456"), "manager_uptime_ms value");
    CK(strstr(out, "\"timestamp\":") == out + 1 && strstr(out, "\"stale\":"), "legacy keys still present, order preserved at start");
    bs.mgr_last_reason = 9;
    build_json(&bs, out, sizeof out);
    CK(strstr(out, "\"manager_last_reason\":\"UNKNOWN\""), "unknown reason code -> UNKNOWN");
    CK(build_json(&bs, out, 40) == 0, "too-small buffer -> 0 (no truncation emitted)");
    /* ---- D13 four-arm block: additive, never idle-by-default, package ids preserved ---- */
    memset(&bs, 0, sizeof bs);
    build_json(&bs, out, sizeof out);
    CK(strstr(out, "\"four_arm\":") && strstr(out, "NOT_POLLED") && strstr(out, "\"zones\":null"), "four_arm not polled -> NOT_POLLED with NO zone values");
    bs.fa_status = BR_FA_INVALID; bs.fa_err = PRT_FA_ERR_STEP;
    build_json(&bs, out, sizeof out);
    CK(strstr(out, "\"INVALID\"") && !strstr(out, "\"zone\":\"RED\""), "invalid four-arm reply -> INVALID, no arm values emitted");
    bs.fa_status = BR_FA_UNSUPPORTED_LEGACY;
    build_json(&bs, out, sizeof out);
    CK(strstr(out, "UNSUPPORTED_LEGACY_CELL") && !strstr(out, "\"zone\":\"RED\""), "legacy cell -> UNSUPPORTED_LEGACY_CELL, never idle arms");
    {
        prt_four_arm_snapshot_t *f = &bs.fa_snap; int i;
        memset(f, 0, sizeof *f);
        f->magic = PRT_FOUR_ARM_MAGIC; f->version = PRT_FOUR_ARM_VERSION; f->struct_size = (uint16_t)sizeof *f;
        f->cell_session = 5; f->snapshot_rev = 9; f->provenance = PRT_FA_PROV_SIMULATED_NATIVE; f->clock_id = PRT_FA_CLOCK_CELL_MONOTONIC_MS;
        f->n_zones = PRT_FA_NZONES; f->flags = PRT_FA_F_COMPLETE;
        for (i = 0; i < (int)PRT_FA_NZONES; i++) {
            f->zone[i].zone_id = (uint8_t)i; f->zone[i].arm_id = (uint8_t)i; f->zone[i].validity = PRT_FA_ZV_OBSERVED;
            f->zone[i].lane_len = 2; f->zone[i].lane_id[0] = 10u + (uint32_t)i; f->zone[i].lane_id[1] = 20u + (uint32_t)i;
            f->zone[i].amr_cargo_len = 1; f->zone[i].cargo_id[0] = 30u + (uint32_t)i;
        }
        bs.fa_status = BR_FA_OBSERVED; bs.fa_have_snap = 1; bs.fa_valid_ms = prt_now_ms();
        n = build_json(&bs, out, sizeof out);
        CK(n > 0 && n < BRIDGE_TX_BUF, "line with a full four_arm block fits BRIDGE_TX_BUF");
        CK(strstr(out, "\"zone\":\"RED\"") && strstr(out, "\"zone\":\"BLUE\"") && strstr(out, "\"zone\":\"GREEN\"") && strstr(out, "\"zone\":\"YELLOW\""), "all four zones carried independently");
        CK(strstr(out, "\"lane_ids\":[10,20]") && strstr(out, "\"lane_ids\":[13,23]") && strstr(out, "\"cargo_ids\":[30]") && strstr(out, "\"cargo_ids\":[33]"), "per-zone lane and cargo package ids preserved in the JSON line");
    }
    /* ---- manager-query health (component 9): failures are counted and observable, never silent ---- */
    memset(&bs, 0, sizeof bs);
    n = build_json(&bs, out, sizeof out);
    CK(strstr(out, "\"manager_query\":{\"fail_total\":0,\"consecutive\":0,\"reconnects\":0,\"last_errno\":0}"), "fresh state: manager_query counters are zero");
    bs.mq_fail_total = 7; bs.mq_fail_consec = 3; bs.mq_reconnects = 2; bs.mq_last_errno = 3;
    n = build_json(&bs, out, sizeof out);
    CK(strstr(out, "\"fail_total\":7,\"consecutive\":3,\"reconnects\":2,\"last_errno\":3"), "failures, consecutive count, reconnects and last errno are reported");
    CK(n > 0 && n < BRIDGE_TX_BUF, "line with manager_query still fits BRIDGE_TX_BUF");
    printf("\nSUMMARY: %d passed, %d failed\n", pass, fail);
    return fail ? 1 : 0;
}

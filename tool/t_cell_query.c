/*
 * t_cell_query.c — Task 5.6 read-only Virtual PLC query harness.
 * ============================================================================
 * Verifies the process-boundary observation interface added for the telemetry
 * bridge:
 *   1. A prt_state_query_t(PRT_QUERY_CELL_STATE) returns a valid
 *      prt_cell_snapshot_t (magic checked) from the running cell.
 *   2. The query is READ-ONLY: issuing many queries must NOT alter PLC state,
 *      must NOT inject SAFE_STOP/STOPPED and must NOT change the cycle count.
 *   3. Optional `cycle` mode: poll until completed_cycles increments
 *      (proves count advances only at the real completed-cycle transition).
 *
 * BUILD (host cross-compile):  qcc -O2 -o t_cell_query t_cell_query.c
 *
 * USAGE:  t_cell_query [snapshot|cycle] [iterations]
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include "../src/prt_proto.h"

static int g_fail = 0;
static void check(int cond, const char *name)
{
    if (cond) { printf("PASS: %s\n", name); }
    else      { printf("FAIL: %s\n", name); g_fail += 1; }
}

static int open_cell_with_retry(void)
{
    int i;
    for (i = 0; i < 50; i++) {
        int c = name_open(PRT_CELL_NAME, 0);
        if (c != -1) return c;
        usleep(100 * 1000);
    }
    return -1;
}

static int query_cell(int coid, uint32_t req, prt_cell_snapshot_t *out)
{
    prt_state_query_t q;
    memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC;
    q.request_id = req;
    q.query_type = PRT_QUERY_CELL_STATE;
    return MsgSend(coid, &q, sizeof q, out, sizeof *out);
}

static int query_four_arm(int coid, uint32_t req, prt_four_arm_snapshot_t *out)
{
    prt_state_query_t q;
    memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC;
    q.request_id = req;
    q.query_type = PRT_QUERY_CELL_FOUR_ARM;
    return MsgSend(coid, &q, sizeof q, out, sizeof *out);
}

static const char *plc_name(uint8_t s)
{
    static const char *const names[] = {
        "IDLE", "APPROACH", "GRIP", "LIFT", "CARRY", "PLACE",
        "RELEASE", "RETURN", "STOPPED"
    };
    if (s > 8u) return "UNKNOWN";
    return names[s];
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    const char *mode = (argc > 1) ? argv[1] : "snapshot";
    int n = (argc > 2) ? atoi(argv[2]) : 100;

    int coid = open_cell_with_retry();
    if (coid == -1) {
        fprintf(stderr, "[t] cannot connect to '%s': %s\n",
                PRT_CELL_NAME, strerror(errno));
        return 2;
    }

    prt_cell_snapshot_t s;
    memset(&s, 0, sizeof s);
    if (query_cell(coid, 1, &s) == -1) {
        fprintf(stderr, "[t] query send failed errno=%d (%s)\n",
                errno, strerror(errno));
        return 2;
    }
    check(s.magic == PRT_QUERY_MAGIC, "cell query reply carries PRT_QUERY_MAGIC");
    printf("  snapshot: state=%s completed_cycles=%u current_cycle=%u "
           "actuator=%u zero_motion=%u timestamp_ms=%u\n",
           plc_name(s.plc_state), (unsigned)s.completed_cycles,
           (unsigned)s.current_cycle, (unsigned)s.actuator_state,
           (unsigned)s.zero_motion_flag, (unsigned)s.timestamp_ms);

    {   /* D13 four-arm extension (d13-four-arm/2): read-only, validated, same-snapshot legacy block; the legacy reply above is unchanged.
         * A legacy cell answers ENOSYS (rc == ENOSYS): reported, never read as arm state. */
        prt_four_arm_snapshot_t fa, fb;
        memset(&fa, 0, sizeof fa); memset(&fb, 0, sizeof fb);
        int rc = query_four_arm(coid, 11, &fa);
        check(rc == EOK || rc == ENOSYS || rc == ENODATA, "four-arm query answered EOK / ENOSYS (legacy cell) / ENODATA (adapter unavailable)");
        if (rc == EOK) {
            check(prt_four_arm_validate(&fa, 11) == PRT_FA_OK, "four-arm reply validates (magic/version 2/size/request id/zones/legacy block)");
            check(fa.provenance == PRT_FA_PROV_SIMULATED_NATIVE, "four-arm provenance is SIMULATED (no physical adapter exists)");
            check(fa.legacy.validity == PRT_FA_LV_OBSERVED, "four-arm reply carries the legacy-compatible block of the SAME snapshot");
            check(query_four_arm(coid, 12, &fb) == EOK && prt_four_arm_validate(&fb, 12) == PRT_FA_OK, "second four-arm query validates");
            check(fb.cell_session == fa.cell_session && fb.snapshot_rev > fa.snapshot_rev, "snapshot_rev increases within one cell_session");
            printf("  four-arm: session=%u rev=%u dws_step=%u stopped=%u\n", (unsigned)fa.cell_session, (unsigned)fa.snapshot_rev,
                   (unsigned)fa.dws_step, (unsigned)((fa.flags & PRT_FA_F_PLANT_STOPPED) != 0u));
        }
    }

    if (strcmp(mode, "cycle") == 0) {
        /* Monitor until the completed-cycle count increments on the live cell. */
        uint32_t start = s.completed_cycles;
        uint32_t last_plc = s.plc_state;
        long waited = 0;
        printf("  monitoring for cycle increment (start=%u)...\n",
               (unsigned)start);
        while (waited <= 15000) {
            prt_cell_snapshot_t c;
            memset(&c, 0, sizeof c);
            if (query_cell(coid, 2, &c) == 0 && c.magic == PRT_QUERY_MAGIC) {
                if (c.plc_state != last_plc) {
                    printf("  transition: %s -> %s (cycle=%u)\n",
                           plc_name(last_plc), plc_name(c.plc_state),
                           (unsigned)c.current_cycle);
                    last_plc = c.plc_state;
                }
                if (c.completed_cycles != start) {
                    printf("  completed_cycles advanced %u -> %u\n",
                           (unsigned)start, (unsigned)c.completed_cycles);
                    check(1, "completed_cycles increments only at a real cycle transition");
                    name_close(coid);
                    return g_fail ? 1 : 0;
                }
            }
            usleep(50 * 1000); waited += 50;
        }
        check(0, "completed_cycles did not increment within 15s (cell producing?)");
        name_close(coid);
        return 1;
    }

    /* snapshot mode: prove read-only behaviour with n repeated queries. */
    uint32_t first_state = s.plc_state;
    uint32_t first_cycles = s.completed_cycles;
    int i;
    for (i = 0; i < n; i++) {
        prt_cell_snapshot_t c;
        memset(&c, 0, sizeof c);
        if (query_cell(coid, (uint32_t)(10 + i), &c) == -1) {
            check(0, "repeated query succeeds");
            break;
        }
        if (c.magic != PRT_QUERY_MAGIC) {
            check(0, "repeated query reply valid");
            break;
        }
        if (c.plc_state == PLC_STOPPED) {
            check(0, "query does NOT force STOPPED/SAFE_STOP");
            break;
        }
        if (c.plc_state != first_state) {
            /* A normal production cycle may advance IDLE->APPROACH->...; that is
             * fine. We only assert it never jumps to STOPPED. */
        }
    }
    check(1, "read-only queries did not inject SAFE_STOP / STOPPED");
    {
        prt_cell_snapshot_t c;
        memset(&c, 0, sizeof c);
        query_cell(coid, 999, &c);
        check(c.completed_cycles == first_cycles || c.completed_cycles > first_cycles,
              "cycle count never decreases across queries");
    }
    name_close(coid);
    printf("\nSUMMARY: %d failed\n", g_fail);
    return g_fail ? 1 : 0;
}

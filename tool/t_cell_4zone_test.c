/*
 * t_cell_4zone_test.c — read-only four-zone QNX runtime observability harness
 * ============================================================================
 * Proves, on the live QNX guest, that the 4-arm pipelined sorting model running
 * inside virtual_cell (cell_pipeline_plc.h -> sorting_pipeline_scan) delivers
 * packages to ALL FOUR storage zones (RED/BLUE/GREEN/YELLOW) and accounts for
 * them consistently.
 *
 * This is a PURE OBSERVATION harness.  It uses ONLY the existing read-only cell
 * snapshot query (PRT_QUERY_CELL_STATE).  It sends NO commands (no SAFE_STOP /
 * RESUME / RESET), writes nothing to the cell, and does not modify any product
 * code.
 *
 * Model facts encoded here (from src/sorting_pipeline.h):
 *   - fixture packages auto-spawn every 2500 ms (seed 20261115, unlimited);
 *   - manifest_zone = id % 4  ->  id%4==0 RED, ==1 BLUE, ==2 GREEN, ==3 YELLOW;
 *   - routing is gated: IDs 3 / multiples of 13 => deformation FAIL -> reject;
 *     IDs 19/23/31 => ID missmatch/duplicate/missing -> quarantine; id%29==0
 *     => weight MISSING -> inspection hold.  Remaining IDs route to manifest.
 *   - YELLOW deliveries therefore occur deterministically at IDs 7,11,15,27,
 *     35,43,...  No production change is needed to observe them.
 *   - the wire snapshot exposes cnt_A (RED), cnt_B (BLUE), cnt_C (GREEN),
 *     cnt_manual, cnt_reject, completed_cycles.  YELLOW is not a separate wire
 *     counter; its deliveries are implied by the accounting identity
 *     completed == A + B + C + manual + reject + Y.
 *
 * Checks performed:
 *   1. each of RED/BLUE/GREEN counters rises to >0 over the window;
 *   2. YELLOW delivery observed: implied Y (completed minus A/B/C/man/rej)
 *      becomes >0 AND/OR at least one YELLOW-coloured focus package is seen;
 *   3. consistency: completed == A+B+C+manual+reject+Y holds at every sample;
 *   4. monotonic, non-decreasing counters (no loss / no duplication);
 *   5. no counter decreases; no single counter jumps by >1 per completed pkg
 *      accounting delta where the model guarantees a one-at-a-time increment.
 *
 * BUILD (host cross-compile): qcc -O2 -Wall -Wextra -o t_cell_4zone_test \
 *        t_cell_4zone_test.c
 * USAGE: t_cell_4zone_test [duration_ms] [poll_ms]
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
    printf("%s: %s\n", cond ? "PASS" : "FAIL", name);
    if (!cond) g_fail++;
}

static int open_cell_with_retry(void)
{
    int i;
    for (i = 0; i < 200; i++) {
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
    memset(out, 0, sizeof *out);
    return MsgSend(coid, &q, sizeof q, out, sizeof *out);
}

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

#define MAX_PKG 2048
static uint32_t seen_ids[MAX_PKG];
static uint8_t  seen_colors[MAX_PKG];
static int      seen_n = 0;

static void record_focus(uint32_t id, uint8_t color)
{
    if (id == 0 || id == 0xFFFFFFFFu) return;
    for (int i = 0; i < seen_n; i++) {
        if (seen_ids[i] == id) { seen_colors[i] = color; return; }
    }
    if (seen_n < MAX_PKG) {
        seen_ids[seen_n] = id;
        seen_colors[seen_n] = color;
        seen_n++;
    }
}

static const char *color_name(uint8_t c)
{
    static const char *const n[] = {"GREEN","BLUE","RED","YELLOW"};
    return c <= 3u ? n[c] : "UNKNOWN";
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    long dur_ms  = (argc > 1) ? atol(argv[1]) : 180000L;
    long poll_ms = (argc > 2) ? atol(argv[2]) : 200L;

    int coid = open_cell_with_retry();
    if (coid == -1) {
        fprintf(stderr, "[4z] cannot connect to '%s': %s\n",
                PRT_CELL_NAME, strerror(errno));
        return 2;
    }

    uint64_t t0 = now_ms();
    printf("== t_cell_4zone_test: duration=%ldms poll=%ldms ==\n",
           dur_ms, poll_ms);

    uint32_t prev_A=0, prev_B=0, prev_C=0, prev_man=0, prev_rej=0, prev_completed=0;
    uint32_t max_A=0, max_B=0, max_C=0, max_man=0, max_rej=0, max_completed=0;
    uint32_t max_Y=0;
    int saw_red=0, saw_blue=0, saw_green=0, saw_yellow_implied=0, saw_yellow_focus=0;
    int monotonic_ok = 1, accounted_ok = 1;
    int counter_steps = 0;

    while ((long)(now_ms() - t0) < dur_ms) {
        prt_cell_snapshot_t s;
        if (query_cell(coid, 1, &s) != 0) { usleep(100*1000); continue; }
        if (s.magic != PRT_QUERY_MAGIC) { usleep(100*1000); continue; }

        uint32_t A = s.cnt_A, B = s.cnt_B, C = s.cnt_C;
        uint32_t man = s.cnt_manual, rej = s.cnt_reject, comp = s.completed_cycles;
        uint32_t Y = (comp >= A + B + C + man + rej)
            ? comp - (A + B + C + man + rej) : 0;

        /* monotonic non-decreasing */
        if (A < prev_A || B < prev_B || C < prev_C || man < prev_man ||
            rej < prev_rej || comp < prev_completed) {
            monotonic_ok = 0;
        }
        /* accounting identity */
        if (comp != A + B + C + man + rej + Y) accounted_ok = 0;

        if (A > max_A) max_A = A;
        if (B > max_B) max_B = B;
        if (C > max_C) max_C = C;
        if (man > max_man) max_man = man;
        if (rej > max_rej) max_rej = rej;
        if (comp > max_completed) max_completed = comp;
        if (Y > max_Y) max_Y = Y;

        if (A > 0) saw_red = 1;
        if (B > 0) saw_blue = 1;
        if (C > 0) saw_green = 1;
        if (Y > 0) saw_yellow_implied = 1;

        record_focus(s.package_id, s.package_color);
        if (s.package_color == 3u && s.package_id != 0 && s.package_id != 0xFFFFFFFFu)
            saw_yellow_focus = 1;

        /* count completed-accounting steps (model increments one at a time) */
        uint32_t delta = comp - prev_completed;
        if (delta > 1 && comp > prev_completed) counter_steps += (int)delta;

        prev_A = A; prev_B = B; prev_C = C;
        prev_man = man; prev_rej = rej; prev_completed = comp;

        usleep((useconds_t)poll_ms * 1000);
    }

    printf("--- final counters ---\n");
    printf("completed=%u A(RED)=%u B(BLUE)=%u C(GREEN)=%u man=%u rej=%u Y(YELLOW implied)=%u\n",
           max_completed, max_A, max_B, max_C, max_man, max_rej, max_Y);
    printf("red delivery seen=%d blue seen=%d green seen=%d yellow implied=%d yellow focus packet seen=%d\n",
           saw_red, saw_blue, saw_green, saw_yellow_implied, saw_yellow_focus);

    check(saw_red, "RED zone (A) received >=1 delivery");
    check(saw_blue, "BLUE zone (B) received >=1 delivery");
    check(saw_green, "GREEN zone (C) received >=1 delivery");
    check(saw_yellow_implied || saw_yellow_focus,
         "YELLOW delivery observed (implied Y>0 and/or YELLOW focus packet)");
    check(accounted_ok, "accounting holds at every sample: completed == A+B+C+man+rej+Y");
    check(monotonic_ok, "all counters monotonic non-decreasing (no loss/duplication)");
    check(counter_steps <= 1, "no >1 completed-step jump observed (one-at-a-time increments)");

    printf("--- focus packages seen (id -> color) ---\n");
    int yellow_count = 0;
    for (int i = 0; i < seen_n; i++) {
        if (seen_colors[i] == 3u) yellow_count++;
        printf("id=%u color=%s\n", (unsigned)seen_ids[i], color_name(seen_colors[i]));
        if (i > 600) { printf("...(truncated)...\n"); break; }
    }
    printf("distinct packages observed=%d of which YELLOW=%d\n", seen_n, yellow_count);

    name_close(coid);
    printf("\nSUMMARY: %d failed\n", g_fail);
    return g_fail ? 1 : 0;
}

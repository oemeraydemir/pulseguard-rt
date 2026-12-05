/* t_lane_contract.c - deterministic lane contract (component 9), MODEL ONLY (host, no IPC, no plant evidence).
 * Complements t_lane_overload.c (which stays active and unchanged).  It does NOT decide the owner question "capacity-1 hand-off
 * register vs bounded queue": it only proves that the EXISTING model never loses, duplicates or overwrites a package and
 * that its accounting is exact under forced back-pressure, repeated overload and recovery.
 * build: gcc -O2 -Wall -Wextra -o /tmp/t_lane_contract tool/t_lane_contract.c        */
#include <stdio.h>
#include <string.h>
#include "../src/sorting_pipeline.h"

static int g_fail = 0, g_n = 0;
#define CK(c, m) do { g_n++; if (!(c)) { g_fail++; printf("FAIL  %s  (line %d)\n", m, __LINE__); } } while (0)

/* The environment (not the lane logic) is made hostile: every AMR is held away from its dock, so no robot can pick and the
 * lanes must fill up and apply back-pressure. */
static void hold_amrs_away(sorting_pipeline_t *p) { for (int z = 0; z < SP_NZONES; z++) { p->amr_state[z] = AMR_RETURNING; p->amr_ms[z] = 0; } }

static void fast_recipe(sorting_pipeline_t *p) { p->recipe.step_dwell_ms = 20; p->recipe.weight_settle_ms = 20; p->spawn_interval_ms = 20; }

static void invariants(sorting_pipeline_t *p, const char *where)
{
    char m[96];
    snprintf(m, sizeof m, "%s: model invariants (identities unique, capacities, conservation)", where);   CK(sorting_pipeline_check(p) == 0, m);
    snprintf(m, sizeof m, "%s: lane accounting (push-pop==depth, peak covers depth, <=cap)", where);        CK(sorting_pipeline_lane_accounting_check(p) == 0, m);
}

static uint32_t total_lane(const sorting_pipeline_t *p) { uint32_t n = 0; for (int z = 0; z < SP_NZONES; z++) n += (uint32_t)p->lane_len[z]; return n; }

int main(void)
{
    /* ---- 1. forced back-pressure: a full lane holds the package on the platform, nothing is overwritten ---- */
    sorting_pipeline_t p; sorting_pipeline_init(&p, 4242u); fast_recipe(&p);
    int reached_cap = 0; uint32_t prev_push[SP_NZONES] = {0}; int prev_len[SP_NZONES] = {0}; uint32_t held_scans = 0;
    for (long i = 0; i < 40000; i++) {
        hold_amrs_away(&p);
        sorting_pipeline_scan(&p, 20, 0);
        for (int z = 0; z < SP_NZONES; z++) {
            CK(p.lane_len[z] <= SP_LANE_CAP, "depth never exceeds capacity");
            CK(p.lane_push_cnt[z] >= prev_push[z], "push counter monotone (never reset or wrapped)");
            if (p.lane_len[z] == SP_LANE_CAP) reached_cap = 1;
            if (prev_len[z] == SP_LANE_CAP && p.lane_push_cnt[z] != prev_push[z]) CK(0, "a lane that was FULL at the previous scan accepted another package (overwrite)");
            prev_push[z] = p.lane_push_cnt[z]; prev_len[z] = p.lane_len[z];
            CK(p.lane_pop_cnt[z] == 0, "no robot pick while every AMR is held away (pop stays 0: nothing vanished from the lane)");
        }
        if (sorting_pipeline_check(&p) != 0 || sorting_pipeline_lane_accounting_check(&p) != 0) { invariants(&p, "back-pressure"); break; }
        { sp_slot_t *d = sp_dws_slot(&p); if (d && p.dws_step == SS_PACKAGE_COMPLETE) held_scans++; }
    }
    invariants(&p, "after forced back-pressure");
    CK(reached_cap, "some lane reached its capacity under forced overload");
    CK(total_lane(&p) <= (uint32_t)(SP_NZONES * SP_LANE_CAP), "total lane occupancy bounded");
    { uint32_t held = 0; for (int i = 0; i < SP_MAX; i++) if (p.slot[i].stage != SPS_FREE) held++;
      CK(p.pkg_id_counter == (p.cnt_manual + p.cnt_reject + p.cnt_zone[0] + p.cnt_zone[1] + p.cnt_zone[2] + p.cnt_zone[3]) + sorting_pipeline_inflight(&p),
         "conservation: every issued id is delivered/terminal or still in flight (none lost)");
      CK(held > 0, "back-pressured packages are still on the belt/platform (held, not dropped)"); }
    (void)held_scans;
    uint32_t peak_after_first[SP_NZONES]; for (int z = 0; z < SP_NZONES; z++) peak_after_first[z] = p.lane_peak_depth[z];
    uint32_t push_before[SP_NZONES], pop_before[SP_NZONES]; for (int z = 0; z < SP_NZONES; z++) { push_before[z] = p.lane_push_cnt[z]; pop_before[z] = p.lane_pop_cnt[z]; }

    /* ---- 2. recovery: once the AMRs are available again every lane drains deterministically; counters keep their history ---- */
    p.spawn_limit = p.pkg_id_counter;       /* stop admitting new packages so the pipeline can run empty */
    for (long i = 0; i < 60000 && total_lane(&p) > 0; i++) {
        sorting_pipeline_scan(&p, 20, 0);
        if (i % 97 == 0) invariants(&p, "drain");
    }
    for (long i = 0; i < 20000; i++) sorting_pipeline_scan(&p, 20, 0);            /* let AMRs finish delivering */
    invariants(&p, "after drain");
    /* Remaining in-flight packages are legitimate ONLY while a terminal buffer is full: the model has no operator action that empties the
     * reject/manual buffer, so a reject-routed package is HELD on the platform (back-pressure) instead of being dropped.  That is the
     * documented 'stay frozen for operator recovery' behaviour, not a lane defect, and it is asserted explicitly. */
    CK(sorting_pipeline_inflight(&p) == 0 || p.rej_len == SP_REJ_CAP || p.man_len == SP_MAN_CAP,
       "pipeline drained after recovery, or the only held packages wait on a FULL terminal buffer (held, never dropped)");
    for (int z = 0; z < SP_NZONES; z++) {
        CK(p.lane_len[z] == 0, "lane empty after recovery");
        CK(p.lane_push_cnt[z] >= push_before[z] && p.lane_pop_cnt[z] >= pop_before[z], "push/pop history kept (not reset by recovery)");
        CK(p.lane_push_cnt[z] == p.lane_pop_cnt[z], "after drain every deposit has a matching removal");
        CK(p.lane_peak_depth[z] >= peak_after_first[z], "peak depth keeps the overload record");
    }

    /* ---- 3. repeated overload cycles: peak is a high-water mark, counters only grow, the model never leaves its envelope ---- */
    { sorting_pipeline_t q; sorting_pipeline_init(&q, 9u); fast_recipe(&q);
      uint32_t last_peak[SP_NZONES] = {0}, last_push[SP_NZONES] = {0};
      for (int cycle = 0; cycle < 3; cycle++) {
          q.spawn_limit = 0;
          for (long i = 0; i < 8000; i++) { hold_amrs_away(&q); sorting_pipeline_scan(&q, 20, 0); if (i % 200 == 0) invariants(&q, "overload cycle"); }
          q.spawn_limit = q.pkg_id_counter;
          for (long i = 0; i < 40000 && total_lane(&q) + sorting_pipeline_inflight(&q) > 0; i++) sorting_pipeline_scan(&q, 20, 0);
          invariants(&q, "cycle end");
          for (int z = 0; z < SP_NZONES; z++) {
              CK(q.lane_peak_depth[z] >= last_peak[z], "peak never decreases across cycles");
              CK(q.lane_push_cnt[z] >= last_push[z], "push counter never decreases across cycles");
              last_peak[z] = q.lane_peak_depth[z]; last_push[z] = q.lane_push_cnt[z];
          }
      }
    }

    /* ---- 4. determinism: same seed + same stimulus => identical lane accounting ---- */
    { sorting_pipeline_t a, b; sorting_pipeline_init(&a, 77u); sorting_pipeline_init(&b, 77u); fast_recipe(&a); fast_recipe(&b);
      for (long i = 0; i < 20000; i++) { if (i % 3000 < 1500) { hold_amrs_away(&a); hold_amrs_away(&b); } sorting_pipeline_scan(&a, 20, 0); sorting_pipeline_scan(&b, 20, 0); }
      CK(memcmp(a.lane_push_cnt, b.lane_push_cnt, sizeof a.lane_push_cnt) == 0 && memcmp(a.lane_pop_cnt, b.lane_pop_cnt, sizeof a.lane_pop_cnt) == 0 &&
         memcmp(a.lane_peak_depth, b.lane_peak_depth, sizeof a.lane_peak_depth) == 0 && memcmp(a.lane_len, b.lane_len, sizeof a.lane_len) == 0 &&
         memcmp(a.lane, b.lane, sizeof a.lane) == 0, "deterministic: two identical runs have identical lane contents and accounting"); }

    /* ---- 5. protective stop freezes the lane: no push, no pop, nothing lost ---- */
    { sorting_pipeline_t s; sorting_pipeline_init(&s, 5u); fast_recipe(&s);
      for (long i = 0; i < 3000; i++) { hold_amrs_away(&s); sorting_pipeline_scan(&s, 20, 0); }
      uint32_t push[SP_NZONES], pop[SP_NZONES]; int len[SP_NZONES];
      for (int z = 0; z < SP_NZONES; z++) { push[z] = s.lane_push_cnt[z]; pop[z] = s.lane_pop_cnt[z]; len[z] = s.lane_len[z]; }
      for (long i = 0; i < 500; i++) sorting_pipeline_scan(&s, 20, 1);          /* protective_stop = 1 */
      int frozen = 1; for (int z = 0; z < SP_NZONES; z++) if (push[z] != s.lane_push_cnt[z] || pop[z] != s.lane_pop_cnt[z] || len[z] != s.lane_len[z]) frozen = 0;
      CK(frozen, "protective stop: lane depth and counters frozen");
      invariants(&s, "after protective stop"); }

    /* ---- 6. the checkers themselves catch corruption (negative tests; a checker that cannot fail proves nothing) ---- */
    { sorting_pipeline_t c; sorting_pipeline_init(&c, 1u);
      CK(sorting_pipeline_lane_accounting_check(&c) == 0 && sorting_pipeline_check(&c) == 0, "empty model is consistent");
      c.lane[0][0] = 5; c.lane_len[0] = 1; c.pkg_id_counter = 1;                      /* a package appears in a lane without a counted push */
      CK(sorting_pipeline_lane_accounting_check(&c) == 17, "phantom package (no counted push) detected: code 17");
      c.lane_push_cnt[0] = 1; c.lane_peak_depth[0] = 1;
      CK(sorting_pipeline_lane_accounting_check(&c) == 0, "counted deposit accepted");
      c.lane_pop_cnt[0] = 1;                                                           /* a removal was counted but the package is still there */
      CK(sorting_pipeline_lane_accounting_check(&c) == 17, "uncounted/over-counted removal detected: code 17");
      c.lane_pop_cnt[0] = 0; c.lane_peak_depth[0] = 0;
      CK(sorting_pipeline_lane_accounting_check(&c) == 18, "peak below current depth detected: code 18");
      c.lane_peak_depth[0] = SP_LANE_CAP + 1;
      CK(sorting_pipeline_lane_accounting_check(&c) == 18, "peak above capacity detected: code 18");
      c.lane_peak_depth[0] = 1; c.lane_max_depth[0] = 2;
      CK(sorting_pipeline_lane_accounting_check(&c) == 19, "boundary depth deeper than the any-instant peak detected: code 19");
      c.lane_max_depth[0] = 1; c.lane_len[0] = SP_LANE_CAP + 1;
      CK(sorting_pipeline_lane_accounting_check(&c) == 8, "depth above capacity detected: code 8");
      sorting_pipeline_t d; sorting_pipeline_init(&d, 1u);
      d.lane[0][0] = 5; d.lane[1][0] = 5; d.lane_len[0] = 1; d.lane_len[1] = 1; d.pkg_id_counter = 2;
      CK(sorting_pipeline_check(&d) == 10, "duplicate package identity across two lanes detected: code 10");
      sorting_pipeline_t e; sorting_pipeline_init(&e, 1u); e.lane_len[2] = SP_LANE_CAP + 1;
      CK(sorting_pipeline_check(&e) == 8, "lane over capacity rejected by the model check: code 8");
    }

    printf("\nlane contract (MODEL ONLY, not plant evidence): %s  checks=%d failures=%d\n", g_fail ? "FAIL" : "PASS", g_n, g_fail);
    return g_fail ? 1 : 0;
}

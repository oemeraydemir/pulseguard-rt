/* Host test for src/sorting_pipeline.h — 4-zone AUTONOMOUS STORAGE CELL
 * (HOST_TESTED; not a QNX runtime test). Verifies the two-robot/one-AMR
 * model replaced by a 4-zone cell: per-zone robot -> AMR, cargo lists,
 * manifest routing after explicit inspection PASS, per-vehicle back-pressure,
 * and SAFE_STOP. */
#include <stdio.h>
#include "../src/sorting_pipeline.h"
static int fails, checks;
#define CHECK(c, msg) do { checks++; if (c) printf("PASS  %s\n", msg); else { fails++; printf("FAIL  %s  (line %d)\n", msg, __LINE__); } } while (0)
static void run(sorting_pipeline_t *p, uint32_t ms, int stop) { for (uint32_t t = 0; t < ms; t += 20) sorting_pipeline_scan(p, 20, stop); }
static uint32_t done(const sorting_pipeline_t *p) { uint32_t d = 0; for (int z = 0; z < SP_NZONES; z++) d += p->cnt_zone[z]; return d + p->cnt_manual + p->cnt_reject; }

static int no_double_assign(const sorting_pipeline_t *p)
{
    uint32_t ids[SP_MAX + SP_NZONES * SP_LANE_CAP + SP_MAN_CAP + SP_REJ_CAP + SP_NZONES * SP_AMR_CAP + SP_NZONES];
    int n = 0;
    for (int i = 0; i < SP_MAX; i++) if (p->slot[i].stage != SPS_FREE) ids[n++] = p->slot[i].pkg.id;
    for (int z = 0; z < SP_NZONES; z++) for (int i = 0; i < p->lane_len[z]; i++) ids[n++] = p->lane[z][i];
    for (int i = 0; i < p->man_len; i++) ids[n++] = p->man[i];
    for (int i = 0; i < p->rej_len; i++) ids[n++] = p->rej[i];
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->r_hand[z] != SP_HAND_NONE) ids[n++] = p->r_hand[z];
        for (int i = 0; i < p->amr_cargo_len[z]; i++) ids[n++] = p->amr_cargo[z][i];
    }
    for (int a = 0; a < n; a++) for (int b = a + 1; b < n; b++) if (ids[a] == ids[b]) return 1;
    return 0;
}

int main(void)
{
    /* 1: several packages in flight across zones; unique ids; invariants */
    sorting_pipeline_t p; sorting_pipeline_init(&p, 20261115); p.spawn_interval_ms = 800;
    int max_inflight = 0, max_dws = 0, bad = 0;
    for (int i = 0; i < 4000; i++) {
        sorting_pipeline_scan(&p, 20, 0);
        uint32_t n = sorting_pipeline_inflight(&p); if ((int)n > max_inflight) max_inflight = (int)n;
        int d = 0; for (int k = 0; k < SP_MAX; k++) d += p.slot[k].stage == SPS_DWS;
        if (d > max_dws) max_dws = d;
        if (sorting_pipeline_check(&p)) { bad = sorting_pipeline_check(&p); break; }
    }
    CHECK(max_inflight >= 6, "several packages in flight across the storage cell");
    CHECK(max_dws == 1, "exactly one package on the DWS at most");
    CHECK(!bad, "invariants hold every scan (identity, capacity, one-owner, accounting)");
    CHECK(done(&p) >= 8, "packages complete through the cell");

    /* 2: 4 zones each receive deliveries (R/B/G/Y) */
    {
        sorting_pipeline_init(&p, 11); p.spawn_interval_ms = 500;
        for (int i = 0; i < 120000; i++) { sorting_pipeline_scan(&p, 20, 0); if (sorting_pipeline_check(&p)) break; }
        int all = 1; for (int z = 0; z < SP_NZONES; z++) if (p.cnt_zone[z] == 0) all = 0;
        CHECK(all, "all four storage zones receive at least one delivered package");
    }

    /* 3: a package is never owned by two actors at once (robots, lanes, cargo, buffers) */
    {
        sorting_pipeline_init(&p, 202); p.spawn_interval_ms = 500;
        int bad2 = 0;
        for (int i = 0; i < 60000; i++) {
            sorting_pipeline_scan(&p, 20, 0);
            if (no_double_assign(&p)) { bad2 = 1; break; }
            if (sorting_pipeline_check(&p)) { bad2 = 1; break; }
        }
        CHECK(!bad2, "no package is ever owned by two actors at once");
    }

    /* 4: each robot holds at most one package and buffers are bounded */
    {
        sorting_pipeline_init(&p, 505); p.spawn_interval_ms = 300;
        int handlers_ok = 1, capbad = 0;
        for (int i = 0; i < 80000; i++) {
            sorting_pipeline_scan(&p, 20, 0);
            int hands = 0; for (int z = 0; z < SP_NZONES; z++) if (p.r_hand[z] != SP_HAND_NONE) hands++;
            if (hands > 4) handlers_ok = 0;
            for (int z = 0; z < SP_NZONES; z++) if (p.lane_len[z] > SP_LANE_CAP || p.amr_cargo_len[z] > SP_AMR_CAP) capbad = 1;
            if (p.man_len > SP_MAN_CAP || p.rej_len > SP_REJ_CAP) capbad = 1;
            if (sorting_pipeline_check(&p)) { capbad = 1; break; }
        }
        CHECK(handlers_ok, "four robots hold at most one package each (4 concurrent max)");
        CHECK(!capbad, "all buffer capacities bounded (lanes, AMR cargo, manual, reject)");
    }

    /* 5: each AMR cycles dock -> load -> depart -> deliver -> return */
    {
        sorting_pipeline_init(&p, 606); p.spawn_interval_ms = 350;
        int saw_load[SP_NZONES] = {0}, saw_deliver[SP_NZONES] = {0}, saw_return[SP_NZONES] = {0};
        for (int i = 0; i < 160000; i++) {
            sorting_pipeline_scan(&p, 20, 0);
            for (int z = 0; z < SP_NZONES; z++) {
                if (p.amr_state[z] == AMR_LOADING) saw_load[z] = 1;
                if (p.amr_state[z] == AMR_DELIVERING) saw_deliver[z] = 1;
                if (p.amr_state[z] == AMR_RETURNING) saw_return[z] = 1;
            }
            if (sorting_pipeline_check(&p)) break;
        }
        int all_ok = 1; for (int z = 0; z < SP_NZONES; z++) if (!(saw_load[z] && saw_deliver[z] && saw_return[z])) all_ok = 0;
        CHECK(all_ok, "each AMR cycles loading -> delivering -> returning");
        CHECK(done(&p) > 0, "AMRs deliver packages to zones (air > 0)");
    }

    /* 6: explicit inspection outcomes are retained by reason in one reject buffer */
    {
        sorting_pipeline_init(&p, 13); p.spawn_interval_ms = 300;
        for (int i = 0; i < 120000; i++) { sorting_pipeline_scan(&p, 20, 0); if (sorting_pipeline_check(&p)) break; }
        CHECK(p.cnt_quality_reject > 0, "simulated failed quality checks reach QUALITY_REJECT");
        CHECK(p.cnt_id_quarantine > 0, "simulated wrong/unknown/duplicate IDs reach traceability quarantine");
        CHECK(p.cnt_inspection_hold > 0, "simulated missing inspection data reaches INSPECTION_HOLD");
        CHECK(p.cnt_reject == p.cnt_quality_reject + p.cnt_id_quarantine +
              p.cnt_inspection_hold + p.cnt_sensor_fault + p.cnt_stale_data +
              p.cnt_resume_reject,
              "shared reject total equals its separate reason counters");
        CHECK(p.cnt_manual == 0,
              "colour/manifest mismatch and missing quality data do not use MANUAL as a shipment route");
    }

    /* 7: back-pressure — a queued package is NOT picked while the AMR is
     * absent; it IS picked once the AMR returns (deterministic check) */
    {
        sorting_pipeline_init(&p, 707); p.spawn_interval_ms = 3000;   /* keep natural spawns out of the way */
        p.lane[0][0] = 777u; p.lane_len[0] = 1;   /* inject one waiting package into zone 0 lane */
        p.amr_state[0] = AMR_NOT_PRESENT; p.amr_ms[0] = 0;
        run(&p, 4000, 0);                          /* 4 s with the AMR away */
        CHECK(p.r_hand[0] == SP_HAND_NONE && p.lane_len[0] == 1,
              "robot does not start picking while its AMR is absent (back-pressure)");
        p.amr_state[0] = AMR_DOCKED; p.amr_ms[0] = 0;   /* AMR arrives */
        run(&p, 20000, 0);
        CHECK(p.r_hand[0] != SP_HAND_NONE || p.amr_cargo_len[0] > 0 || p.cnt_zone[0] > 0,
              "robot loads the queued package once its AMR is back");
    }

    /* 8: SAFE_STOP freezes everything; no auto-resume; nothing dropped */
    {
        sorting_pipeline_init(&p, 99); p.spawn_interval_ms = 900;
        run(&p, 12000, 0);
        /* snapshot everything that must be preserved */
        uint32_t man_before = p.man_len, rej_before = p.rej_len, done_before = done(&p);
        int lane_len_before[SP_NZONES]; for (int z = 0; z < SP_NZONES; z++) lane_len_before[z] = p.lane_len[z];
        int cargo_len_before[SP_NZONES]; for (int z = 0; z < SP_NZONES; z++) cargo_len_before[z] = p.amr_cargo_len[z];
        uint32_t hands_before[SP_NZONES]; for (int z = 0; z < SP_NZONES; z++) hands_before[z] = p.r_hand[z];
        uint8_t amr_before[SP_NZONES]; for (int z = 0; z < SP_NZONES; z++) amr_before[z] = p.amr_state[z];
        uint32_t steps_before[SP_NZONES]; for (int z = 0; z < SP_NZONES; z++) steps_before[z] = p.r_step[z];
        run(&p, 30000, 1);
        int same = p.man_len == man_before && p.rej_len == rej_before && done(&p) == done_before;
        for (int z = 0; z < SP_NZONES; z++)
            same = same && p.lane_len[z] == lane_len_before[z] && p.amr_cargo_len[z] == cargo_len_before[z]
                  && p.r_hand[z] == hands_before[z] && p.amr_state[z] == amr_before[z] && p.r_step[z] == steps_before[z];
        CHECK(same, "frozen: lanes, robot hands, AMR cargo/states, buffers, counters unchanged for 30 s");
        run(&p, 5000, 0);
        /* after the stop input drops, still frozen (no auto-resume) */
        int still_frozen = p.stopped == 1;
        for (int z = 0; z < SP_NZONES; z++)
            still_frozen = still_frozen && p.lane_len[z] == lane_len_before[z] && p.amr_cargo_len[z] == cargo_len_before[z];
        CHECK(still_frozen, "no motion and no auto-resume when stop input drops without accepted RESUME");
    }

    /* 9: resume policy — held robot packages route to MANUAL under same id, counted once */
    {
        sorting_pipeline_init(&p, 5); p.spawn_interval_ms = 500;
        int got_hand = 0;
        for (int i = 0; i < 60000 && !got_hand; i++) { sorting_pipeline_scan(&p, 20, 0); for (int z = 0; z < SP_NZONES; z++) if (p.r_hand[z] != SP_HAND_NONE) got_hand = 1; }
        CHECK(got_hand, "reached a state with a package in a robot hand");
        uint32_t done_before = done(&p);
        run(&p, 100, 1);
        CHECK(sorting_pipeline_resume(&p) == 1 && p.stopped == 0, "resume accepted only through sorting_pipeline_resume()");
        CHECK(sorting_pipeline_resume(&p) == 0, "second resume is a no-op");
        run(&p, 3000, 0);
        CHECK(p.cnt_interrupted >= 1 && done(&p) >= done_before + 1,
              "held packages resolved to a terminal buffer (same ids), counted once");
        CHECK(sorting_pipeline_check(&p) == 0, "invariants hold after resume");
    }

    /* 10: soak with random protective stops and resumes across 4 zones */
    {
        int soak_ok = 1; uint32_t rnd = 2463534242u; uint32_t stops = 0, resumes = 0;
        for (uint32_t seed = 11; seed < 16 && soak_ok; seed++) {
            sorting_pipeline_init(&p, seed); p.spawn_interval_ms = 600;
            for (int i = 0; i < 80000 && soak_ok; i++) {
                rnd ^= rnd << 13; rnd ^= rnd >> 17; rnd ^= rnd << 5;
                uint32_t r = rnd % 1000; int stop = p.stopped;
                if (!p.stopped && r < 3) { stop = 1; stops++; }
                if (p.stopped && r < 40) { sorting_pipeline_scan(&p, 20, 1); if (sorting_pipeline_resume(&p)) resumes++; stop = 0; }
                sorting_pipeline_scan(&p, 20, stop);
                if (sorting_pipeline_check(&p)) { soak_ok = 0; printf("soak invariant %d seed %u step %d\n", sorting_pipeline_check(&p), seed, i); }
                if (no_double_assign(&p)) { soak_ok = 0; printf("soak double-assign seed %u step %d\n", seed, i); }
            }
        }
        CHECK(soak_ok && stops > 40 && resumes > 40, "soak 5x80k scans with random stops/resumes: invariants never violated");
    }

    /* Component 2 regression: 400 seeds x 3000 scans with VARIABLE scan period (1..200 ms), random spawn/dwell/settle and random
     * protective stops.  Deterministic (own xorshift, no libc rand).  After EVERY scan: sorting_pipeline_check() == 0 (capacities,
     * unique identities across slots/lanes/hands/AMRs, counters) and per lane push - pop == depth (no silent loss, no overflow). */
    {
        long viol = 0, scans = 0; int stops_seen = 0;
        for (uint32_t seed = 1; seed <= 400 && !viol; seed++) {
            uint32_t x = seed * 2654435761u + 1u;
#define XR() (x ^= x << 13, x ^= x >> 17, x ^= x << 5, x)
            sorting_pipeline_t p; sorting_pipeline_init(&p, seed);
            p.spawn_interval_ms = 20 + XR() % 3000u; p.recipe.step_dwell_ms = (uint16_t)(20 + XR() % 400u); p.recipe.weight_settle_ms = (uint16_t)(20 + XR() % 400u);
            int stop = 0, hold = 0;
            for (long i = 0; i < 3000; i++) {
                if (hold-- <= 0) { stop = (XR() % 4u == 0); hold = (int)(1 + XR() % 60u); }
                if (stop) stops_seen++;
                uint32_t dt = (XR() % 10u == 0) ? 1u + XR() % 200u : 20u;
                sorting_pipeline_scan(&p, dt, stop); scans++;
                if (sorting_pipeline_check(&p) != 0) { viol++; printf("violation seed %u scan %ld check=%d\n", seed, i, sorting_pipeline_check(&p)); break; }
                for (int z = 0; z < SP_NZONES; z++) if ((int)(p.lane_push_cnt[z] - p.lane_pop_cnt[z]) != p.lane_len[z]) { viol++; break; }
            }
#undef XR
        }
        CHECK(viol == 0 && scans >= 1000000 && stops_seen > 100000, "400-seed variable-dt stress with random stops: no invariant, capacity, identity or push/pop violation");
    }
    /* Negative controls: the detectors MUST fire on a deliberately corrupted model (a check that cannot fail proves nothing). */
    {
        sorting_pipeline_t p; sorting_pipeline_init(&p, 5u);
        for (int i = 0; i < 4000; i++) sorting_pipeline_scan(&p, 20, 0);
        CHECK(sorting_pipeline_check(&p) == 0, "control baseline: healthy model passes the checker");
        sorting_pipeline_t d = p; d.lane[0][0] = 77u; d.lane[0][1] = 77u; d.lane_len[0] = 2;
        CHECK(sorting_pipeline_check(&d) != 0, "negative control: a duplicated package identity in a lane is detected");
        sorting_pipeline_t o = p; o.lane_len[1] = SP_LANE_CAP + 1;
        CHECK(sorting_pipeline_check(&o) != 0, "negative control: lane depth above capacity is detected");
        sorting_pipeline_t k = p; k.lane_len[2] = 1; k.lane[2][0] = 4242u; /* depth without a matching push */
        CHECK((int)(k.lane_push_cnt[2] - k.lane_pop_cnt[2]) != k.lane_len[2], "negative control: a package that appears without a counted push breaks push-pop accounting");
    }

    printf("RESULT checks=%d fails=%d\n", checks, fails);
    return fails ? 1 : 0;
}

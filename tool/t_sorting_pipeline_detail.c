/*
 * t_sorting_pipeline_detail.c — targeted deterministic tests for the 4-zone
 * sorting_pipeline model that the existing t_sorting_pipeline.c does not
 * pin down: explicit inspection-decision table, single-location occupancy checks,
 * HAND->CARGO ownership transfer, lane-capacity back-pressure (package held at
 * DWS, never lost), shared reject reasons/counters and reject-buffer fallback.
 *
 * HOST TEST ONLY (not a QNX runtime test). Uses C99 language features.
 * No production source is modified; this test only reads the header-inline API.
 */
#include <stdio.h>
#include <string.h>
#include "../src/sorting_pipeline.h"

static int checks, fails;
#define CK(c, m) do { checks++; if (c) printf("PASS  %s\n", m); else { fails++; printf("FAIL  %s (line %d)\n", m, __LINE__); } } while (0)

static void run(sorting_pipeline_t *p, uint32_t ms, int stop)
{
    for (uint32_t t = 0; t < ms; t += 20) sorting_pipeline_scan(p, 20, stop);
}

static void disable_spawns(sorting_pipeline_t *p)
{
    p->spawn_limit = 1;
    p->pkg_id_counter = 1;
}

/* Suppress natural spawns while keeping pkg_id_counter == completed+inflight.
 * disable_spawns() fakes one already-issued ID and must NOT be used in tests
 * that call sorting_pipeline_check() on manually admitted packages. */
static void suppress_spawns(sorting_pipeline_t *p)
{
    p->spawn_limit = 1;
    p->spawn_interval_ms = 0xFFFFFFFFu;
}

/* Make a package whose model ID and manifest target are explicit. */
static package_t mk_pkg(uint32_t id, uint8_t mz)
{
    package_t pk; memset(&pk, 0, sizeof pk);
    pk.id = id;
    pk.length_cm = 30; pk.width_cm = 20; pk.height_cm = 15; pk.weight_g = 1000;
    pk.measurement_status = MEAS_STATUS_MEASURED;
    pk.processing_status = PROC_IN_PROGRESS;
    pk.color = sp_zone_canon[mz];   /* canonical label for the manifest zone */
    return pk;
}

static sp_sensor_bundle_t mk_bundle(uint32_t id, sp_sensor_status_t weight,
        sp_sensor_status_t deformation, uint32_t observed_id, uint64_t now_ms)
{
    sp_sensor_bundle_t b;
    uint32_t seq = id + 1u;
    memset(&b, 0, sizeof b);
    b.package_id = id;
    sp_sensor_result_set(&b.id, id, seq, now_ms,
        observed_id == SP_OBSERVED_ID_UNKNOWN ? SP_SENSOR_MISSING : SP_SENSOR_PASS,
        SP_SENSOR_SOURCE_SIMULATED, observed_id != SP_OBSERVED_ID_UNKNOWN,
        observed_id, SP_SENSOR_UNIT_PACKAGE_ID);
    sp_sensor_result_set(&b.weight, id, seq, now_ms, weight,
        SP_SENSOR_SOURCE_SIMULATED, weight == SP_SENSOR_PASS,
        1000, SP_SENSOR_UNIT_GRAM);
    sp_sensor_result_set(&b.deformation, id, seq, now_ms, deformation,
        SP_SENSOR_SOURCE_SIMULATED, 0, 0, SP_SENSOR_UNIT_NONE);
    return b;
}

static int fail_sensor_read(void *context, uint32_t package_id,
        const package_t *package, uint8_t manifest_zone, uint64_t now_ms,
        sp_sensor_bundle_t *result)
{
    (void)context; (void)package_id; (void)package;
    (void)manifest_zone; (void)now_ms; (void)result;
    return -1;
}

/* ------------------------------------------------------------------ route - */
static void test_route_table(void)
{
    sorting_pipeline_t p;
    sorting_pipeline_init(&p, 1);
    CK(sp_check_observed_id(19u, SP_OBSERVED_ID_UNKNOWN) == SP_ID_UNKNOWN,
       "unknown scan ID is detected");
    CK(sp_check_observed_id(19u, 20u) == SP_ID_MISMATCH,
       "unexpected forward ID is detected as mismatch");
    CK(sp_check_observed_id(23u, 22u) == SP_ID_DUPLICATE,
       "previous ID scan is detected as duplicate");

    /* A PASS on every explicit check routes to the manifest regardless of label. */
    for (int z = 0; z < SP_NZONES; z++) {
        sp_slot_t s; memset(&s, 0, sizeof s);
        s.pkg = mk_pkg(1000u + (uint32_t)z, (uint8_t)z);
        s.manifest_zone = (uint8_t)z;
        s.observed_id = s.pkg.id;
        s.id_check = SP_ID_PASS;
        s.weight_check = SP_CHECK_PASS;
        s.deformation_check = SP_CHECK_PASS;
        sp_route_t r = sp_decide_route(&p, &s);
        CK(r == (sp_route_t)z, "all-PASS package routes to its manifest target");
    }
    /* A colour mismatch is not a quality check and cannot change the manifest target. */
    {
        sp_slot_t s; memset(&s, 0, sizeof s);
        s.pkg = mk_pkg(2000u, 0);
        s.pkg.color = sp_zone_canon[1];
        s.manifest_zone = ZONE_R;
        s.observed_id = s.pkg.id;
        s.id_check = SP_ID_PASS;
        s.weight_check = SP_CHECK_PASS;
        s.deformation_check = SP_CHECK_PASS;
        CK(sp_decide_route(&p, &s) == SP_RT_ZONE_R,
           "colour mismatch leaves shipment target at manifest zone");
    }
    /* Yellow weight PASS + deformation FAIL is a quality reject. */
    {
        sp_slot_t s; memset(&s, 0, sizeof s);
        s.pkg = mk_pkg(3u, ZONE_Y);
        s.pkg.color = PKG_COLOR_YELLOW;
        s.manifest_zone = ZONE_Y;
        s.observed_id = s.pkg.id;
        s.id_check = SP_ID_PASS;
        s.weight_check = SP_CHECK_PASS;
        s.deformation_check = SP_CHECK_FAIL;
        CK(sp_decide_route(&p, &s) == SP_RT_REJECT &&
           sp_reject_reason_for(&s) == SP_REJ_QUALITY,
           "yellow weight PASS and deformation FAIL is QUALITY_REJECT");
    }

    /* Any non-PASS identity result is quarantined before zone routing. */
    {
        const uint8_t states[] = {SP_ID_UNKNOWN, SP_ID_MISMATCH, SP_ID_DUPLICATE};
        for (unsigned i = 0; i < sizeof states / sizeof states[0]; i++) {
            sp_slot_t s; memset(&s, 0, sizeof s);
            s.pkg = mk_pkg(2003u + i, ZONE_Y);
            s.manifest_zone = ZONE_Y;
            s.observed_id = states[i] == SP_ID_UNKNOWN ? SP_OBSERVED_ID_UNKNOWN
                : states[i] == SP_ID_MISMATCH ? s.pkg.id + 1u : s.pkg.id - 1u;
            s.id_check = states[i];
            s.weight_check = SP_CHECK_PASS;
            s.deformation_check = SP_CHECK_PASS;
            CK(sp_decide_route(&p, &s) == SP_RT_REJECT &&
               sp_reject_reason_for(&s) == SP_REJ_ID_TRACEABILITY,
               "unknown/wrong/duplicate ID is ID_TRACEABILITY_QUARANTINE");
        }
    }

    /* Missing any required check must hold, never pass. */
    {
        sp_slot_t s; memset(&s, 0, sizeof s);
        s.pkg = mk_pkg(2006u, ZONE_G);
        s.manifest_zone = ZONE_G;
        s.observed_id = s.pkg.id;
        s.id_check = SP_ID_PASS;
        s.weight_check = SP_CHECK_PASS;
        s.deformation_check = SP_CHECK_MISSING;
        CK(sp_decide_route(&p, &s) == SP_RT_REJECT &&
           sp_reject_reason_for(&s) == SP_REJ_INSPECTION_HOLD,
           "missing deformation data is INSPECTION_HOLD, never PASS");
    }
}

/* ------------------------------------------------------------ occupancy - */
static int snapshot_has_dup_location(const sorting_pipeline_t *p)
{
    /* aggregate (id,loc) pairs across belt slots, lanes, hands, cargo, buffers */
    uint32_t ids[SP_MAX + SP_NZONES * SP_LANE_CAP + SP_MAN_CAP + SP_REJ_CAP +
                 SP_NZONES * SP_AMR_CAP + SP_NZONES];
    uint8_t locs[sizeof ids / sizeof ids[0]];
    int n = 0;
    for (int i = 0; i < SP_MAX; i++)
        if (p->slot[i].stage != SPS_FREE) { ids[n] = p->slot[i].pkg.id; locs[n] = 1; n++; }
    for (int z = 0; z < SP_NZONES; z++)
        for (int i = 0; i < p->lane_len[z]; i++) { ids[n] = p->lane[z][i]; locs[n] = 2; n++; }
    for (int i = 0; i < p->man_len; i++) { ids[n] = p->man[i]; locs[n] = 3; n++; }
    for (int i = 0; i < p->rej_len; i++) { ids[n] = p->rej[i]; locs[n] = 4; n++; }
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->r_hand[z] != SP_HAND_NONE) { ids[n] = p->r_hand[z]; locs[n] = 5; n++; }
        for (int i = 0; i < p->amr_cargo_len[z]; i++) { ids[n] = p->amr_cargo[z][i]; locs[n] = 6; n++; }
    }
    for (int a = 0; a < n; a++)
        for (int b = a + 1; b < n; b++)
            if (ids[a] == ids[b] && locs[a] != locs[b]) return 1;
    return 0;
}

/* Count every authoritative location holding a given model ID (delivered
 * packages are accounted separately via cnt_zone, not stored as an object). */
static int model_id_present(const sorting_pipeline_t *p, uint32_t id)
{
    int n = 0;
    for (int i = 0; i < SP_MAX; i++)
        if (p->slot[i].stage != SPS_FREE && p->slot[i].pkg.id == id) n++;
    for (int z = 0; z < SP_NZONES; z++) {
        for (int i = 0; i < p->lane_len[z]; i++) if (p->lane[z][i] == id) n++;
        if (p->r_hand[z] == id) n++;
        for (int i = 0; i < p->amr_cargo_len[z]; i++) if (p->amr_cargo[z][i] == id) n++;
    }
    for (int i = 0; i < p->man_len; i++) if (p->man[i] == id) n++;
    for (int i = 0; i < p->rej_len; i++) if (p->rej[i] == id) n++;
    return n;
}

static void test_occupancy_transfer(void)
{
    sorting_pipeline_t p; sorting_pipeline_init(&p, 1234); p.spawn_interval_ms = 300;
    unsigned seen_hand[512] = {0};
    unsigned got_transfer = 0, bad = 0;
    for (int i = 0; i < 200000 && !got_transfer; i++) {
        sorting_pipeline_scan(&p, 20, 0);
        if (sorting_pipeline_check(&p)) { bad = 1; break; }
        if (snapshot_has_dup_location(&p)) { bad = 1; break; }
        for (int z = 0; z < SP_NZONES; z++) {
            if (p.r_hand[z] != SP_HAND_NONE && p.r_hand[z] < 512u) seen_hand[p.r_hand[z]] = 1;
            for (int k = 0; k < p.amr_cargo_len[z]; k++) {
                uint32_t id = p.amr_cargo[z][k];
                if (id < 512u && seen_hand[id]) got_transfer = 1;
            }
        }
    }
    CK(!bad, "no duplicate single-location occupancy and invariants across scans");
    CK(got_transfer, "a package that was held in a HAND later appears in an AMR CARGO (ownership transfer)");
}

/* ---------------------------------------------------------- back-pressure - */
static void test_lane_backpressure(void)
{
    sorting_pipeline_t p; sorting_pipeline_init(&p, 7); disable_spawns(&p);
    uint32_t counter_before = p.pkg_id_counter;
    /* fill zone 0 lane to capacity */
    for (int i = 0; i < SP_LANE_CAP; i++) p.lane[0][i] = 4000u + (uint32_t)i;
    p.lane_len[0] = SP_LANE_CAP;

    /* place a package on the DWS at ROUTE_SELECTION, ready to route to zone 0 */
    sp_slot_t *s = &p.slot[0];
    memset(s, 0, sizeof *s);
    s->stage = SPS_DWS; s->pkg = mk_pkg(999u, 0);
    s->x_mm = SP_DWS_X; s->manifest_zone = 0;
    s->observed_id = s->pkg.id; s->id_check = SP_ID_PASS;
    s->weight_check = SP_CHECK_PASS; s->deformation_check = SP_CHECK_PASS;
    p.dws_step = SS_ROUTE_SELECTION; p.dws_ms = 0;

    run(&p, 400, 0);
    CK(p.slot[0].stage == SPS_DWS && p.lane_len[0] == SP_LANE_CAP && p.pkg_id_counter == counter_before,
       "lane-full back-pressure holds the package on the DWS (not lost, not duplicated)");

    /* free one lane slot -> package should move into the lane */
    p.lane_len[0]--;
    run(&p, 400, 0);
    CK(p.lane_len[0] == SP_LANE_CAP, "package proceeds into the lane once capacity frees");
    CK(p.slot[0].stage == SPS_FREE, "DWS slot released after routing into the lane");
}

/* ----- shared reject reasons and full-buffer back-pressure ---------------- */
static void test_reject_route_and_backpressure(void)
{
    sorting_pipeline_t p; sorting_pipeline_init(&p, 2); disable_spawns(&p);
    p.recipe.step_dwell_ms = 20;
    p.pkg_id_counter = 4;
    for (int i = 0; i < SP_REJ_CAP; i++) {
        p.rej[i] = 6000u + (uint32_t)i;
        p.rej_reason[i] = SP_REJ_QUALITY;
    }
    p.rej_len = SP_REJ_CAP;
    p.cnt_reject = p.cnt_quality_reject = SP_REJ_CAP;
    p.completed_cycles = SP_REJ_CAP;

    sp_slot_t *s = &p.slot[0];
    memset(s, 0, sizeof *s);
    s->stage = SPS_DWS; s->pkg = mk_pkg(3u, ZONE_Y); s->pkg.color = PKG_COLOR_YELLOW;
    s->x_mm = SP_DWS_X; s->manifest_zone = ZONE_Y;
    s->observed_id = 3u; s->id_check = SP_ID_PASS;
    s->weight_check = SP_CHECK_PASS; s->deformation_check = SP_CHECK_FAIL;
    s->sensor_results_present = 1u;
    s->sensors = mk_bundle(3u, SP_SENSOR_PASS, SP_SENSOR_FAIL, 3u, 0u);
    s->sensors.id.valid_until_ms = 40u;
    s->sensors.weight.valid_until_ms = 40u;
    s->sensors.deformation.valid_until_ms = 40u;
    p.dws_step = SS_ROUTE_SELECTION; p.dws_ms = 0;
    run(&p, 1000, 0);
    CK(p.slot[0].stage == SPS_DWS && p.slot[0].pkg.id == 3u,
       "full shared reject buffer holds the failed package at DWS under the same ID");
    CK(p.slot[0].decision_made && p.slot[0].decision_reason == SP_REJ_QUALITY &&
       p.slot[0].decision_time_ms == 20u,
       "first route decision and reason stay latched while reject back-pressure lets samples age");
    int no_alternate_route = p.man_len == 0 && p.cnt_manual == 0;
    for (int z = 0; z < SP_NZONES; z++)
        no_alternate_route = no_alternate_route && p.lane_len[z] == 0 &&
            p.r_hand[z] == SP_HAND_NONE && p.amr_cargo_len[z] == 0;
    CK(no_alternate_route,
       "reject back-pressure never redirects the package to MANUAL, a zone, or an AMR");
    CK(p.cnt_reject == SP_REJ_CAP && p.cnt_quality_reject == SP_REJ_CAP &&
       p.completed_cycles == SP_REJ_CAP,
       "full reject buffer does not prematurely count or complete the package");

    p.rej_len--;
    run(&p, 400, 0);
    CK(p.slot[0].stage == SPS_FREE && p.rej_len == SP_REJ_CAP &&
       p.rej[SP_REJ_CAP - 1] == 3u,
       "package enters the shared reject buffer when capacity frees, same ID");
    CK(p.rej_reason[SP_REJ_CAP - 1] == SP_REJ_QUALITY &&
       p.cnt_reject == SP_REJ_CAP + 1 && p.cnt_quality_reject == SP_REJ_CAP + 1 &&
       p.cnt_id_quarantine == 0 && p.cnt_inspection_hold == 0,
       "quality reason and category counter are retained independently");
    CK(p.completed_cycles == SP_REJ_CAP + 1 && p.cnt_manual == 0,
       "rejected package is counted once and not credited to MANUAL");
}

/* -------------------------------------------------- resume buffer fallback - */
static void test_resume_fallback(void)
{
    sorting_pipeline_t p; sorting_pipeline_init(&p, 9);
    for (int i = 0; i < SP_MAN_CAP; i++) p.man[i] = 5000u + (uint32_t)i;
    p.man_len = SP_MAN_CAP;
    for (int i = 0; i < SP_REJ_CAP; i++) p.rej[i] = 6000u + (uint32_t)i;
    p.rej_len = SP_REJ_CAP;
    p.stopped = 1;
    p.r_hand[2] = 42u; p.r_step[2] = SS_ROBOT_TRANSFER;

    int rc = sorting_pipeline_resume(&p);
    CK(rc == 0 && p.stopped == 1 && p.r_hand[2] == 42u,
       "resume with manual and reject full stays frozen; held package is never dropped");

    /* With manual capacity available, resume resolves the held package there. */
    sorting_pipeline_init(&p, 9);
    for (int i = 0; i < SP_MAN_CAP; i++) p.man[i] = 5000u + (uint32_t)i;
    p.man_len = SP_MAN_CAP - 1;
    for (int i = 0; i < SP_REJ_CAP; i++) p.rej[i] = 6000u + (uint32_t)i;
    p.rej_len = SP_REJ_CAP;
    p.stopped = 1;
    p.r_hand[2] = 42u; p.r_step[2] = SS_ROBOT_TRANSFER;

    rc = sorting_pipeline_resume(&p);
    CK(rc == 1 && p.stopped == 0, "resume accepted after a manual slot frees");
    CK(p.man_len == SP_MAN_CAP && p.man[SP_MAN_CAP - 1] == 42u, "held package resolved to MANUAL under same id");
    CK(p.cnt_interrupted == 1 && p.cnt_manual == 1, "interrupted and manual counters incremented once");
}

/* ------------------- explicit SIMULATED inspection results in real flow ---- *
 * sp_admit_fixture_package() can emit weight PASS/MISSING but never FAIL
 * (sorting_pipeline.h:223-227). The public admission API accepts an explicit
 * simulated result and stamps evidence_source=SP_EVIDENCE_SIMULATED; these
 * tests drive THAT API through scan -> DWS -> route -> reject. No physical
 * sensor, PLC, QNX or heartbeat behaviour is claimed.                        */
static void test_weight_fail_real_flow(void)
{
    sorting_pipeline_t p; sorting_pipeline_init(&p, 41); suppress_spawns(&p);
    uint32_t expect_id = p.pkg_id_counter;
    package_t pk = mk_pkg(0u, ZONE_Y);
    CK(sorting_pipeline_admit_checked(&p, pk, expect_id, ZONE_Y,
           SP_CHECK_FAIL, SP_CHECK_PASS) == 1,
       "explicit SIMULATED weight FAIL is admitted through the model API");
    CK(p.slot[0].stage != SPS_FREE && p.slot[0].pkg.id == expect_id &&
       p.slot[0].id_check == SP_ID_PASS &&
       p.slot[0].weight_check == SP_CHECK_FAIL &&
       p.slot[0].deformation_check == SP_CHECK_PASS &&
       p.slot[0].evidence_source == SP_EVIDENCE_SIMULATED,
       "slot retains SIMULATED weight FAIL, not an invented sensor reading");
    for (uint32_t t = 0; t < 60000 && p.rej_len == 0; t += 20)
        sorting_pipeline_scan(&p, 20, 0);
    CK(p.rej_len == 1 && p.rej[0] == expect_id &&
       p.rej_reason[0] == SP_REJ_QUALITY,
       "weight FAIL is detected in the real DWS flow and routed to reject as QUALITY_REJECT");
    CK(p.cnt_quality_reject == 1 && p.cnt_reject == 1 &&
       p.cnt_id_quarantine == 0 && p.cnt_inspection_hold == 0 &&
       p.cnt_manual == 0 && p.completed_cycles == 1,
       "weight FAIL increments only the quality counter and completes once");
    CK(sorting_pipeline_check(&p) == 0 && !snapshot_has_dup_location(&p),
       "weight FAIL flow keeps model invariants and single ownership");
}

static void test_weight_missing_real_flow(void)
{
    sorting_pipeline_t p; sorting_pipeline_init(&p, 42); suppress_spawns(&p);
    uint32_t expect_id = p.pkg_id_counter;
    package_t pk = mk_pkg(0u, ZONE_G);
    CK(sorting_pipeline_admit_checked(&p, pk, expect_id, ZONE_G,
           SP_CHECK_MISSING, SP_CHECK_PASS) == 1,
       "explicit SIMULATED weight MISSING is admitted through the model API");
    CK(p.slot[0].weight_check == SP_CHECK_MISSING &&
       p.slot[0].deformation_check == SP_CHECK_PASS &&
       p.slot[0].evidence_source == SP_EVIDENCE_SIMULATED,
       "weight-only MISSING is isolated (deformation PASS, evidence SIMULATED)");
    for (uint32_t t = 0; t < 60000 && p.rej_len == 0; t += 20)
        sorting_pipeline_scan(&p, 20, 0);
    CK(p.rej_len == 1 && p.rej[0] == expect_id &&
       p.rej_reason[0] == SP_REJ_INSPECTION_HOLD,
       "weight MISSING is detected in the real flow and held as INSPECTION_HOLD");
    CK(p.cnt_inspection_hold == 1 && p.cnt_reject == 1 &&
       p.cnt_quality_reject == 0 && p.cnt_id_quarantine == 0 &&
       p.cnt_manual == 0 && p.completed_cycles == 1,
       "weight MISSING increments only the inspection-hold counter and completes once");
    CK(sorting_pipeline_check(&p) == 0 && !snapshot_has_dup_location(&p),
       "weight MISSING flow keeps model invariants and single ownership");
}

static void test_duplicate_id_real_flow(void)
{
    sorting_pipeline_t p; sorting_pipeline_init(&p, 43); suppress_spawns(&p);
    uint32_t first_id = p.pkg_id_counter;
    package_t good = mk_pkg(0u, ZONE_R);
    CK(sorting_pipeline_admit_checked(&p, good, first_id, ZONE_R,
           SP_CHECK_PASS, SP_CHECK_PASS) == 1,
       "first valid package admitted with its matching observed ID");
    CK(p.slot[0].pkg.id == first_id && p.slot[0].id_check == SP_ID_PASS,
       "first package keeps PASS identity in the model");
    for (uint32_t t = 0; t < 60000 &&
         !(p.slot[0].stage == SPS_FREE && p.dws_step == SS_IDLE); t += 20)
        sorting_pipeline_scan(&p, 20, 0);
    CK(p.slot[0].stage == SPS_FREE && p.dws_step == SS_IDLE &&
       (model_id_present(&p, first_id) || p.cnt_zone[0] > 0),
       "first valid package cleared DWS into the cell before the repeated scan");

    uint32_t second_id = p.pkg_id_counter;
    package_t dup = mk_pkg(0u, ZONE_R);
    CK(sorting_pipeline_admit_checked(&p, dup, first_id, ZONE_R,
           SP_CHECK_PASS, SP_CHECK_PASS) == 1,
       "second package admitted with the previously seen ID");
    CK(second_id == first_id + 1u && p.slot[0].pkg.id == second_id &&
       p.slot[0].id_check == SP_ID_DUPLICATE &&
       p.slot[0].weight_check == SP_CHECK_PASS &&
       p.slot[0].observed_id == first_id,
       "model classifies the repeated scan as DUPLICATE under a new unique model ID");
    for (uint32_t t = 0; t < 60000 && p.cnt_id_quarantine == 0; t += 20)
        sorting_pipeline_scan(&p, 20, 0);
    CK(p.rej_len == 1 && p.rej[0] == second_id &&
       p.rej_reason[0] == SP_REJ_ID_TRACEABILITY,
       "duplicate ID is detected in the real flow and quarantined as ID_TRACEABILITY");
    CK(p.cnt_id_quarantine == 1 && p.cnt_reject == 1 &&
       p.cnt_quality_reject == 0 && p.cnt_inspection_hold == 0 &&
       p.cnt_manual == 0,
       "duplicate ID increments only the traceability quarantine counter");
    sp_package_record_t *record = sp_package_record_for_id(&p, second_id);
    CK(record != 0 && record->decision_reason == SP_REJ_ID_TRACEABILITY &&
       record->observed_id == first_id &&
       record->sensors.id.source == SP_SENSOR_SOURCE_SIMULATED,
       "traceability reason and correlated sensor evidence persist after the DWS slot is released");
    CK(model_id_present(&p, first_id) + (p.cnt_zone[0] > 0 ? 1 : 0) >= 1 &&
       !snapshot_has_dup_location(&p) && sorting_pipeline_check(&p) == 0,
       "original package is neither lost nor duplicated by the quarantine");
}

static void run_bundle_to_reject(sorting_pipeline_t *p, const char *name,
        uint32_t id, sp_sensor_bundle_t *bundle, sp_reject_reason_t expected)
{
    package_t pk = mk_pkg(0u, ZONE_Y);
    CK(sorting_pipeline_admit_sensor_bundle(p, pk, ZONE_Y, bundle) == SP_ADMIT_OK,
       name);
    for (uint32_t t = 0; t < 60000 && p->rej_len == 0; t += 20)
        sorting_pipeline_scan(p, 20, 0);
    CK(p->rej_len == 1 && p->rej[0] == id && p->rej_reason[0] == expected,
       "sensor result fails closed into the expected shared-reject reason");
    CK(p->cnt_zone[ZONE_Y] == 0 && p->amr_total_loaded[ZONE_Y] == 0 &&
       p->amr_delivered[ZONE_Y] == 0,
       "non-PASS sensor result never reaches a zone or AMR");
}

static void test_sensor_fault_stale_and_correlation(void)
{
    sorting_pipeline_t p;
    sp_sensor_bundle_t b;

    sorting_pipeline_init(&p, 51); suppress_spawns(&p);
    b = mk_bundle(0u, SP_SENSOR_FAULT, SP_SENSOR_PASS, 0u, 0u);
    run_bundle_to_reject(&p, "FAULT weight sample is admitted for explicit hold", 0u,
        &b, SP_REJ_SENSOR_FAULT);
    CK(p.cnt_sensor_fault == 1 && p.cnt_quality_reject == 0,
       "sensor FAULT has a separate reject category counter");

    sorting_pipeline_init(&p, 52); suppress_spawns(&p);
    b = mk_bundle(0u, SP_SENSOR_PASS, SP_SENSOR_PASS, 0u, 0u);
    b.weight.valid_until_ms = 20u;
    run_bundle_to_reject(&p, "freshness-limited sample is admitted", 0u,
        &b, SP_REJ_STALE_DATA);
    CK(p.cnt_stale_data == 1 && p.cnt_quality_reject == 0,
       "expired sensor sample has a separate stale-data counter");

    sorting_pipeline_init(&p, 53); suppress_spawns(&p);
    b = mk_bundle(0u, SP_SENSOR_PASS, SP_SENSOR_PASS, 0u, 0u);
    b.weight.package_id = 9u;
    run_bundle_to_reject(&p, "cross-package sensor sample is admitted fail-closed", 0u,
        &b, SP_REJ_INSPECTION_HOLD);
    CK(p.slot[0].stage == SPS_FREE && p.cnt_zone[ZONE_Y] == 0,
       "cross-package inspection result never ships");

    sorting_pipeline_init(&p, 55); suppress_spawns(&p);
    b = mk_bundle(0u, SP_SENSOR_PASS, SP_SENSOR_PASS, 0u, 0u);
    b.package_id = 9u;
    run_bundle_to_reject(&p, "misassociated sensor bundle is retained fail-closed", 0u,
        &b, SP_REJ_ID_TRACEABILITY);
}

static void test_sensor_invalid_injection(void)
{
    /* SC10: four distinct INVALID injections on the weight sample.  Every one must be
     * admitted, classified fail-closed (inspection hold) and never reach a zone or AMR. */
    sorting_pipeline_t p;
    sp_sensor_bundle_t b;

    sorting_pipeline_init(&p, 71); suppress_spawns(&p);
    b = mk_bundle(0u, SP_SENSOR_INVALID, SP_SENSOR_PASS, 0u, 0u);
    run_bundle_to_reject(&p, "INVALID weight status is admitted for explicit hold", 0u,
        &b, SP_REJ_INSPECTION_HOLD);

    sorting_pipeline_init(&p, 72); suppress_spawns(&p);
    b = mk_bundle(0u, SP_SENSOR_PASS, SP_SENSOR_PASS, 0u, 0u);
    b.weight.status = (uint8_t)(SP_SENSOR_INVALID + 5u);
    run_bundle_to_reject(&p, "out-of-range sensor status is treated as INVALID", 0u,
        &b, SP_REJ_INSPECTION_HOLD);

    sorting_pipeline_init(&p, 73); suppress_spawns(&p);
    b = mk_bundle(0u, SP_SENSOR_PASS, SP_SENSOR_PASS, 0u, 0u);
    b.weight.sequence = 0u;
    run_bundle_to_reject(&p, "sample with sequence 0 is treated as INVALID", 0u,
        &b, SP_REJ_INSPECTION_HOLD);

    sorting_pipeline_init(&p, 74); suppress_spawns(&p);
    b = mk_bundle(0u, SP_SENSOR_PASS, SP_SENSOR_PASS, 0u, 0u);
    b.weight.captured_at_ms = 5000u;
    b.weight.valid_until_ms = 10000u;
    run_bundle_to_reject(&p, "sample captured in the future is treated as INVALID", 0u,
        &b, SP_REJ_INSPECTION_HOLD);
    CK(p.slot[0].stage == SPS_FREE && p.cnt_zone[ZONE_Y] == 0,
       "future-timestamped sample never ships to a zone");
}

static void test_duplicate_sensor_bundle_and_zone_flow(void)
{
    sorting_pipeline_t p;
    sorting_pipeline_init(&p, 54); suppress_spawns(&p);
    sp_sensor_bundle_t b = mk_bundle(0u, SP_SENSOR_PASS, SP_SENSOR_PASS, 0u, 0u);
    package_t pk = mk_pkg(0u, ZONE_R);
    CK(sorting_pipeline_admit_sensor_bundle(&p, pk, ZONE_R, &b) == SP_ADMIT_OK,
       "first correlated sensor bundle admits one package");
    CK(sorting_pipeline_admit_sensor_bundle(&p, pk, ZONE_R, &b) == SP_ADMIT_DUPLICATE &&
       p.pkg_id_counter == 1u,
       "replayed sensor bundle cannot create a duplicate package");

    for (int z = 0; z < SP_NZONES; z++) {
        sorting_pipeline_init(&p, 60u + (uint32_t)z); suppress_spawns(&p);
        b = mk_bundle(0u, SP_SENSOR_PASS, SP_SENSOR_PASS, 0u, 0u);
        pk = mk_pkg(0u, (uint8_t)z);
        if (z == ZONE_Y) pk.color = PKG_COLOR_RED; /* colour does not override manifest */
        CK(sorting_pipeline_admit_sensor_bundle(&p, pk, (uint8_t)z, &b) == SP_ADMIT_OK,
           "all-PASS sensor bundle admitted for manifest zone");
        for (uint32_t t = 0; t < 30000 &&
             !p.slot[0].decision_made; t += 20)
            sorting_pipeline_scan(&p, 20, 0);
        CK(p.slot[0].decision_made &&
           p.slot[0].decision_route == (uint8_t)z &&
           p.slot[0].decision_reason == SP_REJ_NONE,
           "all-PASS sensor results route to manifest zone, independent of colour");
    }
}

static void test_adapter_failure_fails_closed(void)
{
    sorting_pipeline_t p;
    sorting_pipeline_init(&p, 56); suppress_spawns(&p);
    sp_sensor_adapter_t adapter;
    adapter.read = fail_sensor_read;
    adapter.context = 0;
    adapter.source = SP_SENSOR_SOURCE_SIMULATED;
    CK(sorting_pipeline_set_sensor_adapter(&p, &adapter) == 0,
       "sensor adapter boundary accepts a configured read-only adapter");
    CK(sp_admit_fixture_package(&p) == 1,
       "adapter read error retains the infeed package with fault samples");
    for (uint32_t t = 0; t < 60000 && p.rej_len == 0; t += 20)
        sorting_pipeline_scan(&p, 20, 0);
    CK(p.rej_len == 1 && p.rej_reason[0] == SP_REJ_SENSOR_FAULT &&
       p.cnt_zone[ZONE_R] == 0 && p.cnt_zone[ZONE_B] == 0 &&
       p.cnt_zone[ZONE_G] == 0 && p.cnt_zone[ZONE_Y] == 0,
       "adapter failure is SENSOR_FAULT_HOLD and never reaches a zone or AMR");
}

int main(void)
{
    test_route_table();
    test_occupancy_transfer();
    test_lane_backpressure();
    test_reject_route_and_backpressure();
    test_resume_fallback();
    test_weight_fail_real_flow();
    test_weight_missing_real_flow();
    test_duplicate_id_real_flow();
    test_sensor_fault_stale_and_correlation();
    test_sensor_invalid_injection();
    test_duplicate_sensor_bundle_and_zone_flow();
    test_adapter_failure_fails_closed();
    printf("RESULT checks=%d fails=%d\n", checks, fails);
    return fails ? 1 : 0;
}

/* trace_gen_pipeline.c - host trace of the AUTHORITATIVE 4-zone pipelined C
 * model for the Godot FIXTURE mode (schema "pipeline-3").
 *
 * The C model (src/sorting_pipeline.h) is the sole production authority. It
 * models: infeed -> DWS (ident/weigh/settle/classify; one package) -> PLC
 * sorter routes to ONE of four storage zones (R/B/G/Y) via a per-zone lane ->
 * per-zone robot loads its zone's AMR -> AMR delivers to zone. Manifest selects
 * the target only; explicit simulated ID, weight, and deformation checks gate
 * shipment. Failed or missing checks enter one shared reject buffer, with their
 * reasons and category counters retained.
 *
 * Each JSON line is a snapshot of the model state, including the model ID,
 * observed ID, simulated checks, decision and reason. The trace is
 * FIXTURE/SIMULATED data; it is not sensor or PLC evidence.
 *
 * The protective stop is a SCENARIO INPUT (freeze + resume), not a simulation
 * of the QNX protective core.
 *
 * BUILD: gcc -O2 -Wall -Wextra -Isrc -o trace_gen_pipeline tool/trace_gen_pipeline.c
 */
#include <stdio.h>
#include "../src/sorting_pipeline.h"

#define SCAN_MS 20u
#define N_PKG   40u

static const char *const COL[] = {"GREEN","BLUE","RED","YELLOW"};
static const char *const CLS[] = {"GREEN_SMALL_LIGHT","BLUE_MEDIUM","RED_LARGE_HEAVY","YELLOW_UNKNOWN_OOS"};
static const char *const ZNAME[] = {"ZONE_R","ZONE_B","ZONE_G","ZONE_Y"};
static const char *const AMRS[] = {"NOT_PRESENT","DOCKING","DOCKED","LOADING","READY_TO_DEPART","DELIVERING","RETURNING"};

typedef struct {
    uint8_t seen, mz, id_check, weight_check, deformation_check;
    uint8_t decision_set, reason;
    uint32_t observed_id;
    uint64_t decision_time_ms;
    sp_sensor_bundle_t sensors;
    sp_route_t decision;
    const char *col, *cls;
    uint16_t l, w, h, wt;
} pkrec_t;
static pkrec_t known[512];   /* indexed by package id (ids are small monotonic) */

static void ensure(uint32_t id)
{
    if (id < 512u && !known[id].seen) {
        known[id].seen = 1;
        known[id].col = "GREEN";
        known[id].cls = "PENDING";
        known[id].observed_id = SP_OBSERVED_ID_UNKNOWN;
        known[id].id_check = SP_ID_UNKNOWN;
        known[id].weight_check = SP_CHECK_MISSING;
        known[id].deformation_check = SP_CHECK_MISSING;
        known[id].decision = SP_RT_MANUAL;
        known[id].reason = SP_REJ_NONE;
        known[id].sensors.package_id = id;
    }
}

static void sync_record(pkrec_t *dst, const sp_package_record_t *src)
{
    if (!src) return;
    dst->mz = src->manifest_zone;
    dst->col = COL[src->pkg.color];
    dst->cls = src->decision_made ? CLS[src->pkg.classification] : "PENDING";
    dst->l = src->pkg.length_cm;
    dst->w = src->pkg.width_cm;
    dst->h = src->pkg.height_cm;
    dst->wt = src->pkg.weight_g;
    dst->observed_id = src->observed_id;
    dst->id_check = src->id_check;
    dst->weight_check = src->weight_check;
    dst->deformation_check = src->deformation_check;
    dst->sensors = src->sensors;
    dst->decision_set = src->decision_made;
    dst->decision = (sp_route_t)src->decision_route;
    dst->reason = (sp_reject_reason_t)src->decision_reason;
    dst->decision_time_ms = src->decision_time_ms;
}

static void emit_sensor(const sp_sensor_result_t *s)
{
    printf("{\"package_id\":%u,\"sequence\":%u,\"timestamp_ms\":%llu,"
           "\"valid_until_ms\":%llu,\"status\":\"%s\",\"source\":\"%s\","
           "\"value\":",
           (unsigned)s->package_id, (unsigned)s->sequence,
           (unsigned long long)s->captured_at_ms,
           (unsigned long long)s->valid_until_ms,
           sp_sensor_status_name(s->status), sp_sensor_source_name(s->source));
    if (s->has_value)
        printf("%lld", (long long)s->value);
    else
        printf("null");
    printf(",\"unit\":\"%s\"}", sp_sensor_unit_name(s->unit));
}

static void emit_package(int *first, uint32_t id, const char *loc, int zone,
        const char *stage, int x_mm, const pkrec_t *r)
{
    printf("%s{\"id\":%u,\"loc\":\"%s\",\"zone\":%d,\"stage\":\"%s\",\"x_mm\":%d,"
           "\"color\":\"%s\",\"l_cm\":%u,\"w_cm\":%u,\"h_cm\":%u,\"weight_g\":%u,"
           "\"class\":\"%s\",\"dest\":\"%s\",\"evidence\":\"%s\","
           "\"sensor_source\":\"%s\",\"observed_id\":",
           *first ? "" : ",", id, loc, zone, stage, x_mm, r->col, r->l, r->w,
           r->h, r->wt, r->cls, ZNAME[r->mz],
           sp_sensor_source_name(r->sensors.id.source),
           sp_sensor_source_name(r->sensors.id.source));
    if (r->observed_id == SP_OBSERVED_ID_UNKNOWN) printf("null");
    else printf("%u", r->observed_id);
    printf(",\"id_check\":\"%s\",\"weight_check\":\"%s\",\"deformation_check\":\"%s\","
           "\"decision\":\"%s\",\"reason\":\"%s\",\"decision_t_ms\":",
           sp_id_check_name(r->id_check), sp_check_name(r->weight_check),
           sp_check_name(r->deformation_check),
           r->decision_set ? sp_route_name(r->decision) : "PENDING",
           sp_reject_reason_name(r->reason));
    if (r->decision_set) printf("%llu", (unsigned long long)r->decision_time_ms);
    else printf("null");
    printf(",\"sensors\":{\"id\":");
    emit_sensor(&r->sensors.id);
    printf(",\"weight\":");
    emit_sensor(&r->sensors.weight);
    printf(",\"deformation\":");
    emit_sensor(&r->sensors.deformation);
    printf("}}");
    *first = 0;
}

static void emit(const sorting_pipeline_t *p, uint32_t t)
{
    printf("{\"schema\":\"pipeline-3\",\"source\":\"FIXTURE\",\"t_ms\":%u,\"stopped\":%s,\"dws_step\":\"%s\",",
           t, p->stopped ? "true" : "false", sorting_step_name(p->dws_step));
    printf("\"completed\":%u,\"manual\":%u,\"reject\":%u,\"quality_reject\":%u,"
           "\"id_quarantine\":%u,\"inspection_hold\":%u,\"sensor_fault\":%u,"
           "\"stale_data\":%u,\"resume_reject\":%u,"
           "\"interrupted\":%u,\"ids\":%u,",
           p->completed_cycles, p->cnt_manual, p->cnt_reject, p->cnt_quality_reject,
           p->cnt_id_quarantine, p->cnt_inspection_hold, p->cnt_sensor_fault,
           p->cnt_stale_data, p->cnt_resume_reject,
           p->cnt_interrupted, p->pkg_id_counter);

    printf("\"packages\":[");
    int first = 1;
    /* belt + DWS slots (the source of full package attributes) */
    for (int i = 0; i < SP_MAX; i++) {
        const sp_slot_t *s = &p->slot[i];
        if (s->stage == SPS_FREE) continue;
        uint32_t id = s->pkg.id; ensure(id);
        pkrec_t *r = &known[id];
        r->mz = s->manifest_zone; r->col = COL[s->pkg.color];
        r->l = s->pkg.length_cm; r->w = s->pkg.width_cm; r->h = s->pkg.height_cm; r->wt = s->pkg.weight_g;
        r->observed_id = s->observed_id; r->id_check = s->id_check;
        r->weight_check = s->weight_check; r->deformation_check = s->deformation_check;
        r->sensors = s->sensors;
        if (s->stage == SPS_DWS && p->dws_step >= SS_CLASSIFICATION) r->cls = CLS[s->pkg.classification];
        if (s->decision_made) {
            r->decision = (sp_route_t)s->decision_route;
            r->reason = s->decision_reason;
            r->decision_time_ms = s->decision_time_ms;
            r->decision_set = 1;
        }
        const char *stg = (s->stage == SPS_DWS) ? "DWS" : "BELT";
        emit_package(&first, id, stg, -1, stg, s->x_mm, r);
    }
    /* per-zone lanes, robot hands, AMR cargo */
    for (int z = 0; z < SP_NZONES; z++) {
        for (int i = 0; i < p->lane_len[z]; i++) {
            uint32_t id = p->lane[z][i]; ensure(id);
            sync_record(&known[id], sp_package_record_find(p, id));
            const pkrec_t *r = &known[id];
            emit_package(&first, id, "LANE", z, "LANE", 0, r);
        }
        if (p->r_hand[z] != SP_HAND_NONE) {
            uint32_t id = p->r_hand[z]; ensure(id);
            sync_record(&known[id], sp_package_record_find(p, id));
            const pkrec_t *r = &known[id];
            emit_package(&first, id, "HAND", z, "HAND", 0, r);
        }
        for (int i = 0; i < p->amr_cargo_len[z]; i++) {
            uint32_t id = p->amr_cargo[z][i]; ensure(id);
            sync_record(&known[id], sp_package_record_find(p, id));
            const pkrec_t *r = &known[id];
            emit_package(&first, id, "CARGO", z, "CARGO", 0, r);
        }
    }
    /* terminal REJECT buffer (stored by ID in the model; emitted here so the
     * reject placement is visible and verifiable, not just a counter).
     * zone=-1; the viewer maps to a reject bin deterministically by id. */
    for (int i = 0; i < p->rej_len; i++) {
        uint32_t id = p->rej[i]; ensure(id); pkrec_t *r = &known[id];
        sync_record(r, sp_package_record_find(p, id));
        emit_package(&first, id, "REJECT", -1, "REJECT", 0, r);
    }
    printf("],");

    printf("\"zones\":{\"cnt\":[%u,%u,%u,%u],\"loaded\":[%u,%u,%u,%u],\"delivered\":[%u,%u,%u,%u],"
           "\"docks\":[%u,%u,%u,%u],\"amr\":[\"%s\",\"%s\",\"%s\",\"%s\"],",
           p->cnt_zone[0], p->cnt_zone[1], p->cnt_zone[2], p->cnt_zone[3],
           p->amr_total_loaded[0], p->amr_total_loaded[1], p->amr_total_loaded[2], p->amr_total_loaded[3],
           p->amr_delivered[0], p->amr_delivered[1], p->amr_delivered[2], p->amr_delivered[3],
           p->amr_docks[0], p->amr_docks[1], p->amr_docks[2], p->amr_docks[3],
           AMRS[p->amr_state[0]], AMRS[p->amr_state[1]], AMRS[p->amr_state[2]], AMRS[p->amr_state[3]]);
    printf("\"rstep\":[\"%s\",\"%s\",\"%s\",\"%s\"]}}\n",
           sorting_step_name(p->r_step[0]), sorting_step_name(p->r_step[1]),
           sorting_step_name(p->r_step[2]), sorting_step_name(p->r_step[3]));
}

/* signature of the model state (to gate emission) */
static uint64_t sigof(const sorting_pipeline_t *p)
{
    uint64_t h = 0;
    h = h * 31u + (uint64_t)p->dws_step;
    h = h * 31u + (uint64_t)(p->stopped ? 1 : 0);
    for (int z = 0; z < SP_NZONES; z++) {
        h = h * 31u + (uint64_t)p->r_step[z];
        h = h * 31u + (uint64_t)p->amr_state[z];
        h = h * 31u + (uint64_t)p->r_hand[z];
        h = h * 31u + (uint64_t)p->amr_cargo_len[z];
        h = h * 31u + (uint64_t)p->lane_len[z];
    }
    h = h * 31u + (uint64_t)p->completed_cycles;
    h = h * 31u + (uint64_t)p->pkg_id_counter;
    return h;
}

int main(void)
{
    sorting_pipeline_t p;
    sorting_pipeline_init(&p, 20261115u);
    p.spawn_interval_ms = 700;
    p.spawn_limit = N_PKG;

    uint32_t t = 0, hold = 0;
    int stop = 0, stop_done = 0, stop2 = 0, stop2_done = 0;

    emit(&p, t);
    while ((p.pkg_id_counter < N_PKG || sorting_pipeline_inflight(&p)) && t < 2400000u) {
        /* scenario stop #1: first robot mid-lift */
        if (!stop_done && !stop) {
            int found = -1;
            for (int z = 0; z < SP_NZONES; z++)
                if (p.r_step[z] == SS_ROBOT_LIFT && p.r_ms[z] >= 100u) { found = z; break; }
            if (found >= 0) stop = 1;
        }
        /* scenario stop #2: another robot mid-lift later */
        if (stop_done && !stop2_done && !stop2) {
            int f2 = -1;
            for (int z = 0; z < SP_NZONES; z++)
                if (p.r_step[z] == SS_ROBOT_LIFT && p.r_ms[z] >= 100u) { f2 = z; break; }
            if (f2 >= 0) stop2 = 1;
        }
        int cur_stop = stop || stop2;
        sorting_pipeline_scan(&p, SCAN_MS, cur_stop);
        t += SCAN_MS;

        if (cur_stop) {
            hold += SCAN_MS;
            if (stop && hold >= 3000u) { stop = 0; stop_done = 1; hold = 0; sorting_pipeline_resume(&p); }
            else if (stop2 && hold >= 3000u) { stop2 = 0; stop2_done = 1; hold = 0; sorting_pipeline_resume(&p); }
        }

        if ((t % 80u) == 0u || cur_stop) emit(&p, t);
    }
    emit(&p, t);

    int rc = sorting_pipeline_check(&p);
    fprintf(stderr, "trace_gen_pipeline: t=%u done=%u inflight=%u check=%d\n",
            t, p.completed_cycles, sorting_pipeline_inflight(&p), rc);
    return rc ? 2 : 0;
}

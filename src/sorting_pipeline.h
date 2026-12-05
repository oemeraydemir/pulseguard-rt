/*
 * sorting_pipeline.h - multi-package production authority (4-zone storage cell).
 * ============================================================================
 * Builds ON sorting_plc.h WITHOUT modifying it: same package_t, recipe,
 * classification, step names. The serial sorting_cell_t stays valid and
 * unchanged; this header adds a PIPELINED model in which several packages are
 * in flight at once across an AUTONOMOUS STORAGE CELL:
 *
 *   infeed -> DWS (ident, weigh, settle, classify; ONE package) ->
 *   PLC sorter routes to ONE of 4 zones (R/B/G/Y) via a buffer lane ->
 *   per-zone robot loads its zone's AMR (approach..verify) ->
 *   AMR (dock/load/depart/deliver/return) carries to the zone.
 *
 * The manifest selects the target zone; neither colour nor manifest proves
 * shipment suitability. A package reaches a zone/AMR only when its simulated
 * identity, weight and deformation checks all PASS. Failed quality goes to
 * the single shared reject buffer; identity failures and missing checks use
 * that same buffer with distinct reasons/counters.
 *
 * Ownership: this model owns package identity, position, measurement,
 * classification, destination, process step and counters. It does NOT own
 * protective state: it only consumes the protective-stop flag handed in by
 * the caller and never clears it. Resume is only accepted via
 * sorting_pipeline_resume(), which the caller invokes after the protective
 * path has accepted a RESUME.
 *
 * Pure integer, deterministic, allocation-free, no I/O or clock.
 * Recipe values are illustrative demo values, not an industrial spec.
 * STATUS: HOST_TESTED only. Not wired into a live QNX factory.
 */
#ifndef SORTING_PIPELINE_H
#define SORTING_PIPELINE_H

#include "sorting_plc.h"
#include "sorting_sensor_adapter.h"

#define SP_MAX          12
#define SP_SENSOR_X     500
#define SP_DWS_X        2000
#define SP_PICK_X       5500
#define SP_GAP_MM       100
#define SP_SPEED_MMS    350
#define SP_PKG_LEN_MM(p) ((int)(p)->length_cm * 10)

typedef enum { SPS_FREE = 0, SPS_BELT, SPS_DWS } sp_stage_t;

#define SP_NZONES   4        /* ZONE_R, ZONE_B, ZONE_G, ZONE_Y */
#define SP_LANE_CAP 8        /* capacity of each per-zone buffer lane */
#define SP_AMR_CAP  6        /* AMR vehicle cargo capacity (packages) */
#define SP_MAN_CAP  10       /* manual inspection buffer */
#define SP_REJ_CAP  10       /* reject buffer */
#define SP_TRACK_CAP (SP_MAX + SP_NZONES * SP_LANE_CAP + SP_NZONES + \
                      SP_NZONES * SP_AMR_CAP + SP_MAN_CAP + SP_REJ_CAP)
#define SP_HAND_NONE 0xFFFFFFFFu  /* sentinel: a robot's hand is empty */
#define SP_OBSERVED_ID_UNKNOWN 0xFFFFFFFFu

typedef enum { ZONE_R = 0, ZONE_B, ZONE_G, ZONE_Y } sp_zone_t;

typedef enum {
    SP_RT_ZONE_R = 0, SP_RT_ZONE_B, SP_RT_ZONE_G, SP_RT_ZONE_Y,
    SP_RT_MANUAL, SP_RT_REJECT
} sp_route_t;

typedef enum {
    SP_CHECK_MISSING = SP_SENSOR_MISSING,
    SP_CHECK_PASS = SP_SENSOR_PASS,
    SP_CHECK_FAIL = SP_SENSOR_FAIL,
    SP_CHECK_FAULT = SP_SENSOR_FAULT,
    SP_CHECK_STALE = SP_SENSOR_STALE,
    SP_CHECK_INVALID = SP_SENSOR_INVALID
} sp_check_t;
typedef enum {
    SP_ID_PASS = 0, SP_ID_UNKNOWN, SP_ID_MISMATCH, SP_ID_DUPLICATE,
    SP_ID_FAULT, SP_ID_STALE, SP_ID_INVALID
} sp_id_check_t;
typedef enum {
    SP_REJ_NONE = 0, SP_REJ_QUALITY, SP_REJ_ID_TRACEABILITY,
    SP_REJ_INSPECTION_HOLD, SP_REJ_SENSOR_FAULT, SP_REJ_STALE_DATA,
    SP_REJ_RESUME_FALLBACK
} sp_reject_reason_t;
typedef enum {
    SP_EVIDENCE_SIMULATED = SP_SENSOR_SOURCE_SIMULATED,
    SP_EVIDENCE_FIXTURE = SP_SENSOR_SOURCE_FIXTURE,
    SP_EVIDENCE_DEVICE = SP_SENSOR_SOURCE_DEVICE
} sp_evidence_source_t;

typedef enum {
    SP_ADMIT_INVALID = -2,
    SP_ADMIT_DUPLICATE = -1,
    SP_ADMIT_BACKPRESSURE = 0,
    SP_ADMIT_OK = 1
} sp_admit_result_t;

typedef enum {
    AMR_NOT_PRESENT = 0, AMR_DOCKING, AMR_DOCKED, AMR_LOADING,
    AMR_READY_TO_DEPART, AMR_DELIVERING, AMR_RETURNING
} sp_amr_state_t;

/* canonical label colour per zone (visual consistency; routing is manifest-based) */
static const uint8_t sp_zone_canon[SP_NZONES] = {
    PKG_COLOR_RED, PKG_COLOR_BLUE, PKG_COLOR_GREEN, PKG_COLOR_YELLOW
};

typedef struct {
    package_t pkg;
    uint8_t   stage;          /* sp_stage_t */
    int32_t   x_mm;           /* belt position of package centre */
    uint8_t   interrupted;    /* stop hit while this package was in flight */
    uint8_t   manifest_zone;  /* sp_zone_t: intended destination from the order/manifest */
    uint32_t  observed_id;    /* scanned ID; pkg.id remains the unique model token */
    uint8_t   id_check;       /* sp_id_check_t */
    uint8_t   weight_check;   /* sp_check_t */
    uint8_t   deformation_check; /* sp_check_t */
    uint8_t   evidence_source; /* sp_evidence_source_t */
    uint8_t   sensor_results_present;
    uint8_t   decision_made;
    uint8_t   decision_route;  /* sp_route_t */
    uint8_t   decision_reason; /* sp_reject_reason_t */
    uint64_t  decision_time_ms;
    sp_sensor_bundle_t sensors;
} sp_slot_t;

/* Bounded metadata ownership follows each model ID after the DWS slot is
 * released, through lane/robot/AMR and terminal reject/manual locations. */
typedef struct {
    uint8_t active;
    uint8_t manifest_zone;
    uint8_t id_check;
    uint8_t weight_check;
    uint8_t deformation_check;
    uint8_t evidence_source;
    uint8_t decision_made;
    uint8_t decision_route;
    uint8_t decision_reason;
    uint32_t id;
    uint32_t observed_id;
    uint64_t decision_time_ms;
    package_t pkg;
    sp_sensor_bundle_t sensors;
} sp_package_record_t;

typedef struct {
    sorting_recipe_t recipe;
    uint32_t seed, pkg_id_counter;
    uint64_t clock_ms;
    uint32_t spawn_interval_ms, spawn_ms;
    uint32_t spawn_limit;                  /* 0 = unlimited */
    uint32_t last_sensor_sequence[SP_SENSOR_KIND_COUNT];
    sp_sensor_adapter_t sensor_adapter;
    sp_slot_t slot[SP_MAX];
    sp_package_record_t record[SP_TRACK_CAP];
    sorting_step_t dws_step;               /* SS_IDLE or SS_PACKAGE_DETECTED..SS_ROUTE_SELECTION */
    uint32_t dws_ms;
    uint8_t  stopped;                      /* mirrors protective_stop input; cleared only by resume */
    uint32_t completed_cycles;
    uint32_t cnt_zone[SP_NZONES];          /* delivered to each storage zone */
    uint32_t cnt_manual, cnt_reject, cnt_interrupted;
    uint32_t cnt_quality_reject, cnt_id_quarantine, cnt_inspection_hold;
    uint32_t cnt_sensor_fault, cnt_stale_data;
    uint32_t cnt_resume_reject;
    uint32_t infeed_blocked;

    /* ---- 4-zone autonomous storage cell (authoritative model) ---- */
    uint32_t lane[SP_NZONES][SP_LANE_CAP]; int lane_len[SP_NZONES]; /* per-zone buffer lanes */
    uint32_t man[SP_MAN_CAP]; int man_len;                          /* manual inspection buffer */
    uint32_t rej[SP_REJ_CAP];                                       /* one shared reject buffer */
    uint8_t rej_reason[SP_REJ_CAP]; int rej_len;                    /* reason parallel to each ID */

    /* per-zone robots (one per zone) */
    uint32_t r_hand[SP_NZONES];            /* package id currently handled (SP_HAND_NONE=none) */
    sorting_step_t r_step[SP_NZONES];      /* robot phase */
    uint32_t r_ms[SP_NZONES];

    /* per-zone AMR vehicles (one per zone) */
    uint8_t  amr_state[SP_NZONES];         /* sp_amr_state_t */
    uint32_t amr_ms[SP_NZONES];
    uint32_t amr_cargo[SP_NZONES][SP_AMR_CAP]; int amr_cargo_len[SP_NZONES];
    uint32_t amr_total_loaded[SP_NZONES];  /* cumulative loaded over all docks */
    uint32_t amr_delivered[SP_NZONES];     /* cumulative delivered to the zone */
    uint32_t amr_docks[SP_NZONES];         /* completed dock/depart cycles */

    /* ---- LANE OCCUPANCY OBSERVABILITY (event counters; purely observational) ----
     * The per-zone lane is a buffer between the DWS platform and the zone robot.
     * Under the production recipe the robot drains it inside the SAME 20 ms scan
     * that the DWS fills it, so lane_len[] reads 0 at every scan boundary and an
     * external sampler can never observe occupancy (proven by t_lane_subsample).
     *
     * These counters record the OCCUPANCY EVENTS instead of relying on boundary
     * sampling, which is what makes lane usage observable at any cadence:
     *   lane_push_cnt[z]     - packages deposited into lane z (DWS route release)
     *   lane_pop_cnt[z]      - packages taken from lane z by the zone robot
     *   lane_peak_depth[z]   - deepest lane_len[z] seen at ANY mutation instant
     *   lane_max_depth[z]    - deepest lane_len[z] seen at a scan boundary only
     *   lane_depth_scans[z]  - scans where lane_len[z] > 0 at the boundary
     *
     * They change NO decision, NO timing and NO scan order: they are incremented
     * beside the existing push/pop and at the existing scan boundary.  A lane that
     * was used without ever being deep at a boundary is reported by
     * push_cnt/pop_cnt, and a lane that genuinely queued is reported by peak_depth.
     *
     * lane_peak_depth and lane_max_depth are deliberately BOTH kept: peak_depth is
     * the physical peak occupancy, max_depth is what an external boundary sampler
     * could ever have seen.  The difference between them is exactly the occupancy
     * that is invisible to polling and visible only to event instrumentation. */
    uint32_t lane_push_cnt[SP_NZONES];
    uint32_t lane_pop_cnt[SP_NZONES];
    uint32_t lane_peak_depth[SP_NZONES];
    uint32_t lane_max_depth[SP_NZONES];
    uint32_t lane_depth_scans[SP_NZONES];
} sorting_pipeline_t;

static inline void sorting_pipeline_init(sorting_pipeline_t *p, uint32_t seed)
{
    memset(p, 0, sizeof *p);
    sorting_recipe_defaults(&p->recipe);
    p->seed = seed; p->spawn_interval_ms = 2500; p->dws_step = SS_IDLE;
    p->sensor_adapter.read = sp_simulated_sensor_read;
    p->sensor_adapter.source = SP_SENSOR_SOURCE_SIMULATED;
    for (int z = 0; z < SP_NZONES; z++) p->r_hand[z] = SP_HAND_NONE;
}

/* Replace the read-only sample provider. A null/unavailable provider is
 * treated as a sensor fault by the model; it is never an implicit PASS. */
static inline int sorting_pipeline_set_sensor_adapter(sorting_pipeline_t *p,
        const sp_sensor_adapter_t *adapter)
{
    if (!p || !adapter || !adapter->read ||
            adapter->source > SP_SENSOR_SOURCE_DEVICE) return -1;
    p->sensor_adapter = *adapter;
    return 0;
}

static inline int sp_half(const sp_slot_t *s) { return SP_PKG_LEN_MM(&s->pkg) / 2; }

static inline sp_slot_t *sp_dws_slot(sorting_pipeline_t *p)
{ for (int i = 0; i < SP_MAX; i++) if (p->slot[i].stage == SPS_DWS) return &p->slot[i]; return 0; }

static inline sp_package_record_t *sp_package_record_for_id(sorting_pipeline_t *p,
        uint32_t id)
{
    for (int i = 0; i < SP_TRACK_CAP; i++)
        if (p->record[i].active && p->record[i].id == id) return &p->record[i];
    return 0;
}

static inline const sp_package_record_t *sp_package_record_find(
        const sorting_pipeline_t *p, uint32_t id)
{
    for (int i = 0; i < SP_TRACK_CAP; i++)
        if (p->record[i].active && p->record[i].id == id) return &p->record[i];
    return 0;
}

static inline void sp_package_record_release(sorting_pipeline_t *p, uint32_t id)
{
    sp_package_record_t *r = sp_package_record_for_id(p, id);
    if (r) memset(r, 0, sizeof *r);
}

/* Same classification as sorting_classify() - reused, not re-implemented. */
static inline pkg_class_t sp_classify(const sorting_recipe_t *r, const package_t *pk)
{
    sorting_cell_t tmp; memset(&tmp, 0, sizeof tmp);
    tmp.recipe = *r; tmp.current = *pk;
    return sorting_classify(&tmp);
}

static inline int sp_infeed_free(const sorting_pipeline_t *p, int len_mm)
{
    for (int i = 0; i < SP_MAX; i++) {
        const sp_slot_t *s = &p->slot[i];
        if (s->stage == SPS_FREE) continue;
        if (s->x_mm - sp_half(s) < len_mm + SP_GAP_MM) return 0;
    }
    return 1;
}

static inline sp_id_check_t sp_check_observed_id(uint32_t expected, uint32_t observed)
{
    if (observed == SP_OBSERVED_ID_UNKNOWN) return SP_ID_UNKNOWN;
    if (observed == expected) return SP_ID_PASS;
    return observed < expected ? SP_ID_DUPLICATE : SP_ID_MISMATCH;
}

static inline void sp_sanitize_sensor_result(sp_sensor_result_t *r,
        uint32_t expected_id, uint64_t now_ms, uint32_t *last_sequence)
{
    if (r->source > SP_SENSOR_SOURCE_DEVICE || r->status > SP_SENSOR_INVALID ||
            r->sequence == 0u || r->package_id != expected_id ||
            r->captured_at_ms > now_ms || r->valid_until_ms < r->captured_at_ms) {
        r->status = SP_SENSOR_INVALID;
    } else if (r->sequence <= *last_sequence) {
        r->status = SP_SENSOR_STALE;
    } else if (now_ms > r->valid_until_ms) {
        r->status = SP_SENSOR_STALE;
    }
    if (r->sequence > *last_sequence) *last_sequence = r->sequence;
}

static inline sp_id_check_t sp_id_check_at(const sp_sensor_result_t *r,
        uint32_t expected, uint64_t now_ms)
{
    uint8_t status = r->status;
    if (r->captured_at_ms > now_ms || r->valid_until_ms < r->captured_at_ms)
        status = SP_SENSOR_INVALID;
    else if (now_ms > r->valid_until_ms)
        status = SP_SENSOR_STALE;
    switch (status) {
    case SP_SENSOR_PASS:
    case SP_SENSOR_FAIL:
        if (!r->has_value || r->unit != SP_SENSOR_UNIT_PACKAGE_ID ||
                r->value < 0 || (uint64_t)r->value > UINT32_MAX)
            return SP_ID_INVALID;
        if ((uint32_t)r->value == SP_OBSERVED_ID_UNKNOWN) return SP_ID_UNKNOWN;
        if (status == SP_SENSOR_FAIL) {
            return (uint32_t)r->value < expected ? SP_ID_DUPLICATE : SP_ID_MISMATCH;
        }
        return sp_check_observed_id(expected, (uint32_t)r->value);
    case SP_SENSOR_MISSING: return SP_ID_UNKNOWN;
    case SP_SENSOR_FAULT: return SP_ID_FAULT;
    case SP_SENSOR_STALE: return SP_ID_STALE;
    default: return SP_ID_INVALID;
    }
}

static inline sp_admit_result_t sorting_pipeline_admit_sensor_bundle(
        sorting_pipeline_t *p, package_t pk, uint8_t manifest_zone,
        const sp_sensor_bundle_t *bundle)
{
    if (!p || !bundle || manifest_zone >= SP_NZONES) return SP_ADMIT_INVALID;
    if (p->stopped) return SP_ADMIT_BACKPRESSURE;
    uint32_t model_id = p->pkg_id_counter;
    if (bundle->package_id < model_id) return SP_ADMIT_DUPLICATE;
    int bundle_correlated = bundle->package_id == model_id;

    int free_i = -1;
    for (int i = 0; i < SP_MAX; i++) if (p->slot[i].stage == SPS_FREE) { free_i = i; break; }
    int record_i = -1;
    for (int i = 0; i < SP_TRACK_CAP; i++)
        if (!p->record[i].active) { record_i = i; break; }
    if (free_i < 0 || record_i < 0 || !sp_infeed_free(p, SP_PKG_LEN_MM(&pk))) {
        p->infeed_blocked++;
        return SP_ADMIT_BACKPRESSURE;
    }

    sp_sensor_bundle_t samples = *bundle;
    if (!bundle_correlated) {
        samples.id.status = SP_SENSOR_INVALID;
        samples.weight.status = SP_SENSOR_INVALID;
        samples.deformation.status = SP_SENSOR_INVALID;
    } else {
        sp_sanitize_sensor_result(&samples.id, model_id, p->clock_ms,
            &p->last_sensor_sequence[SP_SENSOR_KIND_ID]);
        sp_sanitize_sensor_result(&samples.weight, model_id, p->clock_ms,
            &p->last_sensor_sequence[SP_SENSOR_KIND_WEIGHT]);
        sp_sanitize_sensor_result(&samples.deformation, model_id, p->clock_ms,
            &p->last_sensor_sequence[SP_SENSOR_KIND_DEFORMATION]);
    }

    p->pkg_id_counter++;
    pk.id = model_id;
    pk.processing_status = PROC_IN_PROGRESS; pk.current_station = STN_INFEED;
    sp_slot_t *s = &p->slot[free_i]; memset(s, 0, sizeof *s);
    s->pkg = pk; s->stage = SPS_BELT; s->x_mm = SP_PKG_LEN_MM(&pk) / 2;
    s->manifest_zone = manifest_zone;
    s->sensors = samples;
    s->sensor_results_present = 1u;
    s->observed_id = samples.id.has_value && samples.id.value >= 0 &&
        (uint64_t)samples.id.value <= UINT32_MAX
        ? (uint32_t)samples.id.value : SP_OBSERVED_ID_UNKNOWN;
    s->id_check = (uint8_t)sp_id_check_at(&samples.id, model_id, p->clock_ms);
    s->weight_check = samples.weight.status;
    s->deformation_check = samples.deformation.status;
    s->evidence_source = samples.id.source;
    sp_package_record_t *record = &p->record[record_i];
    memset(record, 0, sizeof *record);
    record->active = 1u;
    record->id = model_id;
    record->pkg = pk;
    record->manifest_zone = manifest_zone;
    record->observed_id = s->observed_id;
    record->id_check = s->id_check;
    record->weight_check = s->weight_check;
    record->deformation_check = s->deformation_check;
    record->evidence_source = s->evidence_source;
    record->sensors = samples;
    return SP_ADMIT_OK;
}

static inline void sp_make_legacy_bundle(const sorting_pipeline_t *p,
        uint32_t observed_id, sp_check_t weight, sp_check_t deformation,
        sp_sensor_bundle_t *bundle)
{
    uint32_t id = p->pkg_id_counter;
    uint32_t seq = id == UINT32_MAX ? UINT32_MAX : id + 1u;
    memset(bundle, 0, sizeof *bundle);
    bundle->package_id = id;
    sp_sensor_result_set(&bundle->id, id, seq, p->clock_ms,
        observed_id == SP_OBSERVED_ID_UNKNOWN ? SP_SENSOR_MISSING : SP_SENSOR_PASS,
        SP_SENSOR_SOURCE_SIMULATED, observed_id != SP_OBSERVED_ID_UNKNOWN,
        observed_id, SP_SENSOR_UNIT_PACKAGE_ID);
    sp_sensor_result_set(&bundle->weight, id, seq, p->clock_ms,
        (sp_sensor_status_t)weight, SP_SENSOR_SOURCE_SIMULATED,
        weight == SP_CHECK_PASS, 0, SP_SENSOR_UNIT_GRAM);
    sp_sensor_result_set(&bundle->deformation, id, seq, p->clock_ms,
        (sp_sensor_status_t)deformation, SP_SENSOR_SOURCE_SIMULATED,
        0, 0, SP_SENSOR_UNIT_NONE);
    bundle->id.valid_until_ms = UINT64_MAX;
    bundle->weight.valid_until_ms = UINT64_MAX;
    bundle->deformation.valid_until_ms = UINT64_MAX;
}

/* Compatibility helper for tests and callers that provide explicit statuses.
 * The samples remain SIMULATED because this API has no device provenance input. */
static inline int sorting_pipeline_admit_checked(sorting_pipeline_t *p, package_t pk,
        uint32_t observed_id, uint8_t manifest_zone,
        sp_check_t weight_check, sp_check_t deformation_check)
{
    if (weight_check > SP_CHECK_INVALID || deformation_check > SP_CHECK_INVALID)
        return SP_ADMIT_INVALID;
    sp_sensor_bundle_t bundle;
    sp_make_legacy_bundle(p, observed_id, weight_check, deformation_check, &bundle);
    bundle.weight.value = pk.weight_g;
    bundle.weight.has_value = weight_check == SP_CHECK_PASS ? 1u : 0u;
    return sorting_pipeline_admit_sensor_bundle(p, pk, manifest_zone, &bundle) == SP_ADMIT_OK;
}

/* Without explicit control results, admission is fail-closed: the package
 * remains eligible for routing only after missing checks are supplied. */
static inline int sorting_pipeline_admit(sorting_pipeline_t *p, package_t pk)
{
    uint32_t observed_id = pk.id;
    uint8_t manifest_zone = (uint8_t)(p->pkg_id_counter % SP_NZONES);
    return sorting_pipeline_admit_checked(p, pk, observed_id, manifest_zone,
        SP_CHECK_MISSING, SP_CHECK_MISSING);
}

/* Deterministic FIXTURE inputs only; no physical sensor or PLC is connected.
 * IDs 19/23/31 model mismatched/duplicate/unknown scans. ID 3 is a yellow
 * package with weight PASS and deformation FAIL; ID 29 lacks measurements. */
static inline int sp_admit_fixture_package(sorting_pipeline_t *p)
{
    uint32_t id = p->pkg_id_counter;
    package_t pk = sorting_next_package(id, &p->seed);
    uint8_t manifest_zone = (uint8_t)(id % SP_NZONES);
    pk.color = (pkg_color_t)sp_zone_canon[manifest_zone];
    if (id % 17u == 0u)
        pk.color = (pkg_color_t)sp_zone_canon[(manifest_zone + 1u) % SP_NZONES];
    pk.measurement_status = (id % 29u == 0u) ? MEAS_STATUS_UNKNOWN : MEAS_STATUS_MEASURED;

    sp_sensor_bundle_t samples;
    if (!p->sensor_adapter.read ||
            p->sensor_adapter.read(p->sensor_adapter.context, id, &pk,
                manifest_zone, p->clock_ms, &samples) != 0) {
        memset(&samples, 0, sizeof samples);
        samples.package_id = id;
        uint32_t seq = id == UINT32_MAX ? UINT32_MAX : id + 1u;
        sp_sensor_result_set(&samples.id, id, seq, p->clock_ms,
            SP_SENSOR_FAULT, (sp_sensor_source_t)p->sensor_adapter.source,
            0, 0, SP_SENSOR_UNIT_PACKAGE_ID);
        sp_sensor_result_set(&samples.weight, id, seq, p->clock_ms,
            SP_SENSOR_FAULT, (sp_sensor_source_t)p->sensor_adapter.source,
            0, 0, SP_SENSOR_UNIT_GRAM);
        sp_sensor_result_set(&samples.deformation, id, seq, p->clock_ms,
            SP_SENSOR_FAULT, (sp_sensor_source_t)p->sensor_adapter.source,
            0, 0, SP_SENSOR_UNIT_NONE);
    }
    return sorting_pipeline_admit_sensor_bundle(p, pk, manifest_zone, &samples) == SP_ADMIT_OK;
}

/* ---- destination/route decision at the DWS (after measurement) ---- */
static inline uint8_t sp_sensor_status_at(const sp_sensor_result_t *r,
        uint32_t model_id, uint64_t now_ms)
{
    if (r->status > SP_SENSOR_INVALID || r->source > SP_SENSOR_SOURCE_DEVICE ||
            r->package_id != model_id || r->sequence == 0u ||
            r->captured_at_ms > now_ms || r->valid_until_ms < r->captured_at_ms)
        return SP_SENSOR_INVALID;
    if (now_ms > r->valid_until_ms) return SP_SENSOR_STALE;
    return r->status;
}

static inline uint8_t sp_sensor_status_at_kind(const sp_sensor_result_t *r,
        uint32_t model_id, uint64_t now_ms, sp_sensor_kind_t kind)
{
    uint8_t status = sp_sensor_status_at(r, model_id, now_ms);
    if (status != SP_SENSOR_PASS) return status;
    if (kind == SP_SENSOR_KIND_WEIGHT &&
            (!r->has_value || r->unit != SP_SENSOR_UNIT_GRAM))
        return SP_SENSOR_INVALID;
    if (kind == SP_SENSOR_KIND_ID &&
            (!r->has_value || r->unit != SP_SENSOR_UNIT_PACKAGE_ID))
        return SP_SENSOR_INVALID;
    if (kind == SP_SENSOR_KIND_DEFORMATION && r->has_value &&
            r->unit == SP_SENSOR_UNIT_NONE)
        return SP_SENSOR_INVALID;
    return status;
}

static inline sp_reject_reason_t sp_reject_reason_for_at(const sp_slot_t *s,
        uint64_t now_ms)
{
    if (!s->sensor_results_present) {
        if (s->id_check != SP_ID_PASS || s->manifest_zone >= SP_NZONES)
            return SP_REJ_ID_TRACEABILITY;
        if (s->weight_check == SP_CHECK_FAIL || s->deformation_check == SP_CHECK_FAIL)
            return SP_REJ_QUALITY;
        if (s->weight_check != SP_CHECK_PASS || s->deformation_check != SP_CHECK_PASS)
            return SP_REJ_INSPECTION_HOLD;
        return SP_REJ_NONE;
    }

    uint8_t id_status = sp_sensor_status_at_kind(&s->sensors.id, s->pkg.id,
        now_ms, SP_SENSOR_KIND_ID);
    uint8_t weight_status = sp_sensor_status_at_kind(&s->sensors.weight,
        s->pkg.id, now_ms, SP_SENSOR_KIND_WEIGHT);
    uint8_t deformation_status = sp_sensor_status_at_kind(&s->sensors.deformation,
        s->pkg.id, now_ms, SP_SENSOR_KIND_DEFORMATION);
    sp_id_check_t id_check = sp_id_check_at(&s->sensors.id, s->pkg.id, now_ms);
    if (id_check == SP_ID_UNKNOWN || id_check == SP_ID_MISMATCH ||
            id_check == SP_ID_DUPLICATE || id_check == SP_ID_INVALID ||
            s->manifest_zone >= SP_NZONES)
        return SP_REJ_ID_TRACEABILITY;
    if (id_status == SP_SENSOR_FAULT || weight_status == SP_SENSOR_FAULT ||
            deformation_status == SP_SENSOR_FAULT)
        return SP_REJ_SENSOR_FAULT;
    if (id_status == SP_SENSOR_STALE || weight_status == SP_SENSOR_STALE ||
            deformation_status == SP_SENSOR_STALE || id_check == SP_ID_STALE)
        return SP_REJ_STALE_DATA;
    if (weight_status == SP_SENSOR_FAIL || deformation_status == SP_SENSOR_FAIL)
        return SP_REJ_QUALITY;
    if (id_check == SP_ID_FAULT) return SP_REJ_SENSOR_FAULT;
    if (id_status != SP_SENSOR_PASS || weight_status != SP_SENSOR_PASS ||
            deformation_status != SP_SENSOR_PASS || id_check != SP_ID_PASS)
        return SP_REJ_INSPECTION_HOLD;
    return SP_REJ_NONE;
}

static inline sp_reject_reason_t sp_reject_reason_for(const sp_slot_t *s)
{ return sp_reject_reason_for_at(s, s->decision_time_ms); }

static inline sp_route_t sp_decide_route(const sorting_pipeline_t *p, const sp_slot_t *s)
{
    if (sp_reject_reason_for_at(s, p->clock_ms) != SP_REJ_NONE) return SP_RT_REJECT;
    return (sp_route_t)s->manifest_zone;
}

static inline const char *sp_check_name(uint8_t status)
{
    static const char *const names[] = {"MISSING", "PASS", "FAIL", "FAULT", "STALE", "INVALID"};
    return status <= SP_CHECK_INVALID ? names[status] : "INVALID";
}

static inline const char *sp_id_check_name(uint8_t status)
{
    static const char *const names[] = {
        "PASS", "UNKNOWN", "MISMATCH", "DUPLICATE", "FAULT", "STALE", "INVALID"
    };
    return status <= SP_ID_INVALID ? names[status] : "INVALID";
}

static inline const char *sp_reject_reason_name(uint8_t reason)
{
    static const char *const names[] = {
        "NONE", "QUALITY_REJECT", "ID_TRACEABILITY_QUARANTINE",
        "INSPECTION_HOLD", "SENSOR_FAULT_HOLD", "STALE_DATA_HOLD",
        "RESUME_FALLBACK"
    };
    return reason <= SP_REJ_RESUME_FALLBACK ? names[reason] : "INVALID";
}

static inline const char *sp_sensor_source_name(uint8_t source)
{
    static const char *const names[] = {"SIMULATED", "FIXTURE", "DEVICE"};
    return source <= SP_SENSOR_SOURCE_DEVICE ? names[source] : "INVALID";
}

static inline const char *sp_sensor_unit_name(uint8_t unit)
{
    static const char *const names[] = {"NONE", "g", "PACKAGE_ID"};
    return unit <= SP_SENSOR_UNIT_PACKAGE_ID ? names[unit] : "INVALID";
}

static inline const char *sp_sensor_status_name(uint8_t status)
{
    return sp_check_name(status);
}

static inline const char *sp_route_name(sp_route_t route)
{
    static const char *const names[] = {
        "ZONE_R", "ZONE_B", "ZONE_G", "ZONE_Y", "MANUAL", "REJECT"
    };
    return (unsigned)route < sizeof names / sizeof names[0] ? names[route] : "INVALID";
}

static inline void sp_reject_enqueue(sorting_pipeline_t *p, uint32_t id,
        sp_reject_reason_t reason)
{
    sp_package_record_t *record = sp_package_record_for_id(p, id);
    if (record) {
        record->decision_made = 1u;
        record->decision_route = SP_RT_REJECT;
        record->decision_reason = (uint8_t)reason;
        if (record->decision_time_ms == 0u) record->decision_time_ms = p->clock_ms;
    }
    int i = p->rej_len++;
    p->rej[i] = id;
    p->rej_reason[i] = (uint8_t)reason;
    p->cnt_reject++;
    p->completed_cycles++;
    switch (reason) {
    case SP_REJ_QUALITY: p->cnt_quality_reject++; break;
    case SP_REJ_ID_TRACEABILITY: p->cnt_id_quarantine++; break;
    case SP_REJ_INSPECTION_HOLD: p->cnt_inspection_hold++; break;
    case SP_REJ_SENSOR_FAULT: p->cnt_sensor_fault++; break;
    case SP_REJ_STALE_DATA: p->cnt_stale_data++; break;
    case SP_REJ_RESUME_FALLBACK: p->cnt_resume_reject++; break;
    default: break;
    }
}

static inline void sp_move_belt(sorting_pipeline_t *p, uint32_t dt_ms)
{
    int done[SP_MAX] = {0};
    for (int n = 0; n < SP_MAX; n++) {
        int b = -1;
        for (int i = 0; i < SP_MAX; i++) {
            sp_slot_t *s = &p->slot[i];
            if (done[i] || (s->stage != SPS_BELT && s->stage != SPS_DWS)) continue;
            if (b < 0 || s->x_mm > p->slot[b].x_mm) b = i;
        }
        if (b < 0) break;
        done[b] = 1;
        sp_slot_t *s = &p->slot[b];
        if (s->stage == SPS_DWS) continue;                 /* held on the platform */
        int tgt = s->x_mm + (int)((SP_SPEED_MMS * dt_ms) / 1000);
        if (s->x_mm < SP_DWS_X && tgt > SP_DWS_X) tgt = SP_DWS_X;  /* never pass DWS unmeasured */
        if (tgt > SP_PICK_X) tgt = SP_PICK_X;
        for (int j = 0; j < SP_MAX; j++) {
            const sp_slot_t *o = &p->slot[j];
            if (o == s || o->stage == SPS_FREE) continue;
            if (o->x_mm > s->x_mm) { int lim = o->x_mm - sp_half(o) - SP_GAP_MM - sp_half(s); if (tgt < s->x_mm) lim = s->x_mm; if (tgt > lim) tgt = lim; }
        }
        if (tgt > s->x_mm) s->x_mm = tgt;
        if (s->stage == SPS_BELT && s->x_mm == SP_DWS_X && !sp_dws_slot(p) && p->dws_step == SS_IDLE) {
            s->stage = SPS_DWS; s->pkg.current_station = STN_IDENTIFICATION;
            p->dws_step = SS_PACKAGE_DETECTED; p->dws_ms = 0;
        }
    }
}

static inline void sp_dws_scan(sorting_pipeline_t *p, uint32_t dt_ms)
{
    sp_slot_t *s = sp_dws_slot(p);
    if (!s) return;
    p->dws_ms += dt_ms; uint32_t dw = p->recipe.step_dwell_ms;
    switch (p->dws_step) {
    case SS_PACKAGE_DETECTED: if (p->dws_ms >= dw) { p->dws_step = SS_IDENTIFICATION; p->dws_ms = 0; } break;
    case SS_IDENTIFICATION:   if (p->dws_ms >= dw) { s->pkg.current_station = STN_WEIGHING; p->dws_step = SS_WEIGHING; p->dws_ms = 0; } break;
    case SS_WEIGHING:         if (p->dws_ms >= p->recipe.weight_settle_ms) { p->dws_step = SS_WEIGHT_STABLE; p->dws_ms = 0; } break;
    case SS_WEIGHT_STABLE:    if (p->dws_ms >= dw) { s->pkg.current_station = STN_CLASSIFICATION; p->dws_step = SS_CLASSIFICATION; p->dws_ms = 0; } break;
    case SS_CLASSIFICATION:
        if (p->dws_ms >= dw) {
            s->pkg.classification = sp_classify(&p->recipe, &s->pkg);
            p->dws_step = SS_ROUTE_SELECTION; p->dws_ms = 0;
        } break;
    case SS_ROUTE_SELECTION:
        if (p->dws_ms >= dw) {   /* release platform; route into a lane / manual / reject */
            if (!s->decision_made) {
                s->decision_time_ms = p->clock_ms;
                if (s->sensor_results_present) {
                    s->sensors.id.status = sp_sensor_status_at_kind(&s->sensors.id,
                        s->pkg.id, p->clock_ms, SP_SENSOR_KIND_ID);
                    s->sensors.weight.status = sp_sensor_status_at_kind(&s->sensors.weight,
                        s->pkg.id, p->clock_ms, SP_SENSOR_KIND_WEIGHT);
                    s->sensors.deformation.status = sp_sensor_status_at_kind(
                        &s->sensors.deformation, s->pkg.id, p->clock_ms,
                        SP_SENSOR_KIND_DEFORMATION);
                    s->id_check = (uint8_t)sp_id_check_at(&s->sensors.id,
                        s->pkg.id, p->clock_ms);
                    s->weight_check = s->sensors.weight.status;
                    s->deformation_check = s->sensors.deformation.status;
                }
                s->decision_reason = (uint8_t)sp_reject_reason_for_at(s, p->clock_ms);
                s->decision_route = (uint8_t)(s->decision_reason == SP_REJ_NONE
                    ? s->manifest_zone : SP_RT_REJECT);
                s->decision_made = 1u;
                sp_package_record_t *record = sp_package_record_for_id(p, s->pkg.id);
                if (record) {
                    record->decision_made = 1u;
                    record->decision_route = s->decision_route;
                    record->decision_reason = s->decision_reason;
                    record->decision_time_ms = s->decision_time_ms;
                    record->pkg = s->pkg;
                    record->manifest_zone = s->manifest_zone;
                    record->observed_id = s->observed_id;
                    record->id_check = s->id_check;
                    record->weight_check = s->weight_check;
                    record->deformation_check = s->deformation_check;
                    record->sensors = s->sensors;
                }
            }
            sp_reject_reason_t reason = (sp_reject_reason_t)s->decision_reason;
            sp_route_t rt = (sp_route_t)s->decision_route;
            uint32_t id = s->pkg.id;
            int placed = 0;
            if (rt <= SP_RT_ZONE_Y) {
                int z = (int)rt;
                /* zone count is credited when the AMR delivers, not here
                 * (the package is still in flight on the lane/robot/AMR). */
                if (p->lane_len[z] < SP_LANE_CAP) {
                    p->lane[z][p->lane_len[z]++] = id; placed = 1;
                    p->lane_push_cnt[z]++;
                    if ((uint32_t)p->lane_len[z] > p->lane_peak_depth[z])
                        p->lane_peak_depth[z] = (uint32_t)p->lane_len[z];
                }
            } else if (rt == SP_RT_REJECT) {
                if (p->rej_len < SP_REJ_CAP) {
                    sp_reject_enqueue(p, id, reason); placed = 1;
                }
            }
            if (placed) {
                if (s->interrupted) p->cnt_interrupted++;
                s->stage = SPS_FREE; p->dws_step = SS_IDLE; p->dws_ms = 0;
            } else {
                p->dws_ms = 0;   /* back-pressure: hold on platform until a buffer has room */
            }
        } break;
    default: break;
    }
}

/* ---- per-zone robot: pick from its lane, load its zone's AMR (one package) ---- */
static inline void sp_robot_scan_z(sorting_pipeline_t *p, int z, uint32_t dt_ms)
{
    uint32_t dw = p->recipe.step_dwell_ms;
    if (p->r_step[z] == SS_IDLE) {
        /* only start when the AMR is docked/loading AND has cargo room */
        if (p->lane_len[z] == 0) return;
        if (p->amr_state[z] != AMR_DOCKED && p->amr_state[z] != AMR_LOADING) return;
        if (p->amr_cargo_len[z] >= SP_AMR_CAP) return;
        uint32_t id = p->lane[z][0];
        for (int i = 1; i < p->lane_len[z]; i++) p->lane[z][i - 1] = p->lane[z][i];
        p->lane_len[z]--;
        p->lane_pop_cnt[z]++;
        p->r_hand[z] = id;
        p->r_step[z] = SS_ROBOT_APPROACH; p->r_ms[z] = 0;
        return;
    }
    p->r_ms[z] += dt_ms;
    if (p->r_ms[z] < dw) return;
    p->r_ms[z] = 0;
    switch (p->r_step[z]) {
    case SS_ROBOT_APPROACH: p->r_step[z] = SS_ROBOT_GRIP; break;
    case SS_ROBOT_GRIP:     p->r_step[z] = SS_ROBOT_LIFT; break;
    case SS_ROBOT_LIFT:     p->r_step[z] = SS_ROBOT_TRANSFER; break;
    case SS_ROBOT_TRANSFER: p->r_step[z] = SS_ROBOT_PLACE; break;
    case SS_ROBOT_PLACE:    p->r_step[z] = SS_DESTINATION_VERIFY; break;
    case SS_DESTINATION_VERIFY: {
        /* place onto the AMR cargo (single-owner hand clears; cargo owns it now) */
        p->amr_cargo[z][p->amr_cargo_len[z]++] = p->r_hand[z];
        p->amr_total_loaded[z]++;
        p->amr_state[z] = AMR_LOADING; p->amr_ms[z] = 0;
        p->r_hand[z] = SP_HAND_NONE;
        /* the package is on the AMR: the gripper has released it; the arm now completes the cycle (SS_PACKAGE_COMPLETE, one
         * dwell) before it returns to IDLE.  Wire mapping: DESTINATION_VERIFY -> PLC_RELEASE, PACKAGE_COMPLETE -> PLC_RETURN. */
        p->r_step[z] = SS_PACKAGE_COMPLETE;
        break;
    }
    case SS_PACKAGE_COMPLETE: p->r_step[z] = SS_IDLE; break;       /* arm back at home, ready for the next package */
    default: p->r_step[z] = SS_IDLE; break;
    }
}

/* ---- per-zone AMR vehicle: depot/load/depart/deliver/return (FIXTURE/SIMULATED) ---- */
static inline void sp_amr_scan_z(sorting_pipeline_t *p, int z, uint32_t dt_ms)
{
    uint32_t dw = p->recipe.step_dwell_ms;
    switch (p->amr_state[z]) {
    case AMR_NOT_PRESENT:
        p->amr_ms[z] += dt_ms;
        if (p->amr_ms[z] >= 4000u) { p->amr_state[z] = AMR_DOCKING; p->amr_ms[z] = 0; }
        break;
    case AMR_DOCKING:
        p->amr_ms[z] += dt_ms;
        if (p->amr_ms[z] >= dw) { p->amr_state[z] = AMR_DOCKED; p->amr_ms[z] = 0; }
        break;
    case AMR_DOCKED:
        /* depart once loaded and no robot is mid-transfer, when either the cargo
         * is at capacity or the zone lane has nothing more to load */
        if (p->amr_cargo_len[z] > 0 && p->r_hand[z] == SP_HAND_NONE &&
            (p->amr_cargo_len[z] >= SP_AMR_CAP || p->lane_len[z] == 0)) {
            p->amr_state[z] = AMR_READY_TO_DEPART; p->amr_ms[z] = 0; p->amr_docks[z]++;
        }
        break;
    case AMR_LOADING:
        /* linger in LOADING between/after loads (realistic transfer dwell);
         * depart only once loading completes. amr_ms is reset on each load,
         * so the dwell is measured from the last package placed. */
        p->amr_ms[z] += dt_ms;
        if (p->r_hand[z] == SP_HAND_NONE &&
            p->amr_ms[z] >= dw &&
            (p->amr_cargo_len[z] >= SP_AMR_CAP || p->lane_len[z] == 0)) {
            p->amr_state[z] = AMR_READY_TO_DEPART; p->amr_ms[z] = 0; p->amr_docks[z]++;
        }
        break;
    case AMR_READY_TO_DEPART:
        p->amr_ms[z] += dt_ms;
        if (p->amr_ms[z] >= 3000u) { p->amr_state[z] = AMR_DELIVERING; p->amr_ms[z] = 0; }
        break;
    case AMR_DELIVERING:
        p->amr_ms[z] += dt_ms;
        if (p->amr_ms[z] >= dw) {
            /* deliver the cargo to the storage zone (the only place zone
             * deliveries are counted: each package is truly terminal here) */
            p->cnt_zone[z] += (uint32_t)p->amr_cargo_len[z];
            p->amr_delivered[z] += (uint32_t)p->amr_cargo_len[z];
            p->completed_cycles += (uint32_t)p->amr_cargo_len[z];
            for (int i = 0; i < p->amr_cargo_len[z]; i++)
                sp_package_record_release(p, p->amr_cargo[z][i]);
            p->amr_cargo_len[z] = 0;
            p->amr_state[z] = AMR_RETURNING; p->amr_ms[z] = 0;
        }
        break;
    case AMR_RETURNING:
        p->amr_ms[z] += dt_ms;
        if (p->amr_ms[z] >= 3000u) { p->amr_state[z] = AMR_NOT_PRESENT; p->amr_ms[z] = 0; }
        break;
    default: break;
    }
}

/* One PLC scan. protective_stop preempts and freezes EVERYTHING (positions,
 * steps, timers, lanes, robot hands, AMR cargo); nothing is dropped/duplicated. */
static inline void sorting_pipeline_scan(sorting_pipeline_t *p, uint32_t dt_ms, int protective_stop)
{
    p->clock_ms += dt_ms;
    if (protective_stop) {
        if (!p->stopped) {
            p->stopped = 1;
            for (int i = 0; i < SP_MAX; i++) if (p->slot[i].stage == SPS_DWS) p->slot[i].interrupted = 1;
        }
        return;
    }
    if (p->stopped) return;                         /* frozen until resume is accepted */
    if (p->spawn_limit == 0 || p->pkg_id_counter < p->spawn_limit) {
        p->spawn_ms += dt_ms;
        if (p->spawn_ms >= p->spawn_interval_ms) {
            if (sp_admit_fixture_package(p)) p->spawn_ms = 0;   /* else retry next scan (back-pressure) */
        }
    }
    sp_move_belt(p, dt_ms);
    sp_dws_scan(p, dt_ms);
    for (int z = 0; z < SP_NZONES; z++) {
        sp_robot_scan_z(p, z, dt_ms);
        sp_amr_scan_z(p, z, dt_ms);
    }
    /* Lane depth at the SCAN BOUNDARY: exactly what any scan-rate observer sees.
     * Recorded so "was the lane ever occupied, and was it ever deep" is answerable
     * without depending on an external sampler hitting the right millisecond.
     * Pure observation: no branch, ordering or timing change. */
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->lane_len[z] > 0) {
            p->lane_depth_scans[z]++;
            if ((uint32_t)p->lane_len[z] > p->lane_max_depth[z])
                p->lane_max_depth[z] = (uint32_t)p->lane_len[z];
        }
    }
}

/* Called ONLY after the protective path has accepted a RESUME. Policy (same
 * demo recipe policy): a package held in any robot's gripper can no longer be
 * trusted -> MANUAL_INSPECTION under the SAME id, counted once. A package mid-
 * measurement restarts its measurement. All other packages keep their position. */
static inline int sorting_pipeline_resume(sorting_pipeline_t *p)
{
    if (!p->stopped) return 0;
    sp_slot_t *d = sp_dws_slot(p);
    if (d) {
        p->dws_step = SS_PACKAGE_DETECTED; p->dws_ms = 0;
        d->pkg.current_station = STN_IDENTIFICATION; d->interrupted = 0;
    }
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->r_hand[z] != SP_HAND_NONE) {
            uint32_t id = p->r_hand[z];
            /* a held package can no longer be trusted: route it to MANUAL under
             * the same id, counted once. If manual is full, fall back to REJECT
             * (still terminal, still counted once). If neither has room, the
             * cell must STAY FROZEN for operator recovery — we never drop it. */
            if (p->man_len < SP_MAN_CAP) {
                p->r_hand[z] = SP_HAND_NONE; p->r_step[z] = SS_IDLE;
                p->man[p->man_len++] = id; p->cnt_manual++; p->cnt_interrupted++; p->completed_cycles++;
            } else if (p->rej_len < SP_REJ_CAP) {
                p->r_hand[z] = SP_HAND_NONE; p->r_step[z] = SS_IDLE;
                sp_reject_enqueue(p, id, SP_REJ_RESUME_FALLBACK);
                p->cnt_interrupted++;
            } else {
                p->stopped = 1;          /* cannot resolve: remain frozen */
                return 0;
            }
        }
    }
    p->stopped = 0;
    return 1;
}

static inline uint32_t sorting_pipeline_inflight(const sorting_pipeline_t *p)
{
    uint32_t n = 0;
    for (int i = 0; i < SP_MAX; i++) if (p->slot[i].stage != SPS_FREE) n++;
    for (int z = 0; z < SP_NZONES; z++) n += (uint32_t)p->lane_len[z];
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->r_hand[z] != SP_HAND_NONE) n++;
        n += (uint32_t)p->amr_cargo_len[z];
    }
    return n;
}

/* 0 = consistent. Host-testable and cheap enough for runtime assertion. */
static inline int sorting_pipeline_check(const sorting_pipeline_t *p)
{
    uint32_t done = 0;
    for (int z = 0; z < SP_NZONES; z++) done += p->cnt_zone[z];
    done += p->cnt_manual + p->cnt_reject;

    /* Capacity envelope FIRST: the identity scan below indexes lane[z][0..lane_len), amr_cargo[z][..], man[], rej[] and sizes its table
     * from the CAPACITIES, so a corrupted (negative / over-capacity) length would read outside those arrays before it was reported. */
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->lane_len[z] < 0 || p->lane_len[z] > SP_LANE_CAP) return 8;
        if (p->amr_cargo_len[z] < 0 || p->amr_cargo_len[z] > SP_AMR_CAP) return 9;
    }
    if (p->man_len < 0 || p->man_len > SP_MAN_CAP || p->rej_len < 0 || p->rej_len > SP_REJ_CAP) return 12;

    /* no duplicate identity across slots, lanes, manual, reject, robot hands, AMR cargo */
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
        for (int a = 0; a < n; a++) for (int b = a + 1; b < n; b++) if (ids[a] == ids[b]) return 10;
    }

    /* bounded capacities */
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->lane_len[z] > SP_LANE_CAP) return 8;
        if (p->amr_cargo_len[z] > SP_AMR_CAP) return 9;
    }
    if (p->man_len > SP_MAN_CAP || p->rej_len > SP_REJ_CAP) return 12;
    if (p->cnt_reject != p->cnt_quality_reject + p->cnt_id_quarantine +
            p->cnt_inspection_hold + p->cnt_sensor_fault + p->cnt_stale_data +
            p->cnt_resume_reject) return 14;
    {
        uint32_t reason_counts[SP_REJ_RESUME_FALLBACK + 1] = {0};
        for (int i = 0; i < p->rej_len; i++) {
            if (p->rej_reason[i] < SP_REJ_QUALITY ||
                    p->rej_reason[i] > SP_REJ_RESUME_FALLBACK) return 15;
            reason_counts[p->rej_reason[i]]++;
        }
        if (reason_counts[SP_REJ_QUALITY] != p->cnt_quality_reject ||
                reason_counts[SP_REJ_ID_TRACEABILITY] != p->cnt_id_quarantine ||
                reason_counts[SP_REJ_INSPECTION_HOLD] != p->cnt_inspection_hold ||
                reason_counts[SP_REJ_SENSOR_FAULT] != p->cnt_sensor_fault ||
                reason_counts[SP_REJ_STALE_DATA] != p->cnt_stale_data ||
                reason_counts[SP_REJ_RESUME_FALLBACK] != p->cnt_resume_reject) return 16;
    }

    /* each robot holds at most one package (by construction) and no robot may
     * be in a motion step while its hand is empty */
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->r_hand[z] != SP_HAND_NONE && p->r_step[z] == SS_IDLE) return 3;
        /* SS_PACKAGE_COMPLETE (arm returning after the package was handed to the AMR) is the only motion step with an empty hand */
        if (p->r_hand[z] == SP_HAND_NONE && p->r_step[z] != SS_IDLE && p->r_step[z] != SS_PACKAGE_COMPLETE) return 13;
    }

    /* single DWS at a time */
    int dws = 0; for (int i = 0; i < SP_MAX; i++) if (p->slot[i].stage == SPS_DWS) dws++;
    if (dws > 1) return 4;

    /* accounting: completions = zone-delivered + manual + reject; total ids = done + inflight */
    if (done != p->completed_cycles) return 6;
    if (p->pkg_id_counter != done + sorting_pipeline_inflight(p)) return 5;
    return 0;
}

/* Lane ACCOUNTING invariants (component 9), pure and additive: sorting_pipeline_check() is unchanged.  0 = consistent.
 *   17  lane_push_cnt - lane_pop_cnt != lane_len   (a deposit or a removal was not counted: silent loss / phantom package)
 *   18  lane_peak_depth < lane_len or > capacity    (the high-water mark must cover the current depth and respect the capacity)
 *   19  lane_max_depth (scan boundary) > lane_peak_depth (the boundary view can never be deeper than the any-instant view) */
static inline int sorting_pipeline_lane_accounting_check(const sorting_pipeline_t *p)
{
    for (int z = 0; z < SP_NZONES; z++) {
        if (p->lane_len[z] < 0 || p->lane_len[z] > SP_LANE_CAP) return 8;
        if ((int64_t)p->lane_push_cnt[z] - (int64_t)p->lane_pop_cnt[z] != (int64_t)p->lane_len[z]) return 17;
        if (p->lane_peak_depth[z] < (uint32_t)p->lane_len[z] || p->lane_peak_depth[z] > (uint32_t)SP_LANE_CAP) return 18;
        if (p->lane_max_depth[z] > p->lane_peak_depth[z]) return 19;
    }
    return 0;
}

#endif

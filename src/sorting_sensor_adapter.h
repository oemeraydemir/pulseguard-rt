/*
 * sorting_sensor_adapter.h - read-only inspection input boundary.
 *
 * This interface carries simulated/fixture/device samples into the C sorting
 * model. The repository currently implements only the deterministic simulator;
 * DEVICE is reserved for a separately verified adapter and is not produced.
 */
#ifndef SORTING_SENSOR_ADAPTER_H
#define SORTING_SENSOR_ADAPTER_H

#include <stdint.h>
#include <string.h>
#include "sorting_plc.h"

typedef enum {
    SP_SENSOR_MISSING = 0,
    SP_SENSOR_PASS,
    SP_SENSOR_FAIL,
    SP_SENSOR_FAULT,
    SP_SENSOR_STALE,
    SP_SENSOR_INVALID
} sp_sensor_status_t;

typedef enum {
    SP_SENSOR_SOURCE_SIMULATED = 0,
    SP_SENSOR_SOURCE_FIXTURE,
    SP_SENSOR_SOURCE_DEVICE
} sp_sensor_source_t;

typedef enum {
    SP_SENSOR_UNIT_NONE = 0,
    SP_SENSOR_UNIT_GRAM,
    SP_SENSOR_UNIT_PACKAGE_ID
} sp_sensor_unit_t;

typedef enum {
    SP_SENSOR_KIND_ID = 0,
    SP_SENSOR_KIND_WEIGHT,
    SP_SENSOR_KIND_DEFORMATION,
    SP_SENSOR_KIND_COUNT
} sp_sensor_kind_t;

typedef struct {
    uint32_t package_id;
    uint32_t sequence;
    uint64_t captured_at_ms;
    uint64_t valid_until_ms;
    int64_t value;
    uint8_t has_value;
    uint8_t status;        /* sp_sensor_status_t */
    uint8_t source;        /* sp_sensor_source_t */
    uint8_t unit;          /* sp_sensor_unit_t */
} sp_sensor_result_t;

typedef struct {
    uint32_t package_id;
    sp_sensor_result_t id;
    sp_sensor_result_t weight;
    sp_sensor_result_t deformation;
} sp_sensor_bundle_t;

typedef int (*sp_sensor_read_fn)(void *context, uint32_t package_id,
        const package_t *package, uint8_t manifest_zone, uint64_t now_ms,
        sp_sensor_bundle_t *result);

typedef struct {
    sp_sensor_read_fn read;
    void *context;
    uint8_t source; /* expected provenance; DEVICE requires a verified adapter */
} sp_sensor_adapter_t;

#define SP_SIM_SENSOR_VALIDITY_MS 30000u

static inline void sp_sensor_result_set(sp_sensor_result_t *r,
        uint32_t package_id, uint32_t sequence, uint64_t now_ms,
        sp_sensor_status_t status, sp_sensor_source_t source,
        int has_value, int64_t value, sp_sensor_unit_t unit)
{
    memset(r, 0, sizeof *r);
    r->package_id = package_id;
    r->sequence = sequence;
    r->captured_at_ms = now_ms;
    r->valid_until_ms = now_ms > UINT64_MAX - SP_SIM_SENSOR_VALIDITY_MS
        ? UINT64_MAX : now_ms + SP_SIM_SENSOR_VALIDITY_MS;
    r->value = value;
    r->has_value = has_value ? 1u : 0u;
    r->status = (uint8_t)status;
    r->source = (uint8_t)source;
    r->unit = (uint8_t)unit;
}

/*
 * Deterministic simulated sensor adapter. Scenario IDs deliberately exercise
 * mismatch, duplicate, missing-ID, missing-measurement, and quality-fail paths.
 */
static inline int sp_simulated_sensor_read(void *context, uint32_t package_id,
        const package_t *package, uint8_t manifest_zone, uint64_t now_ms,
        sp_sensor_bundle_t *result)
{
    (void)context;
    (void)manifest_zone;
    if (!package || !result) return -1;

    uint32_t sequence = package_id == UINT32_MAX ? UINT32_MAX : package_id + 1u;
    uint32_t observed_id = package_id;
    if (package_id == 19u) observed_id = package_id + 1000u;
    else if (package_id == 23u) observed_id = package_id - 1u;
    else if (package_id == 31u) observed_id = UINT32_MAX;

    memset(result, 0, sizeof *result);
    result->package_id = package_id;
    sp_sensor_result_set(&result->id, package_id, sequence, now_ms,
        observed_id == UINT32_MAX ? SP_SENSOR_MISSING : SP_SENSOR_PASS,
        SP_SENSOR_SOURCE_SIMULATED, observed_id != UINT32_MAX,
        (int64_t)observed_id, SP_SENSOR_UNIT_PACKAGE_ID);

    int measured = package->measurement_status == MEAS_STATUS_MEASURED;
    sp_sensor_result_set(&result->weight, package_id, sequence, now_ms,
        measured ? SP_SENSOR_PASS : SP_SENSOR_MISSING,
        SP_SENSOR_SOURCE_SIMULATED, measured, package->weight_g,
        SP_SENSOR_UNIT_GRAM);

    sp_sensor_status_t deformation = SP_SENSOR_MISSING;
    if (measured)
        deformation = (package_id == 3u || package_id % 13u == 0u)
            ? SP_SENSOR_FAIL : SP_SENSOR_PASS;
    sp_sensor_result_set(&result->deformation, package_id, sequence, now_ms,
        deformation, SP_SENSOR_SOURCE_SIMULATED, 0, 0, SP_SENSOR_UNIT_NONE);
    return 0;
}

#endif

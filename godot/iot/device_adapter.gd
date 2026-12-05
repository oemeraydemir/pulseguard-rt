class_name DeviceAdapter
extends RefCounted

## IoT / Edge adapter layer — READ-ONLY view-model interface.
## ============================================================================
## Adapts existing DeviceHealth records into a provenance-explicit device health
## view. It has NO sockets, NO writes, NO safety/PLC/robot/AMR commands. It never
## creates a physical sensor: absent channels remain NOT_AVAILABLE/NOT_CONFIGURED.
##
## Provenance is never inferred from a value. It comes from the Cockpit's active
## source label and from the observer path that actually produced the record.
##   LIVE_QNX_TELEMETRY -> LIVE observer path
##   FIXTURE            -> FIXTURE trace (NOT live)
##   else               -> UNKNOWN (never healthy by default)
##
## Each adapted record carries the fields the device-health view needs:
## id/type/source/connection/health/provenance/last_seen_ms/age_ms/quality/unit/reason.

const PROV_LIVE := "LIVE"
const PROV_FIXTURE := "FIXTURE"
const PROV_SIMULATED := "SIMULATED"
const PROV_UNKNOWN := "UNKNOWN"
const PROV_NOT_CONFIGURED := "NOT_CONFIGURED"

const HEALTH_HEALTHY := "HEALTHY"
const HEALTH_DEGRADED := "DEGRADED"
const HEALTH_UNKNOWN := "UNKNOWN"
const HEALTH_NOT_AVAILABLE := "NOT_AVAILABLE"

const CONN_CONNECTED := "CONNECTED"
const CONN_DISCONNECTED := "DISCONNECTED"
const CONN_UNKNOWN := "UNKNOWN"

const QUALITY_OBSERVED := "OBSERVED/bridge-validated"
const QUALITY_AGE_CHECKED := "AGE_CHECKED/no sensor value"
const QUALITY_NONE := "NONE"
const UNIT_NONE := "NOT_AVAILABLE"

## Physical/process channels the current bridge does NOT export. They are
## declared as adapters with a NOT_CONFIGURED backend: no synthetic readings.
const CHANNELS := [
	{"id": "photoeye_infeed", "name": "photoelectric (infeed)", "unit": "NOT_AVAILABLE"},
	{"id": "dimension_sensor", "name": "dimension sensor", "unit": "NOT_AVAILABLE"},
	{"id": "load_cell", "name": "load cell", "unit": "NOT_AVAILABLE"},
	{"id": "motor_temperature", "name": "motor temperature", "unit": "degC (no channel)"},
	{"id": "vibration", "name": "vibration", "unit": "mm/s (no channel)"},
	{"id": "humidity_temperature", "name": "humidity / temperature", "unit": "degC/%RH (no channel)"},
	{"id": "light_curtain", "name": "light curtain", "unit": "NOT_AVAILABLE"},
	{"id": "air_quality", "name": "air quality", "unit": "NOT_AVAILABLE"},
	{"id": "energy_meter", "name": "energy meter", "unit": "NOT_AVAILABLE"},
]

static func provenance_for_source(source_label: String) -> String:
	if source_label == ProductionAdapter.SRC_LIVE:
		return PROV_LIVE
	if source_label == ProductionAdapter.SRC_FIXTURE:
		return PROV_FIXTURE
	return PROV_UNKNOWN

## Adapt one DeviceHealth record (evaluate() output). No control authority.
static func adapt_device(d: Dictionary, source_label: String) -> Dictionary:
	var state := str(d.get("state", DeviceHealth.STATE_UNKNOWN))
	var prov := provenance_for_source(source_label)
	# Health label comes from the observer result; DISCONNECTED is never HEALTHY.
	var health := HEALTH_UNKNOWN
	var connection := CONN_UNKNOWN
	var quality := QUALITY_NONE
	match state:
		DeviceHealth.STATE_ONLINE:
			health = HEALTH_HEALTHY if prov == PROV_LIVE else HEALTH_NOT_AVAILABLE
			connection = CONN_CONNECTED if prov == PROV_LIVE else CONN_UNKNOWN
			quality = QUALITY_OBSERVED if prov == PROV_LIVE else QUALITY_AGE_CHECKED
		DeviceHealth.STATE_STALE:
			health = HEALTH_DEGRADED
			connection = CONN_CONNECTED
			quality = QUALITY_OBSERVED
		DeviceHealth.STATE_DISCONNECTED:
			health = HEALTH_UNKNOWN
			connection = CONN_DISCONNECTED
			quality = QUALITY_NONE
		_:
			health = HEALTH_UNKNOWN
			connection = CONN_UNKNOWN
			quality = QUALITY_NONE
	var age := int(d.get("age_ms", -1))
	return {
		"id": str(d.get("id", "unknown")), "type": str(d.get("type", "observer")),
		"name": str(d.get("name", str(d.get("id", "unknown")))),
		"source": str(d.get("source", "none")), "provenance": prov,
		"connection": connection, "health": health, "health_state": state,
		"last_seen_ms": (Time.get_ticks_msec() - age) if age >= 0 else -1,
		"age_ms": age, "data_quality": quality, "unit": UNIT_NONE,
		"reason": str(d.get("detail", "")),
	}

static func adapt_all(devices: Array, source_label: String) -> Array:
	var out: Array = []
	for d in devices:
		if d is Dictionary:
			out.append(adapt_device(d, source_label))
	return out

## Explicitly unconfigured sensor channels. These are adapter declarations,
## not devices and not synthetic values. No safety state is affected.
static func unconfigured_channels() -> Array:
	var out: Array = []
	for ch in CHANNELS:
		out.append({
			"id": str(ch["id"]), "name": str(ch["name"]),
			"type": "physical/process sensor", "source": "none",
			"provenance": PROV_NOT_CONFIGURED, "connection": CONN_UNKNOWN,
			"health": HEALTH_NOT_AVAILABLE, "value": "NOT_AVAILABLE",
			"unit": str(ch["unit"]), "data_quality": QUALITY_NONE,
			"age_ms": -1, "last_seen_ms": -1,
			"reason": "No endpoint/channel exported by the QNX telemetry bridge."
		})
	return out

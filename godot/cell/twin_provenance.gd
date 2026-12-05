class_name TwinProvenance
extends RefCounted

## Single source of truth for WHAT the digital twin / four-arm view / plant data actually represent.
## Model state != observed target state; simulated kinematics != physical motion; a simulated actuator report
## != physical zero-motion verification.  Read-only; no control authority.  No physical-fidelity score exists
## and none is invented ("NOT_ASSESSED").  A future physical data source (robot/HIL) plugs in through
## `hardware_feed` (a Callable returning {"source_id": String, "observed": Dictionary}); it is null today, so
## the physical layer is reported NOT_CONNECTED and nothing physical is ever displayed or implied.

const PLANT_LAYER := "SIMULATED PLANT (virtual_cell model) — not physical hardware"
const PHYSICAL_FEEDBACK := "NOT_CONNECTED"
const FIDELITY := "NOT_ASSESSED"
const ACTUATOR_NOTE := "actuator ACK = simulated actuator report only; NOT physical zero-motion verification"

static var hardware_feed: Callable = Callable()     # future robot/HIL source; unset = no physical data

static func physical_connected() -> bool:
	return hardware_feed.is_valid()

## data_source: the view's own label (SIMULATED PREVIEW | LIVE_QNX_TELEMETRY | STALE | DISCONNECTED | FIXTURE | REPLAY).
static func describe(data_source: String) -> Dictionary:
	var kind := "MODEL (scripted preview — not telemetry)"
	match data_source:
		"LIVE_QNX_TELEMETRY": kind = "MODEL DRIVEN BY RECEIVED TELEMETRY (bridge-reported; not independently verified)"
		"FIXTURE": kind = "FIXTURE data (not live)"
		"REPLAY": kind = "REPLAY of recorded data (not live)"
		"STALE": kind = "LAST-KNOWN telemetry (STALE)"
		"DISCONNECTED": kind = "no telemetry (DISCONNECTED)"
	return {"data_source": data_source, "state_origin": kind, "plant": PLANT_LAYER,
		"physical_feedback": PHYSICAL_FEEDBACK if not physical_connected() else "CONNECTED (separate layer)",
		"fidelity": FIDELITY, "actuator_note": ACTUATOR_NOTE}

static func hud_line(data_source: String) -> String:
	var d := describe(data_source)
	return "PLANT: SIMULATED | PHYSICAL FEEDBACK: %s | FIDELITY: %s" % [d["physical_feedback"], d["fidelity"]]

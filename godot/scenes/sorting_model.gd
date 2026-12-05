## ---- PLANT-MODEL SYNCHRONISATION CONTRACT (d13-four-arm/2) --------------------------------------------------------------
## AUTHORITATIVE per-arm state = the native C model src/sorting_pipeline.h (inside virtual_cell).  THIS file is a deterministic
## PRESENTATION REPLICA (C/GD parity is checked by tests/headless_sorting_c_gd_trace.gd); it is used for fixture / offline /
## preview views.  In LIVE mode the Cockpit shows the bridge-reported `four_arm` block (BridgeSnapshot.parse_four_arm) and
## NEVER lets this replica overwrite it; in REPLAY mode it shows pgrt's recorded frames (FourArmReplay).  A locally rendered
## animation is never recorded or labelled as a PLC-adapter observation or a physical robot observation.
## ----------------------------------------------------------------------------------------------------------------------
class_name SortingAdapter
## PulseGuard RT — Phase 2.0 Task 3
## ============================================================================
## Adapter / view-model that mirrors `src/sorting_plc.h` (the authoritative,
## 60/60-tested C sorting model).  This is NOT an independent second state
## machine: every state name, transition, dwell and threshold here is a direct
## translation of the verified C model so the digital twin displays exactly the
## process the PLC model owns.  Pure logic — no scene/nodes, no QNX.
##
## The state enum below must stay in lock-step with `sorting_step_t` in
## `src/sorting_plc.h`.  The state machine instance itself lives in the
## `SortingRun` class (sorting_run.gd) which is a 1:1 port of
## `sorting_cell_scan()`.

# ---- package attributes (mirror of pkg_* enums in sorting_plc.h) ----------
enum PkgColor { GREEN, BLUE, RED, YELLOW }
enum MeasStatus { MEASURED, UNKNOWN }
enum PkgClass { GREEN_SMALL_LIGHT, BLUE_MEDIUM, RED_LARGE_HEAVY, YELLOW_UNKNOWN_OOS }
enum PkgDest { STATION_A, STATION_B, STATION_C, MANUAL_INSPECTION, REJECT }
enum PkgStation { INFEED, IDENTIFICATION, WEIGHING, CLASSIFICATION, TRANSFER, DESTINATION, REJECT }
enum PkgProc { NEW, IN_PROGRESS, COMPLETED, FAULT }

# ---- PLC state machine (exact mirror of sorting_step_t) --------------------
enum PkgStep {
	IDLE,
	INFEED,
	PACKAGE_DETECTED,
	IDENTIFICATION,
	WEIGHING,
	WEIGHT_STABLE,
	CLASSIFICATION,
	ROUTE_SELECTION,
	CONVEYOR_INDEXING,
	ROBOT_APPROACH,
	ROBOT_GRIP,
	ROBOT_LIFT,
	ROBOT_TRANSFER,
	ROBOT_PLACE,
	DESTINATION_VERIFY,
	PACKAGE_COMPLETE,
	REJECT_ROUTE,
	MANUAL_INSPECTION,
	PROCESS_FAULT,
	SAFE_STOPPED,
}

const STEP_NAMES := [
	"IDLE", "INFEED", "PACKAGE_DETECTED", "IDENTIFICATION", "WEIGHING",
	"WEIGHT_STABLE", "CLASSIFICATION", "ROUTE_SELECTION", "CONVEYOR_INDEXING",
	"ROBOT_APPROACH", "ROBOT_GRIP", "ROBOT_LIFT", "ROBOT_TRANSFER",
	"ROBOT_PLACE", "DESTINATION_VERIFY", "PACKAGE_COMPLETE", "REJECT_ROUTE",
	"MANUAL_INSPECTION", "PROCESS_FAULT", "SAFE_STOPPED",
]
const DEST_NAMES := ["STATION_A", "STATION_B", "STATION_C", "MANUAL_INSPECTION", "REJECT"]
const CLASS_NAMES := ["GREEN_SMALL_LIGHT", "BLUE_MEDIUM", "RED_LARGE_HEAVY", "YELLOW_UNKNOWN_OOS"]
const COLOR_NAMES := ["GREEN", "BLUE", "RED", "YELLOW"]
const STATION_NAMES := ["INFEED", "IDENTIFICATION", "WEIGHING", "CLASSIFICATION", "TRANSFER", "DESTINATION", "REJECT"]
const PROC_NAMES := ["NEW", "IN_PROGRESS", "COMPLETED", "FAULT"]

static func recipe_defaults() -> Dictionary:
	return {
		"green_max_dim_cm": 15,
		"green_max_weight_g": 300,
		"blue_max_dim_cm": 30,
		"red_min_dim_cm": 31,
		"red_min_weight_g": 900,
		"weight_settle_ms": 400,
		"step_dwell_ms": 350,
	}

# ---- deterministic seeded LCG (same constants as the C model) --------------
static func rng_next(s: int) -> int:
	return int((s * 1664525 + 1013904223) & 0xFFFFFFFF)

static func next_package(id: int, seed: int) -> Array:
	# returns [seed, package] — seed is advanced for replayability (mirrors C).
	var s := rng_next(seed)
	var p := {
		"id": id,
		"color": PkgColor.GREEN,
		"width_cm": 0, "height_cm": 0, "length_cm": 0,
		"weight_g": 0,
		"measurement_status": MeasStatus.MEASURED,
		"classification": PkgClass.GREEN_SMALL_LIGHT,
		"destination": PkgDest.STATION_A,
		"current_station": PkgStation.INFEED,
		"processing_status": PkgProc.NEW,
	}
	match id % 4:
		0:  # green / small / light -> Station A
			p["color"] = PkgColor.GREEN
			p["width_cm"] = 10; p["height_cm"] = 8; p["length_cm"] = 12
			p["weight_g"] = 200
		1:  # blue / medium -> Station B
			p["color"] = PkgColor.BLUE
			p["width_cm"] = 22; p["height_cm"] = 18; p["length_cm"] = 24
			p["weight_g"] = 550
		2:  # red / large / heavy -> Station C
			p["color"] = PkgColor.RED
			p["width_cm"] = 40; p["height_cm"] = 32; p["length_cm"] = 44
			p["weight_g"] = 1500
		_:  # yellow / unknown / OOS -> manual inspection or reject
			p["color"] = PkgColor.YELLOW
			p["width_cm"] = 42; p["height_cm"] = 36; p["length_cm"] = 46
			p["weight_g"] = 2000
			p["measurement_status"] = MeasStatus.UNKNOWN
	return [s, p]

static func classify(p: Dictionary, r: Dictionary) -> int:
	var maxdim := int(p["width_cm"])
	if int(p["height_cm"]) > maxdim:
		maxdim = int(p["height_cm"])
	if int(p["length_cm"]) > maxdim:
		maxdim = int(p["length_cm"])
	if int(p["measurement_status"]) == MeasStatus.UNKNOWN:
		return PkgClass.YELLOW_UNKNOWN_OOS
	match int(p["color"]):
		PkgColor.GREEN:
			return PkgClass.GREEN_SMALL_LIGHT if (maxdim <= int(r["green_max_dim_cm"]) and int(p["weight_g"]) <= int(r["green_max_weight_g"])) else PkgClass.YELLOW_UNKNOWN_OOS
		PkgColor.BLUE:
			return PkgClass.BLUE_MEDIUM if maxdim <= int(r["blue_max_dim_cm"]) else PkgClass.YELLOW_UNKNOWN_OOS
		PkgColor.RED:
			return PkgClass.RED_LARGE_HEAVY if (maxdim >= int(r["red_min_dim_cm"]) and int(p["weight_g"]) >= int(r["red_min_weight_g"])) else PkgClass.YELLOW_UNKNOWN_OOS
		_:
			return PkgClass.YELLOW_UNKNOWN_OOS

static func destination_for(cls: int) -> int:
	match cls:
		PkgClass.GREEN_SMALL_LIGHT:
			return PkgDest.STATION_A
		PkgClass.BLUE_MEDIUM:
			return PkgDest.STATION_B
		PkgClass.RED_LARGE_HEAVY:
			return PkgDest.STATION_C
		_:
			return PkgDest.MANUAL_INSPECTION

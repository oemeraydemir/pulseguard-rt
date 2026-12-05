class_name ProductionMirror
extends RefCounted

## READ-ONLY mirror of the latest display state, shaped like the fields the 3D
## sorting cell reads (step, current{}, counters).  It has no scan(), no timers
## and no transitions: it only holds what ProductionAdapter produced.

var step: int = -1
var step_ms: int = -1
var has_current: bool = false
var current: Dictionary = {}
var completed_cycles: int = -1
var fault_flags: int = -1
var cnt_A: int = -1
var cnt_B: int = -1
var cnt_C: int = -1
var cnt_manual: int = -1
var cnt_reject: int = -1
var source: String = ProductionAdapter.SRC_UNKNOWN
var protective_stop: bool = false
var state: Dictionary = {}

func apply(s: Dictionary) -> void:
	state = s
	step = int(s["step"])
	step_ms = int(s["step_ms"])
	has_current = bool(s["has_current"])
	var p: Dictionary = s["pkg"]
	current = {
		"id": p["id"], "color": p["color"], "weight_g": p["weight_g"],
		"width_cm": p["w_cm"], "height_cm": p["h_cm"], "length_cm": p["l_cm"],
		"classification": p["cls"], "destination": p["dest"],
		"current_station": p["station"], "processing_status": p["proc"],
		"measurement_status": p["meas"],
	}
	completed_cycles = int(s["completed_cycles"])
	fault_flags = int(s["fault_flags"])
	var c: Dictionary = s["cnt"]
	cnt_A = int(c["A"])
	cnt_B = int(c["B"])
	cnt_C = int(c["C"])
	cnt_manual = int(c["manual"])
	cnt_reject = int(c["reject"])
	source = str(s["source"])
	protective_stop = bool(s["protective_stop"])

func step_name() -> String:
	if step >= 0 and step < SortingAdapter.STEP_NAMES.size():
		return SortingAdapter.STEP_NAMES[step]
	return "UNKNOWN"

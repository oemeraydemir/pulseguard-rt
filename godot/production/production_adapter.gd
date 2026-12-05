class_name ProductionAdapter
extends RefCounted

## PulseGuard RT — Phase C: production-state ADAPTER (view-model builder).
## ============================================================================
## Converts ONE source record into the display state dictionary used by the 3D
## sorting cell and the Cockpit pages.  It contains NO production logic and NO
## state machine: the authoritative production model is src/sorting_plc.h (C).
##   - FIXTURE: record = one line of godot/fixtures/sorting_fixture.jsonl, a
##     trace printed by tool/trace_gen.c running the C model on the host.
##   - LIVE:    record = the "sorting" block of a QNX telemetry-bridge snapshot.
## Both go through the same gating below so a field is shown only from the
## model step at which the C model has actually produced it:
##   dimensions  : from IDENTIFICATION       (fixture only; bridge has none)
##   weight      : from WEIGHT_STABLE        (never a settling "ramp")
##   class/dest  : from ROUTE_SELECTION      (raw C struct holds zeros before)
## While SAFE_STOPPED / PROCESS_FAULT the step that was interrupted is not in
## the bridge, so only values that were already valid for the SAME package id
## are kept ("latched"); nothing is synthesised.
## Unknown values are -1 / "" and are rendered as NOT_AVAILABLE by the UI.

const SRC_LIVE := "LIVE_QNX_TELEMETRY"
const SRC_FIXTURE := "FIXTURE"
const SRC_STALE := "STALE"
const SRC_DISCONNECTED := "DISCONNECTED"
const SRC_UNKNOWN := "UNKNOWN"
const NA := "NOT_AVAILABLE"

const S_IDENT := 3
const S_WEIGH_STABLE := 5
const S_ROUTE := 7
const S_PROCESS_FAULT := 18
const S_SAFE_STOPPED := 19

var _latch_id: int = -1
var _latch: Dictionary = {}

static func step_index(step_name: String) -> int:
	return SortingAdapter.STEP_NAMES.find(step_name)

static func unknown_state(source: String) -> Dictionary:
	return {
		"source": source, "step": -1, "step_name": "UNKNOWN", "step_ms": -1,
		"protective_stop": false, "process_fault": false,
		"has_current": false, "pkg": _empty_pkg(),
		"cnt": {"A": -1, "B": -1, "C": -1, "manual": -1, "reject": -1, "interrupted": -1},
		"completed_cycles": -1, "fault_flags": -1, "t_ms": -1,
		"fields_not_provided": ["everything"],
	}

static func _empty_pkg() -> Dictionary:
	return {"id": -1, "color": -1, "weight_g": -1, "w_cm": -1, "h_cm": -1, "l_cm": -1,
		"meas": -1, "cls": -1, "dest": -1, "station": -1, "proc": -1}

static func _name_idx(table: Array, v) -> int:
	if v is String:
		return table.find(v)
	return -1

static func _int_or(v, fallback: int) -> int:
	if v is int:
		return v
	if v is float:
		return int(v)
	return fallback

## Fixture record (parsed JSONL line) -> display state.
func from_fixture_row(row: Dictionary) -> Dictionary:
	var raw := {
		"source": SRC_FIXTURE,
		"step_name": str(row.get("step", "")),
		"step_ms": _int_or(row.get("step_ms", -1), -1),
		"protective_stop": bool(row.get("protective_stop", false)),
		"completed_cycles": _int_or(row.get("completed_cycles", -1), -1),
		"fault_flags": _int_or(row.get("fault_flags", -1), -1),
		"t_ms": _int_or(row.get("t_ms", -1), -1),
		"cnt": row.get("cnt", {}),
		"provides_dims": true, "provides_class": true, "provides_station": true,
		"has_current_known": true, "has_current": bool(row.get("has_current", false)),
		"pkg": row.get("pkg", {}),
	}
	return _finalize(raw)

## Bridge snapshot (from BridgeSnapshot.parse_line) -> display state.
func from_bridge(snap: Dictionary) -> Dictionary:
	var s: Dictionary = snap.get("sorting", {})
	if not bool(s.get("available", false)):
		var u := unknown_state(SRC_LIVE)
		u["protective_stop"] = str(snap.get("protective_state", "")) == "SAFE_STATE_ACTIVE"
		u["fields_not_provided"] = ["sorting block (bridge version < 1.1 or PLC data unavailable)"]
		return u
	var pk := {
		"id": s.get("package_id", -1), "color": s.get("package_color", ""),
		"weight_g": s.get("package_weight_g", -1), "dest": s.get("package_destination", ""),
	}
	var raw := {
		"source": SRC_LIVE,
		"step_name": str(s.get("step", "")),
		"step_ms": -1,
		"protective_stop": str(snap.get("protective_state", "")) == "SAFE_STATE_ACTIVE",
		"completed_cycles": _int_or(snap.get("completed_cycles", -1), -1),
		"fault_flags": _int_or(snap.get("plc_fault_mask", -1), -1),
		"t_ms": _int_or(snap.get("plc_snapshot_timestamp", -1), -1),
		"cnt": {"A": s.get("cnt_A", -1), "B": s.get("cnt_B", -1), "C": s.get("cnt_C", -1),
			"manual": s.get("cnt_manual", -1), "reject": s.get("cnt_reject", -1), "interrupted": -1},
		"provides_dims": false, "provides_class": false, "provides_station": false,
		"has_current_known": false, "has_current": false,
		"pkg": pk,
	}
	return _finalize(raw)

func _finalize(raw: Dictionary) -> Dictionary:
	var step_name: String = raw["step_name"]
	var step: int = step_index(step_name)
	var pk_in: Dictionary = raw["pkg"]
	var pkg := _empty_pkg()
	var not_provided: Array = []
	if not raw["provides_dims"]:
		not_provided.append("dimensions")
	if not raw["provides_class"]:
		not_provided.append("classification")
	if not raw["provides_station"]:
		not_provided.append("station")
	not_provided.append("conveyor speed")
	not_provided.append("package coordinates")
	not_provided.append("robot joints")
	if int(raw["step_ms"]) < 0:
		not_provided.append("step_ms")

	var in_flight := step > 0 and step < S_SAFE_STOPPED and step != S_PROCESS_FAULT
	var frozen := step == S_SAFE_STOPPED or step == S_PROCESS_FAULT
	var has_current: bool = bool(raw["has_current"])
	var pid: int = _int_or(pk_in.get("id", -1), -1)

	if step == 0 or step < 0:
		_latch_id = -1
		_latch = {}
		if raw["has_current_known"]:
			has_current = bool(raw["has_current"])
		else:
			has_current = false
	elif not raw["has_current_known"]:
		if frozen:
			has_current = _latch_id >= 0 and not _latch.get("completed", false)
			pid = _latch_id
		else:
			has_current = pid >= 0

	if has_current:
		if pid >= 0 and pid != _latch_id:
			_latch_id = pid
			_latch = {}
		pkg["id"] = pid if pid >= 0 else _latch_id
		var ci := _name_idx(SortingAdapter.COLOR_NAMES, pk_in.get("color", ""))
		if ci >= 0:
			_latch["color"] = ci
		pkg["color"] = int(_latch.get("color", -1))
		if in_flight:
			if step >= S_IDENT and raw["provides_dims"]:
				_latch["dims"] = [_int_or(pk_in.get("w_cm", -1), -1),
					_int_or(pk_in.get("h_cm", -1), -1), _int_or(pk_in.get("l_cm", -1), -1)]
			if step >= S_WEIGH_STABLE:
				_latch["weight_g"] = _int_or(pk_in.get("weight_g", -1), -1)
				if raw["provides_dims"]:
					_latch["meas"] = _name_idx(["MEASURED", "UNKNOWN"], pk_in.get("meas", ""))
			if step >= S_ROUTE:
				_latch["dest"] = _name_idx(SortingAdapter.DEST_NAMES, pk_in.get("dest", ""))
				if raw["provides_class"]:
					_latch["cls"] = _name_idx(SortingAdapter.CLASS_NAMES, pk_in.get("class", ""))
			if raw["provides_station"]:
				pkg["station"] = _name_idx(SortingAdapter.STATION_NAMES, pk_in.get("station", ""))
				pkg["proc"] = _name_idx(SortingAdapter.PROC_NAMES, pk_in.get("proc", ""))
			if step == 15:
				_latch["completed"] = true
		pkg["weight_g"] = int(_latch.get("weight_g", -1))
		pkg["dest"] = int(_latch.get("dest", -1))
		pkg["cls"] = int(_latch.get("cls", -1))
		pkg["meas"] = int(_latch.get("meas", -1))
		if _latch.has("dims"):
			var d: Array = _latch["dims"]
			pkg["w_cm"] = d[0]
			pkg["h_cm"] = d[1]
			pkg["l_cm"] = d[2]

	var cnt_in: Dictionary = raw["cnt"]
	var cnt := {}
	for k in ["A", "B", "C", "manual", "reject", "interrupted"]:
		cnt[k] = _int_or(cnt_in.get(k, -1), -1)
	return {
		"source": raw["source"], "step": step, "step_name": step_name if step >= 0 else "UNKNOWN",
		"step_ms": int(raw["step_ms"]),
		"protective_stop": bool(raw["protective_stop"]) or step == S_SAFE_STOPPED,
		"process_fault": step == S_PROCESS_FAULT,
		"has_current": has_current, "pkg": pkg, "cnt": cnt,
		"completed_cycles": int(raw["completed_cycles"]), "fault_flags": int(raw["fault_flags"]),
		"t_ms": int(raw["t_ms"]), "fields_not_provided": not_provided,
	}

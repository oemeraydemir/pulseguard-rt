class_name BridgeSnapshot
extends RefCounted

## Parses and type-validates one newline-delimited JSON telemetry record emitted by
## the QNX telemetry bridge (src/telemetry_bridge.c).
##
## Returns a normalized Dictionary on success, or null when the record is malformed
## (missing fields, wrong types). Malformed records are ignored by the client.

const STATE_NORMAL := "NORMAL"
const STATE_SAFE_ACTIVE := "SAFE_STATE_ACTIVE"
const STATE_RESET_REJECTED := "RESET_REJECTED"

const ACTUATOR_UNKNOWN := "UNKNOWN"
const ACTUATOR_STOP_ACK := "STOP_ACK_RECEIVED"
const ACTUATOR_SAFE_STOPPED := "SAFE_STOPPED"
const ACTUATOR_RESUME_ACK := "RESUME_ACK_RECEIVED"

const CMD_NONE := "NONE"
const CMD_SAFE_STOP := "SAFE_STOP"
const CMD_RESUME := "RESUME"

const PLC_UNAVAILABLE := "UNAVAILABLE"
## Verified PLC states from the actual cell_plc_state_t enum (prt_proto.h).
const PLC_STATES := [
	"IDLE", "APPROACH", "GRIP", "LIFT", "CARRY", "PLACE",
	"RELEASE", "RETURN", "STOPPED",
]

const PROTECTIVE_STATES := [STATE_NORMAL, STATE_SAFE_ACTIVE, STATE_RESET_REJECTED]
const ACTUATOR_RESULTS := [ACTUATOR_UNKNOWN, ACTUATOR_STOP_ACK, ACTUATOR_SAFE_STOPPED, ACTUATOR_RESUME_ACK]
const PENDING_CMDS := [CMD_NONE, CMD_SAFE_STOP, CMD_RESUME]

## Pipeline-3 (Dispatch cell) live capability. Additive schema contract:
##   "capabilities":{"pipeline3":"NOT_CONFIGURED"|"LIVE"|"STALE"|"UNSUPPORTED"}
## A declaration alone does NOT carry data. A `pipeline3` block is accepted
## ONLY when declared LIVE, has the expected schema/source and passes type
## validation. No producer exists in this build -> default NOT_CONFIGURED.
const PIPE_NOT_CONFIGURED := "NOT_CONFIGURED"
const PIPE_NOT_AVAILABLE := "NOT_AVAILABLE"
const PIPE_LIVE := "LIVE"
const PIPE_STALE := "STALE"
const PIPE_UNSUPPORTED := "UNSUPPORTED"
const PIPE_SCHEMA := "pipeline-3-live"
## Provenance values that are permitted to declare LIVE.  A fixture or any
## other non-QNX source is never accepted as LIVE (no mixing / fallback).
const PIPE_LIVE_SOURCES := ["QNX_SIMULATED"]

## Additive Task 5.6 PLC fields (optional: absent in older bridge JSON).
const PLC_KEYS := [
	"plc_data_available", "plc_state", "completed_cycles",
	"current_cycle", "plc_snapshot_timestamp",
]

## PLC model fault bits (src/plc_model.h PLC_F_*).  Observation only.
const PLC_FAULT_BITS := [
	[0x01, "SENSOR", "part sensor not confirmed during GRIP"],
	[0x02, "GRIPPER", "gripper feedback missing / part dropped"],
	[0x04, "GATE", "safety gate opened during motion"],
	[0x08, "COMM", "protective-core heartbeat timeout"],
	[0x10, "CYCLE", "step exceeded its time budget"],
	[0x20, "ESTOP", "E-stop pressed during motion"],
]

## Names of the set bits in a PLC fault mask (unknown bits reported as BIT_n).
static func plc_fault_names(mask: int) -> Array:
	var out: Array = []
	if mask <= 0:
		return out
	var known := 0
	for b in PLC_FAULT_BITS:
		known |= int(b[0])
		if mask & int(b[0]):
			out.append(str(b[1]))
	for i in range(8):
		if (mask & (1 << i)) and not (known & (1 << i)):
			out.append("BIT_%d" % i)
	return out

static func required_keys() -> Array:
	return [
		"timestamp", "stale", "protective_state", "fault_active",
		"active_fault_seq", "highest_fault_seq", "condition_cleared",
		"actuator_result", "pending_cmd", "pending_cmd_seq",
	]

static func _is_num(v) -> bool:
	return v is int or v is float

static func _as_int(v) -> int:
	if v is int:
		return v
	if v is float:
		return int(v)
	return 0

## ---- D13 four-arm extension ("d13-four-arm/2"), additive.  Observation only.
## The bridge reports the four arms (RED/BLUE/GREEN/YELLOW) independently.  A missing block (older bridge) is
## NOT_RECORDED, a malformed block is INVALID with NO values; neither is ever shown as idle/normal.  Zones are
## present ONLY for OBSERVED / STALE.  Provenance is always the SIMULATED plant: never a physical observation.
const FA_SCHEMA := "d13-four-arm/2"
## Version 2 adds `legacy_scalar` = the legacy-compatible scalar fields of the SAME snapshot (same cell_session + snapshot_rev as the zones).
## The top-level scalar fields of a bridge line come from the revision-less legacy query: relative to the four-arm block they are
## NOT_ESTABLISHED and are never compared with it.  A one-poll difference is not a plant fault.
const FA_PLC_STATES := ["IDLE", "APPROACH", "GRIP", "LIFT", "CARRY", "PLACE", "RELEASE", "RETURN", "STOPPED"]
const FA_ZONES := ["RED", "BLUE", "GREEN", "YELLOW"]
const FA_STATUSES := ["OBSERVED", "STALE", "UNSUPPORTED_LEGACY_CELL", "UNAVAILABLE_SOURCE", "QUERY_FAILED", "INVALID", "NOT_POLLED"]
const FA_STEPS := ["IDLE", "INFEED", "PACKAGE_DETECTED", "IDENTIFICATION", "WEIGHING", "WEIGHT_STABLE", "CLASSIFICATION",
	"ROUTE_SELECTION", "CONVEYOR_INDEXING", "ROBOT_APPROACH", "ROBOT_GRIP", "ROBOT_LIFT", "ROBOT_TRANSFER", "ROBOT_PLACE",
	"DESTINATION_VERIFY", "PACKAGE_COMPLETE", "REJECT_ROUTE", "MANUAL_INSPECTION", "PROCESS_FAULT", "SAFE_STOPPED"]
const FA_AMR := ["NOT_PRESENT", "DOCKING", "DOCKED", "LOADING", "READY_TO_DEPART", "DELIVERING", "RETURNING"]
const FA_PROVENANCE := "SIMULATED_NATIVE_VIA_SIMULATED_ADAPTER"

static func _fa_invalid(detail: String) -> Dictionary:
	return {"status": "INVALID", "detail": detail, "zones": [], "stale": false, "complete": false}

static func _fa_int(v) -> bool:
	return (v is int) or (v is float and float(v) == floor(float(v)) and float(v) >= 0.0)

static func parse_four_arm(data: Dictionary) -> Dictionary:
	if not data.has("four_arm"):
		return {"status": "NOT_RECORDED", "detail": "bridge line carries no four_arm block (older bridge): per-arm state NOT RECORDED, not idle", "zones": [], "stale": false, "complete": false}
	var b = data["four_arm"]
	if not (b is Dictionary):
		return _fa_invalid("four_arm is not an object")
	var d: Dictionary = b
	if str(d.get("schema", "")) != FA_SCHEMA:
		return _fa_invalid("unsupported four_arm schema")
	var st := str(d.get("status", ""))
	if not FA_STATUSES.has(st):
		return _fa_invalid("unknown four_arm status")
	var out := {"status": st, "detail": str(d.get("detail", "")) if d.get("detail", null) is String else "", "zones": [],
		"stale": bool(d.get("stale", false)), "complete": false,
		"cell_session_changes": int(d.get("cell_session_changes", 0)) if _fa_int(d.get("cell_session_changes", 0)) else 0,
		"revision_anomalies": int(d.get("revision_anomalies", 0)) if _fa_int(d.get("revision_anomalies", 0)) else 0,
		"provenance": "SIMULATED", "physical": false}
	if st != "OBSERVED" and st != "STALE":
		return out
	if str(d.get("provenance", "")) != FA_PROVENANCE:
		return _fa_invalid("unsupported provenance (only the simulated plant exists)")
	var zs = d.get("zones", null)
	if not (zs is Array) or (zs as Array).size() != 4:
		return _fa_invalid("zones must hold exactly 4 entries")
	var norm: Array = []
	var all_obs := true
	for i in range(4):
		var z = (zs as Array)[i]
		if not (z is Dictionary) or str(z.get("zone", "")) != FA_ZONES[i] or int(z.get("arm", -1)) != i:
			return _fa_invalid("zone %d identity mismatch" % i)
		var v := str(z.get("validity", ""))
		if not ["OBSERVED", "NOT_AVAILABLE", "NOT_RECORDED"].has(v):
			return _fa_invalid("zone %d validity invalid" % i)
		var e := {"zone": FA_ZONES[i], "arm": i, "validity": v}
		if v == "OBSERVED":
			if not FA_STEPS.has(str(z.get("step", ""))) or not FA_AMR.has(str(z.get("amr_state", ""))):
				return _fa_invalid("zone %d step/amr_state unknown" % i)
			for k in ["amr_cargo", "lane_len", "delivered", "amr_total_loaded", "amr_docks", "step_ms", "amr_ms"]:
				if not _fa_int(z.get(k, null)):
					return _fa_invalid("zone %d %s invalid" % [i, k])
				e[k] = int(z[k])
			if int(e["amr_cargo"]) > 6 or int(e["lane_len"]) > 8:
				return _fa_invalid("zone %d capacity exceeded" % i)
			var h = z.get("hand_package_id", null)
			if h != null and not _fa_int(h):
				return _fa_invalid("zone %d hand_package_id invalid" % i)
			e["hand_package_id"] = null if h == null else int(h)
			# per-zone lane/cargo package ids must be present, non-negative, and their length
			# must equal the depth counts lane_len / amr_cargo (strict, matches the C validator).
			for pair in [["lane_ids", "lane_len"], ["cargo_ids", "amr_cargo"]]:
				var ids = z.get(pair[0], null)
				if not (ids is Array) or (ids as Array).size() != int(e[pair[1]]):
					return _fa_invalid("zone %d %s length must equal %s" % [i, pair[0], pair[1]])
				for id_ in (ids as Array):
					if not _fa_int(id_):
						return _fa_invalid("zone %d %s must be non-negative integers" % [i, pair[0]])
				e[pair[0]] = ids
			e["step"] = str(z["step"]); e["amr_state"] = str(z["amr_state"])
		else:
			all_obs = false
		norm.append(e)
	if not _bool_ok(d.get("complete", null)) or bool(d["complete"]) != all_obs:
		return _fa_invalid("complete flag inconsistent with zone validity")
	out["zones"] = norm
	out["complete"] = all_obs
	out["cell_session"] = int(d.get("cell_session", 0)) if _fa_int(d.get("cell_session", null)) else 0
	out["snapshot_rev"] = int(d.get("snapshot_rev", 0)) if _fa_int(d.get("snapshot_rev", null)) else 0
	if int(out["cell_session"]) <= 0 or int(out["snapshot_rev"]) < 1:
		return _fa_invalid("value-bearing four_arm block without a valid cell_session / snapshot_rev")
	var ls := _parse_legacy_scalar(d.get("legacy_scalar", null), int(out["cell_session"]), int(out["snapshot_rev"]), norm)
	if str(ls.get("binding", "")) == "INVALID":
		return _fa_invalid(str(ls.get("detail", "legacy_scalar invalid")))
	out["legacy_scalar"] = ls
	out["toplevel_legacy_binding"] = "NOT_ESTABLISHED"
	out["plant_stopped"] = bool(d.get("plant_stopped", false))
	out["dws_step"] = str(d.get("dws_step", "")) if d.get("dws_step", null) is String else ""
	out["age_ms"] = int(d.get("age_ms", -1)) if _fa_int(d.get("age_ms", null)) else -1
	out["observed_ms"] = int(d.get("observed_ms", -1)) if _fa_int(d.get("observed_ms", null)) else -1
	out["plant_clock_ms"] = int(d.get("plant_clock_ms", -1)) if _fa_int(d.get("plant_clock_ms", null)) else -1
	return out

## Validates the same-snapshot legacy scalar object.  Returns {binding: SAME_SNAPSHOT|NOT_RECORDED|INVALID, ...}.  Never repairs a value.
static func _parse_legacy_scalar(v, session: int, rev: int, zones: Array) -> Dictionary:
	if not (v is Dictionary):
		return {"binding": "INVALID", "detail": "legacy_scalar missing (schema 2 requires SAME_SNAPSHOT or NOT_RECORDED)"}
	var b := str((v as Dictionary).get("binding", ""))
	if b == "NOT_RECORDED":
		return {"binding": "NOT_RECORDED"}
	if b != "SAME_SNAPSHOT":
		return {"binding": "INVALID", "detail": "legacy_scalar.binding invalid"}
	var d: Dictionary = v
	if not _fa_int(d.get("cell_session", null)) or int(d["cell_session"]) != session or not _fa_int(d.get("snapshot_rev", null)) or int(d["snapshot_rev"]) != rev:
		return {"binding": "INVALID", "detail": "legacy_scalar is not bound to this snapshot's cell_session / snapshot_rev"}
	if not _fa_int(d.get("plc_state", null)) or int(d["plc_state"]) >= FA_PLC_STATES.size():
		return {"binding": "INVALID", "detail": "legacy_scalar.plc_state out of range"}
	for k in ["completed_cycles", "plc_fault_mask", "cnt_manual", "cnt_reject"]:
		if not _fa_int(d.get(k, null)):
			return {"binding": "INVALID", "detail": "legacy_scalar.%s invalid" % k}
	if not FA_STEPS.has(str(d.get("legacy_step", ""))):
		return {"binding": "INVALID", "detail": "legacy_scalar.legacy_step unknown"}
	var pid = d.get("package_id", null)
	if pid != null and not _fa_int(pid):
		return {"binding": "INVALID", "detail": "legacy_scalar.package_id invalid"}
	var cz = d.get("cnt_zone", null)
	if not (cz is Array) or (cz as Array).size() != 4:
		return {"binding": "INVALID", "detail": "legacy_scalar.cnt_zone must hold 4 entries"}
	for i in range(4):
		if not _fa_int((cz as Array)[i]):
			return {"binding": "INVALID", "detail": "legacy_scalar.cnt_zone entry invalid"}
		var zi: Dictionary = zones[i]
		if str(zi.get("validity", "")) == "OBSERVED" and int(zi.get("delivered", -1)) != int((cz as Array)[i]):
			return {"binding": "INVALID", "detail": "legacy_scalar.cnt_zone[%d] differs from the zone of the SAME snapshot" % i}
	return {"binding": "SAME_SNAPSHOT", "plc_state": FA_PLC_STATES[int(d["plc_state"])], "completed_cycles": int(d["completed_cycles"]),
		"plc_fault_mask": int(d["plc_fault_mask"]), "legacy_step": str(d["legacy_step"]), "package_id": null if pid == null else int(pid),
		"cnt_zone": [int((cz as Array)[0]), int((cz as Array)[1]), int((cz as Array)[2]), int((cz as Array)[3])],
		"cnt_manual": int(d["cnt_manual"]), "cnt_reject": int(d["cnt_reject"]), "cell_session": session, "snapshot_rev": rev}

## Scalar view vs per-arm view of the SAME snapshot (same rule as pgrt four_arm.legacy_consistency).  Different revisions are never compared.
## `fa` = a parse_four_arm() result (live).  Returns {status: CONSISTENT|CONTRADICTION|NOT_ESTABLISHED|UNAVAILABLE, reason}.
static func four_arm_consistency(fa: Dictionary) -> Dictionary:
	if not ["OBSERVED", "STALE"].has(str(fa.get("status", ""))):
		return {"status": "UNAVAILABLE", "reason": "no value-bearing four-arm snapshot"}
	var ls = fa.get("legacy_scalar", null)
	if not (ls is Dictionary) or str((ls as Dictionary).get("binding", "")) != "SAME_SNAPSHOT":
		return {"status": "UNAVAILABLE", "reason": "the snapshot carries no scalar view of the same revision"}
	if int((ls as Dictionary).get("snapshot_rev", -1)) != int(fa.get("snapshot_rev", -2)):
		return {"status": "NOT_ESTABLISHED", "reason": "scalar view and arms are not tied to one revision"}
	var zs: Array = fa.get("zones", [])
	for z in zs:
		if str((z as Dictionary).get("validity", "")) != "OBSERVED":
			return {"status": "NOT_ESTABLISHED", "reason": "not every arm observed: the plant's scalar definition cannot be applied"}
	var exp := "SAFE_STOPPED" if bool(fa.get("plant_stopped", false)) else str(fa.get("dws_step", ""))
	if not bool(fa.get("plant_stopped", false)):
		for z in zs:
			if str((z as Dictionary).get("step", "IDLE")) != "IDLE":
				exp = str((z as Dictionary).get("step"))
				break
	if exp == str((ls as Dictionary).get("legacy_step", "")):
		return {"status": "CONSISTENT", "reason": "revision %d: scalar step %s equals the plant's definition over the four arms" % [int(fa.get("snapshot_rev", 0)), exp]}
	return {"status": "CONTRADICTION", "reason": "revision %d: scalar step %s but arms imply %s (same snapshot)" % [int(fa.get("snapshot_rev", 0)), str((ls as Dictionary).get("legacy_step", "")), exp]}

static func _bool_ok(v) -> bool:
	return v is bool

## Parses a single JSON line. Returns a normalized Dictionary or null.
static func parse_line(line: String):
	var text := line.strip_edges()
	if text.is_empty():
		return null
	var data = JSON.parse_string(text)
	if data == null or not (data is Dictionary):
		return null
	for k in required_keys():
		if not data.has(k):
			return null
	# Type validation. JSON numbers arrive as float; accept int or float for numerics.
	if not (data["timestamp"] is int) and not (data["timestamp"] is float):
		return null
	if not (data["stale"] is bool):
		return null
	if not (data["protective_state"] is String):
		return null
	if not (data["fault_active"] is bool):
		return null
	if not (data["active_fault_seq"] is int) and not (data["active_fault_seq"] is float):
		return null
	if not (data["highest_fault_seq"] is int) and not (data["highest_fault_seq"] is float):
		return null
	if not (data["condition_cleared"] is bool):
		return null
	if not (data["actuator_result"] is String):
		return null
	if not (data["pending_cmd"] is String):
		return null
	if not (data["pending_cmd_seq"] is int) and not (data["pending_cmd_seq"] is float):
		return null

	# --- additive PLC fields (Task 5.6). Optional for backward compatibility. ---
	var plc_avail: bool = bool(data.get("plc_data_available", false))
	var plc_state: String = PLC_UNAVAILABLE
	if plc_avail and data.get("plc_state", null) is String:
		var ps := str(data["plc_state"])
		plc_state = ps if PLC_STATES.has(ps) else "UNKNOWN"
	var completed: int = 0
	var current_cycle: int = 0
	var plc_ts: int = 0
	if plc_avail:
		completed = _as_int(data.get("completed_cycles", 0))
		current_cycle = _as_int(data.get("current_cycle", 0))
		plc_ts = _as_int(data.get("plc_snapshot_timestamp", 0))

	# Additive Stage B observability. Wrong types are treated as "not provided",
	# never as a value (no fabrication).
	var plc_mask: int = -1
	if plc_avail and (data.get("plc_fault_mask", null) is float or data.get("plc_fault_mask", null) is int):
		plc_mask = _as_int(data["plc_fault_mask"]) & 0xFF
	var mgr_reason: String = ""
	if data.get("manager_last_reason", null) is String:
		mgr_reason = str(data["manager_last_reason"])
	var mgr_uptime: int = -1
	if data.get("manager_uptime_ms", null) is float or data.get("manager_uptime_ms", null) is int:
		mgr_uptime = _as_int(data["manager_uptime_ms"])

	# Additive bridge v1.1 sorting block.  Valid ONLY when the bridge sent a
	# recognised sorting_step string while PLC data is available; otherwise the
	# whole block is "not available" (never a default value).
	var sorting := {"available": false}
	var sstep = data.get("sorting_step", null)
	if plc_avail and sstep is String and SortingAdapter.STEP_NAMES.has(str(sstep)):
		sorting = {
			"available": true,
			"step": str(sstep),
			"package_id": _as_int(data.get("package_id", -1)) if _is_num(data.get("package_id", null)) else -1,
			"package_color": str(data["package_color"]) if data.get("package_color", null) is String else "",
			"package_weight_g": _as_int(data.get("package_weight_g", -1)) if _is_num(data.get("package_weight_g", null)) else -1,
			"package_destination": str(data["package_destination"]) if data.get("package_destination", null) is String else "",
			"cnt_A": _as_int(data.get("cnt_A", -1)) if _is_num(data.get("cnt_A", null)) else -1,
			"cnt_B": _as_int(data.get("cnt_B", -1)) if _is_num(data.get("cnt_B", null)) else -1,
			"cnt_C": _as_int(data.get("cnt_C", -1)) if _is_num(data.get("cnt_C", null)) else -1,
			"cnt_manual": _as_int(data.get("cnt_manual", -1)) if _is_num(data.get("cnt_manual", null)) else -1,
			"cnt_reject": _as_int(data.get("cnt_reject", -1)) if _is_num(data.get("cnt_reject", null)) else -1,
			"cnt_Y": _as_int(data.get("cnt_Y", -1)) if _is_num(data.get("cnt_Y", null)) else -1,
		}
	var schema_version: String = str(data["version"]) if data.get("version", null) is String else ""

	# --- additive capability declaration + optional pipeline-3 block ---
	# Capability alone never produces data. An undeclared / NOT_CONFIGURED /
	# malformed capability keeps live pipeline status NOT_AVAILABLE. This is
	# intentionally separate from the sorting block: no mixing, no fallback
	# to the fixture, and no fields invented from the legacy serial model.
	var pipeline3_status: String = PIPE_NOT_CONFIGURED
	var caps = data.get("capabilities", null)
	if caps is Dictionary and (caps as Dictionary).get("pipeline3", null) is String:
		pipeline3_status = str((caps as Dictionary)["pipeline3"])
	var pipeline3 := {"available": false, "status": PIPE_NOT_AVAILABLE, "reason": "capability NOT_CONFIGURED"}
	if pipeline3_status == PIPE_LIVE:
		var pb = data.get("pipeline3", null)
		if pb is Dictionary and str((pb as Dictionary).get("schema", "")) == PIPE_SCHEMA:
			var source := str((pb as Dictionary).get("source", ""))
			if source.is_empty():
				pipeline3["reason"] = "MALFORMED: missing source"
			elif not PIPE_LIVE_SOURCES.has(source):
				pipeline3["status"] = PIPE_UNSUPPORTED
				pipeline3["reason"] = "source not a verified QNX live provenance: " + source
			elif bool((pb as Dictionary).get("stale", true)) or bool(data.get("stale", true)):
				pipeline3["status"] = PIPE_STALE
				pipeline3["reason"] = "producer or bridge snapshot stale"
			else:
				# Only validated fields are copied; missing fields stay absent.
				# Keep step/timestamp/package/robot/AMR raw until a producer is
				# verified. No serial sorting field is mapped here.
				pipeline3["available"] = true
				pipeline3["status"] = PIPE_LIVE
				pipeline3["reason"] = "declared LIVE by producer: " + source
				pipeline3["schema"] = PIPE_SCHEMA
				pipeline3["source"] = source
				for k in ["timestamp", "t_ms", "stopped", "dws_step", "packages"]:
					if (pb as Dictionary).has(k):
						pipeline3[k] = (pb as Dictionary)[k]
				# Direct per-zone terminal counters, zone only (never computed by
				# subtraction).  Each is typed and optional: a missing counter is
				# kept absent (NOT EXPOSED), never defaulted to zero.
				var zones := {}
				var zsrc = (pb as Dictionary).get("zones", null)
				if zsrc is Dictionary:
					for zk in ["RED", "BLUE", "GREEN", "YELLOW"]:
						if (zsrc as Dictionary).has(zk) and _is_num((zsrc as Dictionary)[zk]):
							zones[zk] = _as_int((zsrc as Dictionary)[zk])
				pipeline3["zones"] = zones
		elif pb == null:
			pipeline3["reason"] = "capability LIVE but no pipeline block"
		else:
			pipeline3["status"] = PIPE_UNSUPPORTED
			pipeline3["reason"] = "MALFORMED/UNSUPPORTED pipeline block"
	elif pipeline3_status == PIPE_STALE:
		pipeline3["status"] = PIPE_STALE
		pipeline3["reason"] = "producer declared STALE"
	elif pipeline3_status == PIPE_UNSUPPORTED:
		pipeline3["status"] = PIPE_UNSUPPORTED
		pipeline3["reason"] = "producer declared UNSUPPORTED"

	return {
		"timestamp": _as_int(data["timestamp"]),
		"stale": bool(data["stale"]),
		"protective_state": str(data["protective_state"]),
		"fault_active": bool(data["fault_active"]),
		"active_fault_seq": _as_int(data["active_fault_seq"]),
		"highest_fault_seq": _as_int(data["highest_fault_seq"]),
		"condition_cleared": bool(data["condition_cleared"]),
		"actuator_result": str(data["actuator_result"]),
		"pending_cmd": str(data["pending_cmd"]),
		"pending_cmd_seq": _as_int(data["pending_cmd_seq"]),
		"plc_data_available": plc_avail,
		"plc_state": plc_state,
		"completed_cycles": completed,
		"current_cycle": current_cycle,
		"plc_snapshot_timestamp": plc_ts,
		# --- additive Stage B fields; absent in older bridge JSON -> sentinels ---
		"plc_fault_mask": plc_mask,            # -1 = not provided / PLC unavailable
		"manager_last_reason": mgr_reason,     # "" = not provided / no valid manager snapshot
		"manager_uptime_ms": mgr_uptime,       # -1 = not provided / no valid manager snapshot
		"sorting": sorting,                    # {"available": false} when absent / invalid
		"schema_version": schema_version,      # "" = older bridge without a version field
		"capabilities": {"pipeline3": pipeline3_status},
		"pipeline3": pipeline3,                # {"available": false} unless declared + validated
		"four_arm": parse_four_arm(data),      # additive d13-four-arm/2 block (NOT_RECORDED / INVALID / UNAVAILABLE are explicit statuses)
	}

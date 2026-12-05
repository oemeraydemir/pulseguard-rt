class_name FourArmTwinState
extends RefCounted

## ONE canonical state contract for the four-arm 3D Digital Twin (RED / BLUE / GREEN / YELLOW).
##
## LIVE mode and REPLAY mode both produce EXACTLY this dictionary and nothing else reaches the 3D scene:
##   from_live(parse_four_arm result)      <- bridge line, validated by BridgeSnapshot.parse_four_arm
##   from_replay(FourArmReplay.replay_input()) <- recorded pgrt frame, validated here with the same rules
## The twin scene keeps NO arm-state copy of its own: it renders the last applied dictionary and the dictionary is the
## readback.  This file is pure (static functions, no node, no timer, no socket, no command path): it can neither
## drive a PLC/robot/AMR nor alter the plant, and it carries no protective authority.
##
## Honesty rules enforced here (not in the renderer):
##   * Only OBSERVED (live) / RECORDED / HELD (replay) arms carry values.  Missing, stale-without-values, invalid,
##     unsupported and not-established arms carry NO values: there is nothing to render as idle, stopped or healthy.
##   * Arm POSITION and MOTION are not part of the plant model (the authoritative model has step, hand package, AMR state,
##     lane/cargo depth and counters only).  They are carried as NOT_AVAILABLE; any pose the scene draws is derived from
##     the step name (state-based) and is labelled as such.
##   * Provenance is always SIMULATED and physical is always false: a rendered arm is never a physical robot observation.

const SCHEMA := "pulseguard.four_arm_twin/1"
const ZONES := ["RED", "BLUE", "GREEN", "YELLOW"]
const MODE_NONE := "NONE"
const MODE_LIVE := "LIVE"
const MODE_REPLAY := "REPLAY"

## Per-arm state classes.  VALUE-BEARING: OBSERVED, STALE, RECORDED, HELD, HELD_BOUNDARY.  Everything else carries no values.
const VALUE_CLASSES := ["OBSERVED", "STALE", "RECORDED", "HELD", "HELD_BOUNDARY"]
const VALUE_KEYS := ["step", "amr_state", "hand_package_id", "amr_cargo", "lane_len", "delivered", "amr_total_loaded", "amr_docks", "step_ms", "amr_ms"]
const COUNT_KEYS := ["amr_cargo", "lane_len", "delivered", "amr_total_loaded", "amr_docks"]
const TIMER_KEYS := ["step_ms", "amr_ms"]

static func _int_ok(v) -> bool:
	return (v is int and int(v) >= 0) or (v is float and float(v) == floor(float(v)) and float(v) >= 0.0)

static func _blank_arm(i: int, state_class: String, why: String) -> Dictionary:
	return {"zone": ZONES[i], "arm": i, "state_class": state_class, "has_values": false, "why": why,
		"position": "NOT_AVAILABLE", "motion": "NOT_AVAILABLE"}

## Strict per-zone validation (same limits as the C validator / BridgeSnapshot.parse_four_arm).  Returns "" if valid, else the reason.
static func zone_problem(z, i: int) -> String:
	if not (z is Dictionary):
		return "zone %d is not an object" % i
	var d: Dictionary = z
	if str(d.get("zone", "")) != ZONES[i] or not _int_ok(d.get("arm", null)) or int(d.get("arm", -1)) != i:
		return "zone %d identity mismatch" % i
	if str(d.get("validity", "")) != "OBSERVED":
		return ""
	if not BridgeSnapshot.FA_STEPS.has(str(d.get("step", ""))):
		return "zone %d step unknown" % i
	if not BridgeSnapshot.FA_AMR.has(str(d.get("amr_state", ""))):
		return "zone %d amr_state unknown" % i
	for k in COUNT_KEYS:
		if not _int_ok(d.get(k, null)):
			return "zone %d %s invalid" % [i, k]
	for k in TIMER_KEYS:                       # timers are display-only and may be absent in older recordings
		if d.has(k) and not _int_ok(d.get(k, null)):
			return "zone %d %s invalid" % [i, k]
	if int(d["amr_cargo"]) > 6 or int(d["lane_len"]) > 8:
		return "zone %d capacity exceeded" % i
	var h = d.get("hand_package_id", null)
	if h != null and not _int_ok(h):
		return "zone %d hand_package_id invalid" % i
	# per-zone lane/cargo package ids: present, non-negative, length == the depth count.
	for pair in [["lane_ids", "lane_len"], ["cargo_ids", "amr_cargo"]]:
		var ids = d.get(pair[0], null)
		if not (ids is Array) or (ids as Array).size() != int(d[pair[1]]):
			return "zone %d %s length must equal %s" % [i, pair[0], pair[1]]
		for id_ in (ids as Array):
			if not _int_ok(id_):
				return "zone %d %s must be non-negative integers" % [i, pair[0]]
	return ""

static func _copy_values(z: Dictionary) -> Dictionary:
	var out := {}
	for k in VALUE_KEYS:
		if z.has(k):
			out[k] = z[k] if z[k] == null or z[k] is String else int(z[k])
	for k in ["lane_ids", "cargo_ids"]:
		if z.has(k):
			out[k] = z[k]
	if not out.has("hand_package_id"):
		out["hand_package_id"] = null
	return out

## status words that carry no values -> the per-arm class and the reason shown to the operator
static func _class_for_status(status: String) -> String:
	match status:
		"INVALID":
			return "INVALID"
		"UNSUPPORTED_LEGACY_CELL":
			return "UNSUPPORTED"
		"UNAVAILABLE_SOURCE", "QUERY_FAILED", "NOT_POLLED":
			return "UNAVAILABLE"
		"NOT_RECORDED":
			return "NOT_RECORDED"
		_:
			return "NOT_RECORDED"

## A state with NO arm values at all (nothing received / replay not started / link absent).
static func none_state(mode: String, status: String, detail: String) -> Dictionary:
	var arms: Array = []
	for i in range(4):
		arms.append(_blank_arm(i, _class_for_status(status), detail))
	return _finish({"schema": SCHEMA, "mode": mode, "status": status, "detail": detail, "stale": false, "complete": false,
		"cell_session": "", "snapshot_rev": -1, "plant_clock_ms": -1, "observed_ms": -1, "dws_step": "", "plant_stopped": false,
		"arms": arms, "legacy_consistency": {"status": "UNAVAILABLE", "reason": "no value-bearing four-arm snapshot"}, "replay": {}})

## Builds the canonical state from one normalised four-arm BLOCK (live parse result or replay frame payload).
## `arm_class_ok` is the class given to arms whose zone is OBSERVED: OBSERVED / STALE (live) or RECORDED / HELD / HELD_BOUNDARY (replay).
static func _from_block(mode: String, block: Dictionary, arm_class_ok: String, session_text: String) -> Dictionary:
	var status := str(block.get("status", "NOT_RECORDED"))
	var detail := str(block.get("detail", "")) if block.get("detail", null) is String else ""
	if status != "OBSERVED" and status != "STALE":
		return none_state(mode, status, detail if detail != "" else "no value-bearing four-arm snapshot (%s)" % status)
	var zs = block.get("zones", null)
	if not (zs is Array) or (zs as Array).size() != 4:
		return none_state(mode, "INVALID", "zones must hold exactly 4 entries")
	var arms: Array = []
	var all_obs := true
	for i in range(4):
		var prob := zone_problem((zs as Array)[i], i)
		if prob != "":
			return none_state(mode, "INVALID", prob)       # one bad zone invalidates the snapshot: nothing is repaired or kept
	for i in range(4):
		var z: Dictionary = (zs as Array)[i]
		var v := str(z.get("validity", ""))
		if v == "OBSERVED":
			var a := {"zone": ZONES[i], "arm": i, "state_class": arm_class_ok, "has_values": true, "why": "",
				"position": "NOT_AVAILABLE", "motion": "NOT_AVAILABLE"}
			a.merge(_copy_values(z))
			arms.append(a)
		else:
			all_obs = false
			arms.append(_blank_arm(i, "NOT_AVAILABLE" if v == "NOT_AVAILABLE" else "NOT_RECORDED", "the source did not provide this arm (%s)" % v))
	var cons: Dictionary = block.get("legacy_consistency", {}) if block.get("legacy_consistency", null) is Dictionary else \
		{"status": "UNAVAILABLE", "reason": "no scalar view of the same snapshot recorded"}
	return _finish({"schema": SCHEMA, "mode": mode, "status": status, "detail": detail, "stale": status == "STALE",
		"complete": all_obs, "cell_session": session_text, "snapshot_rev": int(block.get("snapshot_rev", -1)) if _int_ok(block.get("snapshot_rev", null)) else -1,
		"plant_clock_ms": int(block.get("plant_clock_ms", -1)) if _int_ok(block.get("plant_clock_ms", null)) else -1,
		"observed_ms": int(block.get("observed_ms", -1)) if _int_ok(block.get("observed_ms", null)) else -1,
		"dws_step": str(block.get("dws_step", "")) if block.get("dws_step", null) is String else "",
		"plant_stopped": bool(block.get("plant_stopped", false)), "arms": arms, "legacy_consistency": cons, "replay": {}})

static func _session_text(v) -> String:
	if v is String:
		return str(v)
	if _int_ok(v) and int(v) > 0:
		return "fa-%d" % int(v)
	return ""

## LIVE: `fa` is a BridgeSnapshot.parse_four_arm() result.  `link_live` = the cockpit currently has a live link.
## A dead link yields NO values (the last snapshot is never shown as current).
static func from_live(fa: Dictionary, link_live: bool) -> Dictionary:
	if not link_live:
		return none_state(MODE_LIVE, "NOT_POLLED", "no live bridge link: arm state is unknown, not idle")
	var st := str(fa.get("status", "NOT_RECORDED"))
	if st == "OBSERVED" or st == "STALE":
		var blk: Dictionary = fa.duplicate()
		blk["legacy_consistency"] = BridgeSnapshot.four_arm_consistency(fa)
		return _from_block(MODE_LIVE, blk, "OBSERVED" if st == "OBSERVED" else "STALE", _session_text(fa.get("cell_session", null)))
	return none_state(MODE_LIVE, st, str(fa.get("detail", "")))

## REPLAY: `ri` = FourArmReplay.replay_input(): {held: canonical pgrt four_arm dict or {}, held_frame, pos, total, boundary_after_held,
## frames_since_held, segment, segment_start, ...}.  The held frame is applied as recorded; it is never mixed with live data.
static func from_replay(ri: Dictionary) -> Dictionary:
	var held: Dictionary = ri.get("held", {}) if ri.get("held", null) is Dictionary else {}
	var out: Dictionary
	if held.is_empty():
		out = none_state(MODE_REPLAY, "NOT_RECORDED", "replay is before the first recorded four-arm snapshot (or the bundle holds none): arm state NOT RECORDED, not idle")
	else:
		var cls := "RECORDED"
		if bool(ri.get("boundary_after_held", false)):
			cls = "HELD_BOUNDARY"
		elif int(ri.get("frames_since_held", 0)) > 0:
			cls = "HELD"
		var blk: Dictionary = held.duplicate()
		out = _from_block(MODE_REPLAY, blk, cls, _session_text(held.get("cell_session", null)))
	out["replay"] = {"frame": int(ri.get("pos", -1)) + 1, "total": int(ri.get("total", 0)), "held_frame": int(ri.get("held_frame", -1)),
		"frames_since_held": int(ri.get("frames_since_held", -1)), "boundary_after_held": bool(ri.get("boundary_after_held", false)),
		"boundaries_passed": int(ri.get("boundaries_passed", 0)), "segment": int(ri.get("segment", 0)), "segment_start": bool(ri.get("segment_start", false)),
		"playing": bool(ri.get("playing", false)), "at_end": bool(ri.get("at_end", false)), "layer": str(ri.get("layer", "")),
		"evidence_class": ri.get("evidence_class", {}) if ri.get("evidence_class", null) is Dictionary else {}}
	return _finish(out)

## Adds provenance, the operator banner and a content key.  Idempotent.
static func _finish(s: Dictionary) -> Dictionary:
	s["provenance"] = "SIMULATED"
	s["physical"] = false
	s["position"] = "NOT_AVAILABLE"
	s["motion"] = "NOT_AVAILABLE"
	s["authority"] = "NONE"
	s["banner"] = banner_for(s)
	s["key"] = content_key(s)
	return s

static func banner_for(s: Dictionary) -> String:
	var mode := str(s.get("mode", MODE_NONE))
	var rp: Dictionary = s.get("replay", {}) if s.get("replay", null) is Dictionary else {}
	if mode == MODE_REPLAY:
		var t := "REPLAY · RECORDED · SIMULATED · historical, NOT live"
		if not rp.is_empty():
			t += " · frame %d/%d" % [int(rp.get("frame", 0)), int(rp.get("total", 0))]
		if bool(rp.get("boundary_after_held", false)):
			t += " · SESSION/CLOCK BOUNDARY passed since the last snapshot"
		elif int(rp.get("frames_since_held", 0)) > 0:
			t += " · held %d frame(s), not observed in between" % int(rp.get("frames_since_held", 0))
		return t
	if mode == MODE_LIVE:
		var st := str(s.get("status", ""))
		if st == "OBSERVED":
			return "LIVE · QNX SIMULATION · plant state, not physical · snapshot rev %d (%s)" % [int(s.get("snapshot_rev", -1)), str(s.get("cell_session", ""))]
		if st == "STALE":
			return "LIVE LINK DEGRADED · STALE last-known values · SIMULATED"
		return "LIVE · NO FOUR-ARM DATA (%s) · arm state unknown, not idle" % st
	return "NO SOURCE · nothing applied"

## Stable signature of everything the renderer shows (changes only when a displayed fact changes; timers are excluded).
static func content_key(s: Dictionary) -> String:
	var parts: PackedStringArray = []
	parts.append(str(s.get("mode", ""))); parts.append(str(s.get("status", ""))); parts.append(str(s.get("cell_session", "")))
	parts.append(str(s.get("snapshot_rev", -1))); parts.append(str(s.get("plant_stopped", false))); parts.append(str(s.get("dws_step", "")))
	var rp: Dictionary = s.get("replay", {}) if s.get("replay", null) is Dictionary else {}
	parts.append(str(rp.get("frame", "-"))); parts.append(str(rp.get("boundary_after_held", "-")))
	for a in s.get("arms", []):
		var d: Dictionary = a
		var p: PackedStringArray = [str(d.get("state_class", ""))]
		for k in ["step", "amr_state", "hand_package_id", "amr_cargo", "lane_len", "delivered", "amr_total_loaded", "amr_docks"]:
			p.append(str(d.get(k, "-")))
		# package identities are displayed facts too: an id-only change (same counts) MUST change the key, otherwise the scene
		# would skip the redraw as "identical content".  Absent ids are keyed as "-" (distinct from an empty list).
		for k in ["lane_ids", "cargo_ids"]:
			p.append(str(d.get(k, "-")))
		parts.append("|".join(p))
	return ";".join(parts)

## ONE interpretation of (authoritative depth count, package-id list) for a lane or an AMR cargo bay.  Live and replay both reach the
## renderer through this canonical state, and the renderer calls this function; nothing else maps ids to cartons.
## The COUNT is authoritative for how many cartons exist.  The id list only labels them, and only where that is unambiguous:
##   EMPTY      count 0 and no ids                       -> no cartons
##   COMPLETE   ids.size()==count, every id valid        -> slot k carries ids[k]
##   PARTIAL    ids.size()==count, some entries invalid  -> valid slots carry their id, the invalid slots are unavailable (-1)
##   DUPLICATE  as COMPLETE but a valid id repeats       -> ids kept as given and the repeats flagged (not rejected: the wire contract
##                                                          does not forbid it; the flag is a display diagnostic only)
##   MISSING    ids absent / not an array                -> `count` cartons, ALL unavailable (-1); no id is invented
##   MISMATCH   ids.size()!=count                        -> `count` cartons, ALL unavailable (-1); nothing is truncated, padded or guessed,
##                                                          because with a different length no slot-to-id mapping is established
## A valid id is an integer 0..0xFFFFFFFF (uint32 on the wire; 0 IS a valid package id: the model counter starts at 0).
## Returns {status, count, ids: Array[int] (len == count, -1 = unavailable), dup: Array[bool] (len == count), note}.
static func identity_plan(ids, count: int) -> Dictionary:
	var n := maxi(count, 0)
	var out_ids: Array = []
	var dup: Array = []
	for _k in range(n):
		out_ids.append(-1)
		dup.append(false)
	var plan := {"status": "EMPTY", "count": n, "ids": out_ids, "dup": dup, "note": ""}
	if not (ids is Array):
		if n > 0:
			plan["status"] = "MISSING"
			plan["note"] = "ids absent (%d carton(s), identity unavailable)" % n
		return plan
	var arr: Array = ids
	if arr.size() != n:
		plan["status"] = "MISMATCH"
		plan["note"] = "%d id(s) for count %d (identity unavailable)" % [arr.size(), n]
		return plan
	if n == 0:
		return plan
	var bad := 0
	var seen := {}
	var any_dup := false
	for k in range(n):
		var v = arr[k]
		var ok: bool = (v is int and int(v) >= 0 and int(v) <= 4294967295) or (v is float and float(v) == floor(float(v)) and float(v) >= 0.0 and float(v) <= 4294967295.0)
		if not ok:
			bad += 1
			continue
		var iv := int(v)
		out_ids[k] = iv
		if seen.has(iv):
			any_dup = true
			dup[k] = true
			dup[seen[iv]] = true
		else:
			seen[iv] = k
	if bad > 0:
		plan["status"] = "PARTIAL"
		plan["note"] = "%d of %d id(s) invalid (those cartons: identity unavailable)" % [bad, n]
	elif any_dup:
		plan["status"] = "DUPLICATE"
		plan["note"] = "duplicate package id(s) in one list (shown as given)"
	else:
		plan["status"] = "COMPLETE"
	return plan

static func arm_of(s: Dictionary, zone: String) -> Dictionary:
	var i := ZONES.find(zone)
	var arms: Array = s.get("arms", [])
	if i < 0 or arms.size() != 4:
		return {}
	return arms[i]

static func has_any_values(s: Dictionary) -> bool:
	for a in s.get("arms", []):
		if bool((a as Dictionary).get("has_values", false)):
			return true
	return false

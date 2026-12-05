extends SceneTree

## Headless test: lane / AMR-cargo PACKAGE IDs reach the ACTUAL rendered carton nodes of the 4-zone 3D twin.
## It inspects the instantiated scene (MeshInstance3D cartons, their "PackageLabel" Label3D children and their runtime metadata) -
## not a parser dictionary and not a source string.  Live and replay both enter through the same canonical FourArmTwinState.
## Run: godot --headless --path godot --script res://tests/headless_package_id_render_test.gd
## Headless PASS is NOT visual acceptance, NOT live QNX bridge evidence and NOT physical-equipment evidence.

var _fails := 0
var _checks := 0
var _shell: Control
var _frames := 0
var _dc

func _ck(cond: bool, msg: String) -> void:
	_checks += 1
	if cond:
		print("PASS  ", msg)
	else:
		_fails += 1
		print("FAIL  ", msg)

# ---------- builders (same block shape the bridge emits; ids are explicit so every expectation is traceable) ----------
func _zone(i: int, lane_ids: Array, cargo_ids: Array, hand = null, step: String = "IDLE") -> Dictionary:
	return {"zone": BridgeSnapshot.FA_ZONES[i], "arm": i, "validity": "OBSERVED", "step": step, "hand_package_id": hand, "amr_state": "DOCKED",
		"amr_cargo": cargo_ids.size(), "lane_len": lane_ids.size(), "delivered": 0, "amr_total_loaded": 0, "amr_docks": 0, "step_ms": 0, "amr_ms": 0,
		"lane_ids": lane_ids, "cargo_ids": cargo_ids}

func _block(zones: Array, rev: int = 5) -> Dictionary:
	return {"schema": BridgeSnapshot.FA_SCHEMA, "status": "OBSERVED", "detail": null, "stale": false, "cell_session_changes": 0, "revision_anomalies": 0,
		"provenance": BridgeSnapshot.FA_PROVENANCE, "cell_session": 9, "snapshot_rev": rev, "observed_ms": 1000, "plant_clock_ms": 500, "age_ms": 10,
		"complete": true, "plant_stopped": false, "dws_step": "IDLE", "zones": zones,
		"legacy_scalar": {"binding": "SAME_SNAPSHOT", "cell_session": 9, "snapshot_rev": rev, "plc_state": 2, "completed_cycles": 0, "plc_fault_mask": 0,
			"legacy_step": "IDLE", "package_id": null, "cnt_zone": [0, 0, 0, 0], "cnt_manual": 0, "cnt_reject": 0}}

## set a zone's lane / cargo ids AND the matching depth count together (a consistent source snapshot)
func _set_lane(zs: Array, z: int, ids: Array) -> void:
	zs[z]["lane_ids"] = ids
	zs[z]["lane_len"] = ids.size()

func _set_cargo(zs: Array, z: int, ids: Array) -> void:
	zs[z]["cargo_ids"] = ids
	zs[z]["amr_cargo"] = ids.size()

## default distinct ids per zone: lane 1000+100*z+j, cargo 2000+100*z+j (zone encoded in the id -> cross-zone leaks are detectable)
func _default_zones(lane_n: Array, cargo_n: Array) -> Array:
	var zs: Array = []
	for i in range(4):
		var l: Array = []
		var c: Array = []
		for j in range(int(lane_n[i])):
			l.append(1000 + 100 * i + j)
		for j in range(int(cargo_n[i])):
			c.append(2000 + 100 * i + j)
		zs.append(_zone(i, l, c))
	return zs

func _live(zones: Array, rev: int = 5) -> Dictionary:
	return FourArmTwinState.from_live(BridgeSnapshot.parse_four_arm({"four_arm": _block(zones, rev)}), true)

## cartons as (kind, zone, slot, id, identity, label) tuples, from the scene readback
func _map() -> Array:
	var out: Array = []
	for r in _dc.four_arm_cartons():
		out.append([r["kind"], r["zone"], r["slot"], r["package_id"], r["identity"], r["label"]])
	return out

func _ids_of(kind: String, zone: String) -> Array:
	var out: Array = []
	for r in _dc.four_arm_cartons():
		if r["kind"] == kind and r["zone"] == zone:
			out.append(r["package_id"])
	return out

func _row(kind: String, zone: String, slot: int) -> Dictionary:
	for r in _dc.four_arm_cartons():
		if r["kind"] == kind and r["zone"] == zone and r["slot"] == slot:
			return r
	return {}

func _node_ids() -> Dictionary:
	var d := {}
	for r in _dc.four_arm_cartons():
		d["%s/%s/%d" % [r["kind"], r["zone"], r["slot"]]] = (r["node"] as Node).get_instance_id()
	return d

## direct scene-tree walk (independent of four_arm_cartons()): every visible FACarton_* node under the twin root and the AMR nodes
func _tree_visible_cartons() -> Array:
	var out: Array = []
	var roots: Array = [_dc._fa_root]
	for a in _dc._amrs:
		roots.append(a)
	for r in roots:
		for n in (r as Node).find_children("FACarton_*", "MeshInstance3D", true, false):
			if (n as MeshInstance3D).visible:
				out.append(n)
	return out

func _initialize() -> void:
	var ps: PackedScene = load("res://cockpit/cockpit_shell.tscn")
	_ck(ps != null, "cockpit shell scene loads")
	if ps != null:
		_shell = ps.instantiate()
		root.add_child(_shell)

func _process(_dt: float) -> bool:
	_frames += 1
	if _shell == null:
		_finish()
		return true
	if _frames < 15:
		return false
	_dc = _shell._dispatch
	_ck(_dc != null and _dc.has_method("four_arm_cartons"), "dispatch scene exposes the carton readback")
	if _dc != null and _dc.has_method("four_arm_cartons"):
		_run()
	_finish()
	return true

func _run() -> void:
	_plan_unit_checks()
	_lane_and_cargo_identity()
	_single_update_and_removal()
	_unavailable_identity()
	_duplicates()
	_held_package_isolation()
	_replay_and_repeat()
	_leave_mode()

# ---------------------------------------------------------------------------------------------------------------------
func _plan_unit_checks() -> void:
	var p := FourArmTwinState.identity_plan([0, 7], 2)
	_ck(p["status"] == "COMPLETE" and p["ids"] == [0, 7], "plan: id 0 is a VALID package id (model counter starts at 0)")
	_ck(FourArmTwinState.identity_plan([], 0)["status"] == "EMPTY" and FourArmTwinState.identity_plan(null, 0)["status"] == "EMPTY", "plan: zero packages -> EMPTY, no cartons")
	_ck(FourArmTwinState.identity_plan(null, 2)["status"] == "MISSING" and FourArmTwinState.identity_plan(null, 2)["ids"] == [-1, -1], "plan: absent ids -> MISSING, all unavailable (nothing invented)")
	_ck(FourArmTwinState.identity_plan([5], 2)["status"] == "MISMATCH" and FourArmTwinState.identity_plan([5], 2)["ids"] == [-1, -1], "plan: too few ids -> MISMATCH, ALL unavailable (no truncation, no padding)")
	_ck(FourArmTwinState.identity_plan([5, 6, 7], 2)["status"] == "MISMATCH" and FourArmTwinState.identity_plan([5, 6, 7], 2)["ids"] == [-1, -1], "plan: too many ids -> MISMATCH, ALL unavailable")
	_ck(FourArmTwinState.identity_plan([5], 0)["status"] == "MISMATCH" and FourArmTwinState.identity_plan([5], 0)["count"] == 0, "plan: ids but count 0 -> MISMATCH, the authoritative count (0) wins")
	var bad := FourArmTwinState.identity_plan([5, -3, "NOT_RECORDED", 4294967296, 1.5, 6], 6)
	_ck(bad["status"] == "PARTIAL" and bad["ids"] == [5, -1, -1, -1, -1, 6], "plan: negative / NOT_RECORDED / >uint32 / fractional ids -> unavailable per slot, valid slots keep their id")
	var dup := FourArmTwinState.identity_plan([5, 6, 5], 3)
	_ck(dup["status"] == "DUPLICATE" and dup["ids"] == [5, 6, 5] and dup["dup"] == [true, false, true], "plan: duplicates kept as given and flagged (not rejected, not rewritten)")
	_ck(FourArmTwinState.identity_plan([5.0, 6.0], 2)["ids"] == [5, 6], "plan: integral JSON floats are accepted as ids")
	# content_key must see id-only changes (regression: identical-content early return would skip the redraw)
	var a := _live(_default_zones([2, 0, 0, 0], [0, 0, 0, 0]))
	var zb := _default_zones([2, 0, 0, 0], [0, 0, 0, 0])
	_set_lane(zb, 0, [1000, 1555])
	var b := _live(zb)
	_ck(a["key"] != b["key"], "content_key changes when ONLY a lane id changes (same counts, same revision)")

func _lane_and_cargo_identity() -> void:
	var st := _live(_default_zones([2, 1, 3, 0], [0, 2, 1, 4]))
	_ck(_dc.apply_four_arm_state(st), "live canonical state accepted by the twin")
	var zn: Array = FourArmTwinState.ZONES
	var ok_lane := true
	var ok_cargo := true
	for z in range(4):
		var arm: Dictionary = st["arms"][z]
		for j in range(int(arm["lane_len"])):
			var r: Dictionary = _row("lane", zn[z], j)
			ok_lane = ok_lane and not r.is_empty() and r["package_id"] == int(arm["lane_ids"][j]) and r["identity"] == "KNOWN" and r["label"] == "#%d" % int(arm["lane_ids"][j])
		for j in range(int(arm["amr_cargo"])):
			var r2: Dictionary = _row("cargo", zn[z], j)
			ok_cargo = ok_cargo and not r2.is_empty() and r2["package_id"] == int(arm["cargo_ids"][j]) and r2["identity"] == "KNOWN" and r2["label"] == "#%d" % int(arm["cargo_ids"][j])
	_ck(ok_lane, "every lane carton carries its zone's authoritative lane package id (node meta + label)")
	_ck(ok_cargo, "every AMR cargo carton carries its zone's authoritative cargo package id (node meta + label)")
	var total := 2 + 1 + 3 + 0 + 0 + 2 + 1 + 4
	_ck(_dc.four_arm_cartons().size() == total and _tree_visible_cartons().size() == total, "rendered carton count == authoritative counts (%d), by readback AND by direct scene-tree walk" % total)
	# the label text on the actual Label3D node equals the canonical id
	var n0: MeshInstance3D = _row("lane", "RED", 1)["node"]
	var lab: Label3D = n0.get_node("PackageLabel")
	_ck(lab.text == "#1001" and int(n0.get_meta("fa_package_id")) == 1001 and str(n0.get_meta("fa_zone")) == "RED" and str(n0.get_meta("fa_kind")) == "lane", "inspected node: PackageLabel text and runtime metadata match the canonical state")
	var n1: MeshInstance3D = _row("cargo", "YELLOW", 3)["node"]
	_ck(n1.get_parent() == _dc._amrs[3] and (n1.get_node("PackageLabel") as Label3D).text == "#2303", "AMR cargo carton is a child of ITS zone's AMR node and shows #2303")
	# zone isolation: ids encode their zone; no id appears in another zone
	var iso := true
	for r in _dc.four_arm_cartons():
		var zi: int = r["zone_index"]
		var base: int = 1000 if r["kind"] == "lane" else 2000
		iso = iso and r["package_id"] >= base + 100 * zi and r["package_id"] < base + 100 * zi + 100
	_ck(iso, "four-zone isolation: every carton shows an id belonging to its own zone")
	var applied: Dictionary = _dc.four_arm_applied()
	_ck(applied["arms"][0]["lane_ids"] == [1000, 1001] and applied["arms"][3]["cargo_ids"] == [2300, 2301, 2302, 2303], "canonical state keeps the per-arm id lists (source of the rendering)")

func _single_update_and_removal() -> void:
	_dc.apply_four_arm_state(_live(_default_zones([2, 1, 3, 0], [0, 2, 1, 4])))
	var before := _map()
	var nodes_before := _node_ids()
	# (4) change ONE lane id, same counts, same revision
	var zs := _default_zones([2, 1, 3, 0], [0, 2, 1, 4])
	_set_lane(zs, 0, [1000, 1555])
	_ck(_dc.apply_four_arm_state(_live(zs)), "id-only change (same counts, same revision) is applied, not skipped as identical content")
	var after := _map()
	var diff := 0
	var changed = null
	for i in range(before.size()):
		if before[i] != after[i]:
			diff += 1
			changed = after[i]
	_ck(before.size() == after.size() and diff == 1 and changed != null and changed[0] == "lane" and changed[1] == "RED" and changed[2] == 1 and changed[3] == 1555, "updating one package id changes exactly that carton (lane RED slot 1 -> #1555); all other cartons unchanged")
	var nodes_after := _node_ids()
	var kept := 0
	for k in nodes_before:
		if k != "lane/RED/1" and nodes_after.get(k, -1) == nodes_before[k]:
			kept += 1
	_ck(kept == nodes_before.size() - 1, "all other cartons keep the same node instance (stable identity across updates)")
	_ck(not (1001 in _ids_of("lane", "RED")), "the replaced id #1001 is no longer shown anywhere in its lane")
	# repeated identical update keeps everything
	var again := _node_ids()
	_dc.apply_four_arm_state(_live(zs, 6))
	_ck(_node_ids() == again and _map() == after, "re-applying unchanged package ids (new revision) keeps every carton instance and mapping")
	# (5) removal of the lane head: queue shifts; the removed id's carton is released, nothing inherits its id
	_dc.apply_four_arm_state(_live(_default_zones([2, 1, 3, 0], [0, 2, 1, 4]), 7))
	var head_node: MeshInstance3D = _row("lane", "RED", 0)["node"]
	var tail_node: MeshInstance3D = _row("lane", "RED", 1)["node"]
	var zr := _default_zones([2, 1, 3, 0], [0, 2, 1, 4])
	_set_lane(zr, 0, [1001])
	_dc.apply_four_arm_state(_live(zr, 8))
	var red := _ids_of("lane", "RED")
	_ck(red == [1001], "removing lane package #1000 leaves only #1001 in the RED lane")
	_ck(_row("lane", "RED", 0)["node"] == tail_node and int(tail_node.get_meta("fa_package_id")) == 1001, "the surviving package keeps its own carton instance (now slot 0)")
	_ck(not head_node.visible and int(head_node.get_meta("fa_package_id")) == -1 and str(head_node.get_meta("fa_identity")) == "FREE" and (head_node.get_node("PackageLabel") as Label3D).text == "", "the removed package's carton is released: hidden, id cleared, label empty (identity not transferred)")
	_ck(_tree_visible_cartons().size() == _dc.four_arm_cartons().size(), "readback and direct tree walk agree after removal")
	# other zones untouched by the RED removal
	_ck(_ids_of("lane", "GREEN") == [1200, 1201, 1202] and _ids_of("cargo", "YELLOW") == [2300, 2301, 2302, 2303], "other zones keep their ids after a RED removal")
	# replacement: different id at the same slot/count
	var zp := _default_zones([2, 1, 3, 0], [0, 2, 1, 4])
	_set_lane(zp, 0, [4242])
	_dc.apply_four_arm_state(_live(zp, 9))
	_ck(_ids_of("lane", "RED") == [4242] and not (1001 in _ids_of("lane", "RED")), "package replacement: the new id is shown and the old id is gone")
	# growth
	var zg := _default_zones([2, 1, 3, 0], [0, 2, 1, 4])
	_set_lane(zg, 0, [4242, 4243, 4244])
	_dc.apply_four_arm_state(_live(zg, 10))
	_ck(_ids_of("lane", "RED") == [4242, 4243, 4244] and _row("lane", "RED", 0)["node"] != null, "package added: count and ids grow together")
	# zero packages
	_dc.apply_four_arm_state(_live(_default_zones([0, 0, 0, 0], [0, 0, 0, 0]), 11))
	_ck(_dc.four_arm_cartons().is_empty() and _tree_visible_cartons().is_empty(), "zero packages: no visible carton anywhere")

func _unavailable_identity() -> void:
	# The canonical LIVE/REPLAY state layer rejects such zones outright (INVALID, no values).  The renderer must ALSO never invent an id if it is
	# handed a canonical-schema state whose arm lacks / garbles ids, so the states below are built by editing a valid canonical state.
	var base := _live(_default_zones([2, 1, 3, 0], [0, 2, 1, 4]), 20)
	var st: Dictionary = base.duplicate(true)
	(st["arms"][0] as Dictionary).erase("lane_ids")                              # count 2, ids ABSENT
	st["key"] = FourArmTwinState.content_key(st)
	_ck(_dc.apply_four_arm_state(st), "state with absent lane ids is rendered (observational), not dropped")
	var r0: Dictionary = _row("lane", "RED", 0)
	var r1: Dictionary = _row("lane", "RED", 1)
	_ck(_dc.four_arm_cartons().size() == 13 and r0["identity"] == "UNAVAILABLE" and r1["identity"] == "UNAVAILABLE" and r0["package_id"] == -1 and r0["label"] == "ID n/a", "valid count + missing ids: 2 cartons, identity UNAVAILABLE ('ID n/a'), no id invented")
	_ck(_ids_of("lane", "GREEN") == [1200, 1201, 1202], "missing ids in RED do not affect other zones")
	_ck(_dc._fa_arm_text(0, st["arms"][0], "OBSERVED", true).contains("PACKAGE IDs: lane MISSING"), "arm status text exposes the diagnostic (lane MISSING)")
	# mismatch: fewer ids than count -> NO truncation, NO partial assignment
	var st2: Dictionary = base.duplicate(true)
	(st2["arms"][2] as Dictionary)["lane_ids"] = [1200]                           # count 3, one id
	st2["key"] = FourArmTwinState.content_key(st2)
	_dc.apply_four_arm_state(st2)
	var g := _ids_of("lane", "GREEN")
	_ck(g == [-1, -1, -1] and not (1200 in g), "count/id mismatch (3 vs 1): 3 cartons, ALL identity-unavailable, the lone id is not attached to any carton")
	_ck(_dc._fa_arm_text(2, st2["arms"][2], "OBSERVED", true).contains("lane MISMATCH"), "mismatch diagnostic shown in the arm text")
	# mismatch: more ids than count
	var st3: Dictionary = base.duplicate(true)
	(st3["arms"][1] as Dictionary)["lane_ids"] = [1100, 1101, 1102]               # count 1, three ids
	st3["key"] = FourArmTwinState.content_key(st3)
	_dc.apply_four_arm_state(st3)
	_ck(_ids_of("lane", "BLUE") == [-1], "more ids than count: exactly the authoritative count of cartons (1), identity unavailable, ids not truncated into view")
	# invalid element (NOT_RECORDED marker) in a right-sized list: only that slot is unavailable
	var st4: Dictionary = base.duplicate(true)
	(st4["arms"][3] as Dictionary)["cargo_ids"] = [2300, "NOT_RECORDED", 2302, -7]
	st4["key"] = FourArmTwinState.content_key(st4)
	_dc.apply_four_arm_state(st4)
	_ck(_ids_of("cargo", "YELLOW") == [2300, -1, 2302, -1], "invalid / NOT_RECORDED entries: only those cartons are unavailable; neighbours keep their own ids")
	_ck(_row("cargo", "YELLOW", 1)["label"] == "ID n/a", "an unavailable carton says so on its label")
	# the same facts through the REAL state layer: strict rejection, nothing drawn, nothing invented
	var zbad := _default_zones([2, 1, 3, 0], [0, 2, 1, 4])
	zbad[0]["lane_ids"] = [1000]                                                   # deliberately inconsistent: lane_len stays 2
	var inv := _live(zbad, 21)
	_ck(inv["status"] == "INVALID" and not FourArmTwinState.has_any_values(inv), "state layer: count/id mismatch -> whole snapshot INVALID with no values (existing strict contract preserved)")
	_dc.apply_four_arm_state(inv)
	_ck(_dc.four_arm_cartons().is_empty(), "INVALID state: no cartons at all (no identity, no count shown)")
	var znone := _default_zones([2, 1, 3, 0], [0, 2, 1, 4])
	znone[0].erase("lane_ids")
	_ck(_live(znone, 22)["status"] == "INVALID", "state layer: absent ids on a value-bearing zone -> INVALID (not repaired)")

func _duplicates() -> void:
	var zs := _default_zones([3, 0, 0, 0], [0, 0, 0, 0])
	_set_lane(zs, 0, [5, 6, 5])
	var st := _live(zs, 30)
	_ck(st["status"] == "OBSERVED", "state layer does not reject duplicate ids (wire contract has no uniqueness rule)")
	_dc.apply_four_arm_state(st)
	_ck(_ids_of("lane", "RED") == [5, 6, 5] and _row("lane", "RED", 0)["flag"] == "DUPLICATE" and _row("lane", "RED", 2)["flag"] == "DUPLICATE" and _row("lane", "RED", 1)["flag"] == "" and _row("lane", "RED", 0)["label"] == "#5 dup", "duplicate ids are drawn as given, the repeats flagged on the label and in metadata")
	_ck(_dc._fa_arm_text(0, st["arms"][0], "OBSERVED", true).contains("lane DUPLICATE"), "duplicate diagnostic shown in the arm text")
	_set_lane(zs, 0, [5, 6, 7])
	_dc.apply_four_arm_state(_live(zs, 31))
	_ck(_ids_of("lane", "RED") == [5, 6, 7] and _row("lane", "RED", 2)["flag"] == "", "after the duplicate is resolved the flag is gone and each carton shows one id")

func _held_package_isolation() -> void:
	# hand package 77 while lane ids / cargo ids are different, then with a lane id that equals the held id
	var zs := _default_zones([2, 2, 0, 0], [0, 1, 0, 0])
	zs[1]["hand_package_id"] = 77
	zs[1]["step"] = "ROBOT_GRIP"
	_dc.apply_four_arm_state(_live(zs, 40))
	var map1 := _map()
	_ck(_dc._fa_held_label[1].text.begins_with("#77") and _ids_of("lane", "BLUE") == [1100, 1101] and _ids_of("cargo", "BLUE") == [2100], "held package label (#77) is separate: lane and cargo identities of the same zone are untouched")
	zs[1]["hand_package_id"] = 88
	_dc.apply_four_arm_state(_live(zs, 41))
	_ck(_dc._fa_held_label[1].text.begins_with("#88") and _map() == map1, "changing only the held package changes only the held label; lane/cargo mapping identical")
	zs[1]["hand_package_id"] = null
	_dc.apply_four_arm_state(_live(zs, 42))
	_ck(_dc._fa_held_label[1].text == "" and _map() == map1, "dropping the held package clears the held label without touching lane/cargo cartons")
	zs[1]["hand_package_id"] = 1101                                              # held id equal to a lane id: two independent displays
	_dc.apply_four_arm_state(_live(zs, 43))
	_ck(_dc._fa_held_label[1].text.begins_with("#1101") and _row("lane", "BLUE", 1)["label"] == "#1101" and _row("lane", "BLUE", 1)["node"] != _dc._robots[1]["held"], "held id equal to a lane id: lane carton keeps its id, the held mesh is a different node")
	_ck(_row("lane", "BLUE", 1)["flag"] == "", "held/lane coincidence is not flagged as a duplicate (different lists; no protocol rule checked)")

func _replay_frame(session: String, zones: Array, rev: int) -> Dictionary:
	return {"kind": "EVENT", "event_type": "FOUR_ARM_SNAPSHOT", "layer": "plc_adapter_cell", "clock": "c", "session": session, "frame_id": rev, "ref": {"run_id": "r", "seq": rev},
		"four_arm": {"status": "OBSERVED", "layer": "plc_adapter_cell", "cell_session": session, "snapshot_rev": rev, "complete": true, "plant_stopped": false, "dws_step": "IDLE", "zones": zones}}

func _replay_and_repeat() -> void:
	var live_zones := _default_zones([1, 1, 1, 1], [1, 1, 1, 1])
	var live := _live(live_zones, 50)
	_dc.apply_four_arm_state(live)
	var live_map := _map()
	# recorded frames with DIFFERENT ids than the live view
	var rz1 := _default_zones([2, 0, 1, 0], [0, 1, 0, 2])
	_set_lane(rz1, 0, [7001, 7002])
	_set_cargo(rz1, 3, [8001, 8002])
	var rz2 := _default_zones([1, 0, 1, 0], [0, 1, 0, 2])
	_set_lane(rz2, 0, [7002])
	_set_cargo(rz2, 3, [8001, 8002])
	var rpl := FourArmReplay.new()
	rpl.load_frames({"frames": [_replay_frame("fa-9", rz1, 1), _replay_frame("fa-9", rz2, 2)]})
	rpl.seek_frame(0)
	_shell.twin_replay_changed(rpl.twin_state())
	_ck(_dc.four_arm_mode() == "REPLAY" and _ids_of("lane", "RED") == [7001, 7002] and _ids_of("cargo", "YELLOW") == [8001, 8002], "replay frame 1: the RECORDED ids reach the carton nodes (mode REPLAY)")
	_ck(not (1000 in _ids_of("lane", "RED")), "no live id leaks into the replay view")
	var map_f1 := _map()
	var node_7002: MeshInstance3D = _row("lane", "RED", 1)["node"]
	rpl.seek_frame(1)
	_shell.twin_replay_changed(rpl.twin_state())
	_ck(_ids_of("lane", "RED") == [7002] and _row("lane", "RED", 0)["node"] == node_7002, "replay frame 2: #7001 removed, #7002 keeps its carton (deterministic frame transition)")
	rpl.seek_frame(0)
	_shell.twin_replay_changed(rpl.twin_state())
	_ck(_map() == map_f1, "replaying the same canonical frame again reproduces the identical identity mapping")
	_shell.twin_replay_changed(rpl.twin_state())
	_ck(_map() == map_f1, "re-applying the same frame is idempotent")
	# live and replay share ONE interpretation: the same zones through both paths give the same mapping
	var same_zones := _default_zones([2, 1, 3, 0], [0, 2, 1, 4])
	rpl.load_frames({"frames": [_replay_frame("fa-9", same_zones, 1)]})
	rpl.seek_frame(0)
	_shell.twin_replay_changed(rpl.twin_state())
	var via_replay := _map()
	_shell.twin_replay_ended()
	_dc.apply_four_arm_state(_live(same_zones, 51))
	_ck(_map() == via_replay and via_replay.size() == 13, "identical zones via REPLAY and via LIVE give the identical id mapping (one canonical interpretation)")
	# replay frame WITHOUT identity information (older recording): honest, nothing invented
	var old_zones := _default_zones([2, 0, 0, 0], [0, 0, 0, 0])
	old_zones[0].erase("lane_ids")
	old_zones[0].erase("cargo_ids")
	rpl.load_frames({"frames": [_replay_frame("fa-9", old_zones, 1)]})
	rpl.seek_frame(0)
	var ost: Dictionary = rpl.twin_state()
	_ck(ost["status"] == "INVALID" and not FourArmTwinState.has_any_values(ost), "replay frame without lane/cargo ids -> canonical state INVALID with no values (ids stay missing; nothing inferred from counts, order or neighbours)")
	_shell.twin_replay_changed(ost)
	_ck(_dc.four_arm_cartons().is_empty() and _dc.four_arm_mode() == "REPLAY", "that frame draws no cartons and no identities")
	_shell.twin_replay_ended()
	_ck(_dc.four_arm_mode() != "REPLAY" and _dc.four_arm_cartons().is_empty(), "after replay ends no replay carton or id remains visible")
	_dc.apply_four_arm_state(_live(same_zones, 52))
	_ck(_map() == via_replay, "live resumes with the live ids only")

func _leave_mode() -> void:
	_dc.apply_four_arm_state(_live(_default_zones([2, 1, 3, 4], [1, 2, 1, 4]), 60))
	_dc.apply_four_arm_state(_live(_with_hand(), 61))
	_ck(_dc.four_arm_cartons().size() > 0, "precondition: cartons visible before leaving four-arm mode")
	_dc.leave_four_arm_mode()
	_ck(_tree_visible_cartons().is_empty() and _dc.four_arm_cartons().is_empty(), "leaving four-arm mode: NO four-arm carton stays visible (cargo cartons live under the shared AMR nodes)")
	var held_empty := true
	for hl in _dc._fa_held_label:
		held_empty = held_empty and (hl as Label3D).text == ""
	_ck(held_empty, "leaving four-arm mode: the four-arm held-package label is cleared (cannot decorate a fixture package)")
	_dc.enter_four_arm_mode()
	_dc.apply_four_arm_state(_live(_default_zones([1, 0, 0, 0], [0, 0, 0, 0]), 62))
	_ck(_ids_of("lane", "RED") == [1000] and _tree_visible_cartons().size() == 1, "re-entering four-arm mode renders fresh state only (no stale carton)")

func _with_hand() -> Array:
	var zs := _default_zones([2, 1, 3, 4], [1, 2, 1, 4])
	zs[1]["hand_package_id"] = 77
	zs[1]["step"] = "ROBOT_GRIP"
	return zs

func _finish() -> void:
	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	print("PACKAGE_ID_RENDER ", "PASS" if _fails == 0 else "FAIL")
	quit(1 if _fails > 0 else 0)

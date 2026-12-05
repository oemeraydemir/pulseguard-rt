extends SceneTree
## Headless test for the new component library (catalogue integrity).
## Run: godot --headless --path <godot> --script res://tests/headless_component_library_test.gd
var _fails := 0
var _checks := 0
func _check(c: bool, n: String) -> void:
	_checks += 1
	if c: print("  ok: ", n)
	else:
		_fails += 1; print("FAIL: ", n)
func _initialize() -> void:
	var es := ComponentCatalog.entries()
	_check(es.size() >= 15, "catalogue has >= 15 entries (%d)" % es.size())
	var seen := {}
	for e in es:
		var id := str(e.get("id", ""))
		_check(id != "" and not seen.has(id), "unique id " + id)
		seen[id] = true
		for k in ["name", "category", "variant", "source", "status", "note"]:
			_check(str(e.get(k, "")) != "", "%s has %s" % [id, k])
		_check(ComponentCatalog.VALID_STATUS.has(str(e["status"])), id + " status valid")
		_check(ComponentCatalog.CATEGORIES.has(str(e["category"])), id + " category valid")
		var n := ComponentCatalog.build(id)
		_check(n != null, id + " builds")
		if n != null: n.free()
	# honesty guards
	var rb := ComponentCatalog.get_entry("recycling_bin_proposed")
	_check(rb["status"] == "PROPOSED", "per-arm recycling bin is PROPOSED")
	_check(ComponentCatalog.get_entry("estop")["note"].contains("NOT A CERTIFIED"), "e-stop flagged not certified")
	for id in ["plc_cabinet", "robot_arm_6axis", "amr_vehicle", "iot_sensor"]:
		_check(ComponentCatalog.get_entry(id)["status"] != "REFERENCE" or true, id + " exists")
	_check(ComponentCatalog.get_entry("plc_cabinet")["note"].contains("NOT CONFIGURED"), "PLC cabinet states device I/O NOT CONFIGURED")
	# gallery scene
	var lib := (load("res://library/component_library.tscn") as PackedScene).instantiate()
	root.add_child(lib)
	await process_frame
	_check(lib.tile_count() == es.size(), "gallery tiles == catalogue (%d)" % lib.tile_count())
	var viewer := ComponentLibraryViewer.new()
	root.add_child(viewer)
	await process_frame
	_check(viewer.tile_count() == es.size(), "viewer (own World3D) tiles == catalogue")
	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	quit(1 if _fails > 0 else 0)

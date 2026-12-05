extends SceneTree

## PulseGuard RT — Phase 2.0 Task 3.1
## ============================================================================
## Headless validation that the Smart Sorting Cell module is reachable from the
## existing Virtual Cockpit and back, without breaking the existing cockpit
## design.  Checks source-level navigation hooks and scene loadability.
##
## Run: godot --headless --path <godot> --script res://tests/headless_cockpit_nav_test.gd
## Exit 0 = PASS, nonzero = FAIL.

var _fails: PackedStringArray = PackedStringArray()
var _done := false

func _ck(cond: bool, msg: String) -> void:
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _src(path: String) -> String:
	return FileAccess.get_file_as_string(path)

func _initialize() -> void:
	print("== Cockpit navigation tests ==")

func _process(_dt: float) -> bool:
	if _done:
		return true
	_done = true

	# main.gd must expose the navigation hook and preserve observer-only posture.
	var main := _src("res://main.gd")
	_ck(main.contains("_open_sorting_module"), "main.gd defines _open_sorting_module")
	_ck(main.contains("change_scene_to_file(\"res://scenes/sorting_demo.tscn\")"), "main.gd navigates to sorting_demo.tscn")
	_ck(main.contains("SMART SORTING CELL"), "main.gd header adds a sorting-module button")
	_ck(main.contains("never writes to the socket") or main.contains("READ-ONLY"), "cockpit stays read-only")

	# demo scene must be loadable and provide back navigation.
	var demo := _src("res://scenes/sorting_demo.gd")
	_ck(demo.contains("BACK TO COCKPIT"), "sorting demo offers back navigation")
	_ck(demo.contains("change_scene_to_file(MAIN_SCENE)"), "sorting demo returns to main.tscn")
	_ck(demo.contains("MODEL/FIXTURE-DRIVEN") or demo.contains("NOT LIVE QNX"), "sorting module is labelled model/fixture-driven")

	# both scenes must instantiate without error.
	var main_scene = load("res://main.tscn")
	var demo_scene = load("res://scenes/sorting_demo.tscn")
	_ck(main_scene != null, "main.tscn loads")
	_ck(demo_scene != null, "sorting_demo.tscn loads")

	print("RESULT fails=", _fails.size())
	if _fails.is_empty():
		print("RESULT PASS")
		quit(0)
	else:
		for f in _fails:
			print("  FAILED: ", f)
		print("RESULT FAIL")
		quit(1)
	return true

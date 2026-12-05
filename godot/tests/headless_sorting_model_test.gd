extends SceneTree

## OBSOLETE after Phase C: uses removed local-model APIs of sorting_cell_3d.gd
## (force_step / set_seed / run.scan ...).  Superseded by tests/headless_shell_test.gd.
## NOT run in this delivery; kept for history.

## PulseGuard RT — Phase 2.0 Task 3
## ============================================================================
## Headless validation that the Godot adapter (sorting_model.gd) mirrors the
## verified C sorting model (sorting_plc.h: 60/60 PASS on QNX).  The same
## scenarios run here so the digital twin displays exactly the model's states.
## Run: godot --headless --path <godot> --script res://tests/headless_sorting_model_test.gd
## Exit 0 = PASS, nonzero = FAIL.

const SCAN_MS := 100

var _fails: PackedStringArray = PackedStringArray()

func _ck(cond: bool, msg: String) -> void:
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _run(s, n: int, protect: bool) -> void:
	for i in n:
		s.scan(SCAN_MS, protect)

func _run_until_step(s, target: int, protect: bool, budget: int) -> bool:
	for i in budget:
		s.scan(SCAN_MS, protect)
		if s.step == target:
			return true
	return false

func _initialize() -> void:
	print("== SortingAdapter model parity tests ==")
	_test_determinism()
	_test_attributes()
	_test_classify_default()
	_test_recipe_configurable()
	_test_dest()
	_test_full_cycle()
	_test_settle()
	_test_protective_freeze()
	_test_resume()
	_test_lifecycle()
	_test_counters()
	_test_reject()
	_test_fault_latch()
	print("RESULT fails=", _fails.size())
	if _fails.is_empty():
		print("RESULT PASS")
		quit(0)
	else:
		for f in _fails:
			print("  FAILED: ", f)
		print("RESULT FAIL")
		quit(1)

func _test_determinism() -> void:
	var a := SortingRun.new(12345)
	var b := SortingRun.new(12345)
	var same := true
	for i in 8:
		a.start(); b.start()
		if a.current["id"] != b.current["id"] or a.current["color"] != b.current["color"] \
			or a.current["width_cm"] != b.current["width_cm"] \
			or a.current["height_cm"] != b.current["height_cm"] \
			or a.current["length_cm"] != b.current["length_cm"] \
			or a.current["weight_g"] != b.current["weight_g"] \
			or a.current["measurement_status"] != b.current["measurement_status"]:
			same = false
	_ck(same, "same seed -> identical 8-package sequence")

func _test_attributes() -> void:
	var s := SortingRun.new(1)
	s.start()
	_ck(s.current["color"] == SortingAdapter.PkgColor.GREEN and s.current["width_cm"] == 10 \
		and s.current["height_cm"] == 8 and s.current["length_cm"] == 12 \
		and s.current["weight_g"] == 200, "package id0 green 10x8x12/200g measured")
	s.start()
	_ck(s.current["color"] == SortingAdapter.PkgColor.BLUE and s.current["weight_g"] == 550 \
		and s.current["measurement_status"] == SortingAdapter.MeasStatus.MEASURED, "package id1 blue/550g")
	s.start()
	_ck(s.current["color"] == SortingAdapter.PkgColor.RED and s.current["weight_g"] == 1500, "package id2 red/1500g")
	s.start()
	_ck(s.current["color"] == SortingAdapter.PkgColor.YELLOW and s.current["weight_g"] == 2000 \
		and s.current["measurement_status"] == SortingAdapter.MeasStatus.UNKNOWN, "package id3 yellow/unknown")

func _test_classify_default() -> void:
	var s := SortingRun.new(1)
	s.start(); _ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.GREEN_SMALL_LIGHT, "green -> GREEN_SMALL_LIGHT")
	s.start(); _ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.BLUE_MEDIUM, "blue -> BLUE_MEDIUM")
	s.start(); _ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.RED_LARGE_HEAVY, "red -> RED_LARGE_HEAVY")
	s.start(); _ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.YELLOW_UNKNOWN_OOS, "yellow -> YELLOW_UNKNOWN_OOS")

func _test_recipe_configurable() -> void:
	var s := SortingRun.new(1)
	s.start()
	_ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.GREEN_SMALL_LIGHT, "green default classify OK")
	s.recipe["green_max_dim_cm"] = 8
	_ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.YELLOW_UNKNOWN_OOS, "green max_dim shrink -> YELLOW")
	s.recipe["green_max_dim_cm"] = 15; s.recipe["green_max_weight_g"] = 150
	_ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.YELLOW_UNKNOWN_OOS, "green max_weight shrink -> YELLOW")
	s = SortingRun.new(1)
	s.start(); s.start()
	s.recipe["blue_max_dim_cm"] = 20
	_ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.YELLOW_UNKNOWN_OOS, "blue max_dim shrink -> YELLOW")
	s = SortingRun.new(1)
	s.start(); s.start(); s.start()
	s.recipe["red_min_dim_cm"] = 45
	_ck(SortingAdapter.classify(s.current, s.recipe) == SortingAdapter.PkgClass.YELLOW_UNKNOWN_OOS, "red min_dim raise -> YELLOW")

func _test_dest() -> void:
	_ck(SortingAdapter.destination_for(SortingAdapter.PkgClass.GREEN_SMALL_LIGHT) == SortingAdapter.PkgDest.STATION_A, "green -> A")
	_ck(SortingAdapter.destination_for(SortingAdapter.PkgClass.BLUE_MEDIUM) == SortingAdapter.PkgDest.STATION_B, "blue -> B")
	_ck(SortingAdapter.destination_for(SortingAdapter.PkgClass.RED_LARGE_HEAVY) == SortingAdapter.PkgDest.STATION_C, "red -> C")
	_ck(SortingAdapter.destination_for(SortingAdapter.PkgClass.YELLOW_UNKNOWN_OOS) == SortingAdapter.PkgDest.MANUAL_INSPECTION, "yellow -> manual")

func _test_full_cycle() -> void:
	var s := SortingRun.new(99)
	var hist: Array = []
	var done := false
	for i in 300:
		if done: break
		var before := s.step
		s.scan(SCAN_MS, false)
		if hist.is_empty() or hist[-1] != s.step:
			hist.append(s.step)
		if s.step == SortingAdapter.PkgStep.IDLE and not s.has_current and s.completed_cycles >= 1:
			done = true
	_ck(done, "green full cycle back to IDLE")
	var mono := true
	for i in range(1, hist.size()):
		if int(hist[i - 1]) == SortingAdapter.PkgStep.PACKAGE_COMPLETE and int(hist[i]) == SortingAdapter.PkgStep.IDLE:
			continue
		if int(hist[i]) != int(hist[i - 1]) + 1:
			mono = false
			break
	_ck(mono, "step sequence strictly sequential (+1, no teleporting)")
	_ck(s.cnt_A == 1, "completed green counted to A")
	_ck(s.completed_cycles == 1, "completed_cycles == 1")
	_ck(s.has_current == false, "cell returned to IDLE")
	_ck(s.current["processing_status"] == SortingAdapter.PkgProc.COMPLETED, "completed processing_status")
	_ck(s.current["current_station"] == SortingAdapter.PkgStation.DESTINATION, "completed at DESTINATION")

func _test_settle() -> void:
	var s := SortingRun.new(7)
	var weigh := 0
	var stable := 0
	var seen_w := false
	var seen_s := false
	for i in 120:
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.WEIGHING:
			weigh += 1; seen_w = true
		if s.step == SortingAdapter.PkgStep.WEIGHT_STABLE:
			stable += 1; seen_s = true
		if s.step == SortingAdapter.PkgStep.PACKAGE_COMPLETE:
			break
	_ck(seen_w and seen_s, "passed through WEIGHING and WEIGHT_STABLE")
	_ck(weigh == 4, "WEIGHING held 4 scans (400ms settle > 350ms dwell)")
	_ck(stable == 4, "WEIGHT_STABLE held 4 scans")

func _test_protective_freeze() -> void:
	var s := SortingRun.new(5)
	_ck(_run_until_step(s, SortingAdapter.PkgStep.ROBOT_GRIP, false, 200), "reached ROBOT_GRIP")
	var frozen_id = s.current["id"]
	_run(s, 6, true)
	_ck(s.step == SortingAdapter.PkgStep.SAFE_STOPPED, "protective_stop -> SAFE_STOPPED")
	_ck((s.fault_flags & 1) != 0, "protective-stop fault flag latched")
	_ck(s.current["id"] == frozen_id, "current package preserved")
	_ck(s.cnt_A == 0 and s.completed_cycles == 0, "no counter advanced during stop")
	var frozen_ms := s.step_ms
	_run(s, 5, true)
	_ck(s.step_ms == frozen_ms, "timer frozen while SAFE_STOPPED")

func _test_resume() -> void:
	var s := SortingRun.new(5)
	_ck(_run_until_step(s, SortingAdapter.PkgStep.ROBOT_GRIP, false, 200), "reached ROBOT_GRIP (resume)")
	var interrupted_id = s.current["id"]
	var counter_before := s.pkg_id_counter
	_run(s, 1, true)
	s.reset_after_resume()
	_ck(s.step == SortingAdapter.PkgStep.IDLE, "reset_after_resume -> IDLE")
	_ck(s.has_current == false, "reset_after_resume clears current")
	_ck((s.fault_flags & 1) == 0, "reset_after_resume clears flag")
	var fresh := false
	for i in 300:
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.INFEED and s.has_current:
			fresh = s.current["id"] != interrupted_id
			break
	_ck(fresh, "after resume a fresh package starts")
	_ck(s.current["id"] == counter_before, "fresh package uses next id counter")
	var done := false
	for i in 300:
		if done: break
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.IDLE and not s.has_current and s.completed_cycles >= 1:
			done = true
	_ck(done and s.completed_cycles == 1, "exactly one completed cycle after resume")

func _test_lifecycle() -> void:
	var s := SortingRun.new(11)
	var ordered := true
	var dest_post_transfer := true
	var seen_transfer := false
	var completed_at_dest := false
	var tracking := false
	var prev := -1
	for i in 200:
		s.scan(SCAN_MS, false)
		if not s.has_current:
			if s.step == SortingAdapter.PkgStep.IDLE and s.completed_cycles >= 1:
				break
			continue
		var st := int(s.current["current_station"])
		if not tracking:
			tracking = true
			prev = st
		else:
			if st < prev:
				ordered = false
			prev = st
		if s.step == SortingAdapter.PkgStep.ROBOT_TRANSFER and not seen_transfer:
			if st == SortingAdapter.PkgStation.TRANSFER:
				seen_transfer = true
		if st == SortingAdapter.PkgStation.DESTINATION and s.step < SortingAdapter.PkgStep.ROBOT_PLACE:
			dest_post_transfer = false
		if s.step == SortingAdapter.PkgStep.PACKAGE_COMPLETE and s.current["processing_status"] == SortingAdapter.PkgProc.COMPLETED:
			if st == SortingAdapter.PkgStation.DESTINATION:
				completed_at_dest = true
	_ck(ordered, "station advances monotonically")
	_ck(seen_transfer, "TRANSFER reached before DESTINATION")
	_ck(dest_post_transfer, "DESTINATION first appears post-transfer")
	_ck(completed_at_dest, "completed package at DESTINATION")

func _test_counters() -> void:
	var s := SortingRun.new(2024)
	for i in 2500:
		if s.completed_cycles >= 8: break
		s.scan(SCAN_MS, false)
	_ck(s.completed_cycles == 8, "8 packages completed")
	_ck(s.cnt_A == 2, "cnt_A == 2")
	_ck(s.cnt_B == 2, "cnt_B == 2")
	_ck(s.cnt_C == 2, "cnt_C == 2")
	_ck(s.cnt_manual == 2, "cnt_manual == 2")
	_ck(s.cnt_reject == 0, "cnt_reject == 0 in normal run")

func _test_reject() -> void:
	var s := SortingRun.new(3)
	var routed := false
	for i in 200:
		if routed: break
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.ROUTE_SELECTION:
			routed = true
	_ck(routed, "reached ROUTE_SELECTION")
	s.current["destination"] = SortingAdapter.PkgDest.REJECT
	var saw_reject := false
	var done := false
	for i in 200:
		if done: break
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.REJECT_ROUTE:
			saw_reject = true
		if s.step == SortingAdapter.PkgStep.IDLE and not s.has_current and s.completed_cycles >= 1:
			done = true
	_ck(saw_reject, "REJECT routed through REJECT_ROUTE")
	_ck(done and s.cnt_reject == 1, "cnt_reject == 1")

func _test_fault_latch() -> void:
	var s := SortingRun.new(1)
	s.step = SortingAdapter.PkgStep.PROCESS_FAULT
	s.step_ms = 0
	_run(s, 8, false)
	_ck(s.step == SortingAdapter.PkgStep.PROCESS_FAULT, "PROCESS_FAULT stays latched")
	_ck(s.step_ms == 0, "PROCESS_FAULT timer frozen")
	s.scan(SCAN_MS, true)
	_ck(s.step == SortingAdapter.PkgStep.SAFE_STOPPED, "protective_stop overrides fault latch")

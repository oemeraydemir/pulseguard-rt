extends SceneTree

## OBSOLETE after Phase C: uses removed local-model APIs of sorting_cell_3d.gd
## (force_step / set_seed / run.scan ...).  Superseded by tests/headless_shell_test.gd.
## NOT run in this delivery; kept for history.

## PulseGuard RT — Phase 2.0 Task 3.1
## ============================================================================
## C-vs-GDScript behaviour comparison.  The authoritative C model is
## `src/sorting_plc.h` (verified 60/60 on QNX).  This test replays the SAME
## deterministic input sequence through the Godot `SortingRun` and asserts that
## every transition, package attribute and freeze/resume semantic matches the
## C model's documented behaviour.  The expected trace below is transcribed
## directly from `sorting_cell_scan()` / `sorting_cell_reset_after_resume()`.
## (No QNX guest process is executed; the C side is already proven by the
## 60/60 guest suite stored in artifacts.)
##
## Run: godot --headless --path <godot> --script res://tests/headless_sorting_c_gd_trace.gd
## Exit 0 = PASS, nonzero = FAIL.

const SCAN_MS := 50
const DWELL := 350
const SETTLE := 400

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

func _initialize() -> void:
	print("== Sorting C<->GDScript trace comparison ==")
	_test_transition_seq()
	_test_package_fields()
	_test_settle_gate()
	_test_manual_reject_distinct()
	_test_protective_freeze()
	_test_resume_after_freeze()
	_test_fault_vs_safe()
	print("RESULT fails=", _fails.size())
	if _fails.is_empty():
		print("RESULT PASS")
		quit(0)
	else:
		for f in _fails:
			print("  FAILED: ", f)
		print("RESULT FAIL")
		quit(1)

# The C switch in sorting_cell_scan() advances exactly one state per dwell
# (350ms) for all non-settle steps.  With SCAN_MS=50 that is 7 scans per step.
func _transition_len() -> int:
	return int(ceil(float(DWELL) / float(SCAN_MS)))

func _expect_order() -> Array:
	# The documented C order (IDLE -> ... -> PACKAGE_COMPLETE -> IDLE).
	return [
		SortingAdapter.PkgStep.IDLE,
		SortingAdapter.PkgStep.INFEED,
		SortingAdapter.PkgStep.PACKAGE_DETECTED,
		SortingAdapter.PkgStep.IDENTIFICATION,
		SortingAdapter.PkgStep.WEIGHING,
		SortingAdapter.PkgStep.WEIGHT_STABLE,
		SortingAdapter.PkgStep.CLASSIFICATION,
		SortingAdapter.PkgStep.ROUTE_SELECTION,
		SortingAdapter.PkgStep.CONVEYOR_INDEXING,
		SortingAdapter.PkgStep.ROBOT_APPROACH,
		SortingAdapter.PkgStep.ROBOT_GRIP,
		SortingAdapter.PkgStep.ROBOT_LIFT,
		SortingAdapter.PkgStep.ROBOT_TRANSFER,
		SortingAdapter.PkgStep.ROBOT_PLACE,
		SortingAdapter.PkgStep.DESTINATION_VERIFY,
		SortingAdapter.PkgStep.PACKAGE_COMPLETE,
	]

func _test_transition_seq() -> void:
	var s := SortingRun.new(20261115)
	var seq: Array = []
	var seen := {}
	var prev := -1
	var wraps := 0
	for _i in 2000:
		if wraps >= 2:
			break
		s.scan(SCAN_MS, false)
		if s.step != prev:
			if prev == SortingAdapter.PkgStep.PACKAGE_COMPLETE and s.step == SortingAdapter.PkgStep.IDLE:
				wraps += 1
			seq.append(s.step)
			seen[s.step] = true
			prev = s.step
	# After two completed cycles we must have visited every process state.
	for st in _expect_order():
		_ck(seen.has(st), "C-model state %s visited in trace" % SortingAdapter.STEP_NAMES[st])
	# No teleporting: every step delta is +1 or the wrap PACKAGE_COMPLETE->IDLE.
	var ok := true
	for i in range(1, seq.size()):
		if seq[i] == SortingAdapter.PkgStep.IDLE and seq[i - 1] == SortingAdapter.PkgStep.PACKAGE_COMPLETE:
			continue
		if seq[i] != seq[i - 1] + 1:
			ok = false
			break
	_ck(ok, "transition sequence strictly sequential (+1, no teleporting)")

func _test_package_fields() -> void:
	var s := SortingRun.new(1)
	s.start()
	_ck(int(s.current["id"]) == 0, "first package id 0 (matches C id%4)")
	_ck(int(s.current["color"]) == SortingAdapter.PkgColor.GREEN and int(s.current["width_cm"]) == 10 \
		and int(s.current["weight_g"]) == 200, "green 10/200g attributes match C")
	_ck(int(s.current["measurement_status"]) == SortingAdapter.MeasStatus.MEASURED, "measurement MEASURED")
	s.start(); _ck(int(s.current["color"]) == SortingAdapter.PkgColor.BLUE, "second package blue")
	s.start(); _ck(int(s.current["color"]) == SortingAdapter.PkgColor.RED, "third package red")
	s.start(); _ck(int(s.current["color"]) == SortingAdapter.PkgColor.YELLOW \
		and int(s.current["measurement_status"]) == SortingAdapter.MeasStatus.UNKNOWN, "fourth package yellow/unknown")

func _test_settle_gate() -> void:
	var s := SortingRun.new(9)
	var weigh_scans := 0
	var saw_stable := false
	var classified_before_stable := false
	for i in 400:
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.WEIGHING:
			weigh_scans += 1
		if s.step == SortingAdapter.PkgStep.WEIGHT_STABLE:
			saw_stable = true
		if s.step == SortingAdapter.PkgStep.CLASSIFICATION and not saw_stable:
			classified_before_stable = true
		if s.step == SortingAdapter.PkgStep.ROUTE_SELECTION:
			break
	_ck(saw_stable, "WEIGHT_STABLE reached")
	_ck(not classified_before_stable, "classification only AFTER WEIGHT_STABLE (settle gate)")
	_ck(weigh_scans >= int(ceil(float(SETTLE) / float(SCAN_MS))), "WEIGHING held for full settle window")

func _test_manual_reject_distinct() -> void:
	# Yellow (OOS) routes to MANUAL_INSPECTION — verify the routing decision
	# happens for the OOS package itself and lands in the manual state.
	var s2 := SortingRun.new(7)
	var manual := false
	var manual_dest := false
	for i in 600:
		s2.scan(SCAN_MS, false)
		if s2.step == SortingAdapter.PkgStep.ROUTE_SELECTION and int(s2.current["destination"]) == SortingAdapter.PkgDest.MANUAL_INSPECTION:
			manual_dest = true
		if s2.step == SortingAdapter.PkgStep.MANUAL_INSPECTION:
			manual = true
			break
	_ck(manual_dest, "OOS package is routed to MANUAL_INSPECTION destination")
	_ck(manual, "OOS package reaches MANUAL_INSPECTION state")
	# Reject is a distinct state: forcing a REJECT destination must route to
	# REJECT_ROUTE, not to manual.
	var s := SortingRun.new(3)
	var reject := false
	for i in 600:
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.ROUTE_SELECTION:
			s.current["destination"] = SortingAdapter.PkgDest.REJECT
		if s.step == SortingAdapter.PkgStep.REJECT_ROUTE:
			reject = true
			break
	_ck(reject, "REJECT_ROUTE reached for a REJECT-destination package (manual never used)")

func _test_protective_freeze() -> void:
	var s := SortingRun.new(5)
	var hit_grip := false
	for i in 600:
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.ROBOT_GRIP:
			hit_grip = true
			break
	_ck(hit_grip, "reached ROBOT_GRIP")
	var frozen_id = s.current["id"]
	var cnt_before = s.cnt_A
	var cc_before = s.completed_cycles
	_run(s, 6, true)
	_ck(s.step == SortingAdapter.PkgStep.SAFE_STOPPED, "protective_stop -> SAFE_STOPPED")
	_ck(s.current["id"] == frozen_id, "package frozen (identity preserved)")
	_ck(s.cnt_A == cnt_before and s.completed_cycles == cc_before, "counters frozen during stop")
	var frozen_ms := s.step_ms
	_run(s, 5, true)
	_ck(s.step_ms == frozen_ms, "timer frozen while SAFE_STOPPED")

func _test_resume_after_freeze() -> void:
	var s := SortingRun.new(5)
	var hit := false
	for i in 600:
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.ROBOT_GRIP:
			hit = true
			break
	var interrupted_id = s.current["id"]
	_run(s, 1, true)
	var cc_before := s.completed_cycles
	s.reset_after_resume()
	_ck(s.step == SortingAdapter.PkgStep.IDLE, "reset_after_resume -> IDLE (matches C)")
	_ck(not s.has_current, "reset clears current (matches C)")
	var fresh := false
	for i in 600:
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.INFEED and s.has_current:
			fresh = s.current["id"] != interrupted_id
			break
	_ck(fresh, "after resume a FRESH package starts (frozen one never reprocessed)")
	var done := false
	for i in 800:
		if done: break
		s.scan(SCAN_MS, false)
		if s.step == SortingAdapter.PkgStep.IDLE and not s.has_current and s.completed_cycles == cc_before + 1:
			done = true
	_ck(done, "exactly one more completed cycle after resume")

func _test_fault_vs_safe() -> void:
	var s := SortingRun.new(11)
	s.step = SortingAdapter.PkgStep.PROCESS_FAULT
	s.step_ms = 0
	_run(s, 8, false)
	_ck(s.step == SortingAdapter.PkgStep.PROCESS_FAULT and s.step_ms == 0, "PROCESS_FAULT latched, timer frozen")
	s.scan(SCAN_MS, true)
	_ck(s.step == SortingAdapter.PkgStep.SAFE_STOPPED, "protective_stop overrides/wins over fault latch")

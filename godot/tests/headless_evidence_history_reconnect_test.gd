extends SceneTree

## Narrow acceptance test for PRODUCT_VISION step 10b:
## "the cockpit reconnects and displays the recorded event history, including every
## protective event that occurred while it was unavailable."
##
## This test uses the REAL PGRT bundle from the final one-lifetime QNX scenario
## (evidence/run_20261202T070253Z_nogit_qnx-qemu). It does NOT connect to the target,
## send commands, or invent events. It selects the bundle in the production
## EvidenceExplorer UI and asserts that the rendered timeline contains the exact
## protective records from the disconnection window.
##
## Run:
##   STEP10B_BASE=<repo>/evidence godot --headless --path godot \
##     --script res://tests/headless_evidence_history_reconnect_test.gd
##
## The bundle is the same one whose live reconnect (10a) was recorded by
## step10_godot_bridge_reconnect.txt; 10a and 10b stay separate criteria.

const BUNDLE_ID := "run_20261202T070253Z_nogit_qnx-qemu"
const EXPECTED_TOTAL := 252

var _fails := 0
var _checks := 0
var _base := ""
var _started := false

func _ck(cond: bool, msg: String) -> void:
	_checks += 1
	if cond:
		print("PASS  ", msg)
	else:
		_fails += 1
		print("FAIL  ", msg)

func _initialize() -> void:
	_base = OS.get_environment("STEP10B_BASE")
	if _base.is_empty():
		_base = ProjectSettings.globalize_path("res://../evidence")

func _process(_dt: float) -> bool:
	if _started:
		return false
	_started = true
	_run()
	print("STEP10B_RESULT checks=%d fails=%d bundle=%s base=%s" % [_checks, _fails, BUNDLE_ID, _base])
	quit(1 if _fails > 0 else 0)
	return true

func _run() -> void:
	var ex := EvidenceExplorer.new()
	ex.base_override = _base
	root.add_child(ex)
	ex.refresh()

	var idx := -1
	for i in range(ex.rows.size()):
		if str((ex.rows[i] as Dictionary)["run_id"]) == BUNDLE_ID:
			idx = i
			break
	_ck(idx >= 0, "final PGRT bundle is listed by the Evidence Explorer")
	if idx < 0:
		return

	# Select the final bundle exactly as an operator would in the Run Explorer.
	ex.tree.get_root().get_child(idx).select(0)
	ex._on_select()
	_ck(ex._sel_id == BUNDLE_ID, "selected run id is the final QNX scenario bundle")

	# "all events" timeline, not a filter that could hide protective records.
	ex.f_kind.select(0)
	ex._fill_timeline()
	var txt: String = ex.t_time.text
	print("TIMELINE_HEAD=", txt.substr(0, 220).replace("\n", " | "))

	var ev := EvidenceIndex.load_events(ex._sel_dir)
	_ck(str(ev["state"]) == "OK", "bundle events are readable")
	_ck(int(ev["total"]) == EXPECTED_TOTAL, "bundle has the expected %d events" % EXPECTED_TOTAL)
	_ck(txt.contains("%d of %d events" % [EXPECTED_TOTAL, EXPECTED_TOTAL]),
		"timeline renders all %d events (no silent filter/truncation)" % EXPECTED_TOTAL)

	# Exact protective records from the disconnected window. The seq numbers are
	# the PGRT event seq values (also cited in the reconciliation report).
	_ck(txt.contains("manager_protection_event"), "timeline shows manager protection events")
	_ck(txt.contains("manager_command_event"), "timeline shows manager command/ACK events")
	_ck(txt.contains("#39") and txt.contains("reason=sensor_out_of_bounds"),
		"PROTECT accepted event #39 is rendered with its reason")
	_ck(txt.contains("#42") and txt.contains("command=SAFE_STOP"),
		"SAFE_STOP command #42 is rendered")
	_ck(txt.contains("#46") and txt.contains("ack_completed_episode"),
		"correlated ACK #46 is rendered")
	_ck(txt.contains("#51") and txt.contains("reason=latch_kept"),
		"RESET rejection #51 is rendered with latch_kept")
	_ck(txt.contains("#57"), "CLEAR observation #57 is rendered")
	_ck(txt.contains("#63") and txt.contains("command=RESUME"),
		"RESUME command #63 is rendered")
	_ck(txt.contains("#67") and txt.contains("reset_finalized_by_resume_receipt"),
		"RESUME-receipt finalisation #67 is rendered")

	# The history must be the recorded bundle, not a live/empty placeholder.
	_ck(not txt.contains("NOT AVAILABLE"), "timeline is not the NOT AVAILABLE placeholder")
	_ck(not txt.contains("no timeline is invented"), "timeline is not an invented/empty fallback")

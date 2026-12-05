extends SceneTree
## Headless validation of the 4-zone Dispatch page. Instantiates
## god_cell.tscn directly, plays every row of the pipeline-3 fixture through
## apply_row(), and asserts the trace drains and accounting is consistent.
## Writes the result to an absolute file (piped stdout is invisible on Windows).
## Usage: godot --headless --path godot --script res://tests/headless_dispatch_test.gd -- RESULT_FILE

var _dispatch: Control
var _rows := []
var _step := 0
var _failed := 0
var _result := ""
var _frames := 0

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_result = args[0]
	var ps = load("res://dispatch/dispatch_cell.tscn")
	if ps == null:
		write_result("FAIL load scene")
		quit(1)
		return
	_dispatch = ps.instantiate()
	root.add_child(_dispatch)
	var f := FileAccess.open("res://fixtures/pipeline_fixture.jsonl", FileAccess.READ)
	if f == null:
		write_result("FAIL fixture not found")
		quit(1)
		return
	while not f.eof_reached():
		var line := f.get_line().strip_edges()
		if not line.is_empty():
			_rows.append(JSON.parse_string(line))
	f.close()

func write_result(s: String) -> void:
	if _result != "":
		var f := FileAccess.open(_result, FileAccess.WRITE)
		if f != null:
			f.store_string(s + "\n")
			f.close()
	print("DISPTEST " + s)

func _process(_dt: float) -> bool:
	_frames += 1
	if _dispatch == null:
		return false
	if _step < _rows.size():
		_dispatch.apply_row(_rows[_step])
		_step += 1
		if _step % 500 == 0:
			write_result("progress step=%d / %d" % [_step, _rows.size()])
		return false
	if _frames > 4000:
		write_result("FAIL frame_cap rows=%d step=%d" % [_rows.size(), _step])
		quit(2)
		return true

	var last: Dictionary = _rows[_rows.size() - 1]
	# terminal buffers (REJECT/MANUAL) are counted in `completed`; only non-
	# terminal in-flight packages must be drained at the end.
	var terminal := 0
	for p in last["packages"]:
		if str(p["loc"]) in ["REJECT", "MANUAL"]:
			terminal += 1
	if last["packages"].size() != terminal:
		_failed += 1
		write_result("FAIL packages not drained at end (n=%d)" % (last["packages"].size() - terminal))
	if int(last["completed"]) != int(last["ids"]):
		_failed += 1
		write_result("FAIL completed(%s) != ids(%s) at end" % [last["completed"], last["ids"]])
	var c: Array = last["zones"]["cnt"]
	if int(c[0]) + int(c[1]) + int(c[2]) + int(c[3]) + int(last["manual"]) + int(last["reject"]) != int(last["completed"]):
		_failed += 1
		write_result("FAIL zone+manual+reject != completed")
	if _failed == 0:
		write_result("PASS rows=%d drained=yes completed=%s" % [_rows.size(), last["completed"]])
	else:
		write_result("FAIL total=%d" % _failed)
	quit(1 if _failed else 0)
	return true

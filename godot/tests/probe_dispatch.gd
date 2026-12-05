extends SceneTree
## Probe: does dispatch_cell.tscn load/instantiate under a --script SceneTree run?
## Writes progress to an absolute log file (piped stdout is invisible on Windows).
## Usage: godot --headless --path godot --script res://tests/probe_dispatch.gd -- LOGFILE

var _log := ""
var _dispatch: Node
var _frames := 0

func logw(s: String) -> void:
	if _log != "":
		var f := FileAccess.open(_log, FileAccess.READ_WRITE)
		if f != null:
			f.seek_end()
			f.store_string(s + "\n")
			f.close()
	else:
		print(s)

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_log = args[0]
	logw("start")
	var ps = load("res://dispatch/dispatch_cell.tscn")
	logw("load=" + str(ps))
	if ps == null:
		logw("LOAD_FAIL")
		quit(2)
		return
	_dispatch = ps.instantiate()
	logw("instantiate=" + str(_dispatch))
	if _dispatch == null:
		logw("INSTANTIATE_FAIL")
		quit(3)
		return
	root.add_child(_dispatch)
	logw("after add_child parent=" + str(_dispatch.get_parent()))

func _process(_dt: float) -> bool:
	_frames += 1
	if _dispatch == null:
		return false
	if _frames % 5 == 0:
		logw("frame=%d parent=%s" % [_frames, str(_dispatch.get_parent())])
	if _frames >= 25:
		logw("PROBE_OK frames=%d" % _frames)
		quit(0)
		return true
	return false

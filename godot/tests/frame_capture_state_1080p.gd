extends SceneTree
## Phase 1.1: reliable 1920x1080 capture of named LIVE PLC states.
## Forces the root viewport to exactly 1920x1080 (after allowing window resize to
## settle), waits for the requested PLC state + animation settle, then saves.
##
## Run: godot --path . --script res://tests/frame_capture_state_1080p.gd -- <outpng> <STATE> [timeout_s]

const W := 1920
const H := 1080

var ui: Node = null
var out_path := "user://state.png"
var want_state := "CARRY"
var timeout_s := 90.0
var settle_needed := 20
var precapture_frames := 8
var _start := 0
var done := false
var resized_frames := 0
var saw_plc := false
var settle_frames := 0
var precapture_remaining := 0
var view_set := false
var _dbg_once := false

func _initialize():
	var a := OS.get_cmdline_user_args()
	if a.size() > 0:
		out_path = a[0]
	if a.size() > 1:
		want_state = a[1].to_upper()
	if a.size() > 2:
		timeout_s = float(a[2])
	if a.size() > 3:
		settle_needed = int(a[3])
	if a.size() > 4:
		precapture_frames = int(a[4])
	OS.set_environment("COCKPIT_AUTOCONNECT", "1" if want_state != "DISCONNECTED" else "0")
	ui = load("res://main.tscn").instantiate()
	root.add_child(ui)
	_start = Time.get_ticks_msec()
	# Force the window + viewport size to our target.
	if DisplayServer.get_name() != "headless":
		DisplayServer.window_set_size(Vector2i(W, H))
	root.size = Vector2i(W, H)
	root.content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
	root.content_scale_size = Vector2i(W, H)

func _process(_dt: float) -> bool:
	if done and precapture_remaining > 0:
		precapture_remaining -= 1
		if precapture_remaining == 0:
			var img := root.get_texture().get_image()
			if img == null:
				print("STATE_CAPTURE_FAIL no_image")
				quit(1)
				return true
			var err := img.save_png(out_path)
			print("STATE_CAPTURE -> ", out_path, " err=", err, " size=", img.get_width(), "x", img.get_height())
			quit(0)
			return true
		return false
	if done:
		return false
	if Time.get_ticks_msec() - _start > timeout_s * 1000.0:
		print("STATE_CAPTURE_TIMEOUT want=", want_state, " saw_plc=", saw_plc)
		quit(1)
		return true
	# Re-assert size for a few frames to let the window settle.
	if resized_frames < 10:
		resized_frames += 1
		root.size = Vector2i(W, H)
		return false
	# Optional camera view (e.g. "PLC" for LIVE_PLC_VIEW).
	if not view_set and want_state == "PLC_VIEW" and ui != null and ui._cell != null:
		if ui._cell.has_method("set_view"):
			ui._cell.set_view("PLC", true)
		view_set = true
	# Read the live PLC state / protective state.
	var plc := "UNAVAILABLE"
	var prot := "UNKNOWN"
	if ui != null and ui.client != null and ui._last_snap != null and not ui._last_snap.is_empty():
		plc = str(ui._last_snap.get("plc_state", "UNAVAILABLE")).to_upper()
		prot = str(ui._last_snap.get("protective_state", "UNKNOWN")).to_upper()
	var matched := false
	if want_state == "DISCONNECTED":
		var conn_state := "?"
		if ui != null and ui.has_method("_conn_status_name"):
			conn_state = str(ui._conn_status_name)
		if resized_frames == 10 and not _dbg_once:
			_dbg_once = true
			print("DBG conn_status=", conn_state, " conn_var=", ui._connected if ui != null else "null")
		matched = (ui._connected != true)
	elif want_state == "PLC_VIEW":
		matched = (prot == "NORMAL" or prot == "SAFE_STATE_ACTIVE")
	elif want_state == "NORMAL":
		matched = (prot == "NORMAL")
	elif want_state == "SAFE":
		matched = (prot == "SAFE_STATE_ACTIVE")
	else:
		matched = (plc == want_state)
	if matched:
		saw_plc = true
		var animating := false
		if ui != null and ui._cell != null and ui._cell.has_method("is_animating"):
			animating = ui._cell.is_animating()
		if not animating:
			settle_frames += 1
			if settle_frames >= settle_needed:
				done = true
				# Re-assert size immediately before capture and let it bake in.
				root.size = Vector2i(W, H)
				if DisplayServer.get_name() != "headless":
					DisplayServer.window_set_size(Vector2i(W, H))
				precapture_remaining = precapture_frames
				return false
		else:
			settle_frames = 0
	else:
		settle_frames = 0
	return false

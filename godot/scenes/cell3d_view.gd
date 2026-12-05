extends SubViewportContainer

## Reusable 3D viewport wrapper for the PulseGuard RT cockpit.
##
## Embeds robot_cell_3d.tscn inside the Control-based HMI via
## SubViewportContainer + SubViewport (the Godot 4 way to mix 3D into a UI).
##
## Resource policy: normally the model is idle and the SubViewport uses
## UPDATE_ONCE, re-armed only on state changes / resize / visibility changes.
## During a live PLC-driven transition (model.is_animating()) the viewport is
## kept in UPDATE_ALWAYS so the motion is visible, then falls back to
## UPDATE_ONCE when the arm reaches its target pose — no idle per-frame
## rendering, no timer-driven fake cycles.

var _state: String = "UNKNOWN"
var _state_col: Color = Color(0.550, 0.600, 0.660)
var _linked: bool = false
var _stale: bool = false

var _sv: SubViewport
var _cell3d: Node
var _render_frames := 0
var _continuous := false

func _ready():
	custom_minimum_size = Vector2(320, 190)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	mouse_filter = Control.MOUSE_FILTER_STOP
	stretch = true

	_sv = get_node("SubViewport")
	_sv.own_world_3d = true
	_sv.transparent_bg = false
	_sv.msaa_3d = Viewport.MSAA_4X
	_sv.use_taa = false
	_cell3d = _sv.get_node("RobotCell3D")

	# Optional diagnostic escape hatch; not used in normal operation.
	_continuous = OS.get_environment("COCKPIT_3D_CONTINUOUS") == "1"
	if _continuous:
		_sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS

	resized.connect(request_render)
	visibility_changed.connect(request_render)
	set_safety(_state, _state_col, _linked, _stale)
	request_render()

## Same signature as the Task 5.2 2D illustration: drop-in replacement.
func set_safety(state: String, col: Color, linked: bool, stale: bool = false):
	_state = state
	_state_col = col
	_linked = linked
	_stale = stale
	if _cell3d != null and _cell3d.has_method("set_safety"):
		_cell3d.set_safety(state, col, linked, stale)
	request_render()

## Task 5.6: feed the live verified PLC state into the 3D boundary.  Motion is
## frozen by the model when the link is down, PLC data is unavailable, or a
## protective stop is active.
func set_plc(state: String, available: bool, protective_active: bool, linked: bool):
	if _cell3d != null and _cell3d.has_method("set_plc"):
		_cell3d.set_plc(state, available, protective_active, linked)
	request_render()

## Task 7 — forward verified telemetry to the 3D PLC panel LEDs.
func set_plc_hw(state: String, available: bool, linked: bool,
		protective_state: String, fault_active: bool, actuator_result: String):
	if _cell3d != null and _cell3d.has_method("set_plc_hw"):
		_cell3d.set_plc_hw(state, available, linked,
			protective_state, fault_active, actuator_result)
	request_render()

## Task 5.6: true while the underlying PLC-driven model is still interpolating
## toward its target pose.  The live capture driver uses this to wait for a
## settled pose before saving a state screenshot, so each screenshot reflects
## the final joint target of that PLC state rather than a mid-transition frame.
func is_animating() -> bool:
	if _cell3d != null and _cell3d.has_method("is_animating"):
		return _cell3d.is_animating()
	return false

func request_render():
	_render_frames = 4

func _process(_dt: float):
	var animating: bool = (_cell3d != null \
		and _cell3d.has_method("is_animating") \
		and _cell3d.is_animating())
	if animating or _continuous:
		# A real PLC-driven transition is in progress: render it.
		_sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		return
	if _render_frames <= 0 or _sv == null:
		return
	_render_frames -= 1
	_sv.render_target_update_mode = SubViewport.UPDATE_ONCE

func _notification(what: int):
	if what == NOTIFICATION_RESIZED or what == NOTIFICATION_VISIBILITY_CHANGED:
		request_render()

func debug_state() -> Dictionary:
	var d := {"state": _state, "linked": _linked, "stale": _stale, "continuous": _continuous}
	if _cell3d != null and _cell3d.has_method("debug_state"):
		d["model"] = _cell3d.debug_state()
	return d

## --- viewer-only camera interaction (no effect on telemetry / sockets) ----------
var _dragging := false

func _gui_input(event: InputEvent):
	if _cell3d == null:
		return
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT or mb.button_index == MOUSE_BUTTON_RIGHT:
			_dragging = mb.pressed
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_UP:
			_cell3d.zoom(0.9)
			request_render()
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_cell3d.zoom(1.1)
			request_render()
	elif event is InputEventMouseMotion and _dragging:
		_cell3d.orbit((event as InputEventMouseMotion).relative.x, (event as InputEventMouseMotion).relative.y)
		request_render()

func set_view(name: String, instant: bool = false):
	if _cell3d != null and _cell3d.has_method("set_view"):
		_cell3d.set_view(name, instant)
	request_render()

func set_auto_orbit(on: bool):
	if _cell3d != null and _cell3d.has_method("set_auto_orbit"):
		_cell3d.set_auto_orbit(on)
	request_render()

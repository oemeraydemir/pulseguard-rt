extends Control

## PulseGuard RT — illustrative industrial robotic cell.
##
## IMPORTANT (truthfulness): PLC state is NOT available over the telemetry
## bridge. This drawing is a STATIC, hand-authored HMI graphic. It never
## animates, never infers motion, and never claims to show physical robot
## geometry or actuator position. The ONLY live input is `protective_state`,
## which drives the safety colouring of the perimeter, status bar and andon
## stack light. PLC-driven animation belongs to a later task.

const VW := 620.0
const VH := 400.0

const BG_COLD := Color(0.055, 0.070, 0.095)
const WALL := Color(0.085, 0.105, 0.135)
const FLOOR := Color(0.105, 0.130, 0.160)
const STEEL_DARK := Color(0.170, 0.200, 0.250)
const STEEL := Color(0.340, 0.390, 0.450)
const STEEL_LIGHT := Color(0.580, 0.630, 0.690)
const ROBOT := Color(0.860, 0.500, 0.180)
const ROBOT_DARK := Color(0.560, 0.320, 0.120)
const ROBOT_EDGE := Color(0.230, 0.150, 0.080)
const BELT := Color(0.140, 0.165, 0.200)
const PART := Color(0.700, 0.750, 0.800)
const PART_TOP := Color(0.820, 0.860, 0.900)
const HAZARD := Color(0.920, 0.720, 0.180)
const HAZARD_DARK := Color(0.130, 0.135, 0.150)

var _state: String = "UNKNOWN"
var _state_col: Color = Color(0.55, 0.60, 0.66)
var _linked: bool = false

func _init():
	custom_minimum_size = Vector2(360, 280)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	resized.connect(queue_redraw)

## state: protective_state string as received from the bridge.
## col:   colour chosen by main.gd for that state.
## linked: true only while the TCP link is actually CONNECTED.
func set_safety(state: String, col: Color, linked: bool):
	_state = state
	_state_col = col
	_linked = linked
	queue_redraw()

func _tint(col: Color, a: float) -> Color:
	return Color(col.r, col.g, col.b, a)

func _limb(a: Vector2, b: Vector2, w1: float, w2: float, col: Color, edge: Color):
	var d: Vector2 = (b - a).normalized()
	var n: Vector2 = Vector2(-d.y, d.x)
	var pts: PackedVector2Array = PackedVector2Array([
		a + n * w1 * 0.5, b + n * w2 * 0.5,
		b - n * w2 * 0.5, a - n * w1 * 0.5,
	])
	draw_colored_polygon(pts, col)
	var outline: PackedVector2Array = PackedVector2Array([
		pts[0], pts[1], pts[2], pts[3], pts[0],
	])
	draw_polyline(outline, edge, 1.6, true)

func _joint(c: Vector2, r: float, hub: Color):
	draw_circle(c, r, STEEL_DARK)
	draw_arc(c, r - 1.5, 0.0, TAU, 28, STEEL, 1.6, true)
	draw_circle(c, r * 0.48, hub)
	draw_circle(c - Vector2(r * 0.12, r * 0.12), r * 0.14, STEEL_LIGHT)

func _draw():
	var w: float = size.x
	var h: float = size.y
	if w <= 0.0 or h <= 0.0:
		return
	var s: float = minf(w / VW, h / VH)
	var ox: float = (w - VW * s) * 0.5
	var oy: float = (h - VH * s) * 0.5
	draw_set_transform(Vector2(ox, oy), 0.0, Vector2(s, s))

	# The safety colour is the ONLY live element in this picture.
	var safety: Color = _state_col if _linked else Color(0.55, 0.60, 0.66)
	var safety_dim: Color = _tint(safety, 0.30)
	var safety_mesh: Color = _tint(safety, 0.15)
	var lamp_index: int = 1  # 0=red  1=amber  2=green
	if _linked:
		if _state == "NORMAL":
			lamp_index = 2
		elif _state == "SAFE_STATE_ACTIVE":
			lamp_index = 0
		elif _state == "RESET_REJECTED":
			lamp_index = 1

	# --- background / industrial hall -------------------------------------
	draw_rect(Rect2(0.0, 0.0, VW, VH), BG_COLD)
	draw_rect(Rect2(16.0, 34.0, VW - 32.0, 286.0), WALL)
	for i in range(1, 8):
		var px: float = 16.0 + i * 73.5
		draw_line(Vector2(px, 34.0), Vector2(px, 320.0), Color(0.13, 0.16, 0.20), 1.0)
	draw_line(Vector2(16.0, 150.0), Vector2(VW - 16.0, 150.0), Color(0.13, 0.16, 0.20), 1.5)

	var floor_poly: PackedVector2Array = PackedVector2Array([
		Vector2(0.0, 318.0), Vector2(VW, 318.0),
		Vector2(VW, VH), Vector2(0.0, VH),
	])
	draw_colored_polygon(floor_poly, FLOOR)
	for i in range(0, 17):
		var gx: float = i * 40.0
		draw_line(Vector2(gx, 320.0), Vector2(gx - 30.0, VH), Color(0.16, 0.19, 0.23), 1.0)
	draw_line(Vector2(0.0, 352.0), Vector2(VW, 352.0), Color(0.16, 0.19, 0.23), 1.0)
	draw_line(Vector2(0.0, 380.0), Vector2(VW, 380.0), Color(0.16, 0.19, 0.23), 1.0)

	# --- safety enclosure / perimeter ------------------------------------
	draw_rect(Rect2(24.0, 46.0, 10.0, 278.0), STEEL_DARK)
	draw_rect(Rect2(586.0, 46.0, 10.0, 278.0), STEEL_DARK)
	draw_rect(Rect2(24.0, 46.0, 572.0, 8.0), safety_dim)
	draw_line(Vector2(24.0, 46.0), Vector2(596.0, 46.0), safety, 3.0, true)
	draw_rect(Rect2(24.0, 316.0, 572.0, 6.0), STEEL_DARK)

	for fx in [36.0, 520.0]:
		for i in range(0, 10):
			var x: float = fx + i * 7.0
			draw_line(Vector2(x, 58.0), Vector2(x, 314.0), safety_mesh, 1.0)
		for j in range(0, 22):
			var y: float = 60.0 + j * 12.0
			draw_line(Vector2(fx, y), Vector2(fx + 64.0, y), safety_mesh, 1.0)
		draw_rect(Rect2(fx, 58.0, 64.0, 256.0), safety_dim, false, 2.0)
		draw_rect(Rect2(fx - 5.0, 58.0, 5.0, 256.0), STEEL)
		draw_rect(Rect2(fx + 64.0, 58.0, 5.0, 256.0), STEEL)

	# hazard tape along the cell boundary
	for i in range(0, 47):
		var x0: float = 28.0 + i * 12.0
		var stripe: PackedVector2Array = PackedVector2Array([
			Vector2(x0, 332.0), Vector2(x0 + 8.0, 332.0),
			Vector2(x0 + 16.0, 322.0), Vector2(x0 + 8.0, 322.0),
		])
		draw_colored_polygon(stripe, HAZARD if i % 2 == 0 else HAZARD_DARK)

	# --- conveyor with rollers -------------------------------------------
	draw_rect(Rect2(340.0, 288.0, 12.0, 40.0), STEEL_DARK)
	draw_rect(Rect2(548.0, 288.0, 12.0, 40.0), STEEL_DARK)
	draw_rect(Rect2(332.0, 326.0, 28.0, 6.0), STEEL)
	draw_rect(Rect2(540.0, 326.0, 28.0, 6.0), STEEL)
	draw_rect(Rect2(312.0, 234.0, 272.0, 56.0), STEEL_DARK)
	draw_rect(Rect2(318.0, 240.0, 260.0, 40.0), BELT)
	draw_rect(Rect2(312.0, 232.0, 272.0, 5.0), STEEL_LIGHT)
	draw_rect(Rect2(312.0, 280.0, 272.0, 6.0), STEEL)
	for i in range(0, 10):
		var rx: float = 332.0 + i * 26.0
		draw_circle(Vector2(rx, 260.0), 10.0, STEEL)
		draw_circle(Vector2(rx, 260.0), 6.0, STEEL_DARK)
		draw_circle(Vector2(rx - 2.0, 258.0), 2.2, STEEL_LIGHT)
	draw_rect(Rect2(312.0, 288.0, 272.0, 4.0), ROBOT_DARK)

	# workpiece resting on the conveyor (static prop)
	draw_rect(Rect2(424.0, 224.0, 56.0, 8.0), Color(0.0, 0.0, 0.0, 0.28))
	var part_top: PackedVector2Array = PackedVector2Array([
		Vector2(424.0, 214.0), Vector2(480.0, 214.0),
		Vector2(470.0, 204.0), Vector2(434.0, 204.0),
	])
	draw_colored_polygon(part_top, PART_TOP)
	draw_rect(Rect2(424.0, 214.0, 56.0, 14.0), PART)
	draw_rect(Rect2(424.0, 222.0, 56.0, 3.0), Color(0.30, 0.55, 0.72))
	draw_line(Vector2(480.0, 214.0), Vector2(480.0, 228.0), Color(0.42, 0.46, 0.52), 1.5)

	# --- six-axis-style robot arm -----------------------------------------
	draw_rect(Rect2(132.0, 318.0, 148.0, 10.0), Color(0.0, 0.0, 0.0, 0.30))
	var plinth: PackedVector2Array = PackedVector2Array([
		Vector2(140.0, 318.0), Vector2(272.0, 318.0),
		Vector2(258.0, 290.0), Vector2(154.0, 290.0),
	])
	draw_colored_polygon(plinth, STEEL_DARK)
	draw_polyline(PackedVector2Array([
		plinth[0], plinth[1], plinth[2], plinth[3], plinth[0],
	]), STEEL, 1.5, true)
	draw_rect(Rect2(152.0, 284.0, 108.0, 8.0), STEEL)
	draw_circle(Vector2(164.0, 288.0), 2.6, STEEL_LIGHT)
	draw_circle(Vector2(248.0, 288.0), 2.6, STEEL_LIGHT)

	var turret: PackedVector2Array = PackedVector2Array([
		Vector2(170.0, 284.0), Vector2(242.0, 284.0),
		Vector2(232.0, 248.0), Vector2(180.0, 248.0),
	])
	draw_colored_polygon(turret, ROBOT_DARK)
	draw_polyline(PackedVector2Array([
		turret[0], turret[1], turret[2], turret[3], turret[0],
	]), ROBOT_EDGE, 1.5, true)
	draw_rect(Rect2(182.0, 262.0, 36.0, 5.0), _tint(ROBOT, 0.65))

	# harness / cable run behind the arm
	draw_polyline(PackedVector2Array([
		Vector2(186.0, 272.0), Vector2(178.0, 232.0),
		Vector2(198.0, 196.0), Vector2(230.0, 158.0),
		Vector2(252.0, 148.0), Vector2(316.0, 120.0),
	]), Color(0.10, 0.11, 0.13), 4.0, true)

	_limb(Vector2(206.0, 250.0), Vector2(238.0, 152.0), 32.0, 23.0, ROBOT, ROBOT_EDGE)
	_limb(Vector2(238.0, 152.0), Vector2(330.0, 116.0), 23.0, 15.0, ROBOT, ROBOT_EDGE)
	# subtle highlight on the upper arm to read as a shaped casting
	draw_line(Vector2(198.0, 240.0), Vector2(230.0, 158.0), _tint(PART_TOP, 0.28), 3.0, true)

	_joint(Vector2(206.0, 250.0), 20.0, ROBOT)
	_joint(Vector2(238.0, 152.0), 15.0, ROBOT)
	_joint(Vector2(330.0, 116.0), 11.0, STEEL_LIGHT)
	_joint(Vector2(346.0, 110.0), 8.0, STEEL)
	_joint(Vector2(358.0, 106.0), 6.0, STEEL_LIGHT)

	# end effector / two-finger gripper, static, above the conveyor
	_limb(Vector2(358.0, 106.0), Vector2(386.0, 132.0), 12.0, 12.0, STEEL, ROBOT_EDGE)
	draw_circle(Vector2(388.0, 134.0), 8.0, STEEL_LIGHT)
	draw_line(Vector2(382.0, 138.0), Vector2(376.0, 158.0), STEEL_LIGHT, 5.0, true)
	draw_line(Vector2(394.0, 138.0), Vector2(400.0, 158.0), STEEL_LIGHT, 5.0, true)
	draw_rect(Rect2(372.0, 156.0, 9.0, 5.0), STEEL)
	draw_rect(Rect2(397.0, 156.0, 9.0, 5.0), STEEL)

	# floor zone marking around the robot base
	var zone_col: Color = _tint(safety, 0.35)
	for i in range(0, 12):
		var zx: float = 112.0 + i * 18.0
		draw_line(Vector2(zx, 342.0), Vector2(zx + 9.0, 342.0), zone_col, 2.0)
		draw_line(Vector2(zx, 300.0), Vector2(zx + 9.0, 300.0), zone_col, 2.0)
	for i in range(0, 3):
		var zy: float = 300.0 + i * 21.0
		draw_line(Vector2(112.0, zy), Vector2(121.0, zy), zone_col, 2.0)
		draw_line(Vector2(304.0, zy), Vector2(313.0, zy), zone_col, 2.0)

	# --- andon stack light (safety status) --------------------------------
	draw_rect(Rect2(556.0, 112.0, 8.0, 112.0), STEEL_DARK)
	draw_rect(Rect2(548.0, 220.0, 24.0, 7.0), STEEL)
	var lamp_cols: Array = [Color(0.94, 0.32, 0.30), Color(0.98, 0.72, 0.22), Color(0.24, 0.82, 0.52)]
	for i in range(0, 3):
		var ly: float = 64.0 + i * 18.0
		var lc = lamp_cols[i]
		var base := Color(lc.r * 0.20 + 0.06, lc.g * 0.20 + 0.06, lc.b * 0.20 + 0.06)
		draw_rect(Rect2(550.0, ly, 20.0, 14.0), base)
		if i == lamp_index:
			draw_circle(Vector2(560.0, ly + 7.0), 17.0, _tint(lc, 0.16))
			draw_rect(Rect2(550.0, ly, 20.0, 14.0), lc)
			draw_line(Vector2(552.0, ly + 2.0), Vector2(568.0, ly + 2.0), Color(1, 1, 1, 0.35), 1.5)
		draw_rect(Rect2(548.0, ly - 3.0, 24.0, 3.0), STEEL_DARK)

	# --- top safety status bar --------------------------------------------
	draw_rect(Rect2(28.0, 20.0, 564.0, 9.0), _tint(safety, 0.16))
	draw_rect(Rect2(28.0, 20.0, 132.0, 9.0), safety)
	for i in range(0, 9):
		var tx: float = 176.0 + i * 46.0
		draw_rect(Rect2(tx, 20.0, 3.0, 9.0), safety_dim)

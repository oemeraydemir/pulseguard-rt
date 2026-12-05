extends Node3D

## PulseGuard RT — Phase 2.0 Task 3.1
## ============================================================================
## Smart Sorting Cell module — composed into the Virtual Cockpit.
##
## This is a MODEL / FIXTURE-driven module.  It renders the deterministic
## sorting model (mirror of src/sorting_plc.h) in 3D with a compact operator
## panel.  It does NOT claim live QNX telemetry (that is Task 8).
##
## The module is reachable from the main cockpit (main.tscn) via a header
## button; a "BACK TO COCKPIT" button returns to the read-only cockpit.
## No second state machine is created — it reuses SortingRun.

const CELL_SCENE := "res://scenes/sorting_cell_3d.tscn"
const PANEL_SCRIPT := "res://scenes/sorting_panel.gd"
const MAIN_SCENE := "res://main.tscn"

var cell: Node3D
var _panel: Node
var _back_btn: Button

func _ready() -> void:
	cell = load(CELL_SCENE).instantiate()
	cell.name = "SortingCell3D"
	add_child(cell)
	_panel = CanvasLayer.new()
	_panel.set_script(load(PANEL_SCRIPT))
	_panel.name = "SortingOperatorPanel"
	_panel.setup(cell)
	add_child(_panel)
	var fx := FixtureSource.new()
	add_child(fx)
	fx.row_played.connect(func(st: Dictionary): cell.apply_state(st, false))
	fx.start()
	_build_nav_overlay()

func _build_nav_overlay() -> void:
	# Small, unobtrusive top-right navigation overlay: model badge + back button.
	var layer := CanvasLayer.new()
	layer.name = "ModuleNav"
	var panel := PanelContainer.new()
	panel.position = Vector2(20, 16)
	layer.add_child(panel)
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.10, 0.125, 0.16, 0.94)
	sb.set_corner_radius_all(8)
	sb.set_border_width_all(1)
	sb.set_border_color(Color(0.30, 0.40, 0.55))
	sb.set_content_margin_all(10)
	panel.add_theme_stylebox_override("panel", sb)
	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 8)
	panel.add_child(vb)
	var badge := Label.new()
	badge.text = "SMART SORTING CELL — FIXTURE (C-model trace), NOT LIVE QNX"
	badge.add_theme_font_size_override("font_size", 12)
	badge.add_theme_color_override("font_color", Color(0.98, 0.78, 0.30))
	badge.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vb.add_child(badge)
	var back_btn := Button.new()
	back_btn.text = "BACK TO COCKPIT"
	back_btn.focus_mode = Control.FOCUS_NONE
	back_btn.add_theme_font_size_override("font_size", 13)
	back_btn.pressed.connect(_go_back)
	vb.add_child(back_btn)
	_back_btn = back_btn
	add_child(layer)

func _go_back() -> void:
	get_tree().change_scene_to_file(MAIN_SCENE)

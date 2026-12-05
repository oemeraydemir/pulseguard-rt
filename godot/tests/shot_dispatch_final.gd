extends SceneTree
## Final mandated evidence renders (>=1600x900) for the 4-robot T-conveyor /
## multi-AMR storage cell. Each frame is tied to a REAL pipeline-3 fixture row
## (C model authority). Captures 8 distinct production moments:
##   01 active overview  | 02 DWS measuring (ID) | 03 sorter divert/route
##   04 robot holding     | 05 robot placing onto colour-matched AMR
##   06 AMR blue LED/wheels/yellow route | 07 reject area | 08 SAFE_STOP frozen
## Writes PNGs + EVIDENCE.txt (row/time/state/packages/source class).
## Usage: godot --path godot --script res://tests/shot_dispatch_final.gd -- OUT_DIR

var _out := "artifacts/dispatch_final_evidence"
var _dispatch: Control
var _rows: Array = []
var _job := 0
var _apply_frame := 0
var _queue: Array = []
var _report: Array = []

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	var ps = load("res://dispatch/dispatch_cell.tscn")
	if ps == null:
		print("SHOTFIN fail load"); quit(1); return
	_dispatch = ps.instantiate()
	root.add_child(_dispatch)
	_dispatch.autoplay = false
	var f := FileAccess.open("res://fixtures/pipeline_fixture.jsonl", FileAccess.READ)
	if f == null:
		print("SHOTFIN fail fixture"); quit(1); return
	while not f.eof_reached():
		var line := f.get_line().strip_edges()
		if not line.is_empty():
			_rows.append(JSON.parse_string(line))
	f.close()
	_build_queue()

func _build_queue() -> void:
	# (row idx, label, view preset) — indices verified against the fixture.
	_queue = [
		[577, "01_active_overview", "OVERVIEW"],
		[87,  "02_dws_measuring", "DWS"],
		[97,  "03_sorter_divert", "SORTER"],
		[143, "04_robot_holding", "TRANSFER"],
		[553, "05_robot_place_amr", "TRANSFER"],
		[602, "06_amr_blue_led_route", "AMR"],
		[577, "07_reject_area", "REJECT"],
		[153, "08_safe_stop_frozen", "OVERVIEW"],
	]

func _summary(idx: int) -> String:
	var r: Dictionary = _rows[idx]
	var z: Dictionary = r["zones"]
	var sb := ""
	sb += "row=%d t_ms=%d" % [idx, int(r.get("t_ms", 0))]
	sb += " | dws_step=%s" % str(r.get("dws_step", "IDLE"))
	sb += " | rstep=%s" % str(z.get("rstep", []))
	sb += " | amr=%s" % str(z.get("amr", []))
	var pk: Array = []
	for p in r["packages"]:
		pk.append("%d:%s:%s:dest=%s" % [int(p["id"]), p["loc"], p["color"], p.get("dest","")])
	sb += " | packages=%s" % str(pk)
	sb += " | source=FIXTURE(C-model pipeline-3)"
	return sb

func _readback() -> String:
	var vis := 0
	for id in _dispatch._pkg_nodes:
		if _dispatch._pkg_nodes[id].visible:
			vis += 1
	var held_info := ""
	var cargo_info := ""
	for pk in _dispatch._row.get("packages", []):
		var loc := str(pk["loc"])
		if loc == "HAND":
			var z := int(pk["zone"])
			var held: MeshInstance3D = _dispatch._robots[z]["held"]
			held_info = "held_vis=%s color=%s" % [held.visible, _hex(_dispatch._pkg_mat(str(pk["color"])).albedo_color)]
		elif loc == "CARGO":
			var id := int(pk["id"])
			var n: Node3D = _dispatch._pkg_nodes[id]
			cargo_info = "cargo_parent_is_amr=%s" % ("yes" if n.get_parent() != null and n.get_parent() != _dispatch._world else "no")
	var body_cols: Array = []
	for mb in _dispatch._amr_body:
		body_cols.append(_hex(mb.albedo_color))
	return "VisibleCartons=%d | %s | %s | AMRbodyHex=[%s]" % [vis, held_info, cargo_info, ", ".join(body_cols)]

func _hex(c: Color) -> String:
	return c.to_html(false)

func _process(_dt: float) -> bool:
	if _dispatch == null:
		return false
	if _job >= _queue.size():
		var sb := ""
		for ln in _report:
			sb += ln + "\n"
		var rf := FileAccess.open("%s/EVIDENCE.txt" % _out, FileAccess.WRITE)
		if rf != null:
			rf.store_string(sb); rf.close()
		print("SHOTFIN done frames=%d" % _queue.size())
		quit(0); return true
	var entry: Array = _queue[_job]
	var kind: int = int(entry[0])
	var label := str(entry[1])
	var view := str(entry[2])
	if _apply_frame == 0:
		_dispatch.apply_row(_rows[kind], kind)
		_dispatch._set_view(view, true)
	_apply_frame += 1
	if _apply_frame < 20:
		return false
	var img := root.get_texture().get_image()
	var path := "%s/%s.png" % [_out, label]
	img.save_png(path)
	var state := _summary(kind)
	var rb := _readback()
	_report.append("%s\n   %s\n   readback: %s" % [label, state, rb])
	print("SHOTFIN %s.png | %s | %s" % [label, state, rb])
	_job += 1
	_apply_frame = 0
	return false

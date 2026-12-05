extends SceneTree
## Layout v4 verification renders — honest, source-verified frames.
## Every frame is tied to a REAL pipeline-3 fixture row (C model authority).
## Rows selected ONLY where the fixture actually shows the event:
##   01 overview            row 577  (active multi-package cell)
##   02 DWS measuring       row 124  (dws_step=WEIGHING, pkg1 BLUE on DWS)
##   03 T-diversion/handover row 143 (pkg1 DWS->HAND zone1, rstep[1]=APPROACH)
##   04 robot holding (LIFT) row 152 (pkg1 HAND zone1, rstep[1]=ROBOT_LIFT)
##   05 AMR place COMPLETED row 560 (all rstep IDLE, hand empty, pkg3 in AMR cargo)
##   06 AMR DELIVERING route row 602 (amr[3]=DELIVERING, pkg3 + pkg4 in cargo)
##   07 reject               row 1959 (pkg37 in REJECT buffer, reject=1)
##   08 SAFE_STOP frozen     row 153  (stopped=true, robot1 LIFT holding pkg1)
## Writes PNGs + EVIDENCE.txt (row/time/package id/robot hand/AMR cargo list/source).
## Usage: godot --path godot --script res://tests/shot_dispatch_v5.gd -- OUT_DIR

var _out := "artifacts/dispatch_evidence_v5"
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
		print("SHOTV5 fail load"); quit(1); return
	_dispatch = ps.instantiate()
	root.add_child(_dispatch)
	_dispatch.autoplay = false
	var f := FileAccess.open("res://fixtures/pipeline_fixture.jsonl", FileAccess.READ)
	if f == null:
		print("SHOTV5 fail fixture"); quit(1); return
	while not f.eof_reached():
		var line := f.get_line().strip_edges()
		if not line.is_empty():
			_rows.append(JSON.parse_string(line))
	f.close()
	_build_queue()

func _build_queue() -> void:
	# (row idx, label, view preset) — rows verified against the fixture.
	_queue = [
		[577,  "01_active_overview", "OVERVIEW"],
		[124,  "02_dws_measuring", "DWS"],
		[143,  "03_t_diversion_handover", "TRANSFER"],
		[152,  "04_robot_holding_lift", "TRANSFER"],
		[560,  "05_amr_place_completed", "AMR"],
		[602,  "06_amr_delivering_route", "AMR"],
		[1959, "07_reject", "REJECT"],
		[153,  "08_safe_stop_frozen", "OVERVIEW"],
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
		pk.append("%d:%s:%s:dest=%s:z=%d" % [int(p["id"]), p["loc"], p["color"], p.get("dest",""), int(p.get("zone",-1))])
	sb += " | packages=%s" % str(pk)
	sb += " | manual=%d reject=%d completed=%d" % [int(r.get("manual",0)), int(r.get("reject",0)), int(r.get("completed",0))]
	sb += " | source=FIXTURE(C-model pipeline-3)"
	return sb

func _readback() -> String:
	# robot hand per-zone state: empty / holding <id>
	var hands: Array = []
	for pk in _dispatch._row.get("packages", []):
		if str(pk["loc"]) == "HAND":
			var zid := int(pk["zone"])
			hands.append("z%d=%d" % [zid, int(pk["id"])])
	if hands.is_empty():
		hands.append("ALL_EMPTY")
	# AMR cargo list per zone (ids)
	var cargo: Array = []
	for z in range(4):
		var ids: Array = []
		for pk in _dispatch._row.get("packages", []):
			if str(pk["loc"]) == "CARGO" and int(pk.get("zone",-1)) == z:
				ids.append(int(pk["id"]))
		var ids_s := ""
		for i in ids:
			if ids_s.length() > 0:
				ids_s += ","
			ids_s += str(i)
		cargo.append("z%d=[%s]" % [z, ids_s])
	# held mesh colour (if any)
	var held_info := ""
	for pk in _dispatch._row.get("packages", []):
		if str(pk["loc"]) == "HAND":
			var z2 := int(pk["zone"])
			var held: MeshInstance3D = _dispatch._robots[z2]["held"]
			held_info = "held_vis=%s color=%s" % [held.visible, _hex(_dispatch._pkg_mat(str(pk["color"])).albedo_color)]
			break
	var body_cols: Array = []
	for mb in _dispatch._amr_body:
		body_cols.append(_hex(mb.albedo_color))
	return "RobotHand=%s | AMRCargo=%s | %s | AMRbodyHex=[%s]" % [", ".join(hands), "; ".join(cargo), held_info, ", ".join(body_cols)]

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
		print("SHOTV5 done frames=%d" % _queue.size())
		quit(0); return true
	var entry: Array = _queue[_job]
	var kind: int = int(entry[0])
	var label := str(entry[1])
	var view := str(entry[2])
	if _apply_frame == 0:
		_dispatch.apply_row(_rows[kind])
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
	print("SHOTV5 %s.png | %s | %s" % [label, state, rb])
	_job += 1
	_apply_frame = 0
	return false

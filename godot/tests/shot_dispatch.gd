extends SceneTree
## Render capture for the 4-zone 3D Dispatch Cell page. Instantiates
## dispatch_cell.tscn directly, disables autoplay (deterministic state), applies
## selected pipeline-3 fixture states and selects camera views, then captures
## the full window. Saves PNGs. Quits controlled after the last capture.
## Usage: godot --path godot --script res://tests/shot_dispatch.gd -- OUT_DIR

var _out := "artifacts/dispatch_3d"
var _dispatch: Control
var _rows := []
var _job := 0
var _apply_frame := 0
var _queue := []

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	var ps = load("res://dispatch/dispatch_cell.tscn")
	if ps == null:
		print("SHOT fail load")
		quit(1)
		return
	_dispatch = ps.instantiate()
	root.add_child(_dispatch)
	_dispatch.autoplay = false
	var f := FileAccess.open("res://fixtures/pipeline_fixture.jsonl", FileAccess.READ)
	if f == null:
		print("SHOT fail fixture")
		quit(1)
		return
	while not f.eof_reached():
		var line := f.get_line().strip_edges()
		if not line.is_empty():
			_rows.append(JSON.parse_string(line))
	f.close()
	_select()

func _select() -> void:
	var dws := -1
	var hand := -1
	var cargo := -1
	var zones_idx := -1
	for i in range(_rows.size()):
		var r: Dictionary = _rows[i]
		var pk: Array = r["packages"]
		if dws < 0 and not bool(r.get("stopped", false)):
			for p in pk:
				if p["loc"] == "DWS":
					dws = i
					break
		if hand < 0:
			for p in pk:
				if p["loc"] == "HAND":
					hand = i
					break
		if cargo < 0:
			for p in pk:
				if p["loc"] == "CARGO":
					cargo = i
					break
		if zones_idx < 0 and i > _rows.size() * 3 / 5 and not bool(r["stopped"]):
			var dsum := 0
			for dv in r["zones"]["delivered"]:
				dsum += dv
			if dsum >= 20:
				zones_idx = i
	# SAFE_STOP episodes
	var episodes: Array = []
	var cur: Array = []
	var prev_i := -1
	for i in range(_rows.size()):
		if bool(_rows[i]["stopped"]):
			if prev_i >= 0 and int(_rows[i]["t_ms"]) - int(_rows[prev_i]["t_ms"]) > 500 and not cur.is_empty():
				episodes.append(cur)
				cur = []
			cur.append(i)
			prev_i = i
	if not cur.is_empty():
		episodes.append(cur)
	var stop1 := -1
	var stop2 := -1
	if not episodes.is_empty():
		stop1 = episodes[0][0]
	if episodes.size() > 1:
		stop2 = episodes[1][0]
	var all_candidates := [
		[0, "01_overview", "OVERVIEW"],
		[dws, "02_dws_measure", "DWS"],
		[hand, "03_robot_transfer", "TRANSFER"],
		[cargo, "04_amr_loading", "AMR"],
		[stop1, "05_safe_stop_1", "OVERVIEW"],
		[stop2, "06_safe_stop_2", "OVERVIEW"],
		[zones_idx, "07_storage_zones", "OVERVIEW"],
		[_rows.size() - 1, "08_final", "OVERVIEW"]]
	for cand in all_candidates:
		if cand[0] >= 0:
			_queue.append(cand)
	print("SHOT queue=%d rows=%d stop_episodes=%d" % [_queue.size(), _rows.size(), episodes.size()])

func _process(_dt: float) -> bool:
	if _dispatch == null:
		return false
	if _job >= _queue.size():
		quit(0)
		return true
	var entry: Array = _queue[_job]
	if _apply_frame == 0:
		_dispatch.apply_row(_rows[int(entry[0])])
		_dispatch._set_view(entry[2], true)
	_apply_frame += 1
	if _apply_frame < 18:
		return false
	var img := root.get_texture().get_image()
	var path := "%s/%s.png" % [_out, entry[1]]
	img.save_png(path)
	print("SHOT ", path, " ", img.get_width(), "x", img.get_height())
	_job += 1
	_apply_frame = 0
	return false

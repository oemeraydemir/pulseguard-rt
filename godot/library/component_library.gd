class_name ComponentLibrary
extends Node3D
## Dark-factory component gallery. Static showcase: every part is tagged with
## its status; nothing here is a working device. VISUAL ONLY.

const FLOOR := Color(0.07, 0.08, 0.10)
const PLATE := Color(0.12, 0.13, 0.16)
const COL_W := 3.0
const ROW_D := 4.2
const BLOCK_W := 20.5      # width of one category column block
const PER_BLOCK := 4        # categories per column block

var cam: Camera3D
var _tiles := {}          # id -> Node3D tile root
var _rows := {}           # category -> row index
var _hdrs := {}           # category -> header label

func _ready() -> void:
	_build_environment()
	_build_tiles()
	cam = Camera3D.new()
	cam.name = "LibraryCam"
	cam.fov = 42.0
	add_child(cam)
	cam.current = true
	frame_all()

func _build_environment() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.03, 0.035, 0.05)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.40, 0.45, 0.55)
	env.ambient_light_energy = 0.9
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	var key := DirectionalLight3D.new()
	key.rotation_degrees = Vector3(-52, 28, 0)
	key.light_energy = 1.25
	key.shadow_enabled = true
	add_child(key)
	var fill := DirectionalLight3D.new()
	fill.rotation_degrees = Vector3(-30, -140, 0)
	fill.light_energy = 0.45
	add_child(fill)

func _build_tiles() -> void:
	var cat_count := {}
	var cats: Array = ComponentCatalog.CATEGORIES
	var max_cols := 0
	for e in ComponentCatalog.entries():
		var cat: String = e["category"]
		if not _rows.has(cat):
			_rows[cat] = cats.find(cat)
		var col: int = int(cat_count.get(cat, 0))
		cat_count[cat] = col + 1
		max_cols = maxi(max_cols, col + 1)
		var tile := Node3D.new()
		tile.name = "Tile_" + str(e["id"])
		tile.position = _origin(cat) + Vector3(col * COL_W, 0, 0)
		add_child(tile)
		var plate := CellParts.box(tile, Vector3(COL_W - 0.3, 0.06, ROW_D - 0.4), Vector3(0, -0.03, 0), PLATE, "Plate", 0.4, 0.55)
		var inst := ComponentCatalog.build(str(e["id"]))
		if inst != null:
			if inst is RobotArm:
				inst.position = Vector3(0, 0.0, 0)
			elif str(e["id"]) == "conveyor_segment":
				inst.rotation_degrees.y = 90
			tile.add_child(inst)
		var st: String = e["status"]
		var title := CellParts.label(tile, str(e["name"]), Vector3(0, 2.75, 0), 0.0030)
		title.modulate = Color(0.95, 0.96, 0.98)
		var tag := CellParts.label(tile, "[%s] %s" % [st, str(e["category"]).to_upper()], Vector3(0, 2.45, 0), 0.0022)
		tag.modulate = ComponentCatalog.STATUS_COLOR[st]
		var strip := CellParts.box(tile, Vector3(COL_W - 0.3, 0.04, 0.10), Vector3(0, 0.02, (ROW_D - 0.4) * 0.5 - 0.06), ComponentCatalog.STATUS_COLOR[st], "StatusStrip", 0.0, 0.5)
		_tiles[str(e["id"])] = tile
	for cat in _rows.keys():
		var hdr := CellParts.label(self, str(cat).to_upper(), _origin(cat) + Vector3(-COL_W * 0.78, 0.35, 0), 0.0045)
		hdr.modulate = Color(0.6, 0.72, 0.9)
		hdr.rotation_degrees.y = 0
		_hdrs[cat] = hdr

func tile_count() -> int:
	return _tiles.size()

func tile_ids() -> Array:
	return _tiles.keys()

func _origin(cat: String) -> Vector3:
	var idx: int = _rows[cat]
	return Vector3((idx / PER_BLOCK) * BLOCK_W, 0.0, (idx % PER_BLOCK) * ROW_D)

func _place_cam(target: Vector3, el_deg: float, dist: float) -> void:
	var e := deg_to_rad(el_deg)
	cam.position = target + Vector3(0.0, sin(e), cos(e)) * dist
	cam.look_at(target, Vector3.UP)

func frame_all() -> void:
	for id in _tiles.keys():
		_tiles[id].visible = true
	for c in _hdrs.keys():
		_hdrs[c].visible = true
	_place_cam(Vector3(16.75, 0.0, (PER_BLOCK - 1) * ROW_D * 0.5), 58.0, 35.0)

func focus_category(cat: String) -> void:
	if not _rows.has(cat):
		return
	var n := 0
	for e in ComponentCatalog.entries():
		if e["category"] == cat:
			n += 1
	# Show only the focused category so neighbouring rows never overlap the frame.
	for e in ComponentCatalog.entries():
		_tiles[str(e["id"])].visible = (e["category"] == cat)
	for c in _hdrs.keys():
		_hdrs[c].visible = (c == cat)
	var o := _origin(cat)
	_place_cam(o + Vector3((n - 1) * COL_W * 0.5, 1.0, 0.0), 40.0, maxf(8.5, n * COL_W * 0.95))

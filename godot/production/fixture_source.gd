class_name FixtureSource
extends Node

## Plays back godot/fixtures/sorting_fixture.jsonl — a trace printed by
## tool/trace_gen.c running the AUTHORITATIVE C model (src/sorting_plc.h) on the
## host.  This node advances NO production logic; it only releases recorded
## model transitions at their recorded t_ms.  Output is always labelled FIXTURE.

signal row_played(state: Dictionary)

const FIXTURE_PATH := "res://fixtures/sorting_fixture.jsonl"

var rows: Array = []
var adapter: ProductionAdapter = ProductionAdapter.new()
var running := false
var _idx := 0
var _clock_ms := 0.0
var loops := 0
var load_error := ""

func load_fixture(path: String = FIXTURE_PATH) -> bool:
	rows = []
	load_error = ""
	if not FileAccess.file_exists(path):
		load_error = "fixture file missing: " + path
		return false
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		load_error = "cannot open fixture"
		return false
	while not f.eof_reached():
		var line := f.get_line().strip_edges()
		if line.is_empty():
			continue
		var d = JSON.parse_string(line)
		if d is Dictionary and d.has("step") and d.has("t_ms"):
			rows.append(d)
	f.close()
	if rows.is_empty():
		load_error = "fixture has no valid rows"
		return false
	return true

func start() -> void:
	if rows.is_empty() and not load_fixture():
		return
	_idx = 0
	_clock_ms = 0.0
	adapter = ProductionAdapter.new()
	running = true
	_emit_current()

func stop() -> void:
	running = false

func _process(dt: float) -> void:
	if not running or rows.is_empty():
		return
	_clock_ms += dt * 1000.0
	var advanced := false
	while _idx + 1 < rows.size() and float(rows[_idx + 1]["t_ms"]) <= _clock_ms:
		_idx += 1
		advanced = true
	if advanced:
		_emit_current()
	if _idx + 1 >= rows.size() and _clock_ms > float(rows[rows.size() - 1]["t_ms"]) + 1500.0:
		loops += 1
		start()

func current_row() -> Dictionary:
	return rows[_idx] if _idx < rows.size() else {}

func _emit_current() -> void:
	if _idx < rows.size():
		row_played.emit(adapter.from_fixture_row(rows[_idx]))

class_name ScenarioContext
extends Control

## Small schematic of the four-arm sorting cell used as VISUAL CONTEXT for a scenario: it highlights the
## stations a scenario is about.  It shows no counters and no live/replay data of any kind.
const ARMS := ["red", "blue", "green", "yellow"]
const ACOL := {"red": Color(0.90, 0.28, 0.26), "blue": Color(0.28, 0.52, 0.95), "green": Color(0.24, 0.78, 0.45), "yellow": Color(0.95, 0.80, 0.22)}
var highlight: Array = []

func _init() -> void:
	custom_minimum_size = Vector2(300, 150)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	clip_contents = true

func set_highlight(h: Array) -> void:
	highlight = h
	queue_redraw()

func _on(key: String) -> bool:
	return highlight.has("all") or highlight.has(key)

func _t(p: Vector2, s: String, sz: int, c: Color) -> void:
	draw_string(ThemeDB.fallback_font, p, s, HORIZONTAL_ALIGNMENT_LEFT, -1, sz, c)

func _draw() -> void:
	var W := size.x
	var H := size.y
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.075, 0.092, 0.118), true)
	var dim := Color(0.34, 0.38, 0.44)
	var lit := Color(0.28, 0.70, 0.90)
	var by := H * 0.30
	draw_rect(Rect2(10, by, W - 120, 8), Color(0.20, 0.24, 0.29), true)
	_t(Vector2(10, by - 6), "INFEED", 10, dim)
	var dws := Rect2(W * 0.16, by - 18, 70, 36)
	draw_rect(dws, Color(0.16, 0.21, 0.27), true); draw_rect(dws, lit if _on("dws") else dim, false, 2.0 if _on("dws") else 1.0)
	_t(dws.position + Vector2(6, 22), "DWS", 11, lit if _on("dws") else dim)
	var td := Rect2(W * 0.16 + 90, by - 14, 52, 28)
	draw_rect(td, Color(0.16, 0.21, 0.27), true); draw_rect(td, lit if _on("diverter") else dim, false, 2.0 if _on("diverter") else 1.0)
	_t(td.position + Vector2(4, 18), "T-DIV", 10, lit if _on("diverter") else dim)
	var rj := Rect2(W - 100, by - 22, 90, 44)
	var rc := Color(0.94, 0.32, 0.30) if _on("reject") else dim
	draw_rect(rj, Color(0.22, 0.12, 0.12) if _on("reject") else Color(0.13, 0.15, 0.18), true); draw_rect(rj, rc, false, 2.0 if _on("reject") else 1.0)
	_t(rj.position + Vector2(5, 17), "REJECT", 10, rc); _t(rj.position + Vector2(5, 32), "shared buffer", 9, rc)
	var x0 := td.position.x + 70.0
	var span := (W - 120.0 - x0) / 4.0
	for i in range(4):
		var k: String = ARMS[i]
		var cx := x0 + span * (i + 0.5)
		var col: Color = ACOL[k] if _on(k) else dim
		draw_rect(Rect2(cx - 3, by + 8, 6, H * 0.30), Color(0.20, 0.24, 0.29), true)
		var zr := Rect2(cx - span * 0.42, by + 8 + H * 0.30, span * 0.84, H * 0.26)
		draw_rect(zr, col.darkened(0.7), true); draw_rect(zr, col, false, 2.0 if _on(k) else 1.0)
		_t(zr.position + Vector2(4, 14), k.to_upper(), 9, col)
	_t(Vector2(10, H - 6), "VISUAL CONTEXT ONLY — schematic; no live or replay data", 9, Color(0.58, 0.63, 0.70))

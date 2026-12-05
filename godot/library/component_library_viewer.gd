class_name ComponentLibraryViewer
extends Control
## Hosts ComponentLibrary in its OWN World3D (SubViewport.own_world_3d = true)
## so it never mixes with other 3D content, and adds a 2D legend overlay.
## VISUAL ONLY — no device is connected to any catalogue item.

var library: ComponentLibrary

func _ready() -> void:
	# Hosted under a plain Node (no Control parent) => size explicitly.
	position = Vector2.ZERO
	size = get_viewport_rect().size
	var bg := ColorRect.new()
	bg.color = Color(0.03, 0.035, 0.05)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)
	var svc := SubViewportContainer.new()
	svc.stretch = true
	svc.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(svc)
	var sv := SubViewport.new()
	sv.own_world_3d = true
	sv.msaa_3d = Viewport.MSAA_4X
	sv.size = Vector2i(1600, 960)
	svc.add_child(sv)
	library = ComponentLibrary.new()
	sv.add_child(library)
	var hdr := Label.new()
	hdr.text = "PULSEGUARD RT · COMPONENT LIBRARY · dark factory   —   VISUAL ONLY: no PLC / sensor / robot / AMR / hypervisor is connected"
	hdr.position = Vector2(16, 10)
	hdr.add_theme_font_size_override("font_size", 17)
	hdr.add_theme_color_override("font_color", Color(0.80, 0.86, 0.95))
	add_child(hdr)
	var x := 16.0
	for st in ComponentCatalog.VALID_STATUS:
		var l := Label.new()
		l.text = "■ " + st
		l.position = Vector2(x, 38)
		l.add_theme_font_size_override("font_size", 15)
		l.add_theme_color_override("font_color", ComponentCatalog.STATUS_COLOR[st])
		add_child(l)
		x += 170.0

func focus_category(cat: String) -> void:
	library.focus_category(cat)

func tile_count() -> int:
	return library.tile_count()

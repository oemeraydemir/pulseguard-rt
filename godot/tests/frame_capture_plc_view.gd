extends SceneTree
## Phase 1.1: capture the LIVE PLC-cabinet camera view at 1920x1080.
## Connects to the real bridge (autoconnect), switches the 3D camera to the
## "PLC" view, waits for the frame to settle, then captures the PNG.

const W := 1920
const H := 1080

var ui: Node = null
var out_path := "user://plc_view.png"
var seconds := 8.0
var _start := 0
var done := false
var view_set := false

func _initialize():
    var a := OS.get_cmdline_user_args()
    if a.size() > 0:
        out_path = a[0]
    if a.size() > 1:
        seconds = float(a[1])
    if DisplayServer.get_name() != "headless":
        DisplayServer.window_set_size(Vector2i(W, H))
    root.size = Vector2i(W, H)
    root.content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
    root.content_scale_size = Vector2i(W, H)
    OS.set_environment("COCKPIT_AUTOCONNECT", "1")
    ui = load("res://main.tscn").instantiate()
    root.add_child(ui)
    _start = Time.get_ticks_msec()

func _process(_dt: float) -> bool:
    if done:
        return false
    # Set the PLC view once the UI tree is ready.
    if not view_set and ui != null and ui._cell != null:
        if ui._cell.has_method("set_view"):
            ui._cell.set_view("PLC", true)
        view_set = true
    if Time.get_ticks_msec() - _start > seconds * 1000.0:
        done = true
        var img := root.get_texture().get_image()
        if img == null:
            print("CAPTURE_FAIL no_image")
            quit(1)
            return true
        var err := img.save_png(out_path)
        print("CAPTURE -> ", out_path, " err=", err, " size=", img.get_width(), "x", img.get_height())
        quit(0)
        return true
    return false

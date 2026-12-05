extends SceneTree
## Generic frame capture for the real PulseGuard RT cockpit (TEST ONLY).
## Loads main.tscn at 1920x1080, waits a number of frames, then captures the
## root viewport to a PNG. Used for live + disconnect evidence.
##
## Run: godot --path . --script res://tests/frame_capture.gd -- <outpng> [seconds] [autoconnect]
## Examples:
##   godot --path . --script res://tests/frame_capture.gd -- /tmp/live.png 6 1
##   godot --path . --script res://tests/frame_capture.gd -- /tmp/disc.png 5 0

const W := 1920
const H := 1080

var ui: Node = null
var out_path := "user://frame.png"
var seconds := 5.0
var autoconnect := 0
var _start := 0
var done := false

func _initialize():
    var a := OS.get_cmdline_user_args()
    if a.size() > 0:
        out_path = a[0]
    if a.size() > 1:
        seconds = float(a[1])
    if a.size() > 2:
        autoconnect = int(a[2])
    # Force a 1920x1080 window / viewport
    if DisplayServer.get_name() != "headless":
        DisplayServer.window_set_size(Vector2i(W, H))
    root.size = Vector2i(W, H)
    root.content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
    root.content_scale_size = Vector2i(W, H)
    if autoconnect == 1:
        OS.set_environment("COCKPIT_AUTOCONNECT", "1")
    else:
        OS.set_environment("COCKPIT_AUTOCONNECT", "0")
    ui = load("res://main.tscn").instantiate()
    root.add_child(ui)
    _start = Time.get_ticks_msec()

func _process(_dt: float) -> bool:
    if done:
        return false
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

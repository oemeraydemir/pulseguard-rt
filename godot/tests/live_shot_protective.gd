extends SceneTree
## LIVE protective-screenshot harness (TEST ONLY).
## Connects the real cockpit (main.tscn) to the running QNX telemetry bridge,
## waits for the first real SAFE_STATE_ACTIVE snapshot and captures ONE render
## of the 3D viewport.  Uses the actual JSON telemetry (not synthetic).
##
## Run (non-headless, so rendering works):
##   godot --path . --script res://tests/live_shot_protective.gd
## Environment: SHOT_OUT (dir), COCKPIT_HOST/COCKPIT_PORT (default 192.168.56.103:7777)

var OUT_DIR := OS.get_environment("SHOT_OUT") if OS.get_environment("SHOT_OUT") != "" else "user://shots"
var ui: Node = null
var done := false
var _start := 0
var _armed := false
var _armed_at := 0
const TIMEOUT_MS := 90_000

func _initialize():
    DirAccess.make_dir_recursive_absolute(OUT_DIR)
    ui = load("res://main.tscn").instantiate()
    root.add_child(ui)
    _start = Time.get_ticks_msec()
    _wire.call_deferred()

func _wire():
    if ui == null:
        return
    ui.client.snapshot_received.connect(_on_snap)
    ui.client.status_changed.connect(_on_status)

func _on_status(s: int, detail: String):
    print("STATUS ", s, " ", detail)

func _on_snap(snap: Dictionary):
    if done:
        return
    var prot := str(snap.get("protective_state", "UNKNOWN"))
    print("SNAP prot=", prot, " plc=", str(snap.get("plc_state","")))
    if prot == "SAFE_STATE_ACTIVE" and not _armed:
        _armed = true
        _armed_at = Time.get_ticks_msec()

func _capture():
    var path := OUT_DIR.path_join("SAFE_STATE_ACTIVE.png")
    var img := ui.get_viewport().get_texture().get_image()
    if img == null:
        print("CAPTURE_FAIL no_image")
        quit(1)
        return
    var err := img.save_png(path)
    print("CAPTURE SAFE_STATE_ACTIVE -> ", path, " err=", err, " size=", img.get_width(), "x", img.get_height())
    done = true
    quit(0)

func _process(_dt: float) -> bool:
    if Time.get_ticks_msec() - _start > TIMEOUT_MS:
        print("TIMEOUT armed=", _armed)
        quit(1)
        return true
    if _armed and Time.get_ticks_msec() - _armed_at > 500:
        _capture()
        return true
    return false

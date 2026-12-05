extends SceneTree

## PulseGuard RT — Phase C/D: capture the LIVE-no-bridge view.
## Runs the main scene with COCKPIT_AUTOCONNECT=1 so mode=LIVE and it tries to
## reach the QNX bridge; with no bridge present the cockpit must show
## DISCONNECTED / UNKNOWN (frozen production) rather than fabricating data.
## Usage:  COCKPIT_AUTOCONNECT=1 godot --path godot --script res://tests/shot_cockpit_disconnected.gd -- OUT_DIR

var _out := "user://cockpit_disconnected"
var _shell: Control
var _frame := 0
var _wait := 220   # let the connect attempt fail/turn disconnected before capturing
var _shot := false

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	change_scene_to_file("res://cockpit/cockpit_shell.tscn")

func _process(_dt: float) -> bool:
	_frame += 1
	if _shell == null:
		for c in root.get_children():
			if c is Control and c.has_method("goto_page"):
				_shell = c
				break
		if _shell == null:
			return false
	if not _shot and _frame >= _wait:
		var img := root.get_texture().get_image()
		var path := "%s/cockpit_live_disconnected.png" % _out
		img.save_png(path)
		print("SHOT ", path, " ", img.get_width(), "x", img.get_height())
		_shot = true
	if _shot and _frame >= _wait + 30:
		quit(0)
		return true
	return false

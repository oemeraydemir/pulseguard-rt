extends SceneTree

## PulseGuard RT — Phase C/D: GUI render capture for the Cockpit shell.
## Runs the real main scene (cockpit_shell.tscn) with FIXTURE playback, waits
## for frames to settle, and captures PNG renders of key pages.
## Usage:  godot --path godot --script res://tests/shot_cockpit_shell.gd -- OUT_DIR

var _out := "user://cockpit_shots"
var _shell: Control
var _frame := 0
var _job := 0
var _pages := ["overview", "sorting", "analytics", "ai", "events", "hypervisor"]
var _pie := 60

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	change_scene_to_file("res://cockpit/cockpit_shell.tscn")

func _process(_dt: float) -> bool:
	_frame += 1
	if _shell == null:
		_shell = root.get_node_or_null("/root/CockpitShell")
		if _shell == null:
			# try adding the scene as a node if not a named root
			for c in root.get_children():
				if c is Control and c.has_method("goto_page"):
					_shell = c
					break
		if _shell == null:
			return false
	if _job >= _pages.size() + 1:
		quit(0)
		return true
	if _frame < _pie:
		return false
	if _job == 0:
		# already on overview
		pass
	else:
		_shell.goto_page(_pages[_job - 1])
	var img := root.get_texture().get_image()
	var name := "cockpit_%02d_%s" % [_job, "overview" if _job == 0 else _pages[_job - 1]]
	var path := "%s/%s.png" % [_out, name]
	img.save_png(path)
	print("SHOT ", path, " ", img.get_width(), "x", img.get_height())
	_job += 1
	_frame = 0
	return false

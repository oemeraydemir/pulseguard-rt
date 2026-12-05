extends SceneTree
## Verifies that the main Cockpit shell can navigate to the 3D Dispatch page
## and that the dispatch cell node is present and visible.

var _shell: Control
var _frames := 0
var _result := ""
var _done := false

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_result = args[0]
	var ps = load("res://cockpit/cockpit_shell.tscn")
	if ps == null:
		write_result("FAIL load shell")
		quit(1)
		return
	_shell = ps.instantiate()
	root.add_child(_shell)

func write_result(s: String) -> void:
	if _result != "":
		var f := FileAccess.open(_result, FileAccess.WRITE)
		if f != null:
			f.store_string(s + "\n")
			f.close()
	print("SHDISP " + s)

func _process(_dt: float) -> bool:
	_frames += 1
	if _shell == null:
		return false
	if _frames == 5:
		_shell.goto_page("dispatch")
	if _frames < 20:
		return false
	var fails := 0
	var page: Node = _shell._pages.get("dispatch", null) if _shell._pages != null else null
	if page == null:
		fails += 1
		write_result("FAIL dispatch page not found")
	else:
		if not page.visible:
			fails += 1
			write_result("FAIL dispatch page not visible")
		var kids := 0
		var stack: Array = page.get_children().duplicate()
		while not stack.is_empty():
			var n: Node = stack.pop_back()
			if n.name == "DispatchCell":
				kids += 1
			for c in n.get_children():
				stack.append(c)
		if kids == 0:
			fails += 1
			write_result("FAIL DispatchCell node missing in page")
	if fails == 0:
		write_result("PASS cockpit -> dispatch (3D cell node present, page visible)")
		quit(0)
	else:
		write_result("FAIL total=%d" % fails)
		quit(1)
	return true

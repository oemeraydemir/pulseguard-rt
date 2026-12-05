class_name ScenariosPage
extends VBoxContainer

## Cockpit page 15 — Scenarios & Targets (developer view, READ-ONLY).
## Explains each test scenario, which target tiers can observe which events, and the run plan per tier.
## Statuses come only from evidence folders; a tier with no run is NO RUN / BLOCKED / UNAVAILABLE.
## The four-arm cell schematic is visual context only. This page cannot start a test or send a command.

signal request_page(id: String)

const C_PASS := "#3dd18a"
const C_FAIL := "#f05050"
const C_BLOCK := "#f5b638"
const C_DIM := "#8c97a8"
const C_ACC := "#48b3e6"

var base_override := ""
var tree: Tree
var ctx: ScenarioContext
var detail: RichTextLabel
var host_sum: Dictionary = {}
var qnx_sum: Dictionary = {}
var host_id := ""
var qnx_id := ""

func _init() -> void:
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 6)
	var nav := HBoxContainer.new()
	add_child(nav)
	var title := Label.new()
	title.text = "SCENARIOS & TARGETS (developer view, read-only)"
	title.add_theme_color_override("font_color", Color(C_ACC))
	title.add_theme_font_size_override("font_size", 14)
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	nav.add_child(title)
	for p in [["Run Explorer", "evidence"], ["Overview", "overview"], ["Dispatch (fixture replay)", "dispatch"], ["Live 4-zone pipeline", "pipeline"]]:
		var b := Button.new()
		b.text = str(p[0])
		b.pressed.connect(func() -> void: request_page.emit(str(p[1])))
		nav.add_child(b)
	var split := HSplitContainer.new()
	split.size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_child(split)
	tree = Tree.new()
	tree.columns = 4
	tree.column_titles_visible = true
	tree.hide_root = true
	tree.select_mode = Tree.SELECT_ROW
	tree.custom_minimum_size = Vector2(640, 200)
	for i in range(4):
		tree.set_column_title(i, ["ID", "Scenario", "Host model", "QNX target"][i])
		tree.set_column_expand(i, i == 1)
		tree.set_column_custom_minimum_width(i, [64, 290, 96, 170][i])
	tree.item_selected.connect(_on_select)
	split.add_child(tree)
	var right := VBoxContainer.new()
	right.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	split.add_child(right)
	ctx = ScenarioContext.new()
	right.add_child(ctx)
	detail = RichTextLabel.new()
	detail.bbcode_enabled = true
	detail.selection_enabled = true
	detail.size_flags_vertical = Control.SIZE_EXPAND_FILL
	detail.add_theme_font_size_override("normal_font_size", 12)
	right.add_child(detail)

func _col(st: String) -> String:
	var u := st.to_upper()
	if u.begins_with("PASS"): return C_PASS
	if u.begins_with("FAIL"): return C_FAIL
	if u.begins_with("BLOCKED") or u.begins_with("NO ") or u.begins_with("NOT") or u.begins_with("UNAVAIL"): return C_BLOCK
	return C_DIM

func _c(t: String) -> String:
	return "[color=%s]%s[/color]" % [_col(t), t]

func refresh() -> void:
	var rows := EvidenceIndex.list_runs(base_override if not base_override.is_empty() else "")
	host_sum = {}; qnx_sum = {}; host_id = ""; qnx_id = ""
	for r in rows:                                   # rows are newest first; take the first valid of each tier
		if str(r["state"]) != "OK":
			continue
		if str(r["tier"]) == "T0_HOST_MODEL" and host_id.is_empty():
			host_id = str(r["run_id"]); host_sum = EvidenceIndex.load_summary(str(r["dir"]))
		elif str(r["tier"]) == "T2_QNX_TARGET" and qnx_id.is_empty():
			qnx_id = str(r["run_id"]); qnx_sum = EvidenceIndex.load_summary(str(r["dir"]))
	tree.clear()
	var root := tree.create_item()
	var first: TreeItem = null
	for sc in ScenarioCatalog.all():
		var it := tree.create_item(root)
		var h := ScenarioCatalog.status_for(sc, "host", host_sum, qnx_sum)
		var q := ScenarioCatalog.status_for(sc, "qnx", host_sum, qnx_sum)
		it.set_text(0, str(sc["id"])); it.set_text(1, str(sc["title"])); it.set_text(2, str(h["state"])); it.set_text(3, str(q["state"]))
		it.set_custom_color(2, Color(_col(str(h["state"])))); it.set_custom_color(3, Color(_col(str(q["state"]))))
		it.set_metadata(0, sc)
		if first == null: first = it
	if first != null:
		first.select(0)
		_on_select()

func _on_select() -> void:
	var it := tree.get_selected()
	if it == null:
		return
	var sc: Dictionary = it.get_metadata(0)
	ctx.set_highlight(sc["hl"] as Array)
	var L: PackedStringArray = []
	L.append("[b]%s — %s[/b]" % [str(sc["id"]), str(sc["title"])])
	L.append(str(sc["what"]))
	L.append("")
	L.append("[b]Targets[/b]  (status = from the latest evidence run of that tier)")
	var tiers := [["host", "HOST MODEL", host_id], ["replay", "FIXTURE / REPLAY", ""], ["qnx", "QNX TARGET", qnx_id], ["hil", "PHYSICAL HARDWARE", ""]]
	for t in tiers:
		var st := ScenarioCatalog.status_for(sc, str(t[0]), host_sum, qnx_sum)
		var src := (" · run " + str(t[2])) if not str(t[2]).is_empty() else ""
		L.append("  [b]%s[/b]: %s — %s%s" % [str(t[1]), _c(str(st["state"])), str(st["detail"]), src])
	L.append("")
	L.append("[b]What each tier can observe[/b]")
	for e in (sc["events"] as Array):
		var ed: Dictionary = e
		L.append("  • %s" % str(ed["name"]))
		L.append("      host model: %s · QNX target: %s · replay: %s · hardware: %s" % [_obs(str(ed["host"])), _obs(str(ed["qnx"])), _c("NOT OBSERVED") if str(sc["replay"]) != "VISUAL" else _c("FIXTURE / REPLAY"), _c("BLOCKED")])
	L.append("")
	L.append("[b]Run plan[/b]  (display only — this page starts nothing)")
	L.append("  host:   %s" % ScenarioCatalog.PLAN["host"])
	L.append("  replay: %s" % ScenarioCatalog.PLAN["replay"])
	L.append("  QNX:    %s" % ScenarioCatalog.PLAN["qnx"])
	L.append("  HIL:    %s" % ScenarioCatalog.PLAN["hil"])
	L.append("")
	if qnx_id.is_empty():
		L.append("[color=%s]No QNX-guest evidence run exists. The QNX target is shown as BLOCKED / UNAVAILABLE; nothing is simulated or assumed.[/color]" % C_BLOCK)
	L.append("[color=%s]SAFE_STOP / ACK / RESUME semantics are unchanged. RESUME_RECEIVED is a receipt ACK, never proof of restart.[/color]" % C_DIM)
	detail.text = "\n".join(L)

func _obs(v: String) -> String:
	match v:
		"YES": return "[color=%s]CAN OBSERVE[/color]" % C_ACC
		"MODEL": return "[color=%s]MODEL-LEVEL[/color]" % C_DIM
	return _c("NOT OBSERVED")

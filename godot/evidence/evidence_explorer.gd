class_name EvidenceExplorer
extends VBoxContainer

## Cockpit page 14 — Test Evidence / Run Explorer (READ-ONLY).
## Lists the evidence runs found on disk, and for the selected run shows its summary, scenario results,
## event timeline, files / measurements and a fixed-command integrity verification.
## Nothing here runs a test, contacts a target or sends a command. Missing data is shown as
## NOT AVAILABLE / NOT MEASURED / NOT OBSERVED / BLOCKED — never invented.

signal request_page(id: String)

const C_PASS := "#3dd18a"
const C_FAIL := "#f05050"
const C_BLOCK := "#f5b638"
const C_DIM := "#8c97a8"
const C_ACC := "#48b3e6"

var base_override := ""
var rows: Array = []
var tree: Tree
var tier_box: HBoxContainer
var tabs: TabContainer
var t_summary: RichTextLabel
var t_scen: RichTextLabel
var t_time: RichTextLabel
var t_files: RichTextLabel
var t_verify: RichTextLabel

## Four-arm Digital-Twin replay of the SELECTED bundle (recorded frames from pgrt; see cockpit/four_arm_replay.gd).
var _fa_replay := FourArmReplay.new()
var _fa_view: OverviewFourArm
var _fa_note: RichTextLabel
var _fa_loaded_dir := ""
var _fa_anchor: OptionButton       # recorded incident anchors (protective/controller/command/adapter events) of the loaded replay
var _fa_owns_twin := false         # true while THIS replay owns the 3D twin (live is refused until released)
var f_kind: OptionButton
var f_src: LineEdit
var btn_verify: Button
var _sel_dir := ""
var _sel_id := ""
var _sel_sum: Dictionary = {}

func _rtl() -> RichTextLabel:
	var r := RichTextLabel.new()
	r.bbcode_enabled = true
	r.scroll_active = true
	r.selection_enabled = true
	r.size_flags_vertical = Control.SIZE_EXPAND_FILL
	r.add_theme_font_size_override("normal_font_size", 12)
	return r

func _init() -> void:
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 6)
	var nav := HBoxContainer.new()
	add_child(nav)
	var title := Label.new()
	title.text = "TEST EVIDENCE · RUN EXPLORER (read-only)"
	title.add_theme_color_override("font_color", Color(C_ACC))
	title.add_theme_font_size_override("font_size", 14)
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	nav.add_child(title)
	for p in [["Scenarios & Targets", "scenarios"], ["Overview", "overview"], ["Dispatch (fixture replay)", "dispatch"]]:
		var b := Button.new()
		b.text = str(p[0])
		b.pressed.connect(func() -> void: request_page.emit(str(p[1])))
		nav.add_child(b)
	var rf := Button.new()
	rf.text = "Rescan"
	rf.pressed.connect(refresh)
	nav.add_child(rf)
	tier_box = HBoxContainer.new()
	tier_box.add_theme_constant_override("separation", 8)
	add_child(tier_box)
	var split := VSplitContainer.new()   # runs table on top (full width), details below
	split.size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_child(split)
	tree = Tree.new()
	tree.columns = 7
	tree.column_titles_visible = true
	tree.hide_root = true
	tree.select_mode = Tree.SELECT_ROW
	tree.custom_minimum_size = Vector2(400, 215)
	var heads := ["Run ID", "Date (UTC)", "Tier", "Result", "Source", "Sc.", "Binary hash"]
	for i in range(heads.size()):
		tree.set_column_title(i, heads[i])
		tree.set_column_expand(i, i in [0, 3, 6])
		tree.set_column_custom_minimum_width(i, [260, 150, 130, 170, 90, 50, 170][i])
	tree.item_selected.connect(_on_select)
	split.add_child(tree)
	tabs = TabContainer.new()
	tabs.custom_minimum_size = Vector2(400, 300)
	tabs.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	split.add_child(tabs)
	t_summary = _rtl(); t_summary.name = "Summary"; tabs.add_child(t_summary)
	t_scen = _rtl(); t_scen.name = "Scenarios"; tabs.add_child(t_scen)
	var tl := VBoxContainer.new(); tl.name = "Timeline"; tabs.add_child(tl)
	var fl := HBoxContainer.new(); tl.add_child(fl)
	f_kind = OptionButton.new()
	for k in ["all events", "lifecycle (run/test/build/command/exit)", "assertions", "failures only", "blocked / not run"]:
		f_kind.add_item(k)
	f_kind.item_selected.connect(func(_i: int) -> void: _fill_timeline())
	fl.add_child(f_kind)
	f_src = LineEdit.new()
	f_src.placeholder_text = "filter by source / test id (display filter only)"
	f_src.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	f_src.text_changed.connect(func(_t: String) -> void: _fill_timeline())
	fl.add_child(f_src)
	t_time = _rtl(); tl.add_child(t_time)
	t_files = _rtl(); t_files.name = "Files & measurements"; tabs.add_child(t_files)
	var vv := VBoxContainer.new(); vv.name = "Verify"; tabs.add_child(vv)
	btn_verify = Button.new()
	btn_verify.text = "Verify this run (fixed command: tool/pg_evidence_verify.py verify <run> --json)"
	btn_verify.pressed.connect(_on_verify)
	vv.add_child(btn_verify)
	t_verify = _rtl(); vv.add_child(t_verify)
	t_verify.text = "[color=%s]Not run.[/color] Verification checks package integrity and internal consistency only; it does not re-run tests and does not prove which target produced the run." % C_DIM
	var rv := VBoxContainer.new(); rv.name = "Four-arm replay"; tabs.add_child(rv)
	var rb := HBoxContainer.new(); rv.add_child(rb)
	for spec in [["Load recorded replay", "load"], ["⏮ Start", "reset"], ["◀ Step back", "back"], ["▶ Play", "play"], ["⏸ Pause", "pause"], ["Step ▶", "fwd"], ["End ⏭", "end"]]:
		var bt := Button.new()
		bt.text = str(spec[0])
		var cmd := str(spec[1])
		bt.pressed.connect(func() -> void: _fa_cmd(cmd))
		rb.add_child(bt)
	var rb2 := HBoxContainer.new(); rv.add_child(rb2)
	_fa_anchor = OptionButton.new()
	_fa_anchor.custom_minimum_size = Vector2(380, 0)
	_fa_anchor.add_item("(load a replay to list recorded incident anchors)")
	rb2.add_child(_fa_anchor)
	for spec2 in [["Go to anchor", "anchor"], ["◀ Prev snapshot", "prev_state"], ["Next snapshot ▶", "next_state"], ["Frame before anchor", "anchor_before"], ["Frame after anchor", "anchor_after"], ["Evidence ↩", "evidence"], ["3D twin ▶", "open3d"], ["⏹ Back to live", "live"]]:
		var bt2 := Button.new()
		bt2.text = str(spec2[0])
		var cmd2 := str(spec2[1])
		bt2.pressed.connect(func() -> void: _fa_cmd(cmd2))
		rb2.add_child(bt2)
	_fa_view = OverviewFourArm.new()
	_fa_view.custom_minimum_size = Vector2(400, 380)
	rv.add_child(_fa_view)
	_fa_note = _rtl(); _fa_note.custom_minimum_size = Vector2(400, 90); rv.add_child(_fa_note)
	_fa_note.text = "[color=%s]Not loaded. The replay shows RECORDED, SIMULATED four-arm state of the selected bundle (historical, not live, not physical). Nothing between records is interpolated.[/color]" % C_DIM
	set_process(true)
	set_meta("ready", true)

func _col(st: String) -> String:
	var u := st.to_upper()
	if u.begins_with("PASS") or u.begins_with("VERIFIED") or u.begins_with("OBSERVED") or u == "OK" or u == "MATCH" or u == "YES":
		return C_PASS
	if u.begins_with("FAIL") or u.begins_with("INVALID") or u.begins_with("MISMATCH"):
		return C_FAIL
	return C_BLOCK if (u.begins_with("BLOCKED") or u.begins_with("NOT") or u.begins_with("NO ") or u.begins_with("UNAVAIL") or u.begins_with("MISSING") or u.begins_with("WARN")) else C_DIM

func _c(txt: String, st: String = "") -> String:
	return "[color=%s]%s[/color]" % [_col(st if not st.is_empty() else txt), txt]

func refresh() -> void:
	var base := base_override if not base_override.is_empty() else EvidenceIndex.base_dir()
	rows = EvidenceIndex.list_runs(base)
	for ch in tier_box.get_children():
		ch.queue_free()
	var ov := EvidenceIndex.tier_overview(rows)
	for t in EvidenceIndex.TIERS.keys():
		var l := Label.new()
		var st := str((ov[t] as Dictionary)["state"])
		l.text = " %s · %s " % [str(EvidenceIndex.TIERS[t]), st]
		l.tooltip_text = str((ov[t] as Dictionary)["detail"])
		l.add_theme_font_size_override("font_size", 12)
		l.add_theme_color_override("font_color", Color(_col(st)))
		var sb := StyleBoxFlat.new()
		sb.bg_color = Color(0.10, 0.125, 0.16); sb.border_color = Color(_col(st)); sb.set_border_width_all(1); sb.set_corner_radius_all(4)
		l.add_theme_stylebox_override("normal", sb)
		tier_box.add_child(l)
	tree.clear()
	var root := tree.create_item()
	var first: TreeItem = null
	for r in rows:
		var it := tree.create_item(root)
		var src_short := str(r["source_kind"]).replace("_TEST", "").replace("HOST_MODEL", "host").replace("QNX_GUEST", "qnx")
		var vals := [str(r["run_id"]).trim_prefix("PGEV_"), str(r["date"]).replace(" UTC", ""), str(r["tier_label"]), str(r["result"]), src_short, str(r["scenario_count"]), str(r["hash"])]
		for i in range(vals.size()):
			it.set_text(i, vals[i])
		it.set_metadata(0, r)
		it.set_tooltip_text(3, str(r["result"]))
		var rc := Color(_col(str(r["result"])))
		it.set_custom_color(3, rc)
		if str(r["state"]) != "OK":
			it.set_tooltip_text(0, str(r["reason"]))
		if first == null:
			first = it
	if first != null:
		first.select(0)
		_on_select()
	else:
		_clear_details("[color=%s]No evidence runs found in %s.[/color]\nRun `python3 tool/pg_evidence_run.py` on the host. No run is invented here." % [C_BLOCK, base])

func _clear_details(msg: String) -> void:
	_sel_dir = ""; _sel_id = ""; _sel_sum = {}
	t_summary.text = msg
	t_scen.text = ""; t_time.text = ""; t_files.text = ""

## Replay controls.  The replay only applies recorded frames supplied by pgrt; it has no control path to any plant.
func _fa_cmd(cmd: String) -> void:
	if cmd == "load" or (_fa_loaded_dir != _sel_dir and not (cmd in ["evidence", "live"])):
		_fa_loaded_dir = ""
		if _sel_dir.is_empty():
			_fa_note.text = "Select a run first."
			return
		var inc := EvidenceIndex.incident_dict(_sel_dir)
		var rp: Dictionary = inc.get("replay", {}) if inc.get("replay", null) is Dictionary else {}
		if rp.is_empty():
			_fa_replay.load_frames({})
			_fa_note.text = "%s — pgrt returned no replay for this run (Python unavailable or no recorded events); nothing is invented." % _c("NOT AVAILABLE", "NOT")
			_refresh_fa()
			return
		_fa_replay.load_frames(rp)
		_fa_loaded_dir = _sel_dir
		_fill_anchor_list()
		_fa_owns_twin = true            # explicit hand-over: this recording now REPLACES live state in the 3D twin
		if cmd == "load":
			_refresh_fa()
			return
	match cmd:
		"reset": _fa_replay.reset()
		"back": _fa_replay.step(-1)
		"fwd": _fa_replay.step(1)
		"play": _fa_replay.play()
		"pause": _fa_replay.pause()
		"end": _fa_replay.seek_end()
		"prev_state":
			if not _fa_replay.step_state(-1):
				_fa_replay.seek_start()
		"next_state":
			if not _fa_replay.step_state(1):
				_fa_replay.seek_end()
		"anchor":
			_goto_selected_anchor()
		"anchor_before", "anchor_after":
			var k := _fa_anchor.selected if _fa_anchor != null else -1
			var fr := _fa_replay.anchor_four_arm_frames(k)
			var target := int(fr.get("before", -1)) if cmd == "anchor_before" else int(fr.get("after", -1))
			if target >= 0:
				_fa_replay.seek_frame(target)
			else:
				_fa_note.text = "%s — %s" % [_c("NOT ESTABLISHED", "NOT"), str(fr.get("basis", "no anchor selected"))]
				return
		"evidence":
			tabs.current_tab = t_summary.get_parent().get_index()   # back to the incident's summary / evidence / provenance tabs
			return
		"open3d":
			request_page.emit("dispatch")
		"live":
			_release_twin()
			_fa_replay.pause()
			_refresh_fa()
			return
	_refresh_fa()

func _fill_anchor_list() -> void:
	if _fa_anchor == null:
		return
	_fa_anchor.clear()
	if _fa_replay.anchors.is_empty():
		_fa_anchor.add_item("(no recorded incident anchors in this bundle)")
		return
	for a in _fa_replay.anchors:
		var ad: Dictionary = a
		_fa_anchor.add_item("frame %d · %s · %s · seg %d%s" % [int(ad.get("frame_id", -1)), str(ad.get("event_type", "?")), str(ad.get("what", "")), int(ad.get("segment", 0)),
			"" if ad.get("four_arm_before_frame", null) != null or ad.get("four_arm_after_frame", null) != null else " · no four-arm frame in segment"])

func _goto_selected_anchor() -> void:
	var k := _fa_anchor.selected if _fa_anchor != null else -1
	if not _fa_replay.goto_anchor(k):
		_fa_note.text = "%s — no anchor selected / none recorded." % _c("NOT AVAILABLE", "NOT")

## Releases the 3D twin back to live.  Replay stops owning it; the next live state is applied by the cockpit.
func _release_twin() -> void:
	if _fa_owns_twin:
		_fa_owns_twin = false
		get_tree().call_group("cockpit_shell", "twin_replay_ended")

func _refresh_fa() -> void:
	if _fa_view == null:
		return
	if _fa_owns_twin and not _fa_replay.frames.is_empty():
		# ONE canonical state for the 3D twin: the same contract as live.  Replay replaces live (the shell/twin refuse live while replaying).
		get_tree().call_group("cockpit_shell", "twin_replay_changed", _fa_replay.twin_state())
	_fa_view.set_model(_fa_replay.overview_model())
	var st := _fa_replay.current_state()
	var ec: Dictionary = st.get("evidence_class", {})
	var m := _fa_replay.meta
	var t := "recorded frames: %d (four-arm frames: %d)%s · grade %s · tier claim %s · REPLAY of a recorded bundle (historical, not live) · values are SIMULATED, not physical" % [_fa_replay.frames.size(), int(m.get("four_arm_frames", 0)), " · TRUNCATED" if bool(m.get("truncated", false)) else "", str(ec.get("grade", "?")), str(ec.get("tier_claim", "?"))]
	if not _fa_replay.has_four_arm():
		t += "\n" + _c("NOT RECORDED", "NOT") + " — this bundle holds no four-arm snapshot: per-arm state is not available (not idle)."
	var lb: Dictionary = st.get("last_boundary", {})
	if int(st.get("boundaries_passed", 0)) > 0 and not lb.is_empty():
		t += "\nBOUNDARY passed (%s): %s — intervals across it are NOT established." % [str(lb.get("reason")), str(lb.get("meaning"))]
	for k in range(_fa_replay.anchors.size()):
		if int((_fa_replay.anchors[k] as Dictionary).get("frame_id", -1)) == _fa_replay.pos:
			var an: Dictionary = _fa_replay.anchors[k]
			t += "\nINCIDENT ANCHOR at this frame: %s %s (seq %s) · %s · affected arm/zone: %s" % [str(an.get("event_type")), str(an.get("what")), str((an.get("ref", {}) as Dictionary).get("seq", "?")), str(an.get("four_arm_basis", "")), "NOT ASSERTED (no evidence names one)"]
			break
	var cons: Dictionary = _fa_replay.twin_state().get("legacy_consistency", {})
	t += "\nscalar-vs-arm check (same snapshot only): %s" % str(cons.get("status", "UNAVAILABLE"))
	_fa_note.text = t

func _process(dt: float) -> void:
	if _fa_replay.playing:
		_fa_replay.tick(dt)
		_refresh_fa()

func _on_select() -> void:
	var it := tree.get_selected()
	if it == null:
		return
	var r: Dictionary = it.get_metadata(0)
	if str(r["dir"]) != _sel_dir:
		_release_twin()
		_fa_replay.load_frames({})
		_fa_loaded_dir = ""
		_fill_anchor_list()
	_sel_dir = str(r["dir"]); _sel_id = str(r["run_id"])
	t_verify.text = "[color=%s]Not run for this selection.[/color]" % C_DIM
	if str(r["state"]) != "OK":
		_sel_sum = {}
		_clear_details("[b]%s[/b]\n%s\nThis folder is listed but NOT accepted as evidence: %s" % [_sel_id, _c("INVALID", "INVALID"), str(r["reason"])])
		_sel_dir = str(r["dir"]); _sel_id = str(r["run_id"])
		get_tree().call_group("cockpit_shell", "set_selected_run", "", "", {})   # not accepted evidence: no binding
		get_tree().call_group("smart_cell", "set_recorded_run", "", "")
		t_files.text = _files_text()
		return
	_sel_sum = EvidenceIndex.load_summary(_sel_dir)
	# Tell the Cockpit (Hypervisor view) which bundle is selected; it rebinds strictly by run_id.
	get_tree().call_group("cockpit_shell", "set_selected_run", _sel_dir, _sel_id, _sel_sum)
	get_tree().call_group("smart_cell", "set_recorded_run", _sel_dir, _sel_id)
	t_summary.text = _summary_text(r)
	t_scen.text = _scen_text(r)
	_fill_timeline()
	t_files.text = _files_text()

func _summary_text(r: Dictionary) -> String:
	var s := _sel_sum
	var L: PackedStringArray = []
	L.append("[b]%s[/b]" % _sel_id)
	L.append("date: %s · target tier: [b]%s[/b] · result: %s" % [str(r["date"]), str(r["tier_label"]), _c(str(r["result"]))])
	L.append("source kind: %s" % str(EvidenceReader.KNOWN_KINDS.get(str(r["source_kind"]), r["source_kind"])))
	var tgt: Variant = s.get("target", null)
	L.append("target note: %s" % (str((tgt as Dictionary).get("label", "—")) if tgt is Dictionary else "NOT RECORDED in this older summary (tier derived from source kind)"))
	var bnd: Variant = (tgt as Dictionary).get("binding", null) if tgt is Dictionary else null
	if bnd is Dictionary:
		L.append("probe binding (builder-recorded; the verifier re-evaluates independently): %s · authenticated: %s" % [str((bnd as Dictionary).get("state", "?")), str((bnd as Dictionary).get("authenticated", false))])
	var lim: Variant = s.get("lifecycle_import", null)
	if lim is Dictionary:
		var lid := lim as Dictionary
		L.append("guest lifecycle import: accepted %s · rejected %s · file complete %s · run state %s (not readiness/health/safety) · %s" % [str(lid.get("accepted", "?")), str(lid.get("rejected", "?")), str(lid.get("complete", "?")), str(lid.get("state", "?")), str(lid.get("clock_domain", "clock domain not stated"))])
	var bidv: Variant = s.get("build_identity", null)
	if bidv is Dictionary and bool((bidv as Dictionary).get("present", false)):
		var bd := bidv as Dictionary
		L.append("build identity (recorded): arch %s · stamp %s · source identity vs CURRENT tree: %s — toolchain strings are recorded text, NOT verified; says nothing about execution" % [str(bd.get("arch", "?")), str(bd.get("stamp", "?")), str(bd.get("source_identity", "?"))])
	var hvi: Variant = s.get("hypervisor_import", null)
	if hvi is Dictionary and bool((hvi as Dictionary).get("present", false)):
		var hd := hvi as Dictionary
		L.append("hypervisor observations import: accepted %s · rejected %s · sessions %s · %s · config/image mismatch %s · session-ref mismatch %s · complete %s — observed ≠ verified; stage unchanged" % [str(hd.get("accepted", "?")), str(hd.get("rejected", "?")), str(hd.get("collector_sessions", [])), "SYNTHETIC (fixture)" if bool(hd.get("synthetic", false)) else "non-fixture origin", str(hd.get("config_identity_mismatch", 0)), str(hd.get("run_ref_mismatch", 0)), str(hd.get("complete", "?"))])
	var g := s.get("git", {}) as Dictionary if s.get("git", null) is Dictionary else {}
	L.append("source: commit %s · dirty entries %s" % [str(g.get("commit", "?")).substr(0, 10), EvidenceIndex.fmt(s.get("git_dirty_entries", "?"))])
	var env := s.get("environment", {}) as Dictionary if s.get("environment", null) is Dictionary else {}
	for k in ["os", "gcc", "godot", "qcc", "guest_uname", "qnx_sdp"]:
		if env.has(k): L.append("  %s: %s" % [k, str(env[k]).substr(0, 140)])
	var hm := str(s.get("host_guest_binary_hash_match", "NOT APPLICABLE"))
	L.append("host == guest binary hash: %s" % _c(hm, "NOT " if hm.begins_with("NOT") else hm))
	var cnt := r["counts"] as Dictionary
	L.append("tests: PASS %d · FAIL %d · BLOCKED %d · NOT RUN %d · scenarios listed: %d" % [int(cnt.get("PASS", 0)), int(cnt.get("FAIL", 0)), int(cnt.get("BLOCKED", 0)), int(cnt.get("NOT RUN", 0)), int(r["scenario_count"])])
	L.append("binary hashes (short): %s" % str(r["hash"]))
	L.append("")
	L.append("[b]SAFE_STOP / RESUME observations[/b]")
	var ch: Variant = _json_file(_sel_dir.path_join("safe_stop_resume_chain.json"))
	if ch is Array:
		for st in ch:
			var obs := str((st as Dictionary).get("observation", ""))
			if obs.is_empty():
				obs = "NOT OBSERVED" if str(st.get("status", "")) == "BLOCKED" else str(st.get("status", "?"))
			L.append("  %s  %s — %s" % [_c(obs), str(st.get("step", "?")), str(st.get("meaning", ""))])
	else:
		L.append("  %s (no chain file in this run)" % _c("NOT AVAILABLE", "NOT"))
	L.append("  [color=%s]RESUME_RECEIVED is a receipt ACK only; it is not evidence that production restarted.[/color]" % C_DIM)
	L.append("")
	L.append("[b]Measurements[/b]")
	for m in EvidenceIndex.measurement_lines(s):
		L.append("  " + (_c(m) if m.contains("NOT MEASURED") else m))
	L.append("")
	L.append("[color=%s]%s[/color]" % [C_DIM, str(s.get("disclaimer", "Not a safety certification and not a hard-real-time guarantee."))])
	var sim_txt := EvidenceIndex.sim_state_text(_sel_dir, _sel_id)
	if not sim_txt.is_empty():
		L.append("")
		L.append(sim_txt)
	var mi: Variant = s.get("manager_import", null)
	var ci: Variant = s.get("controller_import", null)
	if (mi is Dictionary and bool((mi as Dictionary).get("present", false))) or (ci is Dictionary and bool((ci as Dictionary).get("present", false))) or EvidenceIndex.has_event_type(_sel_dir, "FOUR_ARM_SNAPSHOT"):
		var led_txt := EvidenceIndex.incident_text(_sel_dir)     # only bundles that contain a manager record pay the cost
		if not led_txt.is_empty():
			L.append("")
			L.append(led_txt)
	var plc_txt := EvidenceIndex.plc_adapter_text(_sel_dir, _sel_id)
	if not plc_txt.is_empty():
		L.append("")
		L.append(plc_txt)
	return "\n".join(L)

func _json_file(p: String) -> Variant:
	if not FileAccess.file_exists(p):
		return null
	var j := JSON.new()
	return j.data if j.parse(FileAccess.get_file_as_string(p)) == OK else null

func _scen_text(r: Dictionary) -> String:
	var tier := str(r["tier"])
	var key := "qnx" if tier == "T2_QNX_TARGET" else "host"
	var L: PackedStringArray = []
	L.append("Scenario results of this run. Each scenario also lists what this tier can and cannot observe.")
	L.append("")
	for m in (_sel_sum.get("scenarios", []) as Array):
		var md: Dictionary = m
		var cat := ScenarioCatalog.by_id(str(md.get("id", "")))
		L.append("[b]%s[/b] %s  overall %s · host model %s · QNX guest %s" % [str(md.get("id", "?")), str(md.get("title", "")), _c(str(md.get("overall", "?"))), _c(str(md.get("host_model_status", "—"))), _c(str(md.get("qnx_guest_status", "—")))])
		if not cat.is_empty():
			var obs: PackedStringArray = []
			var no: PackedStringArray = []
			for e in (cat["events"] as Array):
				var v := str((e as Dictionary)[key])
				(obs if v != "NO" else no).append("%s%s" % [str(e["name"]), " (model-level)" if v == "MODEL" else ""])
			L.append("   can observe on this tier: %s" % (", ".join(obs) if not obs.is_empty() else "—"))
			if not no.is_empty():
				L.append("   %s on this tier: %s" % [_c("NOT OBSERVED", "NOT"), ", ".join(no)])
		for ev in (md.get("evidence", []) as Array):
			L.append("   evidence: %s lines %s" % [str((ev as Dictionary).get("raw", "")), str(((ev as Dictionary).get("matched", []) as Array).map(func(x: Dictionary) -> int: return int(x.get("line", 0))))])
	if (_sel_sum.get("scenarios", []) as Array).is_empty():
		L.append(_c("NOT AVAILABLE", "NOT") + " — this summary lists no scenarios.")
	for n in (_sel_sum.get("scenario_notes", []) as Array):
		L.append("note: %s" % str(n))
	return "\n".join(L)

func _fill_timeline() -> void:
	if _sel_dir.is_empty():
		return
	var ev := EvidenceIndex.load_events(_sel_dir)
	if str(ev["state"]) != "OK":
		t_time.text = "%s — no events.jsonl in this run (no timeline is invented)." % _c("NOT AVAILABLE", "NOT")
		return
	var mode := f_kind.selected
	var src := f_src.text.strip_edges().to_lower()
	var L: PackedStringArray = []
	var shown := 0
	for e in (ev["rows"] as Array):
		var name := str((e as Dictionary)["event"])
		var det := str(e["detail"])
		var ok := true
		match mode:
			1: ok = name in ["run_start", "run_end", "test_start", "test_end", "build_start", "build_end", "command_sent", "process_exit", "source_identity", "environment"]
			2: ok = name == "assertion"
			3: ok = det.contains("result=FAIL") or det.contains("status=FAIL") or (name == "process_exit" and not det.contains("exit_code=0"))
			4: ok = name == "test_blocked" or det.contains("status=BLOCKED") or det.contains("status=NOT RUN")
		if ok and not src.is_empty() and not str(e["source"]).to_lower().contains(src):
			ok = false
		if not ok:
			continue
		shown += 1
		if shown > 800:
			continue
		var dc := _col(det.replace("result=", "").replace("status=", "")) if (name == "assertion" or name == "test_end") else C_DIM
		var tstr := ("+%.2f ms" % float(e["rel_ms"])) if bool(e.get("clock_available", true)) else "t=n/a (target clock unavailable)"
		var dom := str(e.get("clock_domain", "legacy"))
		L.append("#%d  [%s] %s  [color=%s]%s[/color]  %s  [color=%s]%s[/color]" % [int(e["seq"]), dom, tstr, C_ACC, name, str(e["source"]), dc, det.substr(0, 110)])
	var head := "%d of %d events%s · time = monotonic clock, relative to the first event OF THE SAME CLOCK DOMAIN shown in [brackets] (host / target / hv_host / guest are separate clocks and are never compared)\n" % [shown, int(ev["total"]), " (log capped at %d rows)" % EvidenceIndex.MAX_EVENTS if bool(ev["truncated"]) else ""]
	if shown > 800:
		head += "showing the first 800 matching events — narrow the filter to see the rest\n"
	t_time.text = head + "\n".join(L)

func _files_text() -> String:
	var L: PackedStringArray = []
	var files := EvidenceIndex.list_files(_sel_dir)
	if files.is_empty():
		return _c("NOT AVAILABLE", "NOT") + " — run folder has no readable files."
	L.append("[b]Files in %s[/b]  (hash column = SHA-256 of the file now on disk; ✓ = matches the manifest)" % _sel_id)
	var groups := {}
	for f in files:
		var k := str(f["kind"])
		if not groups.has(k): groups[k] = []
		(groups[k] as Array).append(f)
	for k in groups.keys():
		L.append("")
		L.append("[color=%s][b]%s[/b][/color]" % [C_ACC, k])
		for f in (groups[k] as Array):
			var mark := "—" if not bool(f["in_manifest"]) else ("✓" if bool(f["manifest_match"]) else "✗ MISMATCH")
			L.append("  %s  %d B  %s  manifest %s" % [str(f["rel"]), int(f["size"]), str(f["sha"]), mark])
	L.append("")
	L.append("[b]Measurement summary[/b]")
	for m in EvidenceIndex.measurement_lines(_sel_sum):
		L.append("  " + (_c(m) if m.contains("NOT MEASURED") else m))
	return "\n".join(L)

func _on_verify() -> void:
	if _sel_id.is_empty():
		t_verify.text = "No run selected."
		return
	var res := EvidenceIndex.verify(_sel_id, base_override)
	if str(res["state"]) != "DONE":
		t_verify.text = "%s — %s\n[color=%s]Not shown as verified. The run was not checked.[/color]" % [_c("VERIFY NOT AVAILABLE", "NOT"), str(res.get("reason", "")), C_DIM]
		return
	var L: PackedStringArray = []
	var rs := str(res["result"])
	L.append("[b]%s[/b]  %s" % [_c(rs, "PASS" if rs == "VERIFIED" else ("BLOCKED" if rs == "VERIFIED_PARTIAL" else "FAIL")), _sel_id])
	for c in (res["checks"] as Array):
		L.append("  %s  %s — %s" % [_c(str(c["status"])), str(c["name"]), str(c["detail"])])
	L.append("")
	L.append("[color=%s]%s[/color]" % [C_DIM, str(res.get("scope", ""))])
	if rs == "VERIFIED_PARTIAL":
		L.append("[color=%s]PARTIAL: some listed files or binaries are not shipped here; what is present was checked.[/color]" % C_BLOCK)
	t_verify.text = "\n".join(L)

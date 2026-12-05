class_name TelemetryAdvisor
extends RefCounted

## ADVISORY ONLY — NO SAFETY CONTROL AUTHORITY.  Offline, deterministic RULES (plus simple interval statistics;
## no machine learning, no model, no provider, no network).  Read-only: no method sends, writes, clears, resets,
## resumes or actuates anything.  Input = TelemetryRecorder records (receipts + link states) ONLY; process logs are
## never read and no safety/protocol event is ever created.
##
## Rule severities, confidence classes, uncertainty texts and thresholds come from the SHARED definition
## config/pulseguard/advisory_rules.json (also read by tool/pgrt/advisor.py).  Each finding is an OBSERVATION,
## INFERENCE or RECOMMENDATION; confidence is a rule-reliability class (not a probability); every finding carries
## source_refs, verified=false, authority="NONE".  Missing/stale data lowers the conclusion; it never yields a
## "healthy" finding.  If the rules file is unavailable the advisor says so instead of returning "no findings".

const BANNER := "ADVISORY ONLY — NO SAFETY CONTROL AUTHORITY"
const AUTHORITY := "NONE"

static func _r(rules: Dictionary, rid: String, title: String, evidence: Array, refs: Array, ts_ns: int) -> Dictionary:
	var d: Dictionary = rules["rules"][rid]
	return {"rule_id": rid, "kind": d["kind"], "severity": d["severity"], "title": title, "evidence": evidence,
		"confidence": d["confidence"], "uncertainty": d["uncertainty"], "source_refs": refs, "inspect": d.get("inspect", []),
		"source": "telemetry_recorder (Cockpit receipts)", "timestamp_ms": ts_ns / 1000000, "verified": false,
		"authority": AUTHORITY, "method": "rule"}

static func evaluate(recs: Array, now_ns: int, meta: Dictionary = {}) -> Array:
	var rules := AdvisoryRules.load_rules()
	if rules.is_empty():
		return [{"rule_id": "UNAVAILABLE", "kind": "OBSERVATION", "severity": "WARNING", "title": "Advisory rules unavailable (no findings generated)",
			"evidence": ["config/pulseguard/advisory_rules.json missing or malformed"], "confidence": "HIGH",
			"uncertainty": "This is NOT the same as 'no findings'; nothing was evaluated.", "source_refs": [], "inspect": [],
			"source": "advisor", "timestamp_ms": now_ns / 1000000, "verified": false, "authority": AUTHORITY, "method": "rule"}]
	var th: Dictionary = rules["thresholds"]
	var out: Array = []
	if recs.is_empty():
		out.append(_r(rules, "R_NO_HISTORY", "No telemetry receipts or link events recorded", ["record history is empty"], [], now_ns))
		return out
	var last_link := {}
	var last_rx := {}
	var rx: Array = []
	var link_events: Array = []
	for i in recs.size():
		var r: Dictionary = recs[i]
		if str(r.get("kind", "")) == "RECEIPT":
			r["_i"] = i
			rx.append(r)
			last_rx = r
		elif str(r.get("kind", "")) == "LINK":
			r["_i"] = i
			link_events.append(r)
			last_link = r
	if int(meta.get("dropped", 0)) > 0:
		out.append(_r(rules, "R_HISTORY_TRUNCATED", "History truncated (bounded buffer)", ["dropped=%d oldest records" % int(meta["dropped"])], [], now_ns))
	var lstate := str(last_link.get("state", "UNKNOWN"))
	if lstate != "CONNECTED":
		out.append(_r(rules, "R_LINK_DOWN", "Telemetry link is not CONNECTED (%s)" % lstate, ["last link state=%s" % lstate], [int(last_link.get("_i", -1))], now_ns))
	if not last_rx.is_empty():
		var age: int = now_ns - int(last_rx["host_rx_ns"])
		if lstate == "CONNECTED" and age > int(th["stale_after_ns"]):
			out.append(_r(rules, "R_NO_RECEIPTS_STALE", "No receipts for %.1f s although the link reports CONNECTED" % (age / 1.0e9), ["age=%d ms" % (age / 1000000)], [int(last_rx["_i"])], now_ns))
		var rep: Dictionary = last_rx.get("reported", {})
		if bool(rep.get("stale", false)):
			out.append(_r(rules, "R_BRIDGE_STALE", "Bridge REPORTS its snapshot as stale", ["reported stale=true", "reported last_valid_timestamp=%s (target clock)" % str(rep.get("last_valid_timestamp", null))], [int(last_rx["_i"])], now_ns))
		var obs = rep.get("observer", {})
		if typeof(obs) == TYPE_DICTIONARY:
			var loss := false
			for ok_ in ["clients_dropped", "snapshots_skipped", "partial_sends"]:
				if (obs.get(ok_, 0) is int or obs.get(ok_, 0) is float) and int(obs.get(ok_, 0)) > 0:
					loss = true
			if loss:
				out.append(_r(rules, "R_BRIDGE_OBSERVER_LOSS", "Bridge reports dropped clients / skipped snapshots / partial sends", ["observer=%s" % JSON.stringify(obs)], [int(last_rx["_i"])], now_ns))
		if str(rep.get("protective_state", "")) == "SAFE_STATE_ACTIVE":
			out.append(_r(rules, "R_PROT_ACTIVE", "Bridge REPORTS protective state SAFE_STATE_ACTIVE", ["reported protective_state=SAFE_STATE_ACTIVE", "reported actuator_result=%s" % str(rep.get("actuator_result", "?"))], [int(last_rx["_i"])], now_ns))
	else:
		out.append(_r(rules, "R_NO_RECEIPTS", "No telemetry receipts yet", ["link events only"], [], now_ns))
	var prev_sess := ""
	var prev_seq := -1
	var big_gaps := 0
	var restarts := 0
	var refs_g: Array = []
	for r in rx:
		var rp: Dictionary = r.get("reported", {})
		var sess := str(rp.get("bridge_session", ""))
		if sess.is_empty() or not rp.has("poll_seq"):
			continue
		var sq := int(rp["poll_seq"])
		if not prev_sess.is_empty():
			if sess != prev_sess:
				restarts += 1
				refs_g.append(int(r["rx_seq"]))
			elif sq - prev_seq > int(th["big_poll_gap"]):
				big_gaps += 1
				refs_g.append(int(r["rx_seq"]))
		prev_sess = sess
		prev_seq = sq
	if restarts > 0:
		out.append(_r(rules, "R_BRIDGE_RESTART", "Bridge process instance changed %d time(s)" % restarts, ["bridge_session differs between consecutive receipts"], refs_g, now_ns))
	if big_gaps > 0:
		out.append(_r(rules, "R_POLL_GAP", "%d large poll_seq gap(s) in the received stream" % big_gaps, ["poll_seq jumped by > %d" % int(th["big_poll_gap"])], refs_g, now_ns))
	var downs := 0
	for e in link_events:
		if str(e["state"]) in ["ERROR", "RECONNECTING"]:
			downs += 1
	if downs >= int(th["link_down_events"]):
		out.append(_r(rules, "R_LINK_FLAP", "Link unstable: %d error/reconnect events recorded" % downs, ["ERROR/RECONNECTING count=%d" % downs], [], now_ns))
	var run := 0
	var run_cmd := ""
	var run_seq := -1
	var worst := 0
	var worst_ref := -1
	var w_cmd := ""
	var w_seq := -1
	for r in rx:
		var rp2: Dictionary = r.get("reported", {})
		var pc := str(rp2.get("pending_cmd", "NONE"))
		var psq := int(rp2.get("pending_cmd_seq", 0))
		if pc != "NONE" and pc == run_cmd and psq == run_seq:
			run += 1
		elif pc != "NONE":
			run = 1
			run_cmd = pc
			run_seq = psq
		else:
			run = 0
			run_cmd = ""
			run_seq = -1
		if run > worst:
			worst = run
			worst_ref = int(r["rx_seq"])
			w_cmd = run_cmd
			w_seq = run_seq
	if worst >= int(th["pending_run"]):
		out.append(_r(rules, "R_PENDING_PERSIST", "Reported pending %s (seq %d) persisted across %d receipts" % [w_cmd, w_seq, worst], ["same pending_cmd/pending_cmd_seq in %d consecutive receipts" % worst], [worst_ref], now_ns))
	if rx.size() >= int(th["rate_min_intervals"]) + 2:
		var ints: Array = []
		for k in range(1, rx.size()):
			if str(rx[k]["link_session"]) == str(rx[k - 1]["link_session"]):
				ints.append(float(int(rx[k]["host_rx_ns"]) - int(rx[k - 1]["host_rx_ns"])))
		if ints.size() >= int(th["rate_min_intervals"]):
			var h := ints.size() / 2
			var a := 0.0
			var b := 0.0
			for k in h:
				a += ints[k]
			for k in range(h, ints.size()):
				b += ints[k]
			a /= float(h)
			b /= float(ints.size() - h)
			if a > 0.0 and b > float(th["rate_slow_factor"]) * a:
				out.append(_r(rules, "R_RATE_SLOW", "Receipt rate slowed: mean interval %.0f ms -> %.0f ms" % [a / 1e6, b / 1e6], ["first-half vs second-half mean interval (n=%d)" % ints.size()], [], now_ns))
	var pl_run := 0
	var pl_worst := 0
	var pl_ref := -1
	for r in rx:
		var rpl: Dictionary = r.get("reported", {})
		if rpl.has("plc_data_available") and rpl["plc_data_available"] == false:
			pl_run += 1
		else:
			pl_run = 0
		if pl_run > pl_worst:
			pl_worst = pl_run
			pl_ref = int(r["rx_seq"])
	if pl_worst >= int(th["plc_unavailable_run"]):
		out.append(_r(rules, "R_PLC_UNAVAILABLE", "Bridge reported PLC data unavailable for %d consecutive receipts" % pl_worst, ["reported plc_data_available=false x%d" % pl_worst], [pl_ref], now_ns))
	# --- four-arm (d13-four-arm/2), LIVE view of the same shared rules the offline advisor applies (pgrt: tool/pgrt/advisor.py).
	# Findings name the evidence receipt and state what is UNKNOWN; none implies a cause, a safety state, or physical recovery.
	if not last_rx.is_empty():
		var rep_fa: Dictionary = last_rx.get("reported", {})
		var fa_ref := int(last_rx.get("rx_seq", -1))
		if not rep_fa.has("four_arm"):
			if rules["rules"].has("R_FA_NOT_RECORDED"):
				out.append(_r(rules, "R_FA_NOT_RECORDED", "Per-arm state of RED/BLUE/GREEN/YELLOW is NOT RECORDED (bridge line has no four_arm block)", ["reported keys lack four_arm"], [fa_ref], now_ns))
		elif rep_fa["four_arm"] is Dictionary:
			var fa4: Dictionary = rep_fa["four_arm"]
			var fst := str(fa4.get("status", ""))
			if fst == "STALE" and rules["rules"].has("R_FA_STATE_STALE"):
				out.append(_r(rules, "R_FA_STATE_STALE", "Four-arm state reported STALE (last-known values only)", ["reported four_arm.status=STALE"], [fa_ref], now_ns))
			elif fst == "INVALID" and rules["rules"].has("R_FA_STATE_INVALID"):
				out.append(_r(rules, "R_FA_STATE_INVALID", "Four-arm reply rejected as INVALID (no values kept)", ["reported four_arm.detail=%s" % str(fa4.get("detail", ""))], [fa_ref], now_ns))
			elif ["UNSUPPORTED_LEGACY_CELL", "UNAVAILABLE_SOURCE", "QUERY_FAILED", "NOT_POLLED"].has(fst) and rules["rules"].has("R_FA_STATE_UNAVAILABLE"):
				out.append(_r(rules, "R_FA_STATE_UNAVAILABLE", "Four-arm state UNAVAILABLE (%s)" % fst, ["reported four_arm.status=%s" % fst], [fa_ref], now_ns))
			elif fst == "OBSERVED" and fa4.get("zones", null) is Array and rules["rules"].has("R_FA_ARM_NOT_OBSERVED"):
				for z in (fa4["zones"] as Array):
					if z is Dictionary and str((z as Dictionary).get("validity", "")) != "OBSERVED":
						out.append(_r(rules, "R_FA_ARM_NOT_OBSERVED", "%s arm/zone: %s in the latest four-arm snapshot" % [str(z.get("zone")), str(z.get("validity"))], ["zone validity != OBSERVED (no values)"], [fa_ref], now_ns))
			if int(fa4.get("cell_session_changes", 0)) > 0 and rules["rules"].has("R_FA_SESSION_DISCONTINUITY"):
				out.append(_r(rules, "R_FA_SESSION_DISCONTINUITY", "Cell session changed %d time(s) while the bridge was polling" % int(fa4["cell_session_changes"]), ["reported four_arm.cell_session_changes > 0"], [fa_ref], now_ns))
			if fst == "OBSERVED" and rules["rules"].has("R_FA_DISCREPANCY"):
				# scalar view vs arms: ONE snapshot revision only (BridgeSnapshot rule == pgrt rule).  Never against the revision-less legacy query.
				var cons4: Dictionary = BridgeSnapshot.four_arm_consistency(BridgeSnapshot.parse_four_arm({"four_arm": fa4}))
				if str(cons4.get("status", "")) == "CONTRADICTION":
					out.append(_r(rules, "R_FA_DISCREPANCY", "Scalar view contradicts the per-arm view inside ONE snapshot (%s)" % str(cons4.get("reason", "")), ["same cell_session and snapshot_rev; legacy_scalar vs zones"], [fa_ref], now_ns))
			if int(fa4.get("revision_anomalies", 0)) > 0 and rules["rules"].has("R_FA_REVISION_ANOMALY"):
				out.append(_r(rules, "R_FA_REVISION_ANOMALY", "Bridge counted %d four-arm revision anomaly(ies)" % int(fa4["revision_anomalies"]), ["reported four_arm.revision_anomalies > 0"], [fa_ref], now_ns))
	var vocab: Array = rules.get("sorting_steps", [])
	var bad_steps := {}
	if not vocab.is_empty():
		for r in rx:
			var rs: Dictionary = r.get("reported", {})
			if rs.has("sorting_step") and rs["sorting_step"] != null and not (str(rs["sorting_step"]) in vocab):
				if not bad_steps.has(str(rs["sorting_step"])):
					bad_steps[str(rs["sorting_step"])] = int(r["rx_seq"])
	for bs in bad_steps.keys():
		out.append(_r(rules, "R_SORT_STEP_UNKNOWN", "Reported sorting step '%s' is not in the sorting model vocabulary" % bs, ["reported sorting_step=%s" % bs], [bad_steps[bs]], now_ns))
	var trans: Dictionary = rules.get("sorting_transitions", {})
	if not vocab.is_empty() and not trans.is_empty():
		var have_prev := false
		var p_sess := ""
		var p_seq := -1
		var p_step := ""
		var p_ref := -1
		for r in rx:
			var rt: Dictionary = r.get("reported", {})
			var stp = rt.get("sorting_step", null)
			var fresh: bool = rt.get("plc_data_available", false) == true and rt.get("stale", true) == false and stp != null and (str(stp) in vocab) \
					and rt.has("poll_seq") and not str(rt.get("bridge_session", "")).is_empty()
			if not fresh:
				have_prev = false          # missing/stale/unknown data: tracking restarts, nothing is inferred across it
				continue
			var c_sess := str(rt["bridge_session"])
			var c_seq := int(rt["poll_seq"])
			if have_prev and c_sess == p_sess and c_seq == p_seq + 1 and str(stp) != p_step:
				var allowed: Array = trans.get(p_step, [])
				var any_ok: Array = trans.get("*", [])
				if not (str(stp) in allowed) and not (str(stp) in any_ok):
					out.append(_r(rules, "R_SORT_TRANSITION_INVALID", "Sorting step went %s -> %s between adjacent polls (not in the model)" % [p_step, str(stp)], ["poll_seq %d -> %d, bridge_session %s" % [p_seq, c_seq, c_sess]], [p_ref, int(r["rx_seq"])], now_ns))
			have_prev = true
			p_sess = c_sess
			p_seq = c_seq
			p_step = str(stp)
			p_ref = int(r["rx_seq"])
	var cprev := {}
	var cprev_sess := ""
	var reg: Array = []
	var reg_refs: Array = []
	for r in rx:
		var rq: Dictionary = r.get("reported", {})
		var sess2 := str(rq.get("bridge_session", ""))
		for ck in ["cnt_A", "cnt_B", "cnt_C", "cnt_manual", "cnt_reject", "cnt_Y"]:
			if rq.has(ck) and (rq[ck] is int or rq[ck] is float):
				if sess2 == cprev_sess and not sess2.is_empty() and cprev.has(ck) and int(rq[ck]) < int(cprev[ck]):
					if not (ck in reg):
						reg.append(ck)
					reg_refs.append(int(r["rx_seq"]))
				cprev[ck] = int(rq[ck])
		cprev_sess = sess2
	if not reg.is_empty():
		out.append(_r(rules, "R_COUNTER_REGRESSION", "Sorting counter(s) decreased within a bridge session: %s" % ", ".join(PackedStringArray(reg)), ["reported counters decreased"], reg_refs, now_ns))
	if out.is_empty():
		out.append(_r(rules, "R_NO_RULE", "No rule triggered", ["%d receipts, %d link events" % [rx.size(), link_events.size()]], [], now_ns))
	return out

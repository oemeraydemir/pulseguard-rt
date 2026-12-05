class_name OpsAdvisor
extends RefCounted

## ADVISORY ONLY — NO SAFETY CONTROL AUTHORITY.
## Offline, rule-based, evidence-grounded diagnostics.  No external AI provider
## is configured and no telemetry leaves this process.  This class has NO method
## that sends, submits, or executes anything: it only returns findings and
## schema-validated DRAFT proposals for operator review/export.

const BANNER := "ADVISORY ONLY — NO SAFETY CONTROL AUTHORITY"
const SUBMISSION_INTERFACE := "NOT_AVAILABLE"   # no PLC-side validation/submission interface exists
const ROUTES := ["STATION_A", "STATION_B", "STATION_C", "MANUAL_INSPECTION"]

static func provider_status() -> Dictionary:
	return {
		"provider": "NOT_CONFIGURED", "mode": "OFFLINE_RULES",
		"external_data_sharing": "DISABLED (no provider configured; no consent given)",
		"live_ai_model": false,
	}

static func _f(sev: String, title: String, evidence: Array, source: String, ts: int, uncertainty: String, inspect: Array) -> Dictionary:
	return {"severity": sev, "title": title, "evidence": evidence, "source": source,
		"timestamp_ms": ts, "uncertainty": uncertainty, "inspect": inspect}

## ctx: {state, source_label, age_ms, now_ms, protective_state, stats(summary)}
static func evaluate(ctx: Dictionary) -> Array:
	var out: Array = []
	var st: Dictionary = ctx.get("state", {})
	var src := str(ctx.get("source_label", "UNKNOWN"))
	var now := int(ctx.get("now_ms", 0))
	var age := int(ctx.get("age_ms", -1))
	if src != ProductionAdapter.SRC_LIVE and src != ProductionAdapter.SRC_FIXTURE:
		out.append(_f("WARNING", "Production data is not fresh live data",
			["source=%s" % src, "last update age=%s" % ("unknown" if age < 0 else "%d ms" % age)],
			src, now, "Cannot judge the process: values shown are last-known or absent.",
			["Check the telemetry link (Settings / QNX Protective Core page).", "Do not rely on the 3D view as live motion."]))
		return out
	if st.is_empty() or int(st.get("step", -1)) < 0:
		out.append(_f("INFO", "Insufficient evidence", ["no valid sorting step received"], src, now,
			"No sorting data from this source.", ["Verify the bridge version (>= 1.1) and PLC data availability."]))
		return out
	if bool(st.get("protective_stop", false)):
		out.append(_f("CRITICAL", "Protective stop active — production motion frozen",
			["protective_stop=true", "step=%s" % st.get("step_name", "?"), "package_id=%s" % st["pkg"].get("id", -1)],
			src, now, "Cause is not in the production telemetry; the QNX protective core owns it.",
			["Inspect the QNX Protective Core page (fault seq, actuator result).", "Clearing/resuming is an authorized QNX-side action; this cockpit cannot do it."]))
	var cnt: Dictionary = st.get("cnt", {})
	if int(cnt.get("interrupted", -1)) > 0:
		out.append(_f("INFO", "Interrupted package(s) routed to manual inspection",
			["cnt_interrupted=%d" % int(cnt["interrupted"]), "same package_id retained (candidate demo-recipe policy)"],
			src, now, "Policy is pending user approval; not a protective-safety behaviour.",
			["Inspect the package on the manual inspection table before releasing it."]))
	var stats: Dictionary = ctx.get("stats", {})
	if not stats.is_empty() and bool(stats["weight"]["flag"]):
		out.append(_f("INFO", "Package weight differs from running baseline",
			["z=%.2f over n=%d" % [stats["weight"]["z_last"], stats["weight"]["n"]], "method: Welford z-score (statistical, not ML)"],
			src, now, "z-score is not a probability; weights are class-fixed in the demo recipe.",
			["Check class mix before suspecting the scale."]))
	if out.is_empty():
		out.append(_f("INFO", "No findings", ["no rule triggered for the current evidence"], src, now,
			"Absence of findings is not proof of health; many channels are NOT_AVAILABLE.", []))
	return out

## Builds a DRAFT production-job proposal.  It is never submitted or executed.
static func draft_job(spec: Dictionary) -> Dictionary:
	var errors: Array = []
	var recipe := str(spec.get("recipe_id", ""))
	if recipe.is_empty():
		errors.append("recipe_id required")
	var cnt = spec.get("package_count", 0)
	if not (cnt is int or cnt is float) or int(cnt) < 1 or int(cnt) > 100:
		errors.append("package_count must be 1..100")
	var routes = spec.get("routes", [])
	if not (routes is Array) or routes.is_empty():
		errors.append("routes must be a non-empty array")
	else:
		for r in routes:
			if not ROUTES.has(str(r)):
				errors.append("unknown route: %s" % str(r))
	var proposal := {
		"status": "DRAFT_NOT_SUBMITTED", "banner": BANNER,
		"submission_interface": SUBMISSION_INTERFACE,
		"recipe_id": recipe, "package_count": int(cnt) if (cnt is int or cnt is float) else 0,
		"routes": routes if routes is Array else [],
		"note": "Illustrative demo recipe values; requires operator review and PLC-side validation before any use.",
	}
	return {"valid": errors.is_empty(), "errors": errors, "proposal": proposal,
		"json_text": JSON.stringify(proposal, "  ")}

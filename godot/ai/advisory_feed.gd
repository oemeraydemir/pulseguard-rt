class_name AdvisoryFeed
extends RefCounted

## Read-only feed of RECORDED advisory findings (ADVISORY_FINDING events) from the selected pgrt bundle into the
## Cockpit.  Strict: an event is accepted only if it has the same shape the pgrt verifier requires (advisory=true,
## verified=false, authority=NONE, valid kind/confidence, rule_id/title/uncertainty/fingerprint strings,
## source_refs naming THIS run) and its source component starts with "advisor:".  Anything else is counted as
## rejected and never shown as a finding.  Duplicates (same fingerprint) are shown once.  Findings are recorded
## evidence: never LIVE, never verified, never a safety event, and there is no way to act on them from here.

const KINDS := ["OBSERVATION", "INFERENCE", "RECOMMENDATION"]
const CONF := ["LOW", "MEDIUM", "HIGH"]

static func from_events(events: Array, run_id: String) -> Dictionary:
	var out: Array = []
	var seen := {}
	var rejected := 0
	var dup := 0
	for e in events:
		if typeof(e) != TYPE_DICTIONARY or str(e.get("event_type", "")) != "ADVISORY_FINDING":
			continue
		var pl = e.get("payload", {})
		var src = e.get("source", {})
		var ok := typeof(pl) == TYPE_DICTIONARY and typeof(src) == TYPE_DICTIONARY \
			and str(e.get("run_id", "")) == run_id and str(src.get("component", "")).begins_with("advisor:")
		if ok:
			ok = pl.get("advisory", false) == true and pl.get("verified", true) == false and str(pl.get("authority", "")) == "NONE" \
				and str(pl.get("kind", "")) in KINDS and str(pl.get("confidence", "")) in CONF \
				and not str(pl.get("rule_id", "")).is_empty() and not str(pl.get("title", "")).is_empty() \
				and not str(pl.get("uncertainty", "")).is_empty() and not str(pl.get("fingerprint", "")).is_empty() \
				and typeof(pl.get("source_refs", null)) == TYPE_ARRAY
		if ok:
			for r in pl["source_refs"]:
				if typeof(r) != TYPE_DICTIONARY or str(r.get("run_id", "")) != run_id or int(r.get("seq", 0)) < 1 or int(r.get("seq", 0)) >= int(e.get("seq", 0)):
					ok = false
					break
		if not ok:
			rejected += 1
			continue
		var fp := str(pl["fingerprint"])
		if seen.has(fp):
			dup += 1
			continue
		seen[fp] = true
		var refs: Array = []
		for r in pl["source_refs"]:
			refs.append(int(r["seq"]))
		out.append({"rule_id": str(pl["rule_id"]), "kind": str(pl["kind"]), "severity": str(pl.get("severity", "INFO")),
			"title": str(pl["title"]), "confidence": str(pl["confidence"]), "uncertainty": str(pl["uncertainty"]),
			"evidence": pl.get("evidence", []), "inspect": pl.get("inspect", []), "source_refs": refs,
			"seq": int(e.get("seq", 0)), "verified": false, "authority": "NONE"})
	return {"findings": out, "rejected": rejected, "duplicates": dup}

static func text(feed: Dictionary, run_id: String) -> String:
	var L: PackedStringArray = []
	L.append("RECORDED ADVISORIES from bundle %s — offline rules; RECORDED evidence (not live); NOT verified; authority NONE" % run_id)
	var fs: Array = feed.get("findings", [])
	if fs.is_empty():
		L.append("  none recorded in this bundle (absence is not proof of health)")
	for f in fs:
		L.append("  [%s · confidence %s · NOT VERIFIED · authority NONE] [%s] %s  (rule %s, event seq %d)" % [f["kind"], f["confidence"], f["severity"], f["title"], f["rule_id"], int(f["seq"])])
		L.append("    refs to events: %s" % ", ".join(PackedStringArray(f["source_refs"].map(func(x): return str(x)))))
		L.append("    uncertainty: %s" % str(f["uncertainty"]))
	if int(feed.get("rejected", 0)) > 0:
		L.append("  %d advisory event(s) REJECTED (malformed, wrong run, or claiming verification/authority)" % int(feed["rejected"]))
	if int(feed.get("duplicates", 0)) > 0:
		L.append("  %d duplicate finding(s) hidden (same fingerprint)" % int(feed["duplicates"]))
	return "\n".join(L)

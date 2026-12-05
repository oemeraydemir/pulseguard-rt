class_name HvStatus
extends RefCounted

## Hypervisor status.  QNX Hypervisor is NOT installed, configured, booted or validated (stage H0).  This
## view shows the CONFIGURED deployment model (config/pulseguard/hypervisor_deployment.json) strictly as a
## model, and four SEPARATE observation layers per VM that stay UNKNOWN until a real HV_* / guest lifecycle
## event (from a verified pgrt bundle) says otherwise.  Nothing is invented: no VM CPU/RAM/uptime/health
## values.  Host health != VM health != guest OS health != process health != actuator state != verified
## physical zero motion; a running VM says nothing about its guest or PulseGuard processes.
## Read-only: no control authority, no path to the safety guest.  The sorting product works without it.

const STATE := "NOT_CONFIGURED"
const LABEL := "ARCHITECTURE PREVIEW — NOT A LIVE HYPERVISOR"
const MODEL_REL := "../config/pulseguard/hypervisor_deployment.json"
const OBS_STATES := ["launched", "running", "failed", "stopped", "unknown"]
const CLOCK_NOTE := "Clock domains: hv_host and each guest VM have separate clocks; never compared with each other or the host."

static func status() -> Dictionary:
	return {
		"state": STATE, "label": LABEL,
		"evidence": "No Hypervisor SDK/licence/observer interface evidenced; no HV_* observation exists. VirtualBox-hosted QNX guest runs (historical) are NOT QNX Hypervisor execution.",
		"vm_names": ProductionAdapter.NA, "cpu": ProductionAdapter.NA, "ram": ProductionAdapter.NA,
		"uptime": ProductionAdapter.NA, "isolation": ProductionAdapter.NA, "health": ProductionAdapter.NA,
		"preview_note": "Intended split (NOT implemented): protective core in its own partition (safe_state_manager keeps sole protective authority); cockpit/analytics/offline-AI observers read-only in another. Needs separate safety review.",
	}

## Loads the deployment model file.  {"available": bool, "model": Dictionary, "reason": String}
static func load_model() -> Dictionary:
	var path := ProjectSettings.globalize_path("res://").path_join(MODEL_REL).simplify_path()
	if not FileAccess.file_exists(path):
		return {"available": false, "reason": "deployment model file not found (UNAVAILABLE)"}
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {"available": false, "reason": "deployment model file unreadable (UNAVAILABLE)"}
	var parsed = JSON.parse_string(f.get_as_text())
	if typeof(parsed) != TYPE_DICTIONARY or str(parsed.get("schema", "")) != "pulseguard.hypervisor_deployment/1":
		return {"available": false, "reason": "deployment model malformed (UNAVAILABLE)"}
	return {"available": true, "model": parsed, "reason": ""}

## Topology for the CURRENTLY SELECTED evidence bundle.  Strict association: only events whose run_id equals the
## bundle's own run_id are used; others are counted as MISMATCHED and ignored.  Returns the same structure as
## topology() plus "bundle": {run_id, tier_claim, synthetic, events_total, hv_events, malformed, incomplete,
## unmapped, mismatched_run, identity_mismatch}.  Freshness is NOT ASSESSABLE for recorded evidence (no shared
## clock with "now"), so no state is ever labelled LIVE here.
static func topology_for_run(run_dir: String, run_id: String, summary: Dictionary) -> Dictionary:
	if run_dir.is_empty():
		return topology([])
	var raw := EvidenceIndex.load_raw_events(run_dir)
	var meta := {"run_id": run_id, "tier_claim": str(summary.get("tier", "UNKNOWN")), "synthetic": bool(summary.get("synthetic", false)),
		"events_state": str(raw["state"]), "malformed": int(raw["malformed"])}
	var mine: Array = []
	var foreign := 0
	for e in (raw["events"] as Array):
		if str((e as Dictionary).get("run_id", "")) == run_id:
			mine.append(e)
		else:
			foreign += 1
	meta["mismatched_run"] = foreign
	return topology(mine, meta)

## Topology: one entry per VM, layers all UNKNOWN unless `events` (Array of schema-v2 event Dictionaries taken
## from a bundle) contain HV_* / guest-domain observations.  Returns {"available", "stage", "host", "vms": [...], "bundle": {...}}.
static func topology(events: Array = [], meta: Dictionary = {}) -> Dictionary:
	var m := load_model()
	if not m["available"]:
		return {"available": false, "reason": m["reason"], "stage": "UNKNOWN", "host": {}, "vms": [], "bundle": meta}
	var model: Dictionary = m["model"]
	var host := {"state": "UNKNOWN", "basis": "no HV_HOST_OBSERVATION"}
	var vms: Array = []
	var by_id := {}
	var declared := {}
	for v in model.get("vms", []):
		var e := {
			"id": str(v.get("id", "?")), "role": str(v.get("role", "?")),
			"guest_os": str(v.get("guest_os")) if v.get("guest_os") != null else "UNSPECIFIED (prerequisite)",
			"enabled": bool(v.get("enabled", false)),
			"protective_authority": bool(v.get("protective_authority", false)),
			"configured": true,
			"vm": {"state": "UNKNOWN", "basis": "no HV_VM_OBSERVATION"},
			"guest_os_layer": {"state": "UNKNOWN", "basis": "no HV_GUEST_OBSERVATION"},
			"process": {"state": "UNKNOWN", "basis": "no guest-domain lifecycle observation for this VM"},
			"identity": "no observed hash",
		}
		vms.append(e)
		by_id[e["id"]] = e
		declared[e["id"]] = {"qvm_config_sha256": v.get("qvm_config_sha256"), "guest_image_sha256": v.get("guest_image_sha256")}
	var latest := {}
	var procs := {}            # vm_id -> {process -> "event:result"}
	var unmapped := 0
	var id_mismatch := 0
	var hv_n := 0
	var legacy_guest := 0
	var incomplete := false
	var syn_obs := 0
	var ref_mismatch := 0
	var no_clock := 0
	var origins := {}
	for ev in events:
		if typeof(ev) != TYPE_DICTIONARY:
			continue
		var et := str(ev.get("event_type", ""))
		var pl = ev.get("payload", {})
		if typeof(pl) != TYPE_DICTIONARY:
			continue
		var clk = ev.get("clock", {})
		if et == "COLLECTION_INCOMPLETE":
			incomplete = true
		if et.begins_with("GUEST_") and typeof(clk) == TYPE_DICTIONARY:
			if str(clk.get("domain", "")) == "guest" and by_id.has(str(clk.get("vm_id", ""))):
				var vid := str(clk["vm_id"])
				if not procs.has(vid):
					procs[vid] = {}
				procs[vid][str(pl.get("process", "?"))] = "%s:%s" % [et, str(pl.get("result", "?"))]
			elif str(clk.get("domain", "")) == "target":
				legacy_guest += 1        # qnx-qemu / VirtualBox-style guest events: NOT mapped to any Hypervisor VM
			continue
		var st := str(pl.get("state", ""))
		if not (et in ["HV_HOST_OBSERVATION", "HV_VM_OBSERVATION", "HV_GUEST_OBSERVATION"]):
			continue
		hv_n += 1
		if bool(pl.get("synthetic", false)):
			syn_obs += 1
		if bool(pl.get("run_ref_mismatch", false)):
			ref_mismatch += 1
		if ev.get("t_mono_ns") == null:
			no_clock += 1
		origins[str(pl.get("observation_origin", "UNSTATED"))] = true
		if not (st in OBS_STATES):
			continue
		var slot = null
		var key := ""
		var vm_id := str(pl.get("vm_id", ""))
		if et == "HV_HOST_OBSERVATION":
			slot = host
			key = "host"
		elif by_id.has(vm_id):
			slot = by_id[vm_id]["vm"] if et == "HV_VM_OBSERVATION" else by_id[vm_id]["guest_os_layer"]
			key = ("vm:" if et == "HV_VM_OBSERVATION" else "guest:") + vm_id
		else:
			unmapped += 1                # vm_id not in the deployment model: ignored, counted, never displayed as a VM
			continue
		var t := int(ev.get("t_mono_ns", -1)) if ev.get("t_mono_ns") != null else -1
		if latest.has(key) and t < int(latest[key]):
			continue          # an older observation never overwrites a newer one of the same clock
		latest[key] = t
		slot["state"] = st
		slot["basis"] = "%s seq=%s run=%s clock=%s%s" % [et, str(ev.get("seq", "?")), str(ev.get("run_id", "?")),
			str(clk.get("domain", "?")) if typeof(clk) == TYPE_DICTIONARY else "?",
			("/" + str(clk.get("vm_id"))) if typeof(clk) == TYPE_DICTIONARY and clk.has("vm_id") else ""]
		if by_id.has(vm_id):
			# hash/provenance validation against the model's declared identity
			var parts: Array = []
			for hk in ["qvm_config_sha256", "guest_image_sha256"]:
				if pl.has(hk):
					var want = declared[vm_id][hk]
					if pl.get("config_identity_mismatch", "") == hk or (want != null and str(want) != str(pl[hk])):
						parts.append("%s MISMATCH vs model" % hk)
						id_mismatch += 1
					elif want == null:
						parts.append("%s observed; model declares none (UNVERIFIED)" % hk)
					else:
						parts.append("%s matches model" % hk)
			if not parts.is_empty():
				by_id[vm_id]["identity"] = "; ".join(PackedStringArray(parts))
	for vid in procs:
		var items: Array = []
		for pn in procs[vid]:
			items.append("%s=%s" % [pn, procs[vid][pn]])
		items.sort()
		by_id[vid]["process"] = {"state": "OBSERVED (lifecycle facts only; not readiness/health)", "basis": "; ".join(PackedStringArray(items))}
	var b := meta.duplicate()
	b["hv_events"] = hv_n
	b["unmapped"] = unmapped
	b["identity_mismatch"] = id_mismatch
	b["incomplete"] = incomplete
	b["non_hypervisor_guest_events"] = legacy_guest
	b["synthetic_observations"] = syn_obs
	b["run_ref_mismatch"] = ref_mismatch
	b["observations_without_clock"] = no_clock
	b["origins"] = ", ".join(PackedStringArray(origins.keys()))
	return {"available": true, "stage": str(model.get("stage", "UNKNOWN")), "host": host, "vms": vms, "bundle": b,
		"clock_note": CLOCK_NOTE,
		"stage_note": "Stage is taken from the model; any stage above H0 must be backed by verified bundles (model validator enforces stage_evidence)."}

class_name ScenarioCatalog
extends RefCounted

## Developer-facing catalogue of the PulseGuard test scenarios (SC01..SC14), mirroring the scenario matrix of
## tool/pg_evidence_run.py.  It states, per scenario and per target tier, what CAN be observed and what CANNOT.
## It is a description, not a result: statuses always come from evidence folders (EvidenceIndex), and a tier
## without a run is shown as NO RUN / BLOCKED.  Nothing here starts a test or sends a command.
##
## obs values:  YES = this tier can observe the event; MODEL = observed only as a model-level input/state
##              (no real IPC / scheduler / device); NO = this tier cannot observe it.

const PLAN := {
	"host": "python3 tool/pg_evidence_run.py --godot <path-to-godot>",
	"replay": "Open page 12 Dispatch Cell / page 13 Live 4-Zone Pipeline (display only; no run, no PASS)",
	"qnx": "sh tool/pg_guest_preflight.sh root@<guest-ip>   →   python3 tool/pg_guest_evidence.py --guest root@<guest-ip> --i-authorise-isolated-guest",
	"hil": "BLOCKED — no hardware, protocol or I/O map configured",
}

static func _e(name: String, host: String, qnx: String) -> Dictionary:
	return {"name": name, "host": host, "qnx": qnx}

static func all() -> Array:
	return [
		{"id": "SC01", "title": "Four zones receive packages; direct terminal counters", "hl": ["red", "blue", "green", "yellow"], "replay": "VISUAL", "qnx_part": false,
		 "what": "Packages are sorted into RED/BLUE/GREEN/YELLOW; each zone counter is a direct terminal field.",
		 "events": [_e("package reaches terminal of each zone", "MODEL", "YES"), _e("per-zone counter field", "MODEL", "YES")]},
		{"id": "SC02", "title": "SAFE_STOP freezes flow; state transitions", "hl": ["all"], "replay": "NONE", "qnx_part": false,
		 "what": "A stop input freezes lanes, robot hands and AMRs; no counter changes while stopped.",
		 "events": [_e("stop input asserted", "MODEL", "YES"), _e("cell reaches STOPPED", "MODEL", "YES"), _e("zero motion while stopped", "MODEL", "YES")]},
		{"id": "SC03", "title": "ACK type and SAFE_STOP/RESUME ordering (protocol level)", "hl": ["all"], "replay": "NONE", "qnx_part": true,
		 "what": "The manager/cell ACK handshake and its order. Needs the real IPC between safe_state_manager and virtual_cell.",
		 "events": [_e("SAFE_STOP sent", "MODEL", "YES"), _e("ACK sent / received (type + meaning)", "NO", "YES"), _e("RESUME_RECEIVED (receipt only)", "NO", "YES")]},
		{"id": "SC04", "title": "Real flow restart after RESUME", "hl": ["all"], "replay": "NONE", "qnx_part": true,
		 "what": "After RESUME the model must actually progress again. RESUME_RECEIVED is only a receipt, never proof of restart.",
		 "events": [_e("model progresses again (same package id kept)", "MODEL", "YES"), _e("receipt ACK followed by observed progress", "NO", "YES")]},
		{"id": "SC05", "title": "Heartbeat loss / timeout", "hl": [], "replay": "NONE", "qnx_part": true,
		 "what": "Session logic at model level; the real watchdog timeout needs rt_controller on the target.",
		 "events": [_e("session state with no samples", "MODEL", "YES"), _e("watchdog timeout on the real scheduler", "NO", "YES")]},
		{"id": "SC06", "title": "Process restart / consistency after restart", "hl": [], "replay": "NONE", "qnx_part": true,
		 "what": "A restarted producer is accepted as a new session, old-session packets rejected; real process death/restart needs the target.",
		 "events": [_e("new session accepted, old epoch rejected", "MODEL", "YES"), _e("real process kill / restart (COIDDEATH)", "NO", "YES")]},
		{"id": "SC07", "title": "No package assigned twice", "hl": ["dws", "diverter"], "replay": "NONE", "qnx_part": false,
		 "what": "No package is owned by two actors; single-location occupancy.", "events": [_e("ownership uniqueness", "MODEL", "YES")]},
		{"id": "SC08", "title": "Weight FAIL / MISSING", "hl": ["dws", "reject"], "replay": "NONE", "qnx_part": false,
		 "what": "A failed or missing weight is detected in the DWS flow and routed to the shared reject buffer.",
		 "events": [_e("weight FAIL / MISSING detected", "MODEL", "YES"), _e("routed to shared reject", "MODEL", "YES")]},
		{"id": "SC09", "title": "Duplicate / unknown ID", "hl": ["dws", "reject"], "replay": "NONE", "qnx_part": false,
		 "what": "Unknown scan ID and duplicate ID are detected.", "events": [_e("unknown ID", "MODEL", "YES"), _e("duplicate ID", "MODEL", "YES")]},
		{"id": "SC10", "title": "Sensor FAULT / STALE / INVALID / misassociated", "hl": ["dws", "reject"], "replay": "NONE", "qnx_part": false,
		 "what": "Injected bad sensor data fails closed: reject / hold, never a zone or AMR.",
		 "events": [_e("FAULT / STALE / INVALID / misassociated bundle", "MODEL", "YES")]},
		{"id": "SC11", "title": "Reject buffer full → back-pressure", "hl": ["reject", "diverter"], "replay": "VISUAL", "qnx_part": false,
		 "what": "A full shared reject buffer holds the failed package; back-pressure never redirects it into a zone.",
		 "events": [_e("reject buffer full", "MODEL", "YES"), _e("back-pressure holds the package", "MODEL", "YES")]},
		{"id": "SC12", "title": "Physical PLC / HIL integration", "hl": [], "replay": "NONE", "qnx_part": true,
		 "what": "Real PLC, sensors, conveyor, robot/AMR. Not configured.", "events": [_e("any physical I/O", "NO", "NO")], "hil_only": true},
		{"id": "SC13", "title": "Guest-evidence tool orchestration (offline self-test)", "hl": [], "replay": "NONE", "qnx_part": false,
		 "what": "The QNX evidence tool's own logic (refusals, hash MISMATCH blocks, FAIL stays FAIL) with a mock ssh. NOT QNX evidence.",
		 "events": [_e("orchestration logic", "MODEL", "NO")]},
		{"id": "SC14", "title": "Evidence verifier detects tampering", "hl": [], "replay": "NONE", "qnx_part": false,
		 "what": "tool/pg_evidence_verify.py catches tampered logs/binaries/event gaps and never reports a partial package as complete.",
		 "events": [_e("tamper detection", "MODEL", "NO")]},
	]

static func by_id(id: String) -> Dictionary:
	for s in all():
		if str(s["id"]) == id:
			return s
	return {}

## Runtime status of one scenario on one tier, taken ONLY from evidence rows/summaries.
## host/qnx summaries are the latest valid T0/T2 summaries (or empty).  Returns {state, detail}.
static func status_for(sc: Dictionary, tier: String, host_summary: Dictionary, qnx_summary: Dictionary) -> Dictionary:
	var id := str(sc["id"])
	match tier:
		"replay":
			return {"state": "FIXTURE / REPLAY", "detail": "visual context only — not evidence, not LIVE"} if str(sc["replay"]) == "VISUAL" \
				else {"state": "NOT OBSERVABLE", "detail": "the replay data does not contain this event"}
		"hil":
			return {"state": "BLOCKED", "detail": "no hardware / HIL environment configured"}
		"host":
			if bool(sc.get("hil_only", false)):
				return {"state": "NOT RUN", "detail": "needs physical hardware"}
			for m in (host_summary.get("scenarios", []) as Array):
				if str((m as Dictionary).get("id", "")) == id:
					return {"state": str(m.get("host_model_status", "NOT RUN")), "detail": "from the latest host run"}
			return {"state": "NO RUN", "detail": "no host run lists this scenario"} if host_summary.is_empty() else {"state": "NOT RUN", "detail": "scenario not in the latest host run"}
		"qnx":
			for m in (qnx_summary.get("scenarios", []) as Array):
				if str((m as Dictionary).get("id", "")) == id:
					return {"state": str(m.get("qnx_guest_status", "BLOCKED")), "detail": "from the latest QNX-guest run"}
			if bool(sc["qnx_part"]):
				return {"state": "BLOCKED", "detail": "target UNAVAILABLE: no QNX-guest run exists"}
			return {"state": "NOT RUN ON QNX", "detail": "model-level scenario; the guest tool does not run it"}
	return {"state": "?", "detail": ""}

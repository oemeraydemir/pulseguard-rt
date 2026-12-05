"""Structured observations written BY safe_state_manager and rt_controller about themselves -> pgrt events.

Files:  manager.observations.jsonl   MANAGER_COMMAND_EVENT (command/ACK episode lifecycle) and
                                     MANAGER_PROTECTION_EVENT (PROTECT / CLEAR / RESET handling, session start)
        controller.observations.jsonl CONTROLLER_EVENT (local fault latch, heartbeat session, recovery, re-assertion)
Both are observer-only streams written AFTER decisions (see mgr_obs / mgr_obs_prot / ctl_obs in the C sources); they are
never parsed from logs.  Provenance: observer target:safe_state_manager / target:rt_controller; clock = the target's
CLOCK_MONOTONIC in ms (scaled exactly to ns), target or guest (vm_id) domain; no host time is substituted.  Session
identity: manager_session / controller_session (a restart is a NEW session); run_ref must equal the guest lifecycle session
id, a missing or different run_ref is flagged.  Nothing is inferred; nothing here is a verified physical fact; the local
latch and the manager's latch are NOT assumed to be synchronized.
"""
import datetime, hashlib, json, os, re

from .events import now_ns

_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
ACK_STATES = {1: "STOP_RECEIVED", 2: "SAFE_STOPPED", 3: "RESUME_RECEIVED"}

CMD_WHAT = ("command_sent", "command_not_sent", "ack_malformed", "ack_ignored_no_pending", "ack_wrong_sequence", "ack_rejected",
            "stop_received_receipt", "ack_completed_episode", "reset_finalized_by_resume_receipt", "command_timeout_unknown",
            "episode_invalidated_receiver", "reassert_stop_after_rejected_reset")
PROT_WHAT = (# OWNER DECISION 2026-12-01 (persistent latch + explicit recovery handshake) replaced the old
             # "manager_started_latch_not_inherited" name, which stated the opposite of what now happens.  The drift test
             # (both directions) is what forced this removal: a whitelisted name that no source emits is drift.
             "manager_started_no_latched_fault", "manager_started_latch_inherited", "manager_session_started",
             "manager_build_identity", "latch_record_write_failed", "latch_record_clear_failed",
             "clock_unusable_protective_timing_frozen",
             "protect_accepted_safe_state_active", "protect_duplicate_ignored",
             "protect_stale_rejected", "protect_malformed_ignored", "clear_observed_state_unchanged", "clear_ignored",
             "reset_requested", "reset_noop_already_normal", "reset_ignored_previous_pending",
             "reset_accepted_awaiting_resume_receipt", "reset_rejected_resume_not_delivered",
             "reset_rejected_condition_not_observed_clear", "reset_pending_cancelled_by_newer_protect", "reset_rejected_reassert_pending")
CTL_WHAT = ("controller_started", "heartbeat_session_anchored", "heartbeat_session_changed", "fault_latched_local",
            "fault_latched_local_unreported_seq_exhausted", "condition_clear_observed_latch_kept",
            "recovery_confirmed_latch_released", "manager_lost_episode_reasserted",
            # 2026-12-02 reconcile-sequence convergence fix.  These are emitted by
            # src/rt_controller.c and MUST be imported, not silently rejected as
            # "unknown what" by the PGRT adapter.
            "fault_seq_baseline_adopted", "manager_sequence_converged",
            "fault_seq_rebased_after_manager_restart")

SPECS = {
    "manager": {"observer": "target:safe_state_manager", "session_key": "manager_session", "scope": "manager_observations",
                "types": {"MANAGER_COMMAND_EVENT": CMD_WHAT, "MANAGER_PROTECTION_EVENT": PROT_WHAT}, "component": "harness:manager_import"},
    "controller": {"observer": "target:rt_controller", "session_key": "controller_session", "scope": "controller_observations",
                   "types": {"CONTROLLER_EVENT": CTL_WHAT}, "component": "harness:controller_import"},
}


def _int(x):
    return isinstance(x, int) and not isinstance(x, bool)


def _import(kind, log, path, scenario_id, raw_relpath, guest_session_ids):
    sp = SPECS[kind]
    S = {"present": os.path.isfile(path), "accepted": 0, "rejected": [], "complete": False, "reasons": [], "sha256": "",
         "run_ref_mismatch": 0, "run_ref_missing": 0, "sessions": [], "gaps": []}
    if not S["present"]:
        return S
    with open(path, "rb") as _fh:
        raw = _fh.read()
    S["sha256"] = hashlib.sha256(raw).hexdigest()
    gs, sessions = set(guest_session_ids), set()
    # Sequence is per PROCESS SESSION (the C observers count from 1 in each process; a restart is a NEW session that
    # restarts at 1).  Within a session seq must be strictly increasing and contiguous; a gap or a missing head is
    # missing evidence (incomplete), a repeat/rollback is rejected.  A session may not re-appear after another started.
    cur_sess, last_seq, closed, last_t, gaps = None, 0, set(), 0, []
    for n, ln in enumerate(raw.decode("utf-8", errors="replace").split("\n"), 1):
        if not ln.strip():
            continue
        def rej(w): S["rejected"].append({"line": n, "reason": w})
        try: r = json.loads(ln)
        except ValueError: rej("not valid JSON"); continue
        if not isinstance(r, dict) or r.get("event_type") not in sp["types"]: rej("unknown event_type"); continue
        et = r["event_type"]
        if r.get("observer") != sp["observer"]: rej("observer must be %s" % sp["observer"]); continue
        sq, sess, rr, vm, t = r.get("seq"), r.get(sp["session_key"]), r.get("run_ref"), r.get("vm_id"), r.get("t_mono_ms")
        if not isinstance(sess, str) or not _ID.match(sess): rej("%s invalid" % sp["session_key"]); continue
        if not _int(sq) or sq < 1: rej("seq must be a positive integer"); continue
        if sess != cur_sess and sess in closed: rej("%s %s re-appears after another session started (interleaved or duplicated segment)" % (sp["session_key"], sess)); continue
        if sess == cur_sess and sq <= last_seq: rej("seq must be strictly increasing within a session (duplicate or rollback)"); continue
        if rr is not None and (not isinstance(rr, str) or not _ID.match(rr)): rej("run_ref invalid"); continue
        if vm is not None and (not isinstance(vm, str) or not _ID.match(vm)): rej("vm_id invalid"); continue
        if not _int(t) or t < 0: rej("t_mono_ms must be a non-negative integer (never host-substituted)"); continue
        if t < last_t: rej("t_mono_ms went backwards (%d < %d): clock rollback, guest restart or foreign file" % (t, last_t)); continue
        if r.get("clock") != "CLOCK_MONOTONIC": rej("clock must be CLOCK_MONOTONIC"); continue
        pl = r.get("payload")
        if not isinstance(pl, dict) or pl.get("what") not in sp["types"][et]: rej("payload.what invalid for %s" % et); continue
        bad = None
        if et == "MANAGER_COMMAND_EVENT":
            if pl.get("command") not in ("SAFE_STOP", "RESUME", None): bad = "command"
            for k in ("cmd_seq", "ack_state"):
                if pl.get(k) is not None and (not _int(pl[k]) or pl[k] < 0): bad = k
        elif et == "MANAGER_PROTECTION_EVENT":
            if pl.get("fault_seq") is not None and (not _int(pl["fault_seq"]) or pl["fault_seq"] < 0): bad = "fault_seq"
            if not _int(pl.get("high_water")) or not isinstance(pl.get("protective_state"), str): bad = "high_water/protective_state"
        else:
            if pl.get("fault_seq") is not None and (not _int(pl["fault_seq"]) or pl["fault_seq"] < 0): bad = "fault_seq"
            if pl.get("heartbeat_epoch") is not None and (not _int(pl["heartbeat_epoch"]) or not 0 <= pl["heartbeat_epoch"] <= 31): bad = "heartbeat_epoch"
        if bad: rej("payload.%s invalid" % bad); continue
        if sess != cur_sess:
            if cur_sess is not None: closed.add(cur_sess)
            cur_sess, last_seq = sess, 0
            if sq != 1: gaps.append("%s %s: first observed seq is %d, not 1 (head of the segment missing)" % (sp["session_key"], sess, sq))
        elif sq != last_seq + 1:
            gaps.append("%s %s: seq gap %d -> %d (%d record(s) missing)" % (sp["session_key"], sess, last_seq, sq, sq - last_seq - 1))
        last_seq, last_t = sq, t
        body = dict(pl, origin=kind + "_observations_jsonl", origin_file=raw_relpath, origin_line=n, layer="command_episode" if et == "MANAGER_COMMAND_EVENT" else ("protection" if et == "MANAGER_PROTECTION_EVENT" else "controller_local"),
                    implies_safety_state=False, run_ref=rr,
                    establishes="a fact about this process's own handling; not a verified physical fact; the manager's and the controller's latches are not assumed to be synchronized")
        body[sp["session_key"]] = sess
        body[kind + "_seq"] = sq
        if et == "MANAGER_COMMAND_EVENT": body["ack_state_name"] = ACK_STATES.get(pl.get("ack_state"))
        if rr is None: body["run_ref_missing"] = True; S["run_ref_missing"] += 1
        elif gs and rr not in gs: body["run_ref_mismatch"] = True; S["run_ref_mismatch"] += 1
        sessions.add(sess)
        log.emit(et, scenario=scenario_id, payload=body, component=sp["observer"], domain="guest" if vm else "target",
                 t_mono_ns=t * 1000000, vm_id=vm)
        S["accepted"] += 1
    S["sessions"] = sorted(sessions)
    if S["rejected"]: S["reasons"].append("%d record(s) rejected" % len(S["rejected"]))
    if raw and not raw.endswith(b"\n"): S["reasons"].append("file ends with a partial line (truncated collection)")
    S["gaps"] = gaps
    if gaps: S["reasons"].append("sequence integrity: " + "; ".join(gaps[:10]) + (" ..." if len(gaps) > 10 else ""))
    if len(sessions) > 1: S["reasons"].append("multiple %s values in one file: %s (the process restarted; segments are not merged)" % (sp["session_key"], ", ".join(sorted(sessions))))
    if S["run_ref_mismatch"]: S["reasons"].append("%d record(s) reference a different guest session" % S["run_ref_mismatch"])
    if S["run_ref_missing"]: S["reasons"].append("%d record(s) carry no run_ref (session association unavailable)" % S["run_ref_missing"])
    if S["accepted"] == 0: S["reasons"].append("no record accepted")
    S["complete"] = not S["reasons"]
    log.emit("LIFECYCLE_IMPORT", scenario=scenario_id, component=sp["component"], domain="host", t_mono_ns=now_ns(),
             payload={"observation": "host import of %s.observations.jsonl (NOT target collection time)" % kind, "scope": sp["scope"],
                      "source_file": raw_relpath, "sha256": S["sha256"], "size_bytes": len(raw), "accepted": S["accepted"],
                      "rejected": S["rejected"][:50], "sessions": S["sessions"], "run_ref_mismatch": S["run_ref_mismatch"],
                      "run_ref_missing": S["run_ref_missing"], "complete": S["complete"], "incomplete_reasons": S["reasons"], "sequence_gaps": S["gaps"][:50],
                      "host_import_wall_utc": datetime.datetime.now(datetime.timezone.utc).isoformat()})
    if not S["complete"]:
        log.emit("COLLECTION_INCOMPLETE", scenario=scenario_id, component=sp["component"], domain="host", t_mono_ns=now_ns(),
                 payload={"scope": sp["scope"], "reasons": S["reasons"]})
    return S


def import_manager_observations(log, path, scenario_id, raw_relpath, guest_session_ids=()):
    return _import("manager", log, path, scenario_id, raw_relpath, guest_session_ids)


def import_controller_observations(log, path, scenario_id, raw_relpath, guest_session_ids=()):
    return _import("controller", log, path, scenario_id, raw_relpath, guest_session_ids)

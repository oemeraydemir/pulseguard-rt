"""virtual_cell structured observations (cell.observations.jsonl) -> pgrt events PLC_ADAPTER_HEALTH / PLC_ADAPTER_EVENT.

The file is written by virtual_cell ABOUT ITSELF (see cell_obs_emit in src/virtual_cell.c); it is structured JSON Lines and
is never derived from log text.  Records:
  PLC_ADAPTER_HEALTH  periodic adapter health: adapter name, provenance (SIMULATED | PHYSICAL), link, comm_supervision
                      (INACTIVE for the simulated adapter), counters failed/refused/timeouts/mismatched/malformed/
                      disconnects/connect_failures, ack_session
  PLC_ADAPTER_EVENT   a discrete fail-closed / session event: what in a fixed vocabulary + cmd_seq + provenance
Provenance rules: the observer is "target:virtual_cell"; the clock is the producing node's CLOCK_MONOTONIC (milliseconds,
scaled exactly to ns) in the target domain, or the guest domain when the record names a vm_id; no host time is ever
substituted.  A record whose provenance says SIMULATED is simulated adapter state: it is NEVER physical PLC
communication, and a simulated confirmation is never physical zero-motion verification.  Session association: run_ref
must equal the bundle's guest lifecycle session id; a missing or different run_ref is flagged, never silently accepted.
"""
import datetime, hashlib, json, os, re

from .events import now_ns
from . import four_arm as FA

COMPONENT = "harness:cell_import"
OBSERVER = "target:virtual_cell"
TYPES = ("PLC_ADAPTER_HEALTH", "PLC_ADAPTER_EVENT", "FOUR_ARM_SNAPSHOT")
PROVENANCE = ("SIMULATED", "PHYSICAL")
WHAT = ("stop_obligation_voided_session_lost", "ack_dropped_session_changed", "ack_send_failed",
        "ack_withheld_stop_not_confirmed", "resume_failed_closed",
        # additive (four-arm integration): each is emitted by virtual_cell ONLY where the code actually observed the fact.
        # None of them is physical, and "received/accepted" never means "applied".
        "stop_command_received_valid", "resume_command_received_valid", "command_rejected_malformed",
        "stop_applied_simulated_model_observed_stopped", "stop_not_applied_model_not_stopped",
        "resume_accepted_by_plc_model", "resume_refused_by_plc_model",
        "resume_applied_simulated_model_observed_not_stopped", "resume_not_applied_simulated_model",
        "ack_session_established", "four_arm_snapshot_adapter_unavailable", "four_arm_not_provided_by_backend",
        "four_arm_snapshot_rejected_invalid")
# events that are NOT about one manager command: their cmd_seq (0 or a sequence) must never be used to join a command row
UNCORRELATED_WHAT = ("command_rejected_malformed", "ack_session_established", "four_arm_snapshot_adapter_unavailable",
                     "four_arm_not_provided_by_backend", "four_arm_snapshot_rejected_invalid")
LINKS = ("DISCONNECTED", "CONNECTING", "CONNECTED", "FAULT")
COMM = ("INACTIVE", "UNKNOWN", "SUPERVISED_OK", "SUPERVISED_LOST")
COUNTERS = ("failed", "refused", "timeouts", "mismatched", "malformed", "disconnects", "connect_failures", "ack_session")
_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")


def _int(x):
    return isinstance(x, int) and not isinstance(x, bool)


def import_cell_observations(log, path, scenario_id, raw_relpath, guest_session_ids=()):
    S = {"present": os.path.isfile(path), "accepted": 0, "health": 0, "events": 0, "rejected": [], "complete": False,
         "reasons": [], "sha256": "", "provenance": [], "run_ref_mismatch": 0, "run_ref_missing": 0, "four_arm": 0}
    if not S["present"]:
        return S
    raw = open(path, "rb").read()
    S["sha256"] = hashlib.sha256(raw).hexdigest()
    gs = set(guest_session_ids)
    last_seq, provs, last_rev = 0, set(), {}
    for n, ln in enumerate(raw.decode("utf-8", errors="replace").split("\n"), 1):
        if not ln.strip():
            continue
        def rej(w): S["rejected"].append({"line": n, "reason": w})
        try: r = json.loads(ln)
        except ValueError: rej("not valid JSON"); continue
        if not isinstance(r, dict) or r.get("event_type") not in TYPES: rej("unknown event_type"); continue
        if r.get("observer") != OBSERVER: rej("observer must be %s" % OBSERVER); continue
        sq, sess, rr, vm, t = r.get("seq"), r.get("cell_session"), r.get("run_ref"), r.get("vm_id"), r.get("t_mono_ms")
        if not _int(sq) or sq <= last_seq: rej("seq must be strictly increasing"); continue
        if not isinstance(sess, str) or not _ID.match(sess): rej("cell_session invalid"); continue
        if rr is not None and (not isinstance(rr, str) or not _ID.match(rr)): rej("run_ref invalid"); continue
        if vm is not None and (not isinstance(vm, str) or not _ID.match(vm)): rej("vm_id invalid"); continue
        if not _int(t) or t < 0: rej("t_mono_ms must be a non-negative integer (never host-substituted)"); continue
        if r.get("clock") != "CLOCK_MONOTONIC": rej("clock must be CLOCK_MONOTONIC"); continue
        pl = r.get("payload")
        if not isinstance(pl, dict): rej("payload must be an object"); continue
        if pl.get("provenance") not in PROVENANCE: rej("payload.provenance must be SIMULATED or PHYSICAL"); continue
        et = r["event_type"]
        if et == "FOUR_ARM_SNAPSHOT":
            # structured four-arm observation: validated against the shared contract; a record that fails is REJECTED (never
            # imported as an observation).  Revisions must strictly increase within one cell session.
            if pl.get("provenance") != "SIMULATED": rej("four-arm provenance must be SIMULATED (no physical adapter exists)"); continue
            cano = FA.from_cell_record(pl, rr)
            bad = FA.validate_payload(cano)
            if bad: rej("four-arm record invalid: " + "; ".join(bad[:3])); continue
            sk = cano["cell_session"]
            if sk in last_rev and cano["snapshot_rev"] <= last_rev[sk]: rej("snapshot_rev must increase within a cell session"); continue
            last_rev[sk] = cano["snapshot_rev"]
            last_seq = sq
            body = dict(cano, cell_process_session=sess, run_ref=rr, origin="cell_observations_jsonl", origin_file=raw_relpath, origin_line=n,
                        cell_seq=sq,
                        establishes=("the SIMULATED plant's per-arm state as produced through the SIMULATED PLC adapter; NOT a physical observation, "
                                     "NOT physical motion, NOT zero motion, NOT a safety state"))
            if rr is None: body["run_ref_missing"] = True; S["run_ref_missing"] += 1
            elif gs and rr not in gs: body["run_ref_mismatch"] = True; S["run_ref_mismatch"] += 1
            provs.add("SIMULATED")
            log.emit(et, scenario=scenario_id, payload=body, component=OBSERVER, domain=("guest" if vm else "target"), t_mono_ns=t * 1000000, vm_id=vm)
            S["accepted"] += 1; S["four_arm"] += 1
            continue
        if et == "PLC_ADAPTER_HEALTH":
            if not isinstance(pl.get("adapter"), str) or pl.get("link") not in LINKS or pl.get("comm_supervision") not in COMM:
                rej("health: adapter/link/comm_supervision invalid"); continue
            if not all(_int(pl.get(k)) and pl[k] >= 0 for k in COUNTERS): rej("health: counters must be non-negative integers"); continue
            if pl["provenance"] == "SIMULATED" and pl["comm_supervision"] != "INACTIVE":
                rej("a SIMULATED adapter cannot report communication supervision"); continue
        else:
            if pl.get("what") not in WHAT or not _int(pl.get("cmd_seq")): rej("event: what/cmd_seq invalid"); continue
        last_seq = sq
        body = dict(pl, cell_session=sess, run_ref=rr, origin="cell_observations_jsonl", origin_file=raw_relpath, origin_line=n,
                    cell_seq=sq, layer="plc_adapter", implies_safety_state=False,
                    establishes=("adapter-path health of the " + pl["provenance"] + " PLC adapter; NOT physical PLC communication, "
                                 "NOT physical zero motion, NOT readiness" if pl["provenance"] == "SIMULATED" else
                                 "adapter-path health only; NOT verified physical state"))
        if rr is None: body["run_ref_missing"] = True; S["run_ref_missing"] += 1
        elif gs and rr not in gs: body["run_ref_mismatch"] = True; S["run_ref_mismatch"] += 1
        provs.add(pl["provenance"])
        dom = "guest" if vm else "target"
        log.emit(et, scenario=scenario_id, payload=body, component=OBSERVER, domain=dom,
                 t_mono_ns=t * 1000000, vm_id=vm)
        S["accepted"] += 1
        S["health" if et == "PLC_ADAPTER_HEALTH" else "events"] += 1
    S["provenance"] = sorted(provs)
    if S["rejected"]: S["reasons"].append("%d record(s) rejected" % len(S["rejected"]))
    if raw and not raw.endswith(b"\n"): S["reasons"].append("file ends with a partial line (truncated collection)")
    if S["accepted"] == 0: S["reasons"].append("no record accepted")
    if S["health"] == 0: S["reasons"].append("no PLC_ADAPTER_HEALTH record: adapter health is UNKNOWN for this run")
    if S["run_ref_mismatch"]: S["reasons"].append("%d record(s) reference a different guest session" % S["run_ref_mismatch"])
    if S["run_ref_missing"]: S["reasons"].append("%d record(s) carry no run_ref (session association unavailable)" % S["run_ref_missing"])
    S["complete"] = not S["reasons"]
    log.emit("LIFECYCLE_IMPORT", scenario=scenario_id, component=COMPONENT, domain="host", t_mono_ns=now_ns(),
             payload={"observation": "host import of cell.observations.jsonl (NOT target collection time)", "scope": "cell_observations",
                      "source_file": raw_relpath, "sha256": S["sha256"], "size_bytes": len(raw), "accepted": S["accepted"],
                      "health_records": S["health"], "event_records": S["events"], "four_arm_records": S["four_arm"], "rejected": S["rejected"][:50],
                      "provenance": S["provenance"], "run_ref_mismatch": S["run_ref_mismatch"], "run_ref_missing": S["run_ref_missing"],
                      "complete": S["complete"], "incomplete_reasons": S["reasons"],
                      "host_import_wall_utc": datetime.datetime.now(datetime.timezone.utc).isoformat()})
    if not S["complete"]:
        log.emit("COLLECTION_INCOMPLETE", scenario=scenario_id, component=COMPONENT, domain="host", t_mono_ns=now_ns(),
                 payload={"scope": "cell_observations", "reasons": S["reasons"]})
    return S

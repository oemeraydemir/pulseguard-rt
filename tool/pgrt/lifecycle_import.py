"""Structured guest lifecycle JSONL -> pgrt schema-v2 events.

Input:  lifecycle.observations.jsonl written ON the guest by tool/guest_qnx_run_5proc.sh
        (structured JSON Lines only; plain-text process logs are NEVER parsed into events here).
Output: schema-v2 events in the bundle's event log:
          GUEST_LAUNCH / GUEST_LIVENESS / GUEST_STOP_SIGTERM / GUEST_STOP_FORCE / GUEST_STOP_FINAL /
          GUEST_RUN_END      one event per ACCEPTED guest record (observer = the guest harness component)
          LIFECYCLE_IMPORT   one HOST-side event describing the import (host import observation)
          COLLECTION_INCOMPLETE  when the file is partial, malformed, or lacks a clean run end

Rules enforced:
  * Only the six known guest event names are mapped; anything else is REJECTED (counted, never inferred).
  * No safety/protocol event is ever produced (no SAFE_STOP/STOPPED/ACK/RESUME/HEARTBEAT/zero-motion).
    Lifecycle facts (spawned, alive, signal_sent, force_slain, still_present, ...) stay lifecycle facts.
  * Target monotonic timestamps are preserved exactly as the target helper supplied them (domain
    "target").  A null timestamp (helper failed) is imported as clock.available=false / t_mono_ns=null.
    No host wall or host monotonic value is substituted.
  * The guest's own `source.tier` is a SELF-CLAIM: kept only as payload.guest_claimed_tier, never used as
    the event tier.  Event tier is the bundle tier decided by the verifier-facing binding logic.
  * The imported event's `source.component` is the guest observer identity, which must start with
    "harness:guest_" (observer provenance preserved).
  * Guest `seq` must be strictly increasing; the bundle re-sequences (contiguous) and keeps guest_seq in
    the payload.  Mixed guest session ids are rejected.
  * Host import time (host monotonic + host wall UTC) lives ONLY on the LIFECYCLE_IMPORT event, labelled
    a host import observation -- it is not the target collection time.
  * Byte-for-byte preservation of the raw file is done by the caller (raw/ copy); this module reports the
    sha256/size/line count of the file as read.
"""
import datetime, hashlib, json, os

from .events import now_ns
from .schema import GUEST_LIFECYCLE_TYPES

OBSERVER_PREFIX = "harness:guest_"
ENDPOINTS = ("prt_safe", "prt_ack", "prt_cell")
EXPECTED_PROCS = ("safe_state_manager", "virtual_cell", "rt_controller", "sensor_sim", "telemetry_bridge")
RUN_END_SUBJECT = "run_5proc"

# event_type -> allowed `result` values (exactly what guest_qnx_run_5proc.sh can emit)
ALLOWED_RESULTS = {
    "GUEST_LAUNCH": {"spawned"},
    "GUEST_LIVENESS": {"alive", "not_alive"},
    "GUEST_STOP_SIGTERM": {"signal_sent", "signal_failed"},
    "GUEST_STOP_FORCE": {"force_slain", "force_failed"},
    "GUEST_STOP_FINAL": {"still_present", "not_present"},
    "GUEST_RUN_END": {"complete", "interrupted", "aborted_partial_start", "incomplete_endpoints"},
    "GUEST_ENDPOINT": {"present", "absent"},
}
MEANING = {   # what each fact does NOT establish -- carried in every payload so consumers cannot over-read it
    "GUEST_LAUNCH": "process was spawned; NOT readiness",
    "GUEST_LIVENESS": "kill -0 liveness only; NOT readiness or health",
    "GUEST_STOP_SIGTERM": "signal request outcome only; NOT proof the process exited",
    "GUEST_STOP_FORCE": "forced-stop request outcome only; NOT proof of absence",
    "GUEST_STOP_FINAL": "final PID presence observation only; NOT safe state",
    "GUEST_RUN_END": "harness reached its end; NOT safe state or success",
    "GUEST_ENDPOINT": "a named channel was (not) attached in /dev/name/local; NOT readiness or health",
}


def _wall_utc():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def _is_int(x):
    return isinstance(x, int) and not isinstance(x, bool)


class Parsed:
    """Result of parsing one lifecycle JSONL file (no side effects)."""
    def __init__(self):
        self.present = False
        self.size_bytes = 0
        self.sha256 = ""
        self.lines = 0
        self.records = []        # accepted (line_no, rec)
        self.rejected = []       # (line_no, reason)
        self.session_ids = set()
        self.null_clock = 0
        self.truncated_tail = False
        self.has_run_end = False
        self.incomplete_reasons = []
        self.run_end_results = []
        self.not_alive = set()

    @property
    def complete(self):
        """Collection completeness of the FILE (nothing missing, rejected or truncated)."""
        return self.present and not self.incomplete_reasons

    @property
    def state(self):
        """Run lifecycle state from structured records only (same vocabulary as qnx_deploy_run.sh):
        missing | no_run_end | aborted_partial_start | interrupted | incomplete_endpoints |
        process_not_alive_observed | complete.  Distinct from `complete` (file completeness) and NEVER readiness,
        health or safety: 'complete' only means the harness reached its end with all endpoints attached and no
        process observed not alive."""
        if not self.present:
            return "missing"
        if not self.run_end_results:
            return "no_run_end"
        last = self.run_end_results[-1]
        if last in ("aborted_partial_start", "interrupted", "incomplete_endpoints"):
            return last
        if last == "complete" and self.not_alive:
            return "process_not_alive_observed"
        return "complete" if last == "complete" else "no_run_end"


def parse_lifecycle_jsonl(path):
    p = Parsed()
    if not os.path.isfile(path):
        p.incomplete_reasons.append("lifecycle.observations.jsonl not present")
        return p
    p.present = True
    with open(path, "rb") as f:
        data = f.read()
    p.size_bytes = len(data)
    p.sha256 = hashlib.sha256(data).hexdigest()
    p.lines = data.count(b"\n") + (1 if data and not data.endswith(b"\n") else 0)
    if data and not data.endswith(b"\n"):
        p.truncated_tail = True
        p.incomplete_reasons.append("final line has no newline terminator (truncated collection)")
    if not data:
        p.incomplete_reasons.append("lifecycle.observations.jsonl is empty")
        return p
    text = data.decode("utf-8", errors="replace")
    last_seq = 0
    for n, ln in enumerate(text.split("\n"), 1):
        if not ln.strip():
            continue
        def rej(why):
            p.rejected.append((n, why))
        try:
            r = json.loads(ln)
        except ValueError:
            rej("not valid JSON"); continue
        if not isinstance(r, dict):
            rej("not a JSON object"); continue
        et = r.get("event_type")
        if et not in GUEST_LIFECYCLE_TYPES:
            rej("unknown event_type %r (not mapped, never inferred)" % (et,)); continue
        src = r.get("source")
        comp = src.get("component") if isinstance(src, dict) else None
        if not isinstance(comp, str) or not comp.startswith(OBSERVER_PREFIX):
            rej("observer identity missing/invalid (need %s*)" % OBSERVER_PREFIX); continue
        clk = r.get("clock")
        _dom = clk.get("domain") if isinstance(clk, dict) else None
        if not isinstance(clk, dict) or clk.get("source") != "CLOCK_MONOTONIC" or _dom not in ("target", "guest") \
                or (_dom == "guest" and (not isinstance(clk.get("vm_id"), str) or not clk.get("vm_id"))) \
                or (_dom == "target" and "vm_id" in clk):
            rej("clock must be CLOCK_MONOTONIC in the target domain, or the guest domain with a vm_id"); continue
        t = r.get("t_mono_ns")
        if t is not None and (not _is_int(t) or t < 0):
            rej("t_mono_ns must be a non-negative integer or null"); continue
        pay = r.get("payload")
        if not isinstance(pay, dict):
            rej("payload must be an object"); continue
        proc, res = pay.get("process"), pay.get("result")
        if et == "GUEST_RUN_END":
            if proc != RUN_END_SUBJECT: rej("GUEST_RUN_END subject must be %r" % RUN_END_SUBJECT); continue
        elif proc not in EXPECTED_PROCS:
            rej("unknown process %r" % (proc,)); continue
        if res not in ALLOWED_RESULTS[et]:
            rej("result %r not valid for %s" % (res, et)); continue
        if et == "GUEST_ENDPOINT" and pay.get("endpoint") not in ENDPOINTS:
            rej("endpoint must be one of %s" % ", ".join(ENDPOINTS)); continue
        pid = r.get("pid")
        if pid is not None and (not _is_int(pid) or pid <= 0):
            rej("pid must be a positive integer or null"); continue
        gs, sid = r.get("seq"), r.get("run_id")
        if not _is_int(gs) or gs < 1:
            rej("guest seq must be an integer >= 1"); continue
        if gs <= last_seq:
            rej("guest seq %d not strictly increasing (after %d)" % (gs, last_seq)); continue
        if not isinstance(sid, str) or not sid:
            rej("session id (run_id) missing"); continue
        last_seq = gs
        p.session_ids.add(sid)
        if t is None:
            p.null_clock += 1
        if et == "GUEST_RUN_END":
            p.has_run_end = True
            p.run_end_results.append(res)
        if et == "GUEST_LIVENESS" and res == "not_alive":
            p.not_alive.add(proc)
        p.records.append((n, r))
    if len(p.session_ids) > 1:
        p.incomplete_reasons.append("multiple guest session ids in one file: %s" % sorted(p.session_ids))
    if p.rejected:
        p.incomplete_reasons.append("%d record(s) rejected" % len(p.rejected))
    if not p.has_run_end:
        p.incomplete_reasons.append("no GUEST_RUN_END record (run may have been interrupted)")
    for _, r in p.records:
        if r["event_type"] == "GUEST_RUN_END" and r["payload"]["result"] != "complete":
            p.incomplete_reasons.append("run ended early: %s" % r["payload"]["result"])
    # per-process: a launch without any later final-presence observation is incomplete lifecycle data
    launched = {r["payload"]["process"] for _, r in p.records if r["event_type"] == "GUEST_LAUNCH"}
    finalised = {r["payload"]["process"] for _, r in p.records if r["event_type"] == "GUEST_STOP_FINAL"}
    for proc in sorted(launched - finalised):
        p.incomplete_reasons.append("%s launched but no final presence observation" % proc)
    for proc in EXPECTED_PROCS:
        if proc not in launched:
            p.incomplete_reasons.append("no launch record for %s" % proc)
    return p


def emit_lifecycle_events(log, parsed, scenario_id, host_component, bundle_tier, raw_relpath):
    """Emit one pgrt event per accepted guest record, then the host-side LIFECYCLE_IMPORT observation and,
    if needed, COLLECTION_INCOMPLETE.  `log` is a pgrt.events.EventLog whose tier is `bundle_tier`."""
    for line_no, r in parsed.records:
        et = r["event_type"]
        t = r.get("t_mono_ns")
        payload = {
            "process": r["payload"]["process"], "result": r["payload"]["result"], "pid": r.get("pid"),
            "origin": "guest_lifecycle_jsonl", "origin_file": raw_relpath, "origin_line": line_no,
            "guest_seq": r["seq"], "guest_session_id": r["run_id"],
            "endpoint": r["payload"].get("endpoint"),
            "guest_claimed_tier": (r.get("source") or {}).get("tier"),   # self-claim; NOT used as the event tier
            "layer": "process_lifecycle",
            "establishes": MEANING[et],
            "implies_safety_state": False,
        }
        _clk = r["clock"]
        if _clk.get("vm_id"): payload["vm_id"] = _clk["vm_id"]
        log.emit(et, scenario=scenario_id, payload=payload, component=r["source"]["component"],
                 domain=_clk["domain"], t_mono_ns=t, clock_source="CLOCK_MONOTONIC",
                 clock_available=(t is not None), vm_id=_clk.get("vm_id"))
    log.emit("LIFECYCLE_IMPORT", scenario=scenario_id, component=host_component, domain="host",
             t_mono_ns=now_ns(), payload={
                 "observation": "host import of guest lifecycle JSONL (NOT target collection time)",
                 "source_file": raw_relpath, "present": parsed.present, "size_bytes": parsed.size_bytes,
                 "sha256": parsed.sha256, "lines": parsed.lines,
                 "accepted": len(parsed.records), "rejected": len(parsed.rejected),
                 "rejected_detail": [{"line": n, "reason": w} for n, w in parsed.rejected[:50]],
                 "null_target_timestamps": parsed.null_clock,
                 "guest_session_ids": sorted(parsed.session_ids),
                 "run_end_observed": parsed.has_run_end, "lifecycle_state": parsed.state,
                 "processes_observed_not_alive": sorted(parsed.not_alive),
                 "complete": parsed.complete, "incomplete_reasons": list(parsed.incomplete_reasons),
                 "host_import_wall_utc": _wall_utc()})
    if not parsed.complete:
        log.emit("COLLECTION_INCOMPLETE", scenario=scenario_id, component=host_component, domain="host",
                 t_mono_ns=now_ns(), payload={
                     "scope": "lifecycle_jsonl", "reasons": list(parsed.incomplete_reasons),
                     "host_import_wall_utc": _wall_utc()})

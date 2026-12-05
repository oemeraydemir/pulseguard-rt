"""Cockpit telemetry capture (pgrt.telemetry.capture/1 JSONL) -> pgrt schema-v2 events.

TELEMETRY_RECEIPT  a line RECEIVED from the telemetry bridge by an observer (host clock).  It is a RECEIPT.
                   The values the bridge reported are carried under payload.reported and labelled
                   "reported by the bridge"; they are NOT verified runtime state, and `stale=true` reports are
                   kept as stale.  The bridge's own `timestamp`/`last_valid_timestamp` are on the TARGET's
                   clock and are carried as data (payload.reported_clock), never compared with host time.
TELEMETRY_LINK     the observer's link state (CONNECTING/CONNECTED/ERROR/RECONNECTING/DISCONNECTED) on the
                   host clock.  Link state is not process health.
Identity: bridge_session (bridge process instance) + poll_seq (gap/restart detection) + observer link session.
Gaps are REPORTED (payload.poll_seq_gap), never filled.  Bounded-buffer drops recorded by the capture header
(`dropped`) make the import COLLECTION_INCOMPLETE.  Capture `source_label` is LIVE | FIXTURE | REPLAY and is
preserved in every payload; it never raises the bundle tier (tier is decided by probe binding alone).
No control or command data is ever read or produced.
"""
import datetime, hashlib, json, os

from .events import now_ns
from . import four_arm as FA

COMPONENT = "harness:telemetry_import"
# Receipt times come from the Cockpit process clock (Godot ticks), a DIFFERENT clock source from the importer's
# own time.monotonic_ns: the verifier keys monotonicity by (clock.source, domain), so they are never mixed.
CLOCK_SRC = "COCKPIT_TICKS_USEC"
SOURCE_LABELS = ("LIVE", "FIXTURE", "REPLAY")
LINK_STATES = ("DISCONNECTED", "CONNECTING", "CONNECTED", "ERROR", "RECONNECTING")
_REPORTED_KEYS = ("stale", "protective_state", "fault_active", "active_fault_seq", "highest_fault_seq",
                  "condition_cleared", "actuator_result", "pending_cmd", "pending_cmd_seq", "plc_data_available",
                  "plc_state", "manager_uptime_ms", "version", "actuator_provenance", "observer",
                  "completed_cycles", "current_cycle", "plc_fault_mask", "plc_snapshot_timestamp", "sorting_step", "package_id", "package_color", "package_weight_g", "package_destination", "cnt_A", "cnt_B", "cnt_C", "cnt_manual", "cnt_reject", "cnt_Y",
                  "four_arm")   # the ORIGINAL bridge-reported four_arm object is preserved verbatim in every receipt


def _wall():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def _int(x):
    return isinstance(x, int) and not isinstance(x, bool)


_CNT = ("cnt_A", "cnt_B", "cnt_C", "cnt_manual", "cnt_reject", "cnt_Y")
_SORT_ID = ("sorting_step", "package_id", "package_color", "package_weight_g", "package_destination")


def _emit_sorting(log, scenario_id, rec_ev, pl, st, t):
    """Sorting decisions/plant state as reported by the bridge -> SIM_OBSERVATION (SIMULATED, NOT physical).
    Emitted only when PLC data was reported available and the sorting state CHANGED.  Counters are never
    corrected: a decrease within one bridge_session is flagged as counter_regression (a reported anomaly)."""
    rep = pl.get("reported") or {}
    if rep.get("plc_data_available") is not True or rep.get("sorting_step") is None:
        return
    ident = tuple(rep.get(k) for k in _SORT_ID)
    cnts = {k: rep.get(k) for k in _CNT if _int(rep.get(k))}
    sig = (pl.get("bridge_session"), ident, tuple(sorted(cnts.items())))
    if st.get("sig") == sig:
        return
    reg = []
    if st.get("session") == pl.get("bridge_session"):
        for k, v in cnts.items():
            if _int(st.get("cnt", {}).get(k)) and v < st["cnt"][k]:
                reg.append(k)
    st["sig"], st["session"], st["cnt"] = sig, pl.get("bridge_session"), cnts
    body = {"simulated": True, "physical": False,
            "model": "virtual_cell sorting pipeline (PLC model + simulated plant), reported via telemetry_bridge",
            "observation": "sorting_state", "reported_by": "telemetry_bridge (self-reported; NOT verified)",
            "source_receipt_seq": rec_ev["seq"], "bridge_session": pl.get("bridge_session"), "poll_seq": pl.get("poll_seq"),
            "source_label": pl.get("source_label"), "implies_safety_state": False,
            "reported_clock": pl.get("reported_clock"), "counters": cnts,
            "plc_state": rep.get("plc_state"), "completed_cycles": rep.get("completed_cycles"),
            "plc_fault_mask": rep.get("plc_fault_mask"), "stale_reported": pl.get("stale_reported")}
    for k in _SORT_ID: body[k] = rep.get(k)
    if reg: body["counter_regression"] = reg
    log.emit("SIM_OBSERVATION", scenario=scenario_id, component=COMPONENT, domain="host", t_mono_ns=t, clock_source=CLOCK_SRC, payload=body)


def _emit_four_arm(log, scenario_id, rec_ev, pl, st, t, link_session):
    """Bridge-reported four_arm block -> FOUR_ARM_SNAPSHOT (SIMULATED, self-reported by the bridge, NOT verified).
    Emitted when the DISCRETE content (or the status) changes, or once per link session when the block is absent.
      - block absent (older bridge build)        -> status NOT_RECORDED, once per link session (never 'all arms idle')
      - block present but malformed/inconsistent -> status INVALID, NO values kept (raw block stays in the receipt)
      - block present and valid                  -> canonical payload; OBSERVED/STALE carry the four zones independently
    Different bridge/cell sessions are never merged: session identity is part of the content signature and a change is
    reported as a discontinuity on the event."""
    rep = pl.get("reported") or {}
    blk = rep.get("four_arm") if "four_arm" in rep else None
    if "four_arm" not in rep:
        if st.get("absent_noted") == link_session:
            return
        st["absent_noted"] = link_session
        body = {"schema": FA.SCHEMA, "layer": "telemetry_bridge_reported", "status": "NOT_RECORDED", "simulated": True, "physical": False,
                "provenance": "SIMULATED", "implies_safety_state": False, "zones": None,
                "detail": "the bridge line carries no four_arm block (legacy bridge build): per-arm state is NOT RECORDED, not idle"}
        problems = []
    else:
        body, problems = FA.from_bridge_block(blk)
    sig = (pl.get("bridge_session"), FA.signature(body))
    if st.get("fa_sig") == sig:
        return
    prev = st.get("fa_prev") or {}
    disc = []
    if body.get("cell_session") and prev.get("cell_session") and body["cell_session"] != prev["cell_session"]:
        disc.append("cell_session changed (%s -> %s): earlier and later arm states are separate segments" % (prev["cell_session"], body["cell_session"]))
    if pl.get("bridge_session") and prev.get("bridge_session") and pl["bridge_session"] != prev["bridge_session"]:
        disc.append("bridge_session changed (%s -> %s)" % (prev["bridge_session"], pl["bridge_session"]))
    st["fa_sig"] = sig
    if body.get("status") in FA.VALUE_STATUSES or body.get("status") == "NOT_RECORDED":
        st["fa_prev"] = {"cell_session": body.get("cell_session") or prev.get("cell_session"), "bridge_session": pl.get("bridge_session")}
    out = dict(body, origin="telemetry_capture", source_receipt_seq=rec_ev["seq"], bridge_session=pl.get("bridge_session"), poll_seq=pl.get("poll_seq"),
               source_label=pl.get("source_label"), link_session=link_session, reported_by="telemetry_bridge (self-reported; NOT verified)",
               reported_clock={"domain": "target", "timestamp_ms": (pl.get("reported_clock") or {}).get("timestamp_ms"), "comparable_with_host": False},
               establishes=("the bridge REPORTED this four-arm state; simulated plant, NOT physical, NOT verified, NOT a safety state"))
    if problems: out["validation_problems"] = problems[:6]
    if disc: out["discontinuity"] = disc
    log.emit("FOUR_ARM_SNAPSHOT", scenario=scenario_id, component=COMPONENT, domain="host", t_mono_ns=t, clock_source=CLOCK_SRC, payload=out)



def import_telemetry_capture(log, path, scenario_id, raw_relpath):
    """Emit events into `log`.  Returns a summary dict (also emitted as a host import observation)."""
    S = {"present": os.path.isfile(path), "accepted": 0, "rejected": [], "links": 0, "gaps": 0,
         "source_label": None, "dropped": 0, "complete": False, "reasons": [], "sha256": "", "size_bytes": 0}
    if not S["present"]:
        S["reasons"].append("telemetry capture not present")
        return S
    data = open(path, "rb").read()
    S["sha256"], S["size_bytes"] = hashlib.sha256(data).hexdigest(), len(data)
    lines = data.decode("utf-8", errors="replace").split("\n")
    hdr = None
    sorting_state = {}
    four_arm_state = {}
    last_poll = {}
    last_rx = {}
    for n, ln in enumerate(lines, 1):
        if not ln.strip():
            continue
        def rej(why): S["rejected"].append({"line": n, "reason": why})
        try:
            r = json.loads(ln)
        except ValueError:
            rej("not valid JSON"); continue
        if not isinstance(r, dict):
            rej("not an object"); continue
        k = r.get("kind")
        if k == "HEADER":
            if hdr is not None or r.get("schema") != "pgrt.telemetry.capture/1" or r.get("source_label") not in SOURCE_LABELS:
                rej("invalid or repeated header"); continue
            hdr = r
            S["source_label"], S["dropped"] = r["source_label"], int(r.get("dropped", 0)) if _int(r.get("dropped", 0)) else 0
            S["finalized"] = r.get("finalized") is True
            S["link_sessions"] = r["link_sessions"] if _int(r.get("link_sessions")) else None
            S["app_session_id"] = r.get("app_session_id") if isinstance(r.get("app_session_id"), str) else None
            S["header_rejected_lines"] = int(r["rejected_lines"]) if _int(r.get("rejected_lines")) and r["rejected_lines"] > 0 else 0
            continue
        if hdr is None:
            rej("record before header"); continue
        t = r.get("host_rx_ns")
        if not _int(t) or t < 0 or not isinstance(r.get("link_session"), str) or not r.get("link_session"):
            rej("host_rx_ns/link_session invalid"); continue
        if t < last_rx.get(r["link_session"], 0):
            rej("host receipt time went backwards within link session"); continue
        last_rx[r["link_session"]] = t
        base = {"origin": "telemetry_capture", "origin_file": raw_relpath, "origin_line": n,
                "source_label": hdr["source_label"], "link_session": r["link_session"],
                "observer": "cockpit_bridge_client", "process": "telemetry_bridge",
                "layer": "telemetry_observation", "implies_safety_state": False}
        if k == "LINK":
            if r.get("state") not in LINK_STATES:
                rej("unknown link state"); continue
            log.emit("TELEMETRY_LINK", scenario=scenario_id, component=COMPONENT, domain="host", t_mono_ns=t, clock_source=CLOCK_SRC,
                     payload=dict(base, state=r["state"], detail=str(r.get("detail", ""))[:200],
                                  establishes="observer link state only; NOT process health"))
            S["links"] += 1
        elif k == "RECEIPT":
            rep = r.get("reported")
            if not isinstance(rep, dict) or not isinstance(r.get("raw_sha256"), str):
                rej("receipt needs reported{} and raw_sha256"); continue
            sess, ps = rep.get("bridge_session"), rep.get("poll_seq")
            pl = dict(base, raw_sha256=r["raw_sha256"],
                      reported={kk: rep.get(kk) for kk in _REPORTED_KEYS if kk in rep},
                      reported_by="telemetry_bridge (self-reported; NOT verified runtime state)",
                      reported_clock={"domain": "target", "timestamp_ms": rep.get("timestamp") if _int(rep.get("timestamp")) else None,
                                      "last_valid_timestamp_ms": rep.get("last_valid_timestamp") if _int(rep.get("last_valid_timestamp")) else None,
                                      "comparable_with_host": False},
                      bridge_session=sess if isinstance(sess, str) else None,
                      poll_seq=ps if _int(ps) else None, stale_reported=bool(rep.get("stale", True)),
                      establishes="a line was received; NOT verified state, NOT liveness of other processes")
            if isinstance(sess, str) and _int(ps):
                prev = last_poll.get(sess)
                if prev is not None:
                    if ps <= prev: pl["poll_seq_anomaly"] = "non-increasing (restart or replay within session)"
                    elif ps > prev + 1: pl["poll_seq_gap"] = ps - prev - 1; S["gaps"] += 1
                last_poll[sess] = ps
            else:
                pl["identity_note"] = "bridge_session/poll_seq absent (older bridge build): gaps cannot be detected"
            rec_ev = log.emit("TELEMETRY_RECEIPT", scenario=scenario_id, component=COMPONENT, domain="host", t_mono_ns=t, clock_source=CLOCK_SRC, payload=pl)
            S["accepted"] += 1
            _emit_sorting(log, scenario_id, rec_ev, pl, sorting_state, t)
            _emit_four_arm(log, scenario_id, rec_ev, pl, four_arm_state, t, r["link_session"])
        else:
            rej("unknown record kind %r" % (k,))
    if hdr is None: S["reasons"].append("no header")
    elif not S.get("finalized"):
        S["reasons"].append("capture NOT finalized (periodic autosave only: the Cockpit was interrupted or is still running)")
    if hdr is not None and S.get("header_rejected_lines"):
        S["reasons"].append("Cockpit rejected %d unparsable bridge line(s) while recording" % S["header_rejected_lines"])
    if data and not data.endswith(b"\n"):
        S["reasons"].append("capture ends with a partial line (torn write)")
    if hdr is not None and S["accepted"] == 0 and S["links"] == 0:
        S["reasons"].append("capture contains no receipts and no link events")
    if S["rejected"]: S["reasons"].append("%d record(s) rejected" % len(S["rejected"]))
    if S["dropped"]: S["reasons"].append("capture buffer dropped %d record(s) (bounded buffer overflow)" % S["dropped"])
    if S["gaps"]: S["reasons"].append("%d poll_seq gap(s) in received stream" % S["gaps"])
    S["complete"] = not S["reasons"]
    log.emit("LIFECYCLE_IMPORT", scenario=scenario_id, component=COMPONENT, domain="host", t_mono_ns=now_ns(),
             payload={"observation": "host import of telemetry capture (NOT target collection time)", "scope": "telemetry_capture",
                      "source_file": raw_relpath, "sha256": S["sha256"], "size_bytes": S["size_bytes"],
                      "accepted": S["accepted"], "rejected": S["rejected"][:50], "links": S["links"],
                      "poll_seq_gaps": S["gaps"], "source_label": S["source_label"], "dropped": S["dropped"],
                      "finalized": bool(S.get("finalized")), "app_session_id": S.get("app_session_id"),
                      "link_sessions_declared": S.get("link_sessions"),
                      "header_rejected_lines": S.get("header_rejected_lines", 0),
                      "complete": S["complete"], "incomplete_reasons": S["reasons"], "host_import_wall_utc": _wall()})
    if not S["complete"]:
        log.emit("COLLECTION_INCOMPLETE", scenario=scenario_id, component=COMPONENT, domain="host", t_mono_ns=now_ns(),
                 payload={"scope": "telemetry_capture", "reasons": S["reasons"], "host_import_wall_utc": _wall()})
    return S

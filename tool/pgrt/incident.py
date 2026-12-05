"""Command-confirmation ledger and incident view for ONE pgrt bundle (deterministic; no model, no inference).

Answers three questions from recorded evidence only:  what was REQUESTED, what was actually RECEIVED/CONFIRMED, and what
remained UNKNOWN or is NOT ESTABLISHED.  Source: MANAGER_COMMAND_EVENT (the manager's own structured record of each command
episode), plus PLC_ADAPTER_EVENT (the cell's fail-closed facts) correlated by cmd_seq, plus the guest lifecycle layer.
Per command (manager_session, cmd_seq) the ledger assigns exactly ONE level:
  NOT_SENT        the request could not be issued (command_not_sent)
  REQUESTED       sent; no receipt, no confirmation, no timeout recorded (open or evidence missing)
  RECEIVED        SAFE_STOP only: STOP_RECEIVED receipt seen; the stop is NOT confirmed
  CONFIRMED_SIM   SAFE_STOPPED accepted for the matching sequence: the SIMULATED actuator reported stopped.  NOT physical
                  zero-motion verification
  RECEIPT_ONLY    RESUME only: RESUME_RECEIVED accepted: receipt, NOT proof that operation resumed
  UNKNOWN         the 200 ms deadline passed (or the episode was invalidated): the result is UNKNOWN; later ACKs never change it
Rejected/late/duplicate ACKs are listed against the command but never advance its level.  Every row carries event refs.
`not_established` states what the evidence cannot show.  Integrity VERIFIED means the records are intact, not that the
actions worked.
"""
import bisect, json, os

from . import four_arm as FA

LEVELS = ("NOT_SENT", "REQUESTED", "RECEIVED", "CONFIRMED_SIM", "RECEIPT_ONLY", "UNKNOWN")


def _clock_key(e):
    c = e.get("clock") if isinstance(e.get("clock"), dict) else {}
    return "%s/%s/%s" % (c.get("source"), c.get("domain"), c.get("vm_id"))


def _load_events(rundir):
    out = []
    p = os.path.join(rundir, "events", "events.jsonl")
    if os.path.isfile(p):
        with open(p, "r", encoding="utf-8") as f:
            for ln in f:
                try: e = json.loads(ln)
                except ValueError: continue
                if isinstance(e, dict): out.append(e)
    return out


def build_ledger(events):
    """events: list of schema-v2 events (any order; sorted by seq here).  Returns {rows, notes}."""
    evs = sorted((e for e in events if isinstance(e, dict) and isinstance(e.get("seq"), int)), key=lambda e: e["seq"])
    mgr = [e for e in evs if e.get("event_type") == "MANAGER_COMMAND_EVENT"]
    adapter = [e for e in evs if e.get("event_type") == "PLC_ADAPTER_EVENT"]
    rows, idx = [], {}
    def row(sess, seq, cmd):
        k = (sess, seq)
        if k not in idx:
            idx[k] = {"manager_session": sess, "cmd_seq": seq, "command": cmd, "level": "REQUESTED", "refs": [], "rejected_acks": [],
                      "adapter_events": [], "notes": [], "closed": False, "requested": None, "observed": [], "unknown": [],
                      "elapsed_ms": None, "independent_confirmation": "NOT AVAILABLE (no physical feedback source exists)",
                      "_t0": None, "_clock": None}
            rows.append(idx[k])
        return idx[k]
    for e in mgr:
        p, ref = e["payload"], {"run_id": e.get("run_id"), "seq": e["seq"]}
        what, seq, cmd, sess = p.get("what"), p.get("cmd_seq"), p.get("command"), p.get("manager_session")
        if seq is None:        # ack_malformed etc. without a usable sequence: listed as a stray fact, never attached
            rows.append({"manager_session": sess, "cmd_seq": None, "command": cmd, "level": "STRAY", "refs": [ref], "rejected_acks": [what],
                         "adapter_events": [], "notes": ["no usable sequence"], "closed": True})
            continue
        r = row(sess, seq, cmd or "?")
        r["refs"].append(ref)
        ck = _clock_key(e)
        r["observed"].append({"what": what, "ref": ref, "t_mono_ns": e.get("t_mono_ns"),
                              "ack_state": p.get("ack_state_name"), "reason": p.get("reason")})
        if what == "command_sent":
            r["command"] = cmd
            r["requested"] = {"command": cmd, "manager_session": sess, "t_mono_ns": e.get("t_mono_ns"), "ref": ref,
                              "ack_timeout_ms": p.get("ack_timeout_ms"), "clock": ck}
            r["_t0"], r["_clock"] = e.get("t_mono_ns"), ck
        elif what == "command_not_sent":
            r["level"], r["closed"] = "NOT_SENT", True
            r["notes"].append(p.get("reason") or "not sent")
        elif what == "stop_received_receipt":
            if not r["closed"] and r["level"] == "REQUESTED": r["level"] = "RECEIVED"
        elif what == "ack_completed_episode":
            if r["closed"]:
                r["rejected_acks"].append("%s after the episode closed (ignored)" % what)
            elif p.get("ack_state") == 2 and cmd == "SAFE_STOP":
                r["level"], r["closed"] = "CONFIRMED_SIM", True
            elif p.get("ack_state") == 3 and cmd == "RESUME":
                r["level"], r["closed"] = "RECEIPT_ONLY", True
            else:
                r["notes"].append("completion with unexpected ack_state=%s (not classified as confirmed)" % p.get("ack_state"))
        elif what == "reset_finalized_by_resume_receipt":
            if not r["closed"]: r["level"], r["closed"] = "RECEIPT_ONLY", True
        elif what in ("command_timeout_unknown", "episode_invalidated_receiver"):
            if not r["closed"]:
                r["level"], r["closed"] = "UNKNOWN", True
                if p.get("reason"): r["notes"].append(p["reason"])
        elif what in ("ack_wrong_sequence", "ack_rejected", "ack_ignored_no_pending", "ack_malformed"):
            r["rejected_acks"].append(what)
        elif what == "reassert_stop_after_rejected_reset":
            # Component 5 / owner decision A.  This is a NOTE about the SAFE_STOP episode it belongs to: the manager
            # answered a failed RESUME with exactly one fresh SAFE_STOP.  It changes NO level and closes NOTHING: the
            # reasserted stop is still only a REQUEST until a correlated SAFE_STOPPED arrives, and a failed RESUME stays
            # UNKNOWN on its own row.  A zero-motion claim is never made here (see not_established()).
            r["notes"].append("reassertion of SAFE_STOP for a failed RESUME (owner decision A, one-shot): a REQUEST only, "
                              "not a confirmation; the failed RESUME keeps its own UNKNOWN row")
    from .cell_import import UNCORRELATED_WHAT
    for e in adapter:
        p = e["payload"]
        if p.get("what") in UNCORRELATED_WHAT: continue     # not about one manager command (cmd_seq 0 / session / four-arm facts)
        for r in rows:
            if r.get("cmd_seq") == p.get("cmd_seq") and r["level"] != "STRAY":
                r["adapter_events"].append("%s (%s)" % (p.get("what"), p.get("provenance")))
                r["refs"].append({"run_id": e.get("run_id"), "seq": e["seq"]})
    close_whats = ("ack_completed_episode", "reset_finalized_by_resume_receipt", "command_timeout_unknown", "episode_invalidated_receiver")
    for e in mgr:
        p = e["payload"]
        k = (p.get("manager_session"), p.get("cmd_seq"))
        r = idx.get(k)
        if r and p.get("what") in close_whats and r["_t0"] is not None and isinstance(e.get("t_mono_ns"), int) and r["_clock"] == _clock_key(e) and r["elapsed_ms"] is None:
            r["elapsed_ms"] = round((e["t_mono_ns"] - r["_t0"]) / 1e6, 3)     # same session, same clock: valid
    for r in rows:
        r.pop("closed", None); r.pop("_t0", None); r.pop("_clock", None)
        if r.get("level") == "STRAY": continue
        if r["requested"] is None: r["unknown"].append("the REQUEST itself was not recorded (no command_sent): the command's origin is unknown")
        if r["level"] == "REQUESTED": r["unknown"].append("no receipt, confirmation or timeout recorded: the outcome is UNKNOWN (episode open or evidence missing)")
        if r["level"] == "RECEIVED": r["unknown"].append("only a receipt: whether the stop completed is UNKNOWN")
        if r["level"] == "UNKNOWN": r["unknown"].append("deadline passed without a matching SAFE_STOPPED/RESUME_RECEIVED: actuator state UNKNOWN; later ACKs do not change this")
        if any(o.get("t_mono_ns") is None for o in r["observed"]): r["unknown"].append("an observation has no target timestamp (clock unavailable)")
    notes = []
    if not mgr:
        notes.append("no MANAGER_COMMAND_EVENT in this bundle: command confirmation CANNOT be reconstructed (not 'nothing happened')")
    return {"rows": rows, "notes": notes}


def not_established(rows):
    n = ["Physical motion stopped: a simulated SAFE_STOPPED is the SIMULATED actuator's own report, never physical zero-motion verification.",
         "That any request was acted on unless a matching SAFE_STOPPED is recorded; STOP_RECEIVED is a receipt only.",
         "That operation resumed after RESUME: RESUME_RECEIVED is a receipt only.",
         "Anything about intervals between events recorded on different clocks or in different sessions.",
         "That the manager's and the controller's latches agree: no synchronization is assumed; each is reported separately.",
         "A root cause: this view lists recorded facts and unknowns only."]
    if any(r["level"] == "UNKNOWN" for r in rows):
        n.append("The outcome of every UNKNOWN command: a late ACK does not retroactively confirm an expired episode.")
    return n


def _segments(evs, types, key):
    seg = {}
    for e in evs:
        if e.get("event_type") not in types: continue
        sess = (e.get("payload") or {}).get(key)
        g = seg.setdefault(sess, {"session": sess, "clock": _clock_key(e), "first_event_seq": e["seq"], "last_event_seq": e["seq"],
                                   "t_first_ns": e.get("t_mono_ns"), "t_last_ns": e.get("t_mono_ns"), "events": 0, "run_refs": set()})
        g["last_event_seq"] = e["seq"]; g["events"] += 1
        if isinstance(e.get("t_mono_ns"), int): g["t_last_ns"] = e["t_mono_ns"]
        rr = (e.get("payload") or {}).get("run_ref")
        g["run_refs"].add(rr)
    out = sorted(seg.values(), key=lambda g: g["first_event_seq"])
    for g in out: g["run_refs"] = sorted(str(x) for x in g["run_refs"])
    return out



# ---------------------------------------------------------------------------------------------------------------------
# Four-arm cell, recovery, PLC-interface stages, replay frames and the operator investigation summary.
# Every block below is derived ONLY from recorded events (no log-text parsing, no inference of safety state, no
# cross-clock arithmetic).  Anything the evidence does not carry is reported as NOT_RECORDED, never filled in.
# ---------------------------------------------------------------------------------------------------------------------
FOUR_ARM_CELL = {
    "cell": "four-arm storage / sorting cell (one robot and one AMR per zone)",
    "zones": [{"zone": "ZONE_R", "label": "RED", "arm": "zone robot 0"}, {"zone": "ZONE_B", "label": "BLUE", "arm": "zone robot 1"},
              {"zone": "ZONE_G", "label": "GREEN", "arm": "zone robot 2"}, {"zone": "ZONE_Y", "label": "YELLOW", "arm": "zone robot 3"}],
    "authoritative_production_model": "src/sorting_pipeline.h (C: per-zone lane, robot step r_step[z], AMR state amr_state[z])",
    "presentation_replica": "godot/scenes/sorting_model.gd + sorting_cell_3d.gd (deterministic replica; C/GD parity is checked by headless_sorting_c_gd_trace)",
    "evidence_wire_limit": "LEGACY lines/bundles carry ONE scalar sorting_step (first non-idle robot): for them per-zone state is NOT RECORDED and is "
                           "never reconstructed from that scalar.  The owner-authorised d13-four-arm/2 extension (query type 3, additive; the legacy "
                           "snapshot is unchanged) carries each arm's own step, hand package, AMR state, lane/cargo depth and counters; where a bundle "
                           "holds FOUR_ARM_SNAPSHOT events the four independent arm states are recorded, otherwise they are NOT_RECORDED.",
    "state_sources": {
        "native_simulated_plant": "src/sorting_pipeline.h inside virtual_cell: the ONLY authoritative per-arm state in every QNX-simulation / bundle mode",
        "plc_adapter_observation": "the native state as delivered through plca READ_STATUS (SIMULATED provenance); FOUR_ARM_SNAPSHOT layer plc_adapter_cell",
        "bridge_reported": "the same state re-reported by telemetry_bridge and received by the Cockpit; FOUR_ARM_SNAPSHOT layer telemetry_bridge_reported (self-reported, not verified)",
        "godot_rendered_replica": "godot/scenes/sorting_model.gd + sorting_cell_3d.gd: a deterministic PRESENTATION replica for offline/fixture views only; it never writes into, overrides or is recorded as any of the sources above",
        "physical_hardware": "NONE exists; any record claiming it is rejected as unsupported"},
    "destination_to_zone_mapping": "NOT ASSERTED: package_destination is reported as a station label; evidence does not state which zone robot handled it",
}

_REC_FIELDS = ("what", "fault_seq", "reason", "protective_state")


def _P(e):
    return e.get("payload") if isinstance(e.get("payload"), dict) else {}


def _rf(e):
    p = _P(e)
    return {"source": e.get("event_type"), "what": p.get("what"), "session": p.get("manager_session") or p.get("controller_session"),
            "fault_seq": p.get("fault_seq"), "cmd_seq": p.get("cmd_seq"), "t_mono_ns": e.get("t_mono_ns"), "clock": _clock_key(e),
            "ref": {"run_id": e.get("run_id"), "seq": e.get("seq")}}


def build_plant(evs, four_arm=None):
    """SIMULATED four-arm plant facts as REPORTED by the telemetry bridge (latest-value sampling; not a trace).
    Per-zone/arm state is NOT derived from the scalar sorting_step: it comes only from the four_arm_cell block."""
    sims = [e for e in evs if e.get("event_type") == "SIM_OBSERVATION"]
    dests, steps, colors = [], [], []
    for e in sims:
        p = _P(e)
        for lst, k in ((dests, "package_destination"), (steps, "sorting_step"), (colors, "package_color")):
            v = p.get(k)
            if v is not None and v not in lst: lst.append(v)
    last = _P(sims[-1]) if sims else {}
    fault_steps = [x for x in steps if x in ("PROCESS_FAULT", "SAFE_STOPPED")]
    return {"observations": len(sims), "origin": "SIMULATED (virtual_cell sorting pipeline via telemetry_bridge); physical=false",
            "distinct_steps_reported": steps[:40], "destinations_reported": dests, "colors_reported": colors,
            "last_reported": {k: last.get(k) for k in ("sorting_step", "package_id", "package_color", "package_destination", "plc_state",
                                                       "completed_cycles", "plc_fault_mask", "counters")} if sims else None,
            "fault_steps_reported": fault_steps,
            "per_zone_state": (four_arm or {}).get("state", "NOT_RECORDED"), "per_arm_position": "NOT_RECORDED", "arm_motion": "NOT_RECORDED",
            "per_zone_source": "four_arm_cell (d13-four-arm/2 FOUR_ARM_SNAPSHOT records)" if (four_arm or {}).get("records") else "none recorded",
            "plant_state_at_fault": "NOT ESTABLISHED: plant observations are on the cockpit clock, protective events on the target clock; the two are never compared",
            "cell": FOUR_ARM_CELL}



# ---------------------------------------------------------------------------------------------------------------------
# four_arm_cell: independent RED/BLUE/GREEN/YELLOW arm/zone state from FOUR_ARM_SNAPSHOT events (recorded facts only).
# ---------------------------------------------------------------------------------------------------------------------
_FA_FIELDS = ("step", "hand_package_id", "amr_state", "amr_cargo", "lane_len", "delivered", "amr_total_loaded", "amr_docks", "lane_ids", "cargo_ids")
# timers are carried to the Digital Twin contract (display only); they are NOT part of the transition/signature fields
_FA_REPLAY_FIELDS = _FA_FIELDS + ("step_ms", "amr_ms")
_FA_STATE_BY_STATUS = {"STALE": "STATE_STALE", "INVALID": "STATE_INVALID", "UNSUPPORTED_LEGACY_CELL": "STATE_UNAVAILABLE",
                       "UNAVAILABLE_SOURCE": "STATE_UNAVAILABLE", "QUERY_FAILED": "STATE_UNAVAILABLE", "NOT_POLLED": "STATE_UNAVAILABLE",
                       "NOT_RECORDED": "NOT_RECORDED"}


def _fa_compact(pl):
    zs = pl.get("zones") if isinstance(pl.get("zones"), list) else None
    return {"status": pl.get("status"), "layer": pl.get("layer"), "cell_session": pl.get("cell_session"), "snapshot_rev": pl.get("snapshot_rev"),
            "complete": pl.get("complete"), "plant_stopped": pl.get("plant_stopped"), "dws_step": pl.get("dws_step"),
            "observed_ms": pl.get("observed_ms"), "plant_clock_ms": pl.get("plant_clock_ms"), "emit_reason": pl.get("emit_reason"),
            "detail": pl.get("detail"), "stale": pl.get("status") == "STALE",
            "provenance": "SIMULATED", "physical": False,
            # same-snapshot legacy-compatible scalars + the revision-based comparison verdict (never a cross-revision comparison)
            "legacy_scalar": pl.get("legacy_scalar") if isinstance(pl.get("legacy_scalar"), dict) else None,
            "legacy_consistency": FA.legacy_consistency(pl),
            "toplevel_legacy_binding": pl.get("toplevel_legacy_binding"),
            "zones": [{k: z.get(k) for k in ("zone", "arm", "validity") + _FA_REPLAY_FIELDS} if isinstance(z, dict) else None for z in zs] if zs else None}


def build_four_arm_cell(evs, rep, ledger_rows):
    fa = [e for e in evs if e.get("event_type") == "FOUR_ARM_SNAPSHOT"]
    ref = lambda e: {"run_id": e.get("run_id"), "seq": e["seq"]}
    out = {"schema": FA.SCHEMA, "model": FOUR_ARM_CELL, "records": len(fa),
           "evidence_class": {"integrity": rep.get("status"), "grade": rep.get("grade"), "tier_claim": rep.get("tier_claim"),
                              "currency": "RECORDED BUNDLE: a historical record of what was captured, not the live plant",
                              "provenance": "SIMULATED (native C plant model through the SIMULATED PLC adapter); physical=false",
                              "meaning": "integrity VERIFIED = the records are intact; not that the arms moved as shown, and never physical verification"},
           "condition_counts": {}, "sources": [], "discontinuities": [], "transitions_truncated": False}
    for e in fa:
        k = "%s/%s" % ((e["payload"]).get("layer"), (e["payload"]).get("status"))
        out["condition_counts"][k] = out["condition_counts"].get(k, 0) + 1
    arms = [{"zone": FA.ZONES[i], "arm": i, "physical": False, "provenance": "SIMULATED", "state": "NOT_RECORDED", "layer": None,
             "last_observed": None, "latest_record_condition": None, "observations": 0, "transitions": []} for i in range(4)]
    out["arms"] = arms
    if not fa:
        out.update(state="NOT_RECORDED", snapshot_complete=None, latest=None, correlation=[],
                   note="no FOUR_ARM_SNAPSHOT in this bundle: the per-arm state of RED/BLUE/GREEN/YELLOW is NOT RECORDED (not idle, not unchanged)")
        return out
    layers = {}
    for e in fa: layers.setdefault((e["payload"]).get("layer"), []).append(e)
    primary = "plc_adapter_cell" if "plc_adapter_cell" in layers else sorted(layers)[0]
    out["primary_layer"] = primary
    # sources / session segments per layer (sessions are never merged)
    for layer, es in sorted(layers.items(), key=lambda kv: str(kv[0])):
        seg = {}
        for e in es:
            pl = e["payload"]
            key = pl.get("cell_session") or "(no session)"
            g = seg.setdefault(key, {"layer": layer, "cell_session": pl.get("cell_session"), "records": 0, "first_ref": ref(e), "last_ref": ref(e),
                                     "clock": _clock_key(e), "run_refs": set(), "provenance": "SIMULATED"})
            g["records"] += 1; g["last_ref"] = ref(e); g["run_refs"].add(pl.get("run_ref"))
        segs = list(seg.values())
        for g in segs: g["run_refs"] = sorted(str(x) for x in g["run_refs"])
        out["sources"] += segs
        real = [g for g in segs if g["cell_session"]]
        if len(real) > 1:
            out["discontinuities"].append({"layer": layer, "kind": "CELL_SESSION_CHANGED", "sessions": [g["cell_session"] for g in real],
                                           "meaning": "separate segments: arm states before/after are NOT merged and nothing is inferred across the boundary"})
        for e in es:
            for d in ((e["payload"]).get("discontinuity") or [])[:3]:
                out["discontinuities"].append({"layer": layer, "kind": "REPORTED_BY_IMPORTER", "detail": d, "ref": ref(e)})
    latest = layers[primary][-1]
    lpl = latest["payload"]
    out["latest"] = {"ref": ref(latest), "status": lpl.get("status"), "detail": lpl.get("detail"), "layer": primary, "clock": _clock_key(latest),
                     "t_mono_ns": latest.get("t_mono_ns"), "legacy_consistency": FA.legacy_consistency(lpl)}
    # legacy scalar view vs arms: judged per record, only within ONE snapshot revision (never across revisions)
    cons_count = {}
    for e in layers[primary]:
        c = FA.legacy_consistency(e["payload"])["status"]
        cons_count[c] = cons_count.get(c, 0) + 1
    out["legacy_consistency_counts"] = cons_count
    valued = [e for e in layers[primary] if (e["payload"]).get("status") in ("OBSERVED", "STALE") and isinstance(e["payload"].get("zones"), list)]
    lv = valued[-1] if valued else None
    if lpl.get("status") == "OBSERVED":
        out["state"] = "SNAPSHOT_OBSERVED" if lpl.get("complete") is True else "SNAPSHOT_INCOMPLETE"
    else:
        out["state"] = _FA_STATE_BY_STATUS.get(lpl.get("status"), "STATE_UNAVAILABLE")
    out["snapshot_complete"] = (lv["payload"].get("complete") if lv else None)
    if out["discontinuities"] and out["state"] in ("SNAPSHOT_OBSERVED", "SNAPSHOT_INCOMPLETE"):
        out["state_qualifier"] = "SOURCE_SESSION_DISCONTINUITY (earlier segment(s) exist; see discontinuities)"
    # per-arm last observed value + recorded transitions (differences between two RECORDED snapshots only; nothing interpolated)
    cap = 200
    for i, arm in enumerate(arms):
        arm["layer"] = primary
        arm["observations"] = sum(1 for e in valued if isinstance(e["payload"]["zones"][i], dict) and e["payload"]["zones"][i].get("validity") == "OBSERVED")
        arm["latest_record_condition"] = lpl.get("status")
        if lv is not None:
            z = lv["payload"]["zones"][i]
            if isinstance(z, dict):
                arm["last_observed"] = dict({k: z.get(k) for k in ("zone", "arm", "validity") + _FA_FIELDS}, ref=ref(lv), cell_session=lv["payload"].get("cell_session"),
                                            snapshot_rev=lv["payload"].get("snapshot_rev"), clock=_clock_key(lv), t_mono_ns=lv.get("t_mono_ns"),
                                            observed_ms=lv["payload"].get("observed_ms"), plant_clock_ms=lv["payload"].get("plant_clock_ms"),
                                            snapshot_complete=lv["payload"].get("complete"), stale=lv["payload"].get("status") == "STALE",
                                            provenance="SIMULATED", physical=False)
                v = z.get("validity")
                arm["state"] = ("STALE" if (v == "OBSERVED" and lv["payload"].get("status") == "STALE") else v) if v else "NOT_RECORDED"
        if lpl.get("status") != "OBSERVED" and arm["state"] in ("OBSERVED", "STALE"):
            arm["state"] = _FA_STATE_BY_STATUS.get(lpl.get("status"), "STATE_UNAVAILABLE")
            arm["superseded_by_latest_record"] = ref(latest)          # the last valid values are shown only as last-known
        for a, b in zip(valued, valued[1:]):
            if a["payload"].get("cell_session") != b["payload"].get("cell_session"): continue
            za, zb = a["payload"]["zones"][i], b["payload"]["zones"][i]
            if not (isinstance(za, dict) and isinstance(zb, dict)): continue
            if za.get("validity") != zb.get("validity"):
                arm["transitions"].append({"field": "validity", "from": za.get("validity"), "to": zb.get("validity"), "from_ref": ref(a), "to_ref": ref(b)})
                continue
            if za.get("validity") != "OBSERVED": continue
            for k in _FA_FIELDS:
                if za.get(k) != zb.get(k):
                    if len(arm["transitions"]) >= cap: out["transitions_truncated"] = True; break
                    ra, rb = a["payload"].get("snapshot_rev"), b["payload"].get("snapshot_rev")
                    arm["transitions"].append({"field": k, "from": za.get(k), "to": zb.get(k), "from_ref": ref(a), "to_ref": ref(b),
                                               "cell_session": b["payload"].get("cell_session"), "t_mono_ns": b.get("t_mono_ns"), "clock": _clock_key(b),
                                               "snapshot_rev_from": ra, "snapshot_rev_to": rb,
                                               "meaning": "difference between two RECORDED snapshots; unrecorded intermediate states may exist"})
    # correlation with manager/controller/command events: ONLY where the clocks are the same clock (ordering valid there)
    snaps = {}
    for e in valued:
        if layers.get(primary) is not None and isinstance(e.get("t_mono_ns"), int):
            snaps.setdefault(_clock_key(e), []).append(e)
    for k in snaps: snaps[k].sort(key=lambda x: (x["t_mono_ns"], x["seq"]))
    arm_steps = lambda e: {z.get("zone"): z.get("step") for z in e["payload"]["zones"] if isinstance(z, dict)}
    corr = []
    for e in evs:
        if e.get("event_type") not in ("MANAGER_COMMAND_EVENT", "MANAGER_PROTECTION_EVENT", "CONTROLLER_EVENT", "PLC_ADAPTER_EVENT"): continue
        p = _P(e)
        if e.get("event_type") == "MANAGER_COMMAND_EVENT" and p.get("what") not in ("command_sent", "ack_completed_episode", "command_timeout_unknown", "reset_finalized_by_resume_receipt"): continue
        row = {"event": e.get("event_type"), "what": p.get("what"), "cmd_seq": p.get("cmd_seq"), "fault_seq": p.get("fault_seq"),
               "session": p.get("manager_session") or p.get("controller_session"), "clock": _clock_key(e), "ref": ref(e), "before": None, "after": None}
        ck, t = _clock_key(e), e.get("t_mono_ns")
        lst = snaps.get(ck)
        if not lst or not isinstance(t, int):
            row["basis"] = "NOT_ESTABLISHED: no four-arm snapshot on the same clock (cross-clock ordering is refused)" if not lst else "NOT_ESTABLISHED: event has no timestamp"
        else:
            ts = [x["t_mono_ns"] for x in lst]
            j = bisect.bisect_right(ts, t)
            def side(x):
                return {"ref": ref(x), "snapshot_rev": x["payload"].get("snapshot_rev"), "cell_session": x["payload"].get("cell_session"),
                        "delta_ms": round((x["t_mono_ns"] - t) / 1e6, 3), "plant_stopped": x["payload"].get("plant_stopped"), "arm_steps": arm_steps(x)}
            if j > 0: row["before"] = side(lst[j - 1])
            if j < len(lst): row["after"] = side(lst[j])
            row["basis"] = "same clock (%s): ordering valid; correlation is not causation, and states between records are NOT recorded" % ck
        corr.append(row)
        if len(corr) >= 60: break
    out["correlation"] = corr
    out["meaning"] = ("Each arm/zone is recorded independently with its own step, hand package, AMR state, lane/cargo depth and counters.  Values are SIMULATED "
                      "plant state; they are not physical observations and a recorded step is not proof of motion.  A transition is a difference between two "
                      "recorded snapshots; no motion is interpolated and no missing transition is synthesised.")
    return out


_STAGES = (
    ("fault_condition_clear_observed", "Fault condition observed clear (an observation, not a reset)", {"CONTROLLER_EVENT": ("condition_clear_observed_latch_kept",), "MANAGER_PROTECTION_EVENT": ("clear_observed_state_unchanged",)}),
    ("controller_latch_retained", "Controller local latch retained after the condition cleared", {"CONTROLLER_EVENT": ("condition_clear_observed_latch_kept",)}),
    ("controller_latch_released", "Controller local latch released (recovery confirmed by the controller)", {"CONTROLLER_EVENT": ("recovery_confirmed_latch_released",)}),
    ("protect_accepted", "PROTECT accepted by the manager (authoritative latch set)", {"MANAGER_PROTECTION_EVENT": ("protect_accepted_safe_state_active",)}),
    ("protect_rejected_or_ignored", "PROTECT rejected / duplicate / malformed", {"MANAGER_PROTECTION_EVENT": ("protect_stale_rejected", "protect_duplicate_ignored", "protect_malformed_ignored")}),
    ("clear_decision", "CLEAR handled by the manager", {"MANAGER_PROTECTION_EVENT": ("clear_observed_state_unchanged", "clear_ignored")}),
    ("reset_decision", "RESET handled by the manager", {"MANAGER_PROTECTION_EVENT": ("reset_requested", "reset_noop_already_normal", "reset_ignored_previous_pending", "reset_accepted_awaiting_resume_receipt",
                                                                                  "reset_rejected_resume_not_delivered", "reset_rejected_condition_not_observed_clear", "reset_pending_cancelled_by_newer_protect",
                                                                                  # component 5 / owner decision A: a RESET refused because a reasserted SAFE_STOP is still
                                                                                  # awaiting its ACK.  It IS a recorded decision, so leaving it out made this stage report
                                                                                  # NOT_RECORDED and hid a real refusal.
                                                                                  "reset_rejected_reassert_pending")}),
    ("manager_restart", "Manager restart (new session; latch NOT inherited; not proof the fault is gone)", {"MANAGER_PROTECTION_EVENT": ("manager_started_latch_not_inherited",)}),
    ("safe_stop_reasserted", "SAFE_STOP re-asserted by the manager for a failed RESUME (component 5, owner decision A)",
     {"MANAGER_COMMAND_EVENT": ("reassert_stop_after_rejected_reset",)}),
    ("controller_reannounce", "Controller (re)start / heartbeat session change / episode re-assertion", {"CONTROLLER_EVENT": ("controller_started", "heartbeat_session_anchored", "heartbeat_session_changed", "manager_lost_episode_reasserted")}),
)


def build_recovery(evs, ledger_rows):
    """Recovery observations, each kept separate.  Status is OBSERVED or NOT_RECORDED, never 'recovered'."""
    out = []
    for sid, label, spec in _STAGES:
        hits = [_rf(e) for e in evs if e.get("event_type") in spec and _P(e).get("what") in spec[e["event_type"]]]
        out.append({"stage": sid, "label": label, "status": "OBSERVED" if hits else "NOT_RECORDED", "events": hits[:50], "count": len(hits)})
    resume = [r for r in ledger_rows if r.get("command") == "RESUME" and r.get("level") != "STRAY"]
    stop = [r for r in ledger_rows if r.get("command") == "SAFE_STOP" and r.get("level") != "STRAY"]
    def ledger_stage(sid, label, rows, ok, meaning):
        hit = [r for r in rows if ok(r)]
        out.append({"stage": sid, "label": label, "status": "OBSERVED" if hit else "NOT_RECORDED", "count": len(hit), "meaning": meaning,
                    "events": [{"cmd_seq": r["cmd_seq"], "manager_session": r["manager_session"], "level": r["level"], "refs": r["refs"][:6]} for r in hit[:50]]})
    ledger_stage("resume_requested", "RESUME requested by the manager", resume, lambda r: r.get("requested") is not None,
                 "a request only; whether it was authorized is not decided by this view")
    ledger_stage("resume_receipt", "RESUME_RECEIVED accepted for the matching sequence", resume, lambda r: r["level"] == "RECEIPT_ONLY",
                 "RECEIPT ONLY: not proof that operation resumed")
    ledger_stage("actuator_response_simulated", "SAFE_STOPPED accepted from the SIMULATED actuator", stop, lambda r: r["level"] == "CONFIRMED_SIM",
                 "SIMULATED confirmation: not physical zero-motion verification")
    unk = [r for r in ledger_rows if r.get("level") in ("UNKNOWN", "REQUESTED", "RECEIVED")]
    out.append({"stage": "unknown_state", "label": "Commands whose outcome is UNKNOWN / open / receipt-only", "status": "OBSERVED" if unk else "NOT_RECORDED", "count": len(unk),
                "events": [{"command": r["command"], "cmd_seq": r["cmd_seq"], "manager_session": r["manager_session"], "level": r["level"]} for r in unk[:50]],
                "meaning": "OBSERVED here means: unknown outcomes ARE present"})
    seen = {s["stage"] for s in out if s["status"] == "OBSERVED"}
    needed = ("fault_condition_clear_observed", "controller_latch_released", "reset_decision", "resume_receipt")
    missing = [n for n in needed if n not in seen]
    return {"stages": out, "missing_for_end_to_end_chain": missing,
            "complete_chain_recorded": not missing,
            "meaning": "Each stage is a separate recorded fact.  The manager's and the controller's latches are never assumed synchronized; a manager restart "
                       "is never read as the fault having disappeared; no automatic resume after heartbeat loss is asserted or inferred; a recorded chain is "
                       "not a statement that the machine is safe to run."}


def build_plc_interface(evs, ledger_rows, health, adev):
    provs = sorted({(_P(e).get("provenance")) for e in health + adev if _P(e).get("provenance")})
    req = sum(1 for r in ledger_rows if r.get("requested") is not None)
    conf_sim = sum(1 for r in ledger_rows if r.get("level") == "CONFIRMED_SIM")
    unknown = sum(1 for r in ledger_rows if r.get("level") == "UNKNOWN")
    obs = sum(1 for e in evs if e.get("event_type") == "SIM_OBSERVATION")
    fa_cell = [e for e in evs if e.get("event_type") == "FOUR_ARM_SNAPSHOT" and _P(e).get("layer") == "plc_adapter_cell"]
    cnt = lambda *names: sum(1 for e in adev if _P(e).get("what") in names)
    def st(n, rec="RECORDED"): return rec if n else "NOT_RECORDED"
    rx_valid = cnt("stop_command_received_valid", "resume_command_received_valid")
    acc = cnt("resume_accepted_by_plc_model"); ref_ = cnt("resume_refused_by_plc_model", "command_rejected_malformed")
    applied = cnt("stop_applied_simulated_model_observed_stopped", "resume_applied_simulated_model_observed_not_stopped")
    not_applied = cnt("stop_not_applied_model_not_stopped", "resume_not_applied_simulated_model")
    unavail = cnt("four_arm_snapshot_adapter_unavailable", "four_arm_not_provided_by_backend", "four_arm_snapshot_rejected_invalid")
    failclosed = cnt("stop_obligation_voided_session_lost", "ack_dropped_session_changed", "ack_send_failed", "ack_withheld_stop_not_confirmed", "resume_failed_closed")
    sess = cnt("ack_session_established")
    stages = [
        {"stage": "snapshot_produced_and_accepted_by_adapter", "status": st(len(fa_cell), "RECORDED_SIMULATED"), "count": len(fa_cell),
         "source": "FOUR_ARM_SNAPSHOT (plc_adapter_cell): a record exists ONLY if the adapter delivered a valid, correlated, SIMULATED READ_STATUS and the cell self-validated the snapshot"},
        {"stage": "snapshot_not_delivered", "status": st(unavail), "count": unavail, "source": "PLC_ADAPTER_EVENT four_arm_* (adapter unavailable / not provided / rejected as invalid)"},
        {"stage": "command_requested", "status": st(req), "count": req, "source": "manager (MANAGER_COMMAND_EVENT command_sent)"},
        {"stage": "command_received_and_wire_validated", "status": st(rx_valid, "RECORDED_SIMULATED"), "count": rx_valid,
         "source": "virtual_cell: pulse unpacked by prt_cell_unpack (receipt + wire validation only; not execution)"},
        {"stage": "command_accepted_by_adapter", "status": st(acc, "RECORDED_SIMULATED"), "count": acc,
         "source": "RESUME handed through the adapter and accepted by the PLC model (accepted is NOT applied); SAFE_STOP is applied directly to the model and has no accept step"},
        {"stage": "command_rejected_or_refused", "status": st(ref_), "count": ref_, "source": "PLC model refusal of RESUME, or a malformed command wire value"},
        {"stage": "command_applied_to_plant", "status": st(applied, "RECORDED_SIMULATED"), "count": applied,
         "source": "virtual_cell observed the SIMULATED model state change after the command (stopped / left STOPPED); not physical, not proof of motion or zero motion"},
        {"stage": "command_not_applied", "status": st(not_applied), "count": not_applied, "source": "virtual_cell observed the model did NOT reach the commanded state"},
        {"stage": "state_observed", "status": "RECORDED_SIMULATED" if (obs or fa_cell) else "NOT_RECORDED", "count": obs + len(fa_cell),
         "source": "bridge-reported sorting state and cell-recorded four-arm snapshots (SIMULATED)"},
        {"stage": "state_confirmed", "status": st(conf_sim, "RECORDED_SIMULATED"), "count": conf_sim, "source": "SAFE_STOPPED from the simulated actuator; never physical"},
        {"stage": "timeout_or_unknown_result", "status": st(unknown), "count": unknown, "source": "manager ledger: deadline passed -> UNKNOWN"},
        {"stage": "adapter_unavailable_or_comm_failure", "status": st(failclosed + unavail), "count": failclosed + unavail, "source": "PLC_ADAPTER_EVENT fail-closed / unavailable facts"},
        {"stage": "adapter_session_change", "status": st(sess), "count": sess, "source": "PLC_ADAPTER_EVENT ack_session_established (ACK-channel session; see health.ack_session)"}]
    return {"adapter_provenance_recorded": provs, "stages": stages,
            "physical_adapter": "stub only (plca connect() fails with PLCA_ERR_NOT_IMPLEMENTED); no physical PLC communication exists in source",
            "physical_hardware_evidence": "NONE in the project; docs/PLC_TECHNOLOGY_DECISION.md names Siemens S7 / PCS 7 V9 as a SELECTION only, implementation BLOCKED, no device tested",
            "physical_provenance_claimed": "PHYSICAL" in provs,
            "physical_provenance_note": ("a record claims PHYSICAL provenance but no physical adapter exists in source: treat as UNSUPPORTED" if "PHYSICAL" in provs else "no record claims physical provenance")}


_REPLAY_TYPES = ("MANAGER_COMMAND_EVENT", "MANAGER_PROTECTION_EVENT", "CONTROLLER_EVENT", "PLC_ADAPTER_EVENT", "SIM_OBSERVATION", "TELEMETRY_LINK", "FOUR_ARM_SNAPSHOT")


def build_replay(evs, unknown_missing, max_frames=5000, rep=None):
    """Frames for the Digital Twin: ONLY recorded facts, in bundle order, with explicit clock/session boundaries.
    Bundle order is append order; it is NOT a cross-clock time order.  No arm position, motion or actuator state is synthesized."""
    frames, prev_key, prev_sess = [], None, None
    segment = 0
    for e in evs:
        if e.get("event_type") not in _REPLAY_TYPES: continue
        p, key = _P(e), _clock_key(e)
        sess = p.get("manager_session") or p.get("controller_session") or p.get("cell_session") or p.get("bridge_session") or p.get("link_session")
        if frames and (key != prev_key or (sess is not None and prev_sess is not None and sess != prev_sess)):
            segment += 1
            frames.append({"kind": "BOUNDARY", "reason": "clock domain changed" if key != prev_key else "session changed",
                           "from": {"clock": prev_key, "session": prev_sess}, "to": {"clock": key, "session": sess},
                           "segment": segment, "frame_id": len(frames),
                           "meaning": "intervals across this boundary are NOT established; the Digital Twin must not carry arm state across it as one stream"})
        fr = {"kind": "EVENT", "event_type": e.get("event_type"), "what": p.get("what") or p.get("state") or p.get("observation"),
              "clock": key, "t_mono_ns": e.get("t_mono_ns"), "session": sess, "cmd_seq": p.get("cmd_seq"), "fault_seq": p.get("fault_seq"),
              "simulated": bool(p.get("simulated")) or e.get("event_type") == "SIM_OBSERVATION" or p.get("provenance") == "SIMULATED",
              "ref": {"run_id": e.get("run_id"), "seq": e.get("seq")}, "segment": segment, "frame_id": len(frames)}
        if e.get("event_type") == "FOUR_ARM_SNAPSHOT":
            fr["simulated"], fr["layer"] = True, p.get("layer")
            fr["four_arm"] = _fa_compact(p)
            fr["four_arm_note"] = ("a RECORDED snapshot of all four arms (simulated plant); the Digital Twin applies it as-is and holds it until the next recorded "
                                   "snapshot: nothing between records is interpolated, no motion frame is created for unrecorded time")
        if e.get("event_type") == "SIM_OBSERVATION":
            fr["plant"] = {k: p.get(k) for k in ("sorting_step", "package_id", "package_color", "package_destination")}
            fr["plant_note"] = "reported simulated state; arm positions and motion were NOT recorded"
        if e.get("t_mono_ns") is None: fr["time"] = "MISSING (clock unavailable)"
        frames.append(fr)
        prev_key, prev_sess = key, (sess if sess is not None else prev_sess)
        if len(frames) >= max_frames: break
    # Incident navigation anchors: every recorded protective/controller/command/adapter event frame, with the nearest recorded four-arm
    # frame before/after it INSIDE THE SAME SEGMENT (a boundary in between => NOT_ESTABLISHED).  The affected arm is never asserted.
    fa_idx = [i for i, f in enumerate(frames) if f.get("kind") == "EVENT" and f.get("four_arm")]
    anchors = []
    for i, f in enumerate(frames):
        if f.get("kind") != "EVENT" or f.get("event_type") in ("FOUR_ARM_SNAPSHOT", "SIM_OBSERVATION", "TELEMETRY_LINK"): continue
        before = next((j for j in reversed(fa_idx) if j < i and frames[j].get("segment") == f.get("segment")), None)
        after = next((j for j in fa_idx if j > i and frames[j].get("segment") == f.get("segment")), None)
        anchors.append({"frame_id": i, "event_type": f.get("event_type"), "what": f.get("what"), "ref": f.get("ref"), "segment": f.get("segment"),
                        "cmd_seq": f.get("cmd_seq"), "fault_seq": f.get("fault_seq"),
                        "four_arm_before_frame": before, "four_arm_after_frame": after,
                        "four_arm_basis": ("recorded four-arm frame(s) in the same segment" if (before is not None or after is not None)
                                           else "NOT_ESTABLISHED: no recorded four-arm frame in this segment (a boundary or an absent record separates them)"),
                        "affected_arm": "NOT_ASSERTED"})
        if len(anchors) >= 200: break
    return {"frames": frames, "truncated": len(frames) >= max_frames, "order_basis": "bundle append order (seq); not a cross-clock time order",
            "segments": segment + 1, "incident_anchors": anchors, "four_arm_frame_ids": fa_idx,
            "contract": "d13-four-arm twin state: the Digital Twin applies frame.four_arm (canonical, same shape as the live block) and nothing else; live updates never reach a replay",
            "not_recorded": ["arm positions", "physical motion", "actuator states other than the SIMULATED SAFE_STOPPED ACK", "arm/zone state between two recorded four-arm snapshots",
                             "per-zone robot / AMR state in bundles that hold no FOUR_ARM_SNAPSHOT", "timestamps absent from the source record"],
            "evidence_class": {"live": False, "recorded_bundle": True, "grade": (rep or {}).get("grade"), "tier_claim": (rep or {}).get("tier_claim"),
                               "meaning": "REPLAYED HISTORICAL state of a recorded bundle; it is not the live plant. SYNTHETIC_TEST_DATA grade means synthetic. All four-arm frames are SIMULATED."},
            "missing_evidence": list(unknown_missing),
            "meaning": "a reconstruction of recorded information; not proof that any machine performed the depicted motion; the Digital Twin has no protective authority",
            "controls": {"supports": ["play", "pause", "resume", "single_step", "step_back", "reset", "seek_start", "defined_end"], "end_index": len(frames),
                         "note": "frames are an in-memory list of recorded events; stepping back re-applies recorded frames from the start, it never invents state"},
            "four_arm_frames": sum(1 for f in frames if f.get("four_arm"))}


def build_provenance(evs, health, adev):
    sim = sum(1 for e in evs if e.get("event_type") in ("SIM_OBSERVATION", "FOUR_ARM_SNAPSHOT")) + sum(1 for e in health + adev if _P(e).get("provenance") == "SIMULATED")
    phys = sum(1 for e in health + adev if _P(e).get("provenance") == "PHYSICAL")
    return {"simulated_records": sim, "physical_claimed_records": phys, "physical_confirmation": "NONE",
            "meaning": "physical_confirmation is NONE by construction: no physical feedback source exists in this product"}


def _investigate_four_arm(fc):
    """Operator questions about the four arms, answered from the four_arm_cell block ONLY; each answer says when it cannot be established."""
    NE = "cannot be established from the available record"
    if not fc.get("records"):
        return {"state": fc.get("state"), "q_per_arm_state": "NOT_RECORDED: " + NE, "q_which_arm_moved_first": NE, "q_arm_during_incident": NE,
                "q_changes_recorded": NE, "q_scalar_vs_arm_consistency": NE, "q_continuity": NE}
    arms = fc["arms"]
    sess = [d for d in fc["discontinuities"]]
    changed = [(a["zone"], len(a["transitions"])) for a in arms if a["transitions"]]
    first = None
    for a in arms:
        for t in a["transitions"]:
            if t.get("field") == "step" and isinstance(t.get("t_mono_ns"), int):
                if first is None or (t["clock"] == first[1]["clock"] and t["t_mono_ns"] < first[1]["t_mono_ns"]): first = (a["zone"], t)
    cross = len({t["clock"] for a in arms for t in a["transitions"] if t.get("clock")}) > 1
    return {"state": fc["state"], "snapshot_complete": fc.get("snapshot_complete"),
            "q_per_arm_state": {a["zone"]: {"state": a["state"], "step": (a["last_observed"] or {}).get("step"), "amr_state": (a["last_observed"] or {}).get("amr_state"),
                                            "hand_package_id": (a["last_observed"] or {}).get("hand_package_id"), "last_known_only": a["state"] != "OBSERVED"} for a in arms},
            "q_which_arm_moved_first": (("%s (first recorded step change on one clock; recorded snapshots only, not a cause)" % first[0]) if (first and not cross) else NE),
            "q_arm_during_incident": "the incident's affected arm/zone is NOT asserted: correlation rows in four_arm_cell.correlation show the nearest recorded snapshots on the same clock only",
            "q_changes_recorded": {z: n for z, n in changed} or "no recorded transitions between snapshots",
            "q_scalar_vs_arm_consistency": (fc.get("latest") or {}).get("legacy_consistency") or NE,
            "q_continuity": ("SOURCE_SESSION_DISCONTINUITY: %d boundary record(s); segments are not merged" % len(sess)) if sess else "one session per layer recorded; gaps between snapshots are not asserted either way"}


def build_investigation(rp):
    """The eight operator questions, answered from the blocks above (facts and explicit unknowns only)."""
    led = [r for r in rp["ledger"] if r.get("level") != "STRAY"]
    cnt = {}
    for r in led: cnt[r["level"]] = cnt.get(r["level"], 0) + 1
    prot = [f["what"] for f in rp["protection"]]
    ctl = [f["what"] for f in rp["controller"]]
    corr = [r for r in led if r["level"] in ("CONFIRMED_SIM", "RECEIPT_ONLY")]
    rec = {s["stage"]: s["status"] for s in rp["recovery"]["stages"]}
    return {
        "1_what_happened": {"manager_protection_events": prot[:20], "controller_events": ctl[:20], "commands_by_level": cnt,
                            "root_cause": "NOT ESTABLISHED (not inferred)"},
        "2_involved": {"processes": sorted({s for s in ("safe_state_manager" if rp["segments"]["manager"] else None, "rt_controller" if rp["segments"]["controller"] else None, "virtual_cell / PLC adapter" if rp["adapter"]["health_records"] or rp["adapter"]["events"] else None, "telemetry_bridge" if rp["telemetry"]["receipts"] else None) if s}),
                       "zone_or_arm": ("four_arm_cell.state=%s; each arm in four_arm_cell.arms; the affected arm/zone of an incident is NOT asserted (no causal mapping is recorded)" % rp["four_arm_cell"]["state"]) if rp["four_arm_cell"].get("records")
                       else "NOT_RECORDED (no four-arm record; destination %s reported by the scalar line, zone mapping not asserted)" % (rp["plant"]["destinations_reported"] or "none")},
        "3_requested": [{"command": r["command"], "cmd_seq": r["cmd_seq"], "session": r["manager_session"], "recorded": r["requested"] is not None} for r in led][:50],
        "4_observed": {"manager_command_episodes": len(led), "sim_observations": rp["plant"]["observations"], "adapter_events": len(rp["adapter"]["events"])},
        "5_correlated": {"correlated_rows": [{"cmd_seq": r["cmd_seq"], "level": r["level"]} for r in corr][:50], "uncorrelated_or_unknown": sum(1 for r in led if r not in corr)},
        "6_simulated_or_physical": {"simulated": rp["provenance"]["simulated_records"], "physical_claimed": rp["provenance"]["physical_claimed_records"], "physical_confirmation": "NONE"},
        "7_unknown": list(rp["unknown_missing"]),
        "8_recovery": {"stage_status": rec, "missing_for_end_to_end_chain": rp["recovery"]["missing_for_end_to_end_chain"]},
        "9_four_arm": _investigate_four_arm(rp["four_arm_cell"]),
        "success_display_rule": "no green/success state is warranted for RECEIVED, RECEIPT_ONLY, CONFIRMED_SIM, or any bundle with missing evidence",
    }


def incident_report(rundir):
    from . import evidence as ev
    from . import advisor as adv
    rep = ev.verify_report(rundir)
    evs = sorted((e for e in _load_events(rundir) if isinstance(e.get("seq"), int)), key=lambda e: e["seq"])
    led = build_ledger(evs)
    ref = lambda e: {"run_id": e.get("run_id"), "seq": e["seq"]}

    mgr_prot = [e for e in evs if e.get("event_type") == "MANAGER_PROTECTION_EVENT"]
    ctl = [e for e in evs if e.get("event_type") == "CONTROLLER_EVENT"]
    mgr_all = [e for e in evs if e.get("event_type") in ("MANAGER_COMMAND_EVENT", "MANAGER_PROTECTION_EVENT")]
    mseg = _segments(evs, ("MANAGER_COMMAND_EVENT", "MANAGER_PROTECTION_EVENT"), "manager_session")
    cseg = _segments(evs, ("CONTROLLER_EVENT",), "controller_session")

    def fact(e):
        p = e.get("payload") or {}
        return {"what": p.get("what"), "fault_seq": p.get("fault_seq"), "protective_state": p.get("protective_state"),
                "reason": p.get("reason"), "heartbeat_epoch": p.get("heartbeat_epoch"), "session": p.get("manager_session") or p.get("controller_session"),
                "t_mono_ns": e.get("t_mono_ns"), "clock": _clock_key(e), "ref": ref(e)}
    protection = [fact(e) for e in mgr_prot]
    controller = [fact(e) for e in ctl]

    # Per-clock timelines: events are only ordered against each other when they share the SAME clock (source/domain/vm).
    timelines = {}
    for e in evs:
        if e.get("event_type") in ("MANAGER_COMMAND_EVENT", "MANAGER_PROTECTION_EVENT", "CONTROLLER_EVENT", "PLC_ADAPTER_EVENT") and isinstance(e.get("t_mono_ns"), int):
            p = e.get("payload") or {}
            timelines.setdefault(_clock_key(e), []).append({"t_mono_ns": e["t_mono_ns"], "source": e.get("event_type"),
                                                          "what": p.get("what"), "cmd_seq": p.get("cmd_seq"), "fault_seq": p.get("fault_seq"), "ref": ref(e)})
    for k in timelines: timelines[k].sort(key=lambda x: (x["t_mono_ns"], x["ref"]["seq"]))

    # telemetry / sorting / adapter blocks (facts + the shared advisory rules; no second interpreter)
    links = [e for e in evs if e.get("event_type") == "TELEMETRY_LINK"]
    rx = [e for e in evs if e.get("event_type") == "TELEMETRY_RECEIPT"]
    sims = [e for e in evs if e.get("event_type") == "SIM_OBSERVATION"]
    health = [e for e in evs if e.get("event_type") == "PLC_ADAPTER_HEALTH"]
    adev = [e for e in evs if e.get("event_type") == "PLC_ADAPTER_EVENT"]
    imports = [e for e in evs if e.get("event_type") == "LIFECYCLE_IMPORT"]
    states = {}
    for e in links: states[(e.get("payload") or {}).get("state")] = states.get((e.get("payload") or {}).get("state"), 0) + 1
    last_obs = ((rx[-1].get("payload") or {}).get("reported") or {}).get("observer") if rx else None
    dropped = [(e.get("payload") or {}).get("dropped") for e in imports if (e.get("payload") or {}).get("scope") == "telemetry_capture"]
    telemetry = {"link_state_counts": states, "receipts": len(rx), "bridge_sessions": sorted({(e["payload"] or {}).get("bridge_session") for e in rx if (e["payload"] or {}).get("bridge_session")}),
                 "poll_seq_gaps_reported": sum(1 for e in rx if "poll_seq_gap" in (e["payload"] or {})), "poll_seq_anomalies": sum(1 for e in rx if "poll_seq_anomaly" in (e["payload"] or {})),
                 "bridge_observer_counters_last": last_obs, "capture_dropped": dropped[0] if dropped else None,
                 "meaning": "receipts are what the Cockpit RECEIVED from the bridge (reported, not verified); link state is not process health"}
    steps = []
    for e in sims:
        st = (e.get("payload") or {}).get("sorting_step")
        if st is not None and (not steps or steps[-1]["step"] != st):
            steps.append({"step": st, "bridge_session": (e["payload"] or {}).get("bridge_session"), "ref": ref(e)})
    sorting = {"distinct_step_sequence_observed": steps[:200], "observations": len(sims),
               "meaning": "SIMULATED plant state reported by the bridge; latest-value sampling can skip steps; no position or timing was recorded"}
    adapter = {"provenance": sorted({(e["payload"] or {}).get("provenance") for e in health + adev}), "health_records": len(health),
               "last_health": (health[-1].get("payload") if health else None),
               "events": [{"what": (e["payload"] or {}).get("what"), "cmd_seq": (e["payload"] or {}).get("cmd_seq"), "ref": ref(e)} for e in adev],
               "meaning": "SIMULATED adapter-path health; never physical PLC communication; accepted/applied/observed are not separately recorded by the adapter"}
    try:
        rules = adv.load_rules()
        wanted = ("R_SORT_", "R_BRIDGE_", "R_PLC_", "R_ENDPOINT", "R_NOT_ALIVE", "R_RUN_ABORTED", "R_INCOMPLETE", "R_NULL_CLOCK", "R_CONTRADICTION")
        advisory = [dict(f, verified=False, authority="NONE") for f in adv.advise_events(evs, rules) if f["rule_id"].startswith(wanted)]
        advisory_status = "ok"
    except adv.AdvisoryUnavailable as ex:
        advisory, advisory_status = [], "UNAVAILABLE: %s" % ex

    # unknown / missing, aggregated (every item is a statement about ABSENT or UNCERTAIN evidence)
    unk = list(led["notes"])
    if not ctl: unk.append("no CONTROLLER_EVENT in this bundle: the controller's local latch / heartbeat history is UNAVAILABLE (not 'nothing happened')")
    if len(mseg) > 1: unk.append("manager restart observed (%d manager sessions): observations before/after are separate segments and are NOT merged; command sequence numbers may repeat across sessions" % len(mseg))
    if len(cseg) > 1: unk.append("controller restart observed (%d controller sessions): its local latch is volatile and started clear in each session" % len(cseg))
    for e in imports:
        pl = e.get("payload") or {}
        if pl.get("scope") and pl.get("complete") is False:
            unk.append("collection incomplete (%s): %s" % (pl["scope"], "; ".join(str(x) for x in (pl.get("incomplete_reasons") or [])[:4])))
    if sum(1 for e in mgr_all + ctl if e.get("t_mono_ns") is None): unk.append("some manager/controller observations have no target timestamp")
    if not health: unk.append("no PLC adapter health record: adapter state is UNKNOWN")
    if rx and not mgr_all: unk.append("telemetry was received but no manager record exists: reported actuator values cannot be matched to command episodes")
    sess_notes = []
    for g in mseg + cseg:
        if any(r not in ("None", None) for r in g["run_refs"]) is False: sess_notes.append("session %s carries no run_ref" % g["session"])
    unk += sess_notes

    four_arm = build_four_arm_cell(evs, rep, led["rows"])
    plant = build_plant(evs, four_arm)
    recovery = build_recovery(evs, led["rows"])
    plc_if = build_plc_interface(evs, led["rows"], health, adev)
    prov = build_provenance(evs, health, adev)
    if not plant["observations"]: unk.append("no SIM_OBSERVATION: the scalar plant state during this incident is NOT recorded")
    if four_arm["state"] == "NOT_RECORDED": unk.append("no value-bearing FOUR_ARM_SNAPSHOT: the independent state of RED/BLUE/GREEN/YELLOW is NOT RECORDED (not idle, not unchanged)")
    elif four_arm["state"] not in ("SNAPSHOT_OBSERVED",): unk.append("four-arm state is %s: %s" % (four_arm["state"], (four_arm.get("latest") or {}).get("detail") or "see four_arm_cell"))
    for d in four_arm.get("discontinuities", []): unk.append("four-arm source/session discontinuity (%s, %s): segments are not merged" % (d.get("layer"), d.get("kind")))
    if recovery["missing_for_end_to_end_chain"] and (mgr_prot or ctl): unk.append("recovery chain incomplete in the evidence; missing stages: " + ", ".join(recovery["missing_for_end_to_end_chain"]))
    if plc_if["physical_provenance_claimed"]: unk.append(plc_if["physical_provenance_note"])
    replay = build_replay(evs, unk, rep=rep)
    rp_extra = {"four_arm_cell": four_arm, "plant": plant, "recovery": recovery, "plc_interface": plc_if, "provenance": prov, "replay": replay}
    out = {"integrity": rep.get("status"), "tier_claim": rep.get("tier_claim"), "verified_tier": rep.get("verified_tier"),
            "grade": rep.get("grade"), "segments": {"manager": mseg, "controller": cseg},
            "ledger": led["rows"], "ledger_notes": led["notes"], "protection": protection, "controller": controller,
            "timelines": timelines, "telemetry": telemetry, "sorting": sorting, "adapter": adapter,
            "advisory": {"status": advisory_status, "findings": advisory, "note": "advisory rules; verified=false, authority NONE; not a root cause"},
            "unknown_missing": unk, "not_established": not_established(led["rows"]),
            "reading_guide": "integrity VERIFIED = records intact, not that actions succeeded; levels are the strongest fact RECORDED per command; times are only compared within one clock"}
    out.update(rp_extra)
    out["investigation"] = build_investigation(out)
    return out


def render_text(rp):
    L = ["INCIDENT VIEW — requested / observed / unknown",
         "evidence: integrity %s · tier claim %s · verified tier %s · grade %s" % (rp["integrity"], rp["tier_claim"], rp["verified_tier"], rp["grade"])]
    for g in rp["segments"]["manager"]: L.append("  manager session %s: events %d, seq %s..%s (clock %s)" % (g["session"], g["events"], g["first_event_seq"], g["last_event_seq"], g["clock"]))
    for g in rp["segments"]["controller"]: L.append("  controller session %s: events %d, seq %s..%s (clock %s)" % (g["session"], g["events"], g["first_event_seq"], g["last_event_seq"], g["clock"]))
    for r in rp["ledger"]:
        L.append("  %-9s seq %-10s %-14s [%s]%s" % (r["command"] or "?", r["cmd_seq"], r["manager_session"], r["level"], (" in %.1f ms (same clock)" % r["elapsed_ms"]) if r.get("elapsed_ms") is not None else ""))
        for k in ("notes", "rejected_acks", "adapter_events", "unknown"):
            if r.get(k): L.append("      %s: %s" % (k.replace("_", " "), "; ".join(r[k])))
    if rp["protection"]: L.append("  protection events: " + ", ".join("%s%s" % (f["what"], (" #%s" % f["fault_seq"]) if f["fault_seq"] is not None else "") for f in rp["protection"]))
    if rp["controller"]: L.append("  controller events: " + ", ".join("%s%s" % (f["what"], (" #%s" % f["fault_seq"]) if f["fault_seq"] is not None else "") for f in rp["controller"]))
    fc = rp.get("four_arm_cell")
    if fc:
        L.append("FOUR-ARM CELL state=%s (SIMULATED; %d record(s); not physical)" % (fc.get("state"), fc.get("records", 0)))
        for a in fc.get("arms", []):
            lo = a.get("last_observed") or {}
            L.append("  %-6s %-16s step=%s amr=%s hand=%s transitions=%d" % (a["zone"], a["state"], lo.get("step"), lo.get("amr_state"), lo.get("hand_package_id"), len(a["transitions"])))
        for d in fc.get("discontinuities", []): L.append("  DISCONTINUITY (%s): %s" % (d.get("layer"), d.get("kind")))
    pl = rp.get("plant")
    if pl:
        L.append("PLANT (SIMULATED; per-zone/arm state %s): %d observation(s); steps %s; destinations %s" % (pl["per_zone_state"], pl["observations"], " > ".join(pl["distinct_steps_reported"][:12]) or "none", pl["destinations_reported"] or "none"))
    rc = rp.get("recovery")
    if rc:
        L.append("RECOVERY (each stage separate; never 'recovered'): " + ", ".join("%s=%s" % (s["stage"], s["status"]) for s in rc["stages"]))
        if rc["missing_for_end_to_end_chain"]: L.append("  recovery chain NOT fully recorded; missing: " + ", ".join(rc["missing_for_end_to_end_chain"]))
    pi = rp.get("plc_interface")
    if pi: L.append("PLC INTERFACE: " + ", ".join("%s=%s" % (s["stage"], s["status"]) for s in pi["stages"]) + " · physical hardware evidence: NONE")
    rpl = rp.get("replay")
    if rpl: L.append("REPLAY FRAMES: %d (bundle order, boundaries explicit%s); arm motion NOT recorded; %d four-arm frame(s)" % (len(rpl["frames"]), ", TRUNCATED" if rpl["truncated"] else "", rpl.get("four_arm_frames", 0)))
    L.append("UNKNOWN / MISSING:")
    for n in rp["unknown_missing"]: L.append("  - " + n)
    L.append("NOT ESTABLISHED:")
    for n in rp["not_established"]: L.append("  - " + n)
    return "\n".join(L)

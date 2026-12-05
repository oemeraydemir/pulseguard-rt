"""Offline advisory over pgrt v2 events (rules only; no model, no provider, no network; read-only).

Rules, severities, confidence classes, uncertainty texts and thresholds come from the SHARED definition
config/pulseguard/advisory_rules.json, which godot/ai/telemetry_advisor.gd also reads, so the two
implementations cannot silently drift.  If the rules file is missing/invalid the advisor REFUSES to run (no
findings are invented); callers record that as "advisory unavailable", never as "no findings".

A finding: rule_id, kind (OBSERVATION | INFERENCE | RECOMMENDATION), severity, title, confidence class (rule
reliability, NOT a probability), uncertainty, evidence[], source_refs[{run_id, seq}] naming the events relied
upon, inspect[], verified=false, authority="NONE", fingerprint = sha256(rule_id + sorted source seqs + title).
Identical input events always give identical fingerprints, so re-processing never duplicates a finding
(`unique_new`).  Inputs are observations only: ADVISORY_FINDING events are never fed back as inputs.
Nothing here can latch, clear, reset, resume, actuate or suppress a fault; it only returns data.
Stale/unknown/incomplete/contradictory inputs lower the conclusion; absence of findings is never "healthy".
"""
import hashlib, json, os

try:                                    # package import (normal) ...
    from . import four_arm as FA
except ImportError:                     # ... or direct execution of this file from tool/pgrt
    import four_arm as FA

AUTHORITY = "NONE"
_RULES_REL = os.path.join("..", "..", "config", "pulseguard", "advisory_rules.json")


class AdvisoryUnavailable(Exception):
    pass


def load_rules(path=None):
    p = path or os.path.join(os.path.dirname(os.path.abspath(__file__)), _RULES_REL)
    try:
        with open(p, "r", encoding="utf-8") as f:
            d = json.load(f)
    except (OSError, ValueError) as ex:
        raise AdvisoryUnavailable("advisory rules unavailable: %s" % ex)
    if not isinstance(d, dict) or d.get("schema") != "pulseguard.advisory_rules/1" or not isinstance(d.get("rules"), dict):
        raise AdvisoryUnavailable("advisory rules malformed")
    return d


def fingerprint(rule_id, refs, title):
    seqs = ",".join(str(x) for x in sorted({r["seq"] for r in refs if isinstance(r, dict) and isinstance(r.get("seq"), int)}))
    return hashlib.sha256(("%s|%s|%s" % (rule_id, seqs, title)).encode("utf-8")).hexdigest()


def _finding(rules, rid, title, evidence, refs):
    r = rules["rules"][rid]
    refs = [dict(x) for x in refs]
    return {"rule_id": rid, "kind": r["kind"], "severity": r["severity"], "title": title, "confidence": r["confidence"],
            "uncertainty": r["uncertainty"], "evidence": list(evidence), "source_refs": refs, "inspect": list(r.get("inspect", [])),
            "verified": False, "authority": AUTHORITY, "advisory": True, "method": "rule",
            "fingerprint": fingerprint(rid, refs, title)}


def advise_events(events, rules, run_id=None):
    """Pure function over a list of schema-v2 event dicts.  Returns findings (deduplicated by fingerprint)."""
    th = rules["thresholds"]
    evs = [e for e in events if isinstance(e, dict) and e.get("event_type") != "ADVISORY_FINDING"]
    run_id = run_id or (evs[0].get("run_id") if evs else None)
    ref = lambda e: {"run_id": e.get("run_id", run_id), "seq": e.get("seq")}
    F = []
    if not evs:
        F.append(_finding(rules, "R_NO_HISTORY", "No events available", ["event list is empty"], []))
        return _dedup(F)

    # ---------------- telemetry (same rules as the Cockpit, over imported events) ----------------
    rx = [e for e in evs if e.get("event_type") == "TELEMETRY_RECEIPT"]
    links = [e for e in evs if e.get("event_type") == "TELEMETRY_LINK"]
    imp = [e for e in evs if e.get("event_type") == "LIFECYCLE_IMPORT" and (e.get("payload") or {}).get("scope") == "telemetry_capture"]
    for e in imp:
        if (e["payload"].get("dropped") or 0) > 0:
            F.append(_finding(rules, "R_HISTORY_TRUNCATED", "History truncated (bounded buffer)", ["dropped=%s" % e["payload"]["dropped"]], [ref(e)]))
    if imp and not rx:
        F.append(_finding(rules, "R_NO_RECEIPTS", "Telemetry capture contains no receipts", ["accepted=0"], [ref(e) for e in imp]))
    if rx:
        last = rx[-1]
        rep = (last.get("payload") or {}).get("reported") or {}
        if rep.get("stale") is True:
            F.append(_finding(rules, "R_BRIDGE_STALE", "Bridge REPORTS its snapshot as stale",
                              ["reported stale=true", "reported last_valid_timestamp=%s (target clock)" % (last["payload"].get("reported_clock") or {}).get("last_valid_timestamp_ms")], [ref(last)]))
        obs = rep.get("observer") if isinstance(rep.get("observer"), dict) else {}
        if any(isinstance(obs.get(k), int) and obs.get(k) > 0 for k in ("clients_dropped", "snapshots_skipped", "partial_sends")):
            F.append(_finding(rules, "R_BRIDGE_OBSERVER_LOSS", "Bridge reports dropped clients / skipped snapshots / partial sends",
                              ["observer=%s" % json.dumps(obs, sort_keys=True)], [ref(last)]))
        if rep.get("protective_state") == "SAFE_STATE_ACTIVE":
            F.append(_finding(rules, "R_PROT_ACTIVE", "Bridge REPORTS protective state SAFE_STATE_ACTIVE",
                              ["reported protective_state=SAFE_STATE_ACTIVE", "reported actuator_result=%s" % rep.get("actuator_result")], [ref(last)]))
    prev_s, prev_q, restarts, gaps, rr, gr = None, None, 0, 0, [], []
    for e in rx:
        pl = e.get("payload") or {}
        s, q = pl.get("bridge_session"), pl.get("poll_seq")
        if isinstance(s, str) and isinstance(q, int):
            if prev_s is not None:
                if s != prev_s: restarts += 1; rr.append(ref(e))
                elif q - prev_q > th["big_poll_gap"]: gaps += 1; gr.append(ref(e))
            prev_s, prev_q = s, q
    if restarts: F.append(_finding(rules, "R_BRIDGE_RESTART", "Bridge process instance changed %d time(s)" % restarts, ["bridge_session differs between consecutive receipts"], rr))
    if gaps: F.append(_finding(rules, "R_POLL_GAP", "%d large poll_seq gap(s) in the received stream" % gaps, ["poll_seq jumped by > %d" % th["big_poll_gap"]], gr))
    downs = [e for e in links if (e.get("payload") or {}).get("state") in ("ERROR", "RECONNECTING")]
    if len(downs) >= th["link_down_events"]:
        F.append(_finding(rules, "R_LINK_FLAP", "Link unstable: %d error/reconnect events recorded" % len(downs), ["ERROR/RECONNECTING count=%d" % len(downs)], [ref(e) for e in downs[:20]]))
    run_n, run_c, run_q, worst, worst_ref = 0, "", -1, 0, None
    for e in rx:
        rp = (e.get("payload") or {}).get("reported") or {}
        c, q = str(rp.get("pending_cmd", "NONE")), rp.get("pending_cmd_seq", 0)
        if c != "NONE" and c == run_c and q == run_q: run_n += 1
        elif c != "NONE": run_n, run_c, run_q = 1, c, q
        else: run_n, run_c, run_q = 0, "", -1
        if run_n > worst: worst, worst_ref, wc, wq = run_n, e, run_c, run_q
    if worst >= th["pending_run"]:
        F.append(_finding(rules, "R_PENDING_PERSIST", "Reported pending %s (seq %s) persisted across %d receipts" % (wc, wq, worst),
                          ["same pending_cmd/pending_cmd_seq in %d consecutive receipts" % worst], [ref(worst_ref)]))
    pl_run, pl_worst, pl_ref = 0, 0, None
    for e in rx:
        v = ((e.get("payload") or {}).get("reported") or {}).get("plc_data_available")
        if v is False: pl_run += 1
        else: pl_run = 0
        if pl_run > pl_worst: pl_worst, pl_ref = pl_run, e
    if pl_worst >= th["plc_unavailable_run"]:
        F.append(_finding(rules, "R_PLC_UNAVAILABLE", "Bridge reported PLC data unavailable for %d consecutive receipts" % pl_worst,
                          ["reported plc_data_available=false x%d" % pl_worst], [ref(pl_ref)]))
    ints = []
    for a, b in zip(rx, rx[1:]):
        if (a["payload"].get("link_session") == b["payload"].get("link_session") and isinstance(a.get("t_mono_ns"), int) and isinstance(b.get("t_mono_ns"), int)
                and a.get("clock") == b.get("clock")):
            ints.append(float(b["t_mono_ns"] - a["t_mono_ns"]))
    if len(ints) >= th["rate_min_intervals"]:
        h = len(ints) // 2
        a_m, b_m = sum(ints[:h]) / h, sum(ints[h:]) / (len(ints) - h)
        if a_m > 0 and b_m > th["rate_slow_factor"] * a_m:
            F.append(_finding(rules, "R_RATE_SLOW", "Receipt rate slowed: mean interval %.0f ms -> %.0f ms" % (a_m / 1e6, b_m / 1e6),
                              ["first-half vs second-half mean interval (n=%d)" % len(ints)], [ref(e) for e in rx[:1] + rx[-1:]]))

    sim = [e for e in evs if e.get("event_type") == "SIM_OBSERVATION" and (e.get("payload") or {}).get("counter_regression")]
    if sim:
        F.append(_finding(rules, "R_COUNTER_REGRESSION", "Sorting counter(s) decreased within a bridge session: %s" % ", ".join(sorted({c for e in sim for c in e["payload"]["counter_regression"]})),
                          ["SIM_OBSERVATION counter_regression"], [ref(e) for e in sim[:10]]))

    vocab = set(rules.get("sorting_steps") or [])
    if vocab:
        bad = {}
        for e in evs:
            if e.get("event_type") == "SIM_OBSERVATION":
                st = (e.get("payload") or {}).get("sorting_step")
                if isinstance(st, str) and st not in vocab:
                    bad.setdefault(st, []).append(e)
        for st, es in sorted(bad.items()):
            F.append(_finding(rules, "R_SORT_STEP_UNKNOWN", "Reported sorting step %r is not in the sorting model vocabulary" % st,
                              ["SIM_OBSERVATION sorting_step=%r" % st], [ref(x) for x in es[:5]]))

    # Hypervisor VM layer (host-domain observations only).  Per VM, in event-sequence order: after failed/stopped a
    # `running` WITHOUT an intervening `launched` is flagged.  Observation gaps are expected; this is LOW confidence.
    last_state, flagged = {}, {}
    for e in evs:
        if e.get("event_type") != "HV_VM_OBSERVATION":
            continue
        pl = e.get("payload") or {}
        vm, st = pl.get("vm_id"), pl.get("state")
        prev = last_state.get(vm)
        if prev in ("failed", "stopped") and st == "running":
            flagged.setdefault(vm, []).append(e)
        if st in ("launched", "running", "failed", "stopped"):
            last_state[vm] = st
    for vm, es in sorted(flagged.items()):
        F.append(_finding(rules, "R_HV_LIFECYCLE", "VM %s observed running after failed/stopped without an observed launch" % vm,
                          ["HV_VM_OBSERVATION sequence for %s" % vm], [ref(x) for x in es[:5]]))

    trans = rules.get("sorting_transitions") or {}
    if vocab and trans:
        prev = None   # (bridge_session, poll_seq, step, event) of the previous FRESH, KNOWN-step receipt
        for e in rx:
            pl = e.get("payload") or {}
            rp = pl.get("reported") or {}
            st, ps, sess = rp.get("sorting_step"), pl.get("poll_seq"), pl.get("bridge_session")
            fresh = (rp.get("plc_data_available") is True and rp.get("stale") is not True and isinstance(st, str) and st in vocab
                     and isinstance(ps, int) and isinstance(sess, str) and "poll_seq_anomaly" not in pl)
            if not fresh:
                prev = None        # missing/stale/unknown/out-of-order data: tracking restarts, nothing is inferred across it
                continue
            if prev and prev[0] == sess and ps == prev[1] + 1 and st != prev[2]:
                if st not in trans.get(prev[2], []) and st not in trans.get("*", []):
                    F.append(_finding(rules, "R_SORT_TRANSITION_INVALID", "Sorting step went %s -> %s between adjacent polls (not in the model)" % (prev[2], st),
                                      ["poll_seq %d -> %d, bridge_session %s" % (prev[1], ps, sess)], [ref(prev[3]), ref(e)]))
            prev = (sess, ps, st, e)

    # ---------------- lifecycle (guest process observations; a separate layer from safety state) ----------------
    guest = [e for e in evs if str(e.get("event_type", "")).startswith("GUEST_")]
    by = {}
    for e in guest:
        by.setdefault((e.get("payload") or {}).get("process"), []).append(e)
    for proc, es in sorted((k, v) for k, v in by.items() if k and k != "run_5proc"):
        res = {(e["event_type"], (e.get("payload") or {}).get("result")) for e in es}
        refs = [ref(e) for e in es]
        if ("GUEST_STOP_FORCE", "force_slain") in res or ("GUEST_STOP_FORCE", "force_failed") in res:
            F.append(_finding(rules, "R_FORCED_STOP", "%s needed a forced stop after SIGTERM" % proc, ["GUEST_STOP_FORCE observed"], refs))
        if ("GUEST_STOP_FINAL", "still_present") in res:
            F.append(_finding(rules, "R_FINAL_PRESENT", "%s was still present at final observation" % proc, ["GUEST_STOP_FINAL still_present"], refs))
        if ("GUEST_LIVENESS", "not_alive") in res:
            F.append(_finding(rules, "R_NOT_ALIVE", "%s was observed not alive during the run" % proc, ["GUEST_LIVENESS not_alive"], refs))
        if not any(r[0] == "GUEST_LIVENESS" for r in res):
            F.append(_finding(rules, "R_NO_LIVENESS", "No liveness observation for %s" % proc, ["no GUEST_LIVENESS event"], refs))
        # contradiction: final "not_present" but a LATER (same target clock) liveness "alive"
        fin = [e for e in es if e["event_type"] == "GUEST_STOP_FINAL" and e["payload"].get("result") == "not_present" and isinstance(e.get("t_mono_ns"), int)]
        for f_ in fin:
            later = [e for e in es if e["event_type"] == "GUEST_LIVENESS" and e["payload"].get("result") == "alive"
                     and isinstance(e.get("t_mono_ns"), int) and e.get("clock") == f_.get("clock") and e["t_mono_ns"] > f_["t_mono_ns"]]
            if later:
                F.append(_finding(rules, "R_CONTRADICTION", "%s: final 'not present' contradicted by a later 'alive' observation" % proc,
                                  ["conflicting target-clock observations"], [ref(f_)] + [ref(x) for x in later[:3]]))
    for e in guest:
        if e.get("event_type") == "GUEST_ENDPOINT" and (e.get("payload") or {}).get("result") == "absent":
            F.append(_finding(rules, "R_ENDPOINT_ABSENT", "Endpoint %s was not attached (owner: %s)" % (e["payload"].get("endpoint"), e["payload"].get("process")),
                              ["GUEST_ENDPOINT absent"], [ref(e)]))
    # Incident chronology (command episodes, protection handling, controller local latch).  Facts and gaps only.
    mgr_ev = [e for e in evs if e.get("event_type") in ("MANAGER_COMMAND_EVENT", "MANAGER_PROTECTION_EVENT")]
    ctl_ev = [e for e in evs if e.get("event_type") == "CONTROLLER_EVENT"]
    msess = sorted({(e.get("payload") or {}).get("manager_session") for e in mgr_ev})
    if len(msess) > 1:
        F.append(_finding(rules, "R_MANAGER_RESTART", "%d manager sessions observed in one bundle" % len(msess), ["manager_session values: %s" % ", ".join(str(x) for x in msess)],
                          [ref(e) for e in mgr_ev if (e.get("payload") or {}).get("what") == "manager_started_latch_not_inherited"][:5]))
    for e in mgr_ev:
        pl = e.get("payload") or {}
        if pl.get("what") == "command_timeout_unknown":
            F.append(_finding(rules, "R_COMMAND_UNKNOWN", "%s seq %s ended UNKNOWN (deadline passed)" % (pl.get("command"), pl.get("cmd_seq")),
                              ["MANAGER_COMMAND_EVENT command_timeout_unknown"], [ref(e)]))
    for e in ctl_ev:
        pl = e.get("payload") or {}
        if pl.get("what") in ("fault_latched_local", "fault_latched_local_unreported_seq_exhausted") and pl.get("reason") == "missed_heartbeat":
            F.append(_finding(rules, "R_HEARTBEAT_LATCH", "Controller latched a missed-heartbeat fault locally (fault_seq %s)" % pl.get("fault_seq"),
                              ["CONTROLLER_EVENT %s" % pl.get("what")], [ref(e)]))
        if pl.get("what") == "manager_lost_episode_reasserted":
            F.append(_finding(rules, "R_MANAGER_LOST_EPISODE", "Controller re-asserted fault %s to a manager that did not know it" % pl.get("fault_seq"),
                              ["CONTROLLER_EVENT manager_lost_episode_reasserted"], [ref(e)]))
    if rx and not mgr_ev:
        F.append(_finding(rules, "R_NO_MANAGER_RECORD", "Telemetry received but no manager observation stream in this bundle", ["no MANAGER_* events"], [ref(rx[0])]))

    ad_ev_all = [e for e in evs if e.get("event_type") == "PLC_ADAPTER_EVENT"]
    # Only FAIL-CLOSED facts are "failed closed"; receipt/accepted/applied lifecycle facts and four-arm facts are NOT failures.
    _LIFECYCLE_WHATS = ("stop_command_received_valid", "resume_command_received_valid", "stop_applied_simulated_model_observed_stopped",
                        "resume_accepted_by_plc_model", "resume_applied_simulated_model_observed_not_stopped", "ack_session_established")
    _FA_REJECT_WHATS = ("four_arm_snapshot_adapter_unavailable", "four_arm_not_provided_by_backend", "four_arm_snapshot_rejected_invalid",
                        "command_rejected_malformed", "stop_not_applied_model_not_stopped", "resume_refused_by_plc_model", "resume_not_applied_simulated_model")
    ad_ev = [e for e in ad_ev_all if (e.get("payload") or {}).get("what") not in _LIFECYCLE_WHATS + _FA_REJECT_WHATS]
    for e in ad_ev_all:
        if (e.get("payload") or {}).get("what") in _FA_REJECT_WHATS:
            F.append(_finding(rules, "R_FA_ADAPTER_REJECTION", "Adapter/cell path recorded %s (%s)" % (e["payload"].get("what"), e["payload"].get("provenance")),
                              ["PLC_ADAPTER_EVENT what=%s" % e["payload"].get("what")], [ref(e)]))
    for e in ad_ev:
        F.append(_finding(rules, "R_PLC_ADAPTER", "PLC adapter path failed closed: %s (cmd_seq %s, %s)" % (e["payload"].get("what"), e["payload"].get("cmd_seq"), e["payload"].get("provenance")),
                          ["PLC_ADAPTER_EVENT what=%s" % e["payload"].get("what")], [ref(e)]))
    hl = [e for e in evs if e.get("event_type") == "PLC_ADAPTER_HEALTH"]
    if hl:
        last_h = hl[-1]["payload"]
        bad = {k: last_h.get(k) for k in ("failed", "timeouts", "mismatched", "malformed", "disconnects", "connect_failures") if isinstance(last_h.get(k), int) and last_h.get(k) > 0}
        if bad:
            F.append(_finding(rules, "R_PLC_ADAPTER", "PLC adapter health counters above zero (%s): %s" % (last_h.get("provenance"), ", ".join("%s=%s" % kv for kv in sorted(bad.items()))),
                              ["last PLC_ADAPTER_HEALTH counters"], [ref(hl[-1])]))

    # ---------------- four-arm cell (d13-four-arm/2): findings name the arm/zone and the evidence; never a root cause ----------------
    fa = [e for e in evs if e.get("event_type") == "FOUR_ARM_SNAPSHOT"]
    if rx and not [e for e in fa if (e.get("payload") or {}).get("status") != "NOT_RECORDED"]:
        F.append(_finding(rules, "R_FA_NOT_RECORDED", "Per-arm state of RED/BLUE/GREEN/YELLOW is NOT RECORDED in this bundle",
                          ["telemetry receipts exist but no value-bearing FOUR_ARM_SNAPSHOT"], [ref(x) for x in (fa[:1] or rx[:1])]))
    by_status = {}
    for e in fa:
        by_status.setdefault((e.get("payload") or {}).get("status"), []).append(e)
    for stt, rid, label in (("STALE", "R_FA_STATE_STALE", "Four-arm state reported STALE (last-known values only)"),
                            ("INVALID", "R_FA_STATE_INVALID", "Four-arm reply rejected as INVALID (no values kept)")):
        if by_status.get(stt):
            es = by_status[stt]
            F.append(_finding(rules, rid, "%s in %d record(s)" % (label, len(es)),
                              ["FOUR_ARM_SNAPSHOT status=%s" % stt] + [str((es[0].get("payload") or {}).get("detail"))][:1], [ref(x) for x in es[:10]]))
    un = [e for st_ in ("UNSUPPORTED_LEGACY_CELL", "UNAVAILABLE_SOURCE", "QUERY_FAILED") for e in by_status.get(st_, [])]
    if un:
        kinds = sorted({(e.get("payload") or {}).get("status") for e in un})
        F.append(_finding(rules, "R_FA_STATE_UNAVAILABLE", "Four-arm state UNAVAILABLE in %d record(s): %s" % (len(un), ", ".join(kinds)),
                          ["FOUR_ARM_SNAPSHOT status in %s" % ", ".join(kinds)], [ref(x) for x in un[:10]]))
    # per layer: value-bearing records, in bundle order
    layers = {}
    for e in fa:
        pl = e.get("payload") or {}
        if pl.get("status") in ("OBSERVED", "STALE") and isinstance(pl.get("zones"), list):
            layers.setdefault(pl.get("layer"), []).append(e)
    for layer, es in sorted(layers.items(), key=lambda kv: str(kv[0])):
        sess = []
        for e in es:
            s_ = (e["payload"]).get("cell_session")
            if s_ not in sess: sess.append(s_)
        if len(sess) > 1:
            F.append(_finding(rules, "R_FA_SESSION_DISCONTINUITY", "%d different cell sessions in the %s four-arm records" % (len(sess), layer),
                              ["cell_session values: %s" % ", ".join(str(x) for x in sess)], [ref(e) for e in es if (e["payload"]).get("cell_session") != es[0]["payload"].get("cell_session")][:5] + [ref(es[0])]))
        last = es[-1]
        for z in last["payload"]["zones"]:
            if isinstance(z, dict) and z.get("validity") != "OBSERVED":
                F.append(_finding(rules, "R_FA_ARM_NOT_OBSERVED", "%s arm/zone: state %s in the latest %s four-arm snapshot" % (z.get("zone"), z.get("validity"), layer),
                                  ["zone %s validity=%s (no values)" % (z.get("zone"), z.get("validity"))], [ref(last)]))
        # recorded transitions per arm: adjacent records in the same session, discrete fields only
        for zi, zn in enumerate(("RED", "BLUE", "GREEN", "YELLOW")):
            chg = []
            for a, b in zip(es, es[1:]):
                if a["payload"].get("cell_session") != b["payload"].get("cell_session"): continue
                za, zb = a["payload"]["zones"][zi], b["payload"]["zones"][zi]
                if isinstance(za, dict) and isinstance(zb, dict) and za.get("validity") == zb.get("validity") == "OBSERVED":
                    for k in ("step", "amr_state"):
                        if za.get(k) != zb.get(k): chg.append((k, za.get(k), zb.get(k), a, b))
            if chg:
                k0 = chg[0]
                F.append(_finding(rules, "R_FA_ARM_TRANSITION", "%s arm/zone: %d recorded %s/%s change(s) between snapshots (%s: %s -> %s first, %s)" % (zn, len(chg), "step", "amr_state", k0[0], k0[1], k0[2], layer),
                                  ["%s %s -> %s between two recorded snapshots" % (c[0], c[1], c[2]) for c in chg[:3]], [ref(x) for c in chg[:3] for x in (c[3], c[4])]))
    anom = [e for e in rx if isinstance(((e.get("payload") or {}).get("reported") or {}).get("four_arm"), dict)
            and (((e["payload"]["reported"])["four_arm"]).get("revision_anomalies") or 0) > 0]
    if anom:
        F.append(_finding(rules, "R_FA_REVISION_ANOMALY", "Bridge counted %s four-arm revision anomaly(ies)" % ((anom[-1]["payload"]["reported"]["four_arm"]).get("revision_anomalies")),
                          ["reported four_arm.revision_anomalies > 0"], [ref(anom[-1])]))
    # scalar view vs per-arm view: compared ONLY inside one validated snapshot (same cell session + snapshot revision).  A difference
    # between two polls/revisions, or against the revision-less legacy query, is NOT_ESTABLISHED and never produces a finding.
    for e in evs:
        if e.get("event_type") != "FOUR_ARM_SNAPSHOT":
            continue
        cons = FA.legacy_consistency(e.get("payload") or {})
        if cons["status"] == "CONTRADICTION":
            F.append(_finding(rules, "R_FA_DISCREPANCY", "Scalar view contradicts the per-arm view inside ONE snapshot (%s)" % cons["reason"],
                              ["same cell_session and snapshot_rev; legacy_scalar.legacy_step vs the four arms (plant definition)"], [ref(e)]))
            break
    # recovery evidence incomplete (facts only; uses the same stage names as the incident view)
    prot = [e for e in evs if e.get("event_type") == "MANAGER_PROTECTION_EVENT" and (e.get("payload") or {}).get("what") == "protect_accepted_safe_state_active"]
    if prot:
        rel = [e for e in evs if e.get("event_type") == "CONTROLLER_EVENT" and (e.get("payload") or {}).get("what") == "recovery_confirmed_latch_released"]
        rsm = [e for e in evs if e.get("event_type") == "MANAGER_COMMAND_EVENT" and (e.get("payload") or {}).get("command") == "RESUME"
               and (e.get("payload") or {}).get("what") in ("ack_completed_episode", "reset_finalized_by_resume_receipt")]
        miss = [n for n, have in (("controller_latch_released", rel), ("resume_receipt", rsm)) if not have]
        if miss:
            F.append(_finding(rules, "R_FA_RECOVERY_INCOMPLETE", "Recovery evidence incomplete for %d protective episode(s); missing: %s" % (len(prot), ", ".join(miss)),
                              ["protect_accepted_safe_state_active recorded; stage(s) not recorded: %s" % ", ".join(miss)], [ref(x) for x in prot[:5]]))
    nulls = [e for e in guest if e.get("t_mono_ns") is None]
    if nulls:
        F.append(_finding(rules, "R_NULL_CLOCK", "%d guest event(s) have no target timestamp (clock helper failed)" % len(nulls), ["clock.available=false"], [ref(e) for e in nulls[:10]]))
    for e in evs:
        if e.get("event_type") == "COLLECTION_INCOMPLETE":
            F.append(_finding(rules, "R_INCOMPLETE", "Collection incomplete (%s)" % (e.get("payload") or {}).get("scope", "logs"),
                              [str(x) for x in ((e.get("payload") or {}).get("reasons") or [])[:5]], [ref(e)]))
        if e.get("event_type") == "GUEST_RUN_END" and (e.get("payload") or {}).get("result") != "complete":
            F.append(_finding(rules, "R_RUN_ABORTED", "Guest run ended early: %s" % e["payload"].get("result"), ["GUEST_RUN_END result=%s" % e["payload"].get("result")], [ref(e)]))
    if not F:
        F.append(_finding(rules, "R_NO_RULE", "No rule triggered", ["%d events considered" % len(evs)], []))
    return _dedup(F)


def _dedup(F):
    seen, out = set(), []
    for f in F:
        if f["fingerprint"] not in seen:
            seen.add(f["fingerprint"]); out.append(f)
    return out


def emit_findings(log, findings, scenario_id, existing_fingerprints=()):
    """Serialize findings as ADVISORY_FINDING events through the existing EventLog.  Returns count emitted."""
    seen, n = set(existing_fingerprints), 0
    for f in findings:
        if f["fingerprint"] in seen:
            continue
        seen.add(f["fingerprint"])
        payload = {k: f[k] for k in ("rule_id", "kind", "severity", "title", "confidence", "uncertainty", "evidence",
                                       "source_refs", "inspect", "verified", "authority", "advisory", "method", "fingerprint")}
        payload["layer"] = "advisory"
        payload["note"] = "advisory output: not an observation, not a verified or safety event; cannot latch/clear/reset/resume/actuate"
        log.emit("ADVISORY_FINDING", scenario=scenario_id, payload=payload, component="advisor:rules", domain="host")
        n += 1
    return n


def advise_bundle(rundir):
    """Post-hoc advice over a finished bundle (including its verifier result).  Raises AdvisoryUnavailable."""
    from . import evidence as ev
    rules = load_rules()
    rep = ev.verify_report(rundir)
    evs = []
    p = os.path.join(rundir, "events", "events.jsonl")
    if os.path.isfile(p):
        with open(p, "r", encoding="utf-8") as f:
            for ln in f:
                try: e = json.loads(ln)
                except ValueError: continue
                if isinstance(e, dict): evs.append(e)
    F = advise_events(evs, rules)
    extra = []
    if rep["status"] != "VERIFIED":
        extra.append(_finding(rules, "R_INTEGRITY", "Bundle integrity status is %s" % rep["status"], [str(x) for x in (rep.get("problems") or [])[:3]], []))
    if rep.get("tier_claim") == "QNX_TARGET" and rep.get("verified_tier") is None:
        extra.append(_finding(rules, "R_UNAUTH_TARGET", "QNX_TARGET is an unauthenticated claim (binding: %s)" % rep["target_binding"]["state"], [], []))
    if rep.get("grade") == "SYNTHETIC_TEST_DATA":
        extra.append(_finding(rules, "R_SYNTHETIC", "Bundle is marked SYNTHETIC", [], []))
    return _dedup(extra + F)


def write_findings_jsonl(path, findings):
    """Append-only, idempotent: only findings whose fingerprint is not already in the file are appended."""
    have = set()
    if os.path.isfile(path):
        with open(path, "r", encoding="utf-8") as f:
            for ln in f:
                try: have.add(json.loads(ln).get("fingerprint"))
                except ValueError: pass
    new = [f for f in findings if f["fingerprint"] not in have]
    if new:
        with open(path, "a", encoding="utf-8", newline="\n") as f:
            for x in new: f.write(json.dumps(x, ensure_ascii=False) + "\n")
    return len(new)


def main(argv=None):
    import sys
    a = list(sys.argv[1:] if argv is None else argv)
    if len(a) not in (1, 2):
        print("usage: python -m pgrt.advisor <bundle_dir> [findings.jsonl]"); return 2
    try:
        res = advise_bundle(a[0])
    except AdvisoryUnavailable as ex:
        print("ADVISORY UNAVAILABLE:", ex); return 3
    if len(a) == 2:
        print("appended %d new finding(s) (duplicates skipped)" % write_findings_jsonl(a[1], res))
    else:
        print(json.dumps({"advisory": True, "authority": AUTHORITY, "findings": res}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

"""D13 four-arm extension ("d13-four-arm/2"): canonical representation, strict validation, normalisation.

ONE place defines what a four-arm observation looks like inside a pgrt bundle, so the importers, the verifier, the
incident interpreter and the advisory rules never re-interpret raw values independently.

Zones/arms (sp_zone_t order, one robot per zone):  index 0 RED, 1 BLUE, 2 GREEN, 3 YELLOW.

Statuses of a FOUR_ARM_SNAPSHOT event (the condition is part of the record; none of them is an operating state):
  OBSERVED                  validated per-zone values from the producer
  STALE                     last VALID values, explicitly older than the bridge's staleness bound
  UNSUPPORTED_LEGACY_CELL   the cell is a legacy build that does not know the four-arm query
  UNAVAILABLE_SOURCE        the cell is current but its adapter could not deliver a snapshot
  QUERY_FAILED              the bridge could not reach the cell for this poll
  INVALID                   the reply failed validation: NO values are kept
  NOT_POLLED                the bridge had not issued a four-arm query yet
  NOT_RECORDED              the record source (e.g. an older bridge build) carries no four-arm block at all
Only OBSERVED / STALE carry zones.  Per-zone validity is OBSERVED | NOT_AVAILABLE | NOT_RECORDED.

Provenance: the only producer that exists in source is the native C plant model reached through the SIMULATED PLC adapter.
A record claiming PHYSICAL provenance is rejected as unsupported (no physical adapter exists).  Nothing here is a physical
observation, and nothing here has protective authority (implies_safety_state is always false).
"""

SCHEMA = "d13-four-arm/2"
# Version 2 adds `legacy_scalar`: the legacy-compatible scalar/state fields taken from the SAME plant snapshot (same cell session
# and snapshot revision as the four zones).  Binding vocabulary:
#   SAME_SNAPSHOT   scalar fields and zones of one validated reply (comparable with each other)
#   NOT_RECORDED    the producer provided no scalar view for this snapshot
# The top-level scalar fields of a bridge line come from the legacy query, which carries NO revision: relative to a four-arm
# block they are NOT_ESTABLISHED and are never compared with it (a one-poll difference is not a plant fault).
LEGACY_BINDINGS = ("SAME_SNAPSHOT", "NOT_RECORDED")
CONSISTENCY = ("CONSISTENT", "CONTRADICTION", "NOT_ESTABLISHED", "UNAVAILABLE")
PLC_STATE_NAMES = ("IDLE", "APPROACH", "GRIP", "LIFT", "CARRY", "PLACE", "RELEASE", "RETURN", "STOPPED")
ZONES = ("RED", "BLUE", "GREEN", "YELLOW")
STEP_NAMES = ("IDLE", "INFEED", "PACKAGE_DETECTED", "IDENTIFICATION", "WEIGHING", "WEIGHT_STABLE", "CLASSIFICATION",
              "ROUTE_SELECTION", "CONVEYOR_INDEXING", "ROBOT_APPROACH", "ROBOT_GRIP", "ROBOT_LIFT", "ROBOT_TRANSFER",
              "ROBOT_PLACE", "DESTINATION_VERIFY", "PACKAGE_COMPLETE", "REJECT_ROUTE", "MANUAL_INSPECTION",
              "PROCESS_FAULT", "SAFE_STOPPED")
AMR_NAMES = ("NOT_PRESENT", "DOCKING", "DOCKED", "LOADING", "READY_TO_DEPART", "DELIVERING", "RETURNING")
LANE_CAP, AMR_CAP = 8, 6
LAYERS = ("plc_adapter_cell", "telemetry_bridge_reported")
STATUSES = ("OBSERVED", "STALE", "UNSUPPORTED_LEGACY_CELL", "UNAVAILABLE_SOURCE", "QUERY_FAILED", "INVALID", "NOT_POLLED",
            "NOT_RECORDED")
VALUE_STATUSES = ("OBSERVED", "STALE")
ZONE_VALIDITY = ("OBSERVED", "NOT_AVAILABLE", "NOT_RECORDED")
_INTS = ("amr_cargo", "lane_len", "delivered", "amr_total_loaded", "amr_docks", "step_ms", "amr_ms")


def _int(x):
    return isinstance(x, int) and not isinstance(x, bool)


def validate_zone(z, i):
    """Problems for one zone entry (empty list = valid).  Never raises."""
    if not isinstance(z, dict):
        return ["zone %d is not an object" % i]
    pr = []
    if z.get("zone") != ZONES[i]:
        pr.append("zone[%d].zone must be %s" % (i, ZONES[i]))
    if z.get("arm") != i or not _int(z.get("arm")):
        pr.append("zone[%d].arm must be %d" % (i, i))
    v = z.get("validity")
    if v not in ZONE_VALIDITY:
        pr.append("zone[%d].validity invalid" % i)
        return pr
    if v != "OBSERVED":
        return pr                      # non-observed zones carry no values to validate (and the producer sends none)
    if z.get("step") not in STEP_NAMES:
        pr.append("zone[%d].step not a known sorting step" % i)
    if z.get("amr_state") not in AMR_NAMES:
        pr.append("zone[%d].amr_state not a known AMR state" % i)
    for k in _INTS:
        if not _int(z.get(k)) or z[k] < 0:
            pr.append("zone[%d].%s must be a non-negative integer" % (i, k))
    if _int(z.get("amr_cargo")) and z["amr_cargo"] > AMR_CAP:
        pr.append("zone[%d].amr_cargo exceeds capacity" % i)
    if _int(z.get("lane_len")) and z["lane_len"] > LANE_CAP:
        pr.append("zone[%d].lane_len exceeds capacity" % i)
    h = z.get("hand_package_id")
    if h is not None and (not _int(h) or h < 0):
        pr.append("zone[%d].hand_package_id must be null or a non-negative integer" % i)
    # per-zone lane/cargo package ids (merged from the four-arm archive): must be non-negative
    # integers and their lengths must equal the depth counts lane_len / amr_cargo.
    for k, n in (("lane_ids", "lane_len"), ("cargo_ids", "amr_cargo")):
        ids = z.get(k)
        if not isinstance(ids, list) or not all(_int(x) and x >= 0 for x in ids):
            pr.append("zone[%d].%s must be a list of non-negative integers" % (i, k))
        elif _int(z.get(n)) and len(ids) != z[n]:
            pr.append("zone[%d].%s length must equal %s" % (i, k, n))
    return pr


def validate_legacy_scalar(pl):
    """Problems for the `legacy_scalar` object of a value-bearing record.  It must belong to the SAME snapshot (same session and
    revision) and may not contradict the zones of that snapshot.  Missing is allowed only as an explicit NOT_RECORDED binding."""
    ls = pl.get("legacy_scalar")
    if not isinstance(ls, dict):
        return ["legacy_scalar must be an object (binding SAME_SNAPSHOT or NOT_RECORDED)"]
    b = ls.get("binding")
    if b not in LEGACY_BINDINGS:
        return ["legacy_scalar.binding invalid"]
    if b == "NOT_RECORDED":
        return [] if len(ls) == 1 else ["legacy_scalar NOT_RECORDED must carry no values"]
    pr = []
    if ls.get("cell_session") != pl.get("cell_session"):
        pr.append("legacy_scalar.cell_session differs from the snapshot's cell_session (not the same snapshot)")
    if ls.get("snapshot_rev") != pl.get("snapshot_rev"):
        pr.append("legacy_scalar.snapshot_rev differs from the snapshot's revision (not the same snapshot)")
    if not _int(ls.get("plc_state")) or not 0 <= ls["plc_state"] < len(PLC_STATE_NAMES):
        pr.append("legacy_scalar.plc_state out of range")
    for k in ("completed_cycles", "plc_fault_mask", "cnt_manual", "cnt_reject"):
        if not _int(ls.get(k)) or ls[k] < 0:
            pr.append("legacy_scalar.%s must be a non-negative integer" % k)
    if ls.get("legacy_step") not in STEP_NAMES:
        pr.append("legacy_scalar.legacy_step not a known sorting step")
    pid = ls.get("package_id")
    if pid is not None and (not _int(pid) or pid < 0):
        pr.append("legacy_scalar.package_id must be null or a non-negative integer")
    cz = ls.get("cnt_zone")
    if not isinstance(cz, list) or len(cz) != 4 or not all(_int(x) and x >= 0 for x in cz):
        pr.append("legacy_scalar.cnt_zone must be 4 non-negative integers")
    elif isinstance(pl.get("zones"), list) and len(pl["zones"]) == 4:
        for i, z in enumerate(pl["zones"]):
            if isinstance(z, dict) and z.get("validity") == "OBSERVED" and _int(z.get("delivered")) and z["delivered"] != cz[i]:
                pr.append("legacy_scalar.cnt_zone[%d] differs from zone %s delivered of the SAME snapshot" % (i, ZONES[i]))
    return pr


def legacy_consistency(pl):
    """Comparison of the legacy-compatible scalar view with the per-arm view of the SAME snapshot.
    Returns {"status": CONSISTENT | CONTRADICTION | NOT_ESTABLISHED | UNAVAILABLE, "reason": str}.
      UNAVAILABLE      no value-bearing record / no scalar view recorded (nothing to compare)
      NOT_ESTABLISHED  the scalar view is not bound to this snapshot (session/revision missing or different)
      CONSISTENT       one snapshot, scalar step == the plant's definition applied to the arms
      CONTRADICTION    one snapshot, scalar step differs (a producer/contract defect, NOT a plant fault)
    A one-poll difference between two different revisions can never reach CONTRADICTION."""
    if not isinstance(pl, dict) or pl.get("status") not in VALUE_STATUSES or not isinstance(pl.get("zones"), list):
        return {"status": "UNAVAILABLE", "reason": "no value-bearing four-arm record"}
    ls = pl.get("legacy_scalar")
    if not isinstance(ls, dict) or ls.get("binding") != "SAME_SNAPSHOT":
        return {"status": "UNAVAILABLE", "reason": "the record carries no scalar view of the same snapshot (legacy/older producer or NOT_RECORDED)"}
    if not _int(pl.get("snapshot_rev")) or not pl.get("cell_session") or ls.get("snapshot_rev") != pl.get("snapshot_rev"):
        return {"status": "NOT_ESTABLISHED", "reason": "scalar view and arms are not tied to one session/revision"}
    zs = pl["zones"]
    if not all(isinstance(z, dict) and z.get("validity") == "OBSERVED" for z in zs):
        return {"status": "NOT_ESTABLISHED", "reason": "not every arm observed: the plant's scalar definition cannot be applied"}
    exp = "SAFE_STOPPED" if pl.get("plant_stopped") is True else next((z.get("step") for z in zs if z.get("step") != "IDLE"), pl.get("dws_step"))
    if exp == ls.get("legacy_step"):
        return {"status": "CONSISTENT", "reason": "revision %s: scalar step %s equals the plant's definition over the four arms" % (pl.get("snapshot_rev"), exp)}
    return {"status": "CONTRADICTION", "reason": "revision %s: scalar step %s but arms imply %s (same snapshot)" % (pl.get("snapshot_rev"), ls.get("legacy_step"), exp)}


def validate_payload(pl):
    """Problems for a canonical FOUR_ARM_SNAPSHOT payload.  Never raises; an INVALID record is still a valid RECORD."""
    if not isinstance(pl, dict):
        return ["payload is not an object"]
    pr = []
    if pl.get("schema") != SCHEMA:
        pr.append("schema must be %s" % SCHEMA)
    if pl.get("layer") not in LAYERS:
        pr.append("layer invalid")
    st = pl.get("status")
    if st not in STATUSES:
        pr.append("status invalid")
    if pl.get("simulated") is not True or pl.get("physical") is not False:
        pr.append("four-arm record must declare simulated=true, physical=false (no physical producer exists)")
    if pl.get("provenance") != "SIMULATED":
        pr.append("provenance must be SIMULATED (PHYSICAL is unsupported: no physical adapter exists)")
    zones = pl.get("zones")
    if st in VALUE_STATUSES:
        if not isinstance(pl.get("cell_session"), str) or not pl.get("cell_session"):
            pr.append("cell_session (string) required for a value-bearing record")
        if not _int(pl.get("snapshot_rev")) or pl["snapshot_rev"] < 1:
            pr.append("snapshot_rev must be an integer >= 1")
        if not isinstance(zones, list) or len(zones) != 4:
            pr.append("zones must be a list of exactly 4 entries (RED, BLUE, GREEN, YELLOW)")
        else:
            for i, z in enumerate(zones):
                pr += validate_zone(z, i)
            if isinstance(pl.get("complete"), bool):
                allobs = all(isinstance(z, dict) and z.get("validity") == "OBSERVED" for z in zones)
                if pl["complete"] != allobs:
                    pr.append("complete must equal 'every zone OBSERVED'")
            else:
                pr.append("complete must be a boolean")
        if pl.get("dws_step") not in STEP_NAMES:
            pr.append("dws_step not a known sorting step")
        pr += validate_legacy_scalar(pl)
    elif st in STATUSES and zones is not None:
        pr.append("a %s record must not carry zones" % st)
    if pl.get("implies_safety_state") is not False:
        pr.append("implies_safety_state must be false")
    return pr


def _zone_from_cell(z):
    """Cell observation zone (numeric step/amr ids) -> canonical zone, or None if it cannot be normalised."""
    if not isinstance(z, dict):
        return None
    out = {"zone": z.get("zone"), "arm": z.get("arm"), "validity": z.get("validity")}
    if z.get("validity") != "OBSERVED":
        return out
    s, a = z.get("step"), z.get("amr_state")
    out["step"] = STEP_NAMES[s] if _int(s) and 0 <= s < len(STEP_NAMES) else None
    out["amr_state"] = AMR_NAMES[a] if _int(a) and 0 <= a < len(AMR_NAMES) else None
    out["hand_package_id"] = z.get("hand_package_id")
    for k in _INTS:
        out[k] = z.get(k)
    out["lane_ids"] = z.get("lane_ids")
    out["cargo_ids"] = z.get("cargo_ids")
    return out


def _legacy_from_cell(ls, sess_key, rev):
    """Cell record legacy_scalar (numeric ids) -> canonical legacy_scalar (binding SAME_SNAPSHOT: same record, same lock)."""
    if not isinstance(ls, dict) or ls.get("validity") != "OBSERVED":
        return {"binding": "NOT_RECORDED"}
    s = ls.get("legacy_step")
    return {"binding": "SAME_SNAPSHOT", "cell_session": sess_key, "snapshot_rev": rev, "plc_state": ls.get("plc_state"),
            "completed_cycles": ls.get("completed_cycles"), "plc_fault_mask": ls.get("plc_fault_mask"),
            "legacy_step": STEP_NAMES[s] if _int(s) and 0 <= s < len(STEP_NAMES) else None, "package_id": ls.get("package_id"),
            "cnt_zone": ls.get("cnt_zone"), "cnt_manual": ls.get("cnt_manual"), "cnt_reject": ls.get("cnt_reject")}


def from_cell_record(pl, run_ref):
    """virtual_cell FOUR_ARM_SNAPSHOT payload -> canonical payload (numeric ids mapped; NOTHING repaired or defaulted)."""
    zs = pl.get("zones")
    sess = pl.get("fa_session")
    return {"schema": pl.get("schema"), "layer": "plc_adapter_cell", "status": "OBSERVED", "detail": None,
            "simulated": True, "physical": False, "provenance": pl.get("provenance"),
            "implies_safety_state": False,
            "cell_session": ("fa-%d" % sess) if _int(sess) and sess > 0 else None, "snapshot_rev": pl.get("snapshot_rev"),
            "emit_reason": pl.get("emit_reason"), "observed_ms": pl.get("observed_ms"), "plant_clock_ms": pl.get("plant_clock_ms"),
            "clock": "CELL_CLOCK_MONOTONIC_MS", "complete": pl.get("complete"), "plant_stopped": pl.get("plant_stopped"),
            "dws_step": STEP_NAMES[pl["dws_step"]] if _int(pl.get("dws_step")) and 0 <= pl["dws_step"] < len(STEP_NAMES) else None,
            "zones": [_zone_from_cell(z) for z in zs] if isinstance(zs, list) else None, "run_ref": run_ref,
            "legacy_scalar": _legacy_from_cell(pl.get("legacy_scalar"), ("fa-%d" % sess) if _int(sess) and sess > 0 else None, pl.get("snapshot_rev")),
            "toplevel_legacy_binding": None}


def from_bridge_block(b):
    """Bridge-reported `four_arm` object -> canonical payload.  A malformed or inconsistent block becomes status INVALID
    with NO values (the raw block stays preserved in the TELEMETRY_RECEIPT payload).  Returns (payload, problems)."""
    base = {"schema": SCHEMA, "layer": "telemetry_bridge_reported", "simulated": True, "physical": False, "provenance": "SIMULATED",
            "implies_safety_state": False, "zones": None, "detail": None, "cell_session": None, "snapshot_rev": None,
            "clock": "CELL_CLOCK_MONOTONIC_MS", "observed_ms": None, "plant_clock_ms": None, "complete": None,
            "plant_stopped": None, "dws_step": None, "stale_reported": None, "age_ms_reported": None,
            "cell_session_changes": None, "revision_anomalies": None, "legacy_scalar": None, "toplevel_legacy_binding": None}
    if not isinstance(b, dict):
        return dict(base, status="INVALID", detail="four_arm is not an object"), ["four_arm is not an object"]
    st = b.get("status")
    if st not in STATUSES:
        return dict(base, status="INVALID", detail="unknown four_arm status %r" % (st,)), ["unknown status"]
    if b.get("schema") != SCHEMA:
        return dict(base, status="INVALID", detail="unsupported four_arm schema %r" % (b.get("schema"),)), ["unsupported schema"]
    pl = dict(base, status=st, detail=b.get("detail") if isinstance(b.get("detail"), str) else None,
              stale_reported=b.get("stale") if isinstance(b.get("stale"), bool) else None,
              age_ms_reported=b.get("age_ms") if _int(b.get("age_ms")) else None,
              cell_session_changes=b.get("cell_session_changes") if _int(b.get("cell_session_changes")) else None,
              revision_anomalies=b.get("revision_anomalies") if _int(b.get("revision_anomalies")) else None)
    if st in VALUE_STATUSES:
        sess = b.get("cell_session")
        pl.update(cell_session=("fa-%d" % sess) if _int(sess) and sess > 0 else None, snapshot_rev=b.get("snapshot_rev"),
                  observed_ms=b.get("observed_ms"), plant_clock_ms=b.get("plant_clock_ms"), complete=b.get("complete"),
                  plant_stopped=b.get("plant_stopped"), dws_step=b.get("dws_step"), zones=b.get("zones"),
                  toplevel_legacy_binding=b.get("toplevel_legacy_binding") if b.get("toplevel_legacy_binding") == "NOT_ESTABLISHED" else None)
        ls = b.get("legacy_scalar")
        if isinstance(ls, dict) and ls.get("binding") == "SAME_SNAPSHOT":
            ls = dict(ls)
            if _int(ls.get("cell_session")) and ls["cell_session"] > 0:
                ls["cell_session"] = "fa-%d" % ls["cell_session"]
        pl["legacy_scalar"] = ls
        if b.get("provenance") not in ("SIMULATED_NATIVE_VIA_SIMULATED_ADAPTER",):
            return dict(base, status="INVALID", detail="unsupported provenance %r" % (b.get("provenance"),)), ["provenance"]
        pr = validate_payload(pl)
        if pr:
            return dict(base, status="INVALID", detail="; ".join(pr[:4])), pr
    return pl, []


def signature(pl):
    """Content signature that ignores revisions/timestamps/timers: changes only when a DISCRETE per-arm fact changes."""
    if pl.get("status") not in VALUE_STATUSES or not isinstance(pl.get("zones"), list):
        return (pl.get("layer"), pl.get("status"), pl.get("detail"))
    zs = tuple((z.get("validity"), z.get("step"), z.get("hand_package_id"), z.get("amr_state"), z.get("amr_cargo"),
                z.get("lane_len"), z.get("delivered"), z.get("amr_total_loaded"), z.get("amr_docks"),
                tuple(z.get("lane_ids") or ()), tuple(z.get("cargo_ids") or ()))
               if isinstance(z, dict) else None for z in pl["zones"])
    ls = pl.get("legacy_scalar") if isinstance(pl.get("legacy_scalar"), dict) else {}
    lsig = (ls.get("binding"), ls.get("plc_state"), ls.get("completed_cycles"), ls.get("plc_fault_mask"), ls.get("legacy_step"),
            ls.get("package_id"), tuple(ls.get("cnt_zone")) if isinstance(ls.get("cnt_zone"), list) else None, ls.get("cnt_manual"), ls.get("cnt_reject"))
    return (pl.get("layer"), pl.get("status"), pl.get("cell_session"), pl.get("plant_stopped"), pl.get("dws_step"), zs, lsig)

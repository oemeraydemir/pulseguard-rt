#!/usr/bin/env python3
"""Structural + consistency checks for the ACTIVE pipeline-3 fixture that
tool/check_pipeline_trace.py does not cover:
  - exact required top-level/zone keys on every row
  - every robot step that the C model defines appears at least once
  - fixture provenance and simulated inspection evidence are explicit
  - shipment routes follow the manifest only after ID/quality checks PASS
  - REJECT entries retain their decision reason and category counters
  - MANUAL has not emitted as a package entry (counter-only), REJECT is emitted
  - per-zone HAND and CARGO both occur (robot + AMR usage observed)
  - monotonic t_ms and no t_ms regression
Read-only; never writes. Usage:
  python3 tool/check_pipeline_fixture_struct.py godot/fixtures/pipeline_fixture.jsonl
"""
import json, sys

REQUIRED_TOP = {"schema", "source", "t_ms", "stopped", "dws_step", "completed",
                "manual", "reject", "quality_reject", "id_quarantine",
                "inspection_hold", "sensor_fault", "stale_data", "resume_reject",
                "interrupted", "ids", "packages", "zones"}
REQUIRED_ZONE = {"cnt", "loaded", "delivered", "docks", "amr", "rstep"}
REQUIRED_PACKAGE = {"id", "loc", "zone", "stage", "x_mm", "color", "l_cm",
                    "w_cm", "h_cm", "weight_g", "class", "dest", "evidence",
                    "sensor_source", "observed_id", "id_check", "weight_check",
                    "deformation_check", "decision", "reason", "decision_t_ms",
                    "sensors"}
PKG_LOCS = {"BELT", "DWS", "LANE", "HAND", "CARGO", "REJECT"}
ZONE_NAMES = {0: "ZONE_R", 1: "ZONE_B", 2: "ZONE_G", 3: "ZONE_Y"}
CANON_COLOR = {0: "RED", 1: "BLUE", 2: "GREEN", 3: "YELLOW"}
ID_CHECKS = {"PASS", "UNKNOWN", "MISMATCH", "DUPLICATE", "FAULT", "STALE", "INVALID"}
CHECKS = {"MISSING", "PASS", "FAIL", "FAULT", "STALE", "INVALID"}
SENSOR_SOURCES = {"SIMULATED", "FIXTURE", "DEVICE"}
SENSOR_RESULT_KEYS = {"package_id", "sequence", "timestamp_ms", "valid_until_ms",
                      "status", "source", "value", "unit"}
REJECT_REASONS = {"QUALITY_REJECT", "ID_TRACEABILITY_QUARANTINE",
                  "INSPECTION_HOLD", "SENSOR_FAULT_HOLD",
                  "STALE_DATA_HOLD", "RESUME_FALLBACK"}
VALID_STEPS = {
    "IDLE", "ROBOT_APPROACH", "ROBOT_GRIP", "ROBOT_LIFT",
    "ROBOT_TRANSFER", "ROBOT_PLACE", "DESTINATION_VERIFY",
}

rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
errs = []
observed_steps = set()
hand_seen = [0, 0, 0, 0]
cargo_seen = [0, 0, 0, 0]
prev_t = -1
manifest_colour_mismatch_routed = False

for r in rows:
    if set(r.keys()) != REQUIRED_TOP:
        errs.append(f"t={r.get('t_ms')} top-level keys mismatch: {sorted(r.keys())}")
        continue
    if r["schema"] != "pipeline-3" or r["source"] != "FIXTURE":
        errs.append(f"t={r['t_ms']} is not explicitly a pipeline-3 FIXTURE row")
    if r["reject"] != (r["quality_reject"] + r["id_quarantine"] +
                       r["inspection_hold"] + r["sensor_fault"] +
                       r["stale_data"] + r["resume_reject"]):
        errs.append(f"t={r['t_ms']} reject category counters do not sum to reject")
    z = r["zones"]
    if set(z.keys()) != REQUIRED_ZONE:
        errs.append(f"t={r['t_ms']} zone keys mismatch: {sorted(z.keys())}")
    # monotonic time
    if r["t_ms"] < prev_t:
        errs.append("t_ms regression")
    prev_t = r["t_ms"]
    steps = z["rstep"]
    if any(s not in VALID_STEPS for s in steps):
        errs.append(f"t={r['t_ms']} invalid robot step: {steps}")
    for s in steps:
        observed_steps.add(s)
    for i, p in enumerate(r["packages"]):
        if set(p.keys()) != REQUIRED_PACKAGE:
            errs.append(f"t={r['t_ms']} package keys mismatch for id={p.get('id')}")
            continue
        if p["loc"] not in PKG_LOCS:
            errs.append(f"t={r['t_ms']} unknown loc {p['loc']}")
        if p["evidence"] != "SIMULATED":
            errs.append(f"t={r['t_ms']} id={p['id']} lacks SIMULATED evidence label")
        if p["sensor_source"] not in SENSOR_SOURCES:
            errs.append(f"t={r['t_ms']} id={p['id']} has invalid sensor source")
        if p["id_check"] not in ID_CHECKS or p["weight_check"] not in CHECKS or p["deformation_check"] not in CHECKS:
            errs.append(f"t={r['t_ms']} id={p['id']} has invalid check status")
        sensors = p["sensors"]
        if set(sensors) != {"id", "weight", "deformation"}:
            errs.append(f"t={r['t_ms']} id={p['id']} sensor result set is incomplete")
        else:
            for kind, sample in sensors.items():
                if set(sample) != SENSOR_RESULT_KEYS:
                    errs.append(f"t={r['t_ms']} id={p['id']} {kind} sample keys mismatch")
                    continue
                if (sample["package_id"] != p["id"] or sample["sequence"] <= 0
                        or sample["timestamp_ms"] > sample["valid_until_ms"]
                        or sample["status"] not in CHECKS
                        or sample["source"] not in SENSOR_SOURCES):
                    errs.append(f"t={r['t_ms']} id={p['id']} {kind} sample is invalid")
                if sample["source"] == "DEVICE":
                    errs.append(f"t={r['t_ms']} id={p['id']} claims unverified DEVICE data")
                if sample["source"] != p["sensor_source"]:
                    errs.append(f"t={r['t_ms']} id={p['id']} sensor source label disagrees")
        if p["dest"] not in ZONE_NAMES.values():
            errs.append(f"t={r['t_ms']} id={p['id']} has invalid manifest target")
        if p["loc"] == "HAND" and 0 <= p["zone"] < 4:
            hand_seen[p["zone"]] = 1
        if p["loc"] == "CARGO" and 0 <= p["zone"] < 4:
            cargo_seen[p["zone"]] = 1
        if p["loc"] in ("HAND", "LANE", "CARGO"):
            zone = p["zone"]
            if not (0 <= zone < 4):
                errs.append(f"t={r['t_ms']} bad zone {zone} for loc {p['loc']}")
            elif (p["dest"] != ZONE_NAMES[zone] or p["decision"] != ZONE_NAMES[zone]
                  or p["id_check"] != "PASS" or p["weight_check"] != "PASS"
                  or p["deformation_check"] != "PASS" or p["reason"] != "NONE"):
                errs.append(f"t={r['t_ms']} id={p['id']} shipment lacks PASS checks or manifest routing")
            elif (p["decision_t_ms"] is None or any(
                    p["decision_t_ms"] > sample["valid_until_ms"]
                    for sample in p["sensors"].values())):
                errs.append(f"t={r['t_ms']} id={p['id']} routed with expired sensor data")
            elif p["color"] != CANON_COLOR[zone]:
                manifest_colour_mismatch_routed = True
        if p["loc"] == "REJECT" and p["decision"] != "REJECT":
            errs.append(f"t={r['t_ms']} id={p['id']} reject location lacks a REJECT decision")
        if p["decision"] == "REJECT":
            if p["reason"] not in REJECT_REASONS:
                errs.append(f"t={r['t_ms']} id={p['id']} reject decision lacks a reason")
            elif (p["reason"] == "QUALITY_REJECT" and
                  (p["id_check"] != "PASS" or
                   not (p["weight_check"] == "FAIL" or p["deformation_check"] == "FAIL"))):
                errs.append(f"t={r['t_ms']} id={p['id']} quality reject lacks a failed quality check")
            elif (p["reason"] == "ID_TRACEABILITY_QUARANTINE" and p["id_check"] == "PASS"):
                errs.append(f"t={r['t_ms']} id={p['id']} traceability quarantine has a passing ID")
            elif (p["reason"] == "INSPECTION_HOLD" and
                  (p["id_check"] != "PASS" or
                   not (p["weight_check"] in {"MISSING", "INVALID"} or
                        p["deformation_check"] in {"MISSING", "INVALID"}))):
                errs.append(f"t={r['t_ms']} id={p['id']} inspection hold lacks missing check data")
            elif p["reason"] == "SENSOR_FAULT_HOLD" and not any(
                    sample["status"] == "FAULT" for sample in p["sensors"].values()):
                errs.append(f"t={r['t_ms']} id={p['id']} sensor-fault hold lacks a FAULT sample")
            elif p["reason"] == "STALE_DATA_HOLD" and not any(
                    sample["status"] == "STALE" or
                    (p["decision_t_ms"] is not None and
                     p["decision_t_ms"] > sample["valid_until_ms"])
                    for sample in p["sensors"].values()):
                errs.append(f"t={r['t_ms']} id={p['id']} stale hold lacks stale/expired data")
        elif p["decision"] not in ("PENDING", "ZONE_R", "ZONE_B", "ZONE_G", "ZONE_Y"):
            errs.append(f"t={r['t_ms']} id={p['id']} has invalid non-reject decision")
    # manual is counter-only: the C trace never emits MANUAL package entries
    if any(p["loc"] == "MANUAL" for p in r["packages"]):
        errs.append(f"t={r['t_ms']} manual package entry emitted (expected counter-only)")
    reject_entries = [p for p in r["packages"] if p["loc"] == "REJECT"]
    if len(reject_entries) != r["reject"]:
        errs.append(f"t={r['t_ms']} visible reject packages do not match reject count")
    if sum(p["reason"] == "QUALITY_REJECT" for p in reject_entries) != r["quality_reject"]:
        errs.append(f"t={r['t_ms']} QUALITY_REJECT entries do not match their counter")
    if sum(p["reason"] == "ID_TRACEABILITY_QUARANTINE" for p in reject_entries) != r["id_quarantine"]:
        errs.append(f"t={r['t_ms']} traceability entries do not match their counter")
    if sum(p["reason"] == "INSPECTION_HOLD" for p in reject_entries) != r["inspection_hold"]:
        errs.append(f"t={r['t_ms']} inspection-hold entries do not match their counter")
    if sum(p["reason"] == "SENSOR_FAULT_HOLD" for p in reject_entries) != r["sensor_fault"]:
        errs.append(f"t={r['t_ms']} sensor-fault entries do not match their counter")
    if sum(p["reason"] == "STALE_DATA_HOLD" for p in reject_entries) != r["stale_data"]:
        errs.append(f"t={r['t_ms']} stale-data entries do not match their counter")
    if sum(p["reason"] == "RESUME_FALLBACK" for p in reject_entries) != r["resume_reject"]:
        errs.append(f"t={r['t_ms']} resume-fallback entries do not match their counter")

# robot-step coverage
for s in sorted(VALID_STEPS):
    if s not in observed_steps:
        errs.append(f"robot step never observed in fixture: {s}")

for z in range(4):
    if not hand_seen[z]:
        errs.append(f"zone {z}: no HAND (robot) episode in fixture")
    if not cargo_seen[z]:
        errs.append(f"zone {z}: no CARGO (AMR) episode in fixture")
if not manifest_colour_mismatch_routed:
    errs.append("fixture has no all-PASS colour/manifest mismatch routed by manifest")

if rows:
    last = rows[-1]
    if last["ids"] != last["completed"]:
        errs.append(f"final ids({last['ids']}) != completed({last['completed']})")

print(f"rows={len(rows)} steps_seen={sorted(observed_steps)} "
      f"hand_seen={hand_seen} cargo_seen={cargo_seen}")
print("STRUCT_CHECK FAIL: " + "; ".join(errs[:8]) if errs else "STRUCT_CHECK PASS")
sys.exit(1 if errs else 0)

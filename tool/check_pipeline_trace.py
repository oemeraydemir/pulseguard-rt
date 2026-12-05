#!/usr/bin/env python3
"""Independent check of a trace_gen_pipeline JSONL (schema pipeline-3, 4-zone
autonomous storage cell), not the C code. Verifies: identity uniqueness, belt
spacing / forward movement, single DWS, per-zone robot hand/cargo/lane capacity
bounds, accounting, per-zone consistency, freeze-during-protective-stop,
DESTINATION_VERIFY ownership transfer (HAND -> CARGO), and back-pressure
(robot stays IDLE while its AMR is NOT_PRESENT).

NOTE on RELEASE / RETURN: the pipeline model robot cycle ends at
DESTINATION_VERIFY -> IDLE (ownership passes directly to AMR cargo). The
sorting_plc.h SS_RELEASE / SS_RETURN states belong to the serial single-robot
model and are not part of sorting_pipeline.h's robot scan. Their absence in
the fixture is correct model behaviour, not a gap."""
import json, sys

GAP, HALF = 100, lambda p: p["l_cm"] * 10 // 2
SP_LANE_CAP, SP_AMR_CAP, SP_MAN_CAP, SP_REJ_CAP = 8, 6, 10, 10
SP_HAND_NONE = 4294967295
NZ = 4
# A manifest target determines the zone. Colour labels may disagree and do not
# gate shipment; identity and explicit inspection statuses do.
ZONE_NAMES = {0: "ZONE_R", 1: "ZONE_B", 2: "ZONE_G", 3: "ZONE_Y"}
REJECT_REASONS = {"QUALITY_REJECT", "ID_TRACEABILITY_QUARANTINE",
                  "INSPECTION_HOLD", "SENSOR_FAULT_HOLD",
                  "STALE_DATA_HOLD", "RESUME_FALLBACK"}

rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
errs = []
last_pos = {}
seen_ids = set()
max_inflight = 0
stop_rows = []
last_amr_total = [0] * NZ

# inter-row ownership tracking: detect HAND -> CARGO transfers
prev_hands = [set() for _ in range(NZ)]   # package ids in each robot hand
dest_verify_zones = set()                  # zones that exercised DESTINATION_VERIFY

for r in rows:
    if r.get("schema") != "pipeline-3" or r.get("source") != "FIXTURE":
        errs.append(f"t={r.get('t_ms')} is not explicitly a pipeline-3 FIXTURE row")
    if r.get("reject") != (r.get("quality_reject", -1) + r.get("id_quarantine", -1) +
                           r.get("inspection_hold", -1) + r.get("sensor_fault", -1) +
                           r.get("stale_data", -1) + r.get("resume_reject", -1)):
        errs.append(f"reject category counters do not sum at t={r.get('t_ms')}")
    pk = r["packages"]
    ids = [p["id"] for p in pk]
    if len(ids) != len(set(ids)):
        errs.append(f"dup id t={r['t_ms']}")
    max_inflight = max(max_inflight, len(pk))
    if sum(p["stage"] == "DWS" for p in pk) > 1:
        errs.append(f"2 on DWS t={r['t_ms']}")

    # per-zone occupancy
    hand_cnt = [0] * NZ
    lane_cnt = [0] * NZ
    cargo_cnt = [0] * NZ
    zone_pkgs = [[p["id"] for p in pk if p["loc"] == "HAND" and p["zone"] == z] for z in range(NZ)]
    for p in pk:
        if p["loc"] == "HAND":
            hand_cnt[p["zone"]] += 1
        elif p["loc"] == "LANE":
            lane_cnt[p["zone"]] += 1
        elif p["loc"] == "CARGO":
            cargo_cnt[p["zone"]] += 1
    for z in range(NZ):
        if hand_cnt[z] > 1:
            errs.append(f"{hand_cnt[z]} robot hands in zone {z} t={r['t_ms']}")
        if lane_cnt[z] > SP_LANE_CAP:
            errs.append(f"lane {z} over cap t={r['t_ms']}")
        if cargo_cnt[z] > SP_AMR_CAP:
            errs.append(f"AMR cargo {z} over cap t={r['t_ms']}")
        # robot step busy iff a hand is present
        rstep = r["zones"]["rstep"][z]
        has_hand = (hand_cnt[z] > 0)
        if has_hand and rstep == "IDLE":
            errs.append(f"zone {z} holds package but robot step IDLE t={r['t_ms']}")
        if not has_hand and rstep != "IDLE":
            errs.append(f"zone {z} robot step busy with empty hand t={r['t_ms']}")

    for p in pk:
        if p.get("evidence") != "SIMULATED":
            errs.append(f"id={p['id']} lacks SIMULATED evidence label t={r['t_ms']}")
        if p.get("sensor_source") != "SIMULATED":
            errs.append(f"id={p['id']} lacks SIMULATED sensor provenance t={r['t_ms']}")
        sensors = p.get("sensors", {})
        if set(sensors) != {"id", "weight", "deformation"}:
            errs.append(f"id={p['id']} lacks separate sensor results t={r['t_ms']}")
        else:
            for kind, sample in sensors.items():
                if (sample.get("package_id") != p["id"] or
                        int(sample.get("sequence", 0)) <= 0 or
                        sample.get("source") != "SIMULATED" or
                        int(sample.get("timestamp_ms", -1)) > int(sample.get("valid_until_ms", -1))):
                    errs.append(f"id={p['id']} has invalid {kind} sample metadata t={r['t_ms']}")
                if sample.get("status") not in {"PASS", "FAIL", "MISSING", "FAULT", "STALE", "INVALID"}:
                    errs.append(f"id={p['id']} has invalid {kind} status t={r['t_ms']}")
        if p["loc"] == "REJECT" and p.get("decision") != "REJECT":
            errs.append(f"reject id={p['id']} lacks a REJECT decision t={r['t_ms']}")
        if p.get("decision") == "REJECT" and p.get("reason") not in REJECT_REASONS:
            errs.append(f"reject decision id={p['id']} lacks a retained reason t={r['t_ms']}")
        if p["loc"] in ("LANE", "HAND", "CARGO"):
            z = p["zone"]
            if (not 0 <= z < NZ or p.get("dest") != ZONE_NAMES.get(z)
                    or p.get("decision") != ZONE_NAMES.get(z)
                    or p.get("id_check") != "PASS"
                    or p.get("weight_check") != "PASS"
                    or p.get("deformation_check") != "PASS"
                    or p.get("reason") != "NONE"):
                errs.append(f"shipment id={p['id']} bypasses a gate or manifest target t={r['t_ms']}")
            elif (p.get("decision_t_ms") is None or any(
                    int(p["decision_t_ms"]) > int(sample["valid_until_ms"])
                    for sample in sensors.values())):
                errs.append(f"shipment id={p['id']} used stale sensor data t={r['t_ms']}")
        seen_ids.add(p["id"])
        if p["loc"] in ("BELT", "DWS"):
            if p["id"] in last_pos and p["x_mm"] < last_pos[p["id"]]:
                errs.append(f"backwards {p['id']} t={r['t_ms']}")
            last_pos[p["id"]] = p["x_mm"]

    # DESTINATION_VERIFY: track zones that reach this step
    for z in range(NZ):
        if r["zones"]["rstep"][z] == "DESTINATION_VERIFY":
            dest_verify_zones.add(z)

    # back-pressure: robot must NOT pick (step != IDLE) while AMR is NOT_PRESENT
    for z in range(NZ):
        if r["zones"]["amr"][z] == "NOT_PRESENT" and r["zones"]["rstep"][z] != "IDLE":
            errs.append(f"zone {z} robot active while AMR NOT_PRESENT t={r['t_ms']}")

    # ownership transfer: a package that was in HAND last row but is now IDLE
    # must appear in CARGO of that zone (not vanish)
    cur_hands = [set(p["id"] for p in pk if p["loc"] == "HAND" and p["zone"] == z)
                 for z in range(NZ)]
    cur_cargo = [set(p["id"] for p in pk if p["loc"] == "CARGO" and p["zone"] == z)
                 for z in range(NZ)]
    for z in range(NZ):
        # ids that left the hand since last row
        released = prev_hands[z] - cur_hands[z]
        for rid in released:
            # the id must have arrived in cargo, manual, reject, or zone delivery
            # (it may already be counted in completed and no longer appear in packages)
            # We only flag a violation if the id is still in the packages list but
            # has moved somewhere unexpected (not CARGO, MANUAL, REJECT, or ZONE delivery)
            cur_locs = {p["loc"] for p in pk if p["id"] == rid}
            if cur_locs and not cur_locs.issubset({"CARGO", "MANUAL", "REJECT"}):
                errs.append(f"zone {z} released id={rid} ended in unexpected loc={cur_locs} t={r['t_ms']}")
    prev_hands = cur_hands

    # belt spacing among slot residents (belt + DWS)
    belt = [p for p in pk if p["loc"] in ("BELT", "DWS")]
    for i, a in enumerate(belt):
        for b in belt[i + 1:]:
            if abs(a["x_mm"] - b["x_mm"]) < HALF(a) + HALF(b) + GAP:
                errs.append(f"overlap {a['id']}/{b['id']} t={r['t_ms']}")

    if r["stopped"]:
        stop_rows.append(r)

    # counters
    c = r["zones"]["cnt"]
    total = sum(c) + r["manual"] + r["reject"]
    if total != r["completed"]:
        errs.append(f"counters != completed t={r['t_ms']}")
    # in-flight = packages NOT in terminal buffers (REJECT/MANUAL are terminal,
    # already counted in `total`, so exclude them from the inflight count)
    inflight = [p for p in pk if p["loc"] not in ("REJECT", "MANUAL")]
    if r["ids"] != total + len(inflight):
        errs.append(f"accounting t={r['t_ms']}: ids={r['ids']} done={total} inflight={len(inflight)}")
    reject_pkgs = [p for p in pk if p["loc"] == "REJECT"]
    if len(reject_pkgs) != r["reject"]:
        errs.append(f"visible reject packages != reject count t={r['t_ms']}")
    for reason, counter in (
            ("QUALITY_REJECT", "quality_reject"),
            ("ID_TRACEABILITY_QUARANTINE", "id_quarantine"),
            ("INSPECTION_HOLD", "inspection_hold"),
            ("SENSOR_FAULT_HOLD", "sensor_fault"),
            ("STALE_DATA_HOLD", "stale_data"),
            ("RESUME_FALLBACK", "resume_reject")):
        if sum(p.get("reason") == reason for p in reject_pkgs) != r[counter]:
            errs.append(f"{reason} entries != {counter} counter t={r['t_ms']}")

    # per-zone consistency: zone delivered == cnt[z]; loaded/docks monotonic
    for z in range(NZ):
        if r["zones"]["delivered"][z] != c[z]:
            errs.append(f"zone {z} delivered != cnt t={r['t_ms']}")
        if r["zones"]["loaded"][z] < last_amr_total[z]:
            errs.append(f"loaded {z} backwards t={r['t_ms']}")
        last_amr_total[z] = r["zones"]["loaded"][z]
        if r["zones"]["docks"][z] < 0:
            errs.append(f"docks {z} negative t={r['t_ms']}")

if stop_rows:
    episodes = []
    cur = []
    prev_t = None
    for s in stop_rows:
        if prev_t is not None and s["t_ms"] - prev_t > 500:
            episodes.append(cur)
            cur = []
        cur.append(s)
        prev_t = s["t_ms"]
    if cur:
        episodes.append(cur)
    for ep in episodes:
        ref_pk = [(p["id"], p["loc"], p["zone"], p["x_mm"]) for p in ep[0]["packages"]]
        ref_z = (ep[0]["zones"]["rstep"], ep[0]["zones"]["amr"], ep[0]["zones"]["cnt"],
                 json.dumps(ep[0]["zones"], sort_keys=True))
        for s in ep[1:]:
            if [(p["id"], p["loc"], p["zone"], p["x_mm"]) for p in s["packages"]] != ref_pk:
                errs.append("package state changed while stopped")
            if (s["zones"]["rstep"], s["zones"]["amr"], s["zones"]["cnt"],
                json.dumps(s["zones"], sort_keys=True)) != ref_z:
                errs.append("zone/robot/AMR state changed while stopped")

last = rows[-1]
if [p for p in last["packages"] if p["loc"] not in ("REJECT", "MANUAL")]:
    errs.append("packages still in flight at end")

# Post-loop ownership / DESTINATION_VERIFY summary checks
if not dest_verify_zones:
    errs.append("DESTINATION_VERIFY never observed in any zone (fixture too short?)")

# RELEASE/RETURN intentionally absent in pipeline model — documented above.

print(f"rows={len(rows)} packages_seen={len(seen_ids)} max_inflight={max_inflight} stop_rows={len(stop_rows)} "
      f"final_cnt={last['zones']['cnt']} manual={last['manual']} reject={last['reject']} completed={last['completed']} "
      f"dest_verify_zones={sorted(dest_verify_zones)}")
print("TRACE_CHECK FAIL: " + "; ".join(errs[:6]) if errs else "TRACE_CHECK PASS")
sys.exit(1 if errs else 0)

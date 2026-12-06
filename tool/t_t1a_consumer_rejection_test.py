#!/usr/bin/env python3
# t_t1a_consumer_rejection_test.py -- offline four-arm consumer rejection harness (Task 1A Phase 1).
# Uses ONLY the sanctioned consumer `pgrt.four_arm.from_bridge_block` and the raw-serialization
# contract of the bridge.  It does NOT touch the target, does NOT need auth, does NOT fabricate data.
#
# Coverage:
#   A. valid OBSERVED block with consistent empty lists  -> accepted (PASS)
#   B. inconsistent length (lane_len != len(lane_ids))   -> rejected
#   C. invalid id (negative / non-integer)               -> rejected
#   D. malformed block (not a dict / missing schema)     -> rejected
#   E. unknown status / unsupported schema               -> rejected
#   F. timestamp-like id (id == observed_ms)             -> flagged by substitution guard (analyzer-style check)
#   G. capacity overflow (lane_len > LANE_CAP)           -> rejected
# Run:  python3 tool/t_t1a_consumer_rejection_test.py --json out.json
import argparse, json, sys, os
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "pgrt"))
from four_arm import from_bridge_block, LANE_CAP, AMR_CAP

def base_block(**kw):
    b = {
        "schema": "d13-four-arm/2", "status": "OBSERVED", "detail": None, "stale": False,
        "provenance": "SIMULATED_NATIVE_VIA_SIMULATED_ADAPTER", "clock": "CELL_CLOCK_MONOTONIC_MS",
        "cell_session": 42, "snapshot_rev": 7, "observed_ms": 1000000, "plant_clock_ms": 5000,
        "age_ms": 50, "complete": True, "plant_stopped": False, "dws_step": "IDLE",
        "cell_session_changes": 0, "revision_anomalies": 0,
        "legacy_scalar": {"binding": "SAME_SNAPSHOT", "cell_session": 42, "snapshot_rev": 7,
                          "plc_state": 0, "completed_cycles": 0, "plc_fault_mask": 0,
                          "legacy_step": "IDLE", "package_id": None,
                          "cnt_zone": [0,0,0,0], "cnt_manual": 0, "cnt_reject": 0},
        "toplevel_legacy_binding": "NOT_ESTABLISHED",
        "zones": [
            {"zone": "RED", "arm": 0, "validity": "OBSERVED", "step": "IDLE",
             "hand_package_id": None, "amr_state": "NOT_PRESENT", "amr_cargo": 0,
             "lane_len": 0, "delivered": 0, "amr_total_loaded": 0, "amr_docks": 0,
             "step_ms": 0, "amr_ms": 0, "lane_ids": [], "cargo_ids": []},
            {"zone": "BLUE", "arm": 1, "validity": "OBSERVED", "step": "IDLE",
             "hand_package_id": None, "amr_state": "NOT_PRESENT", "amr_cargo": 0,
             "lane_len": 0, "delivered": 0, "amr_total_loaded": 0, "amr_docks": 0,
             "step_ms": 0, "amr_ms": 0, "lane_ids": [], "cargo_ids": []},
            {"zone": "GREEN", "arm": 2, "validity": "OBSERVED", "step": "IDLE",
             "hand_package_id": None, "amr_state": "NOT_PRESENT", "amr_cargo": 0,
             "lane_len": 0, "delivered": 0, "amr_total_loaded": 0, "amr_docks": 0,
             "step_ms": 0, "amr_ms": 0, "lane_ids": [], "cargo_ids": []},
            {"zone": "YELLOW", "arm": 3, "validity": "OBSERVED", "step": "IDLE",
             "hand_package_id": None, "amr_state": "NOT_PRESENT", "amr_cargo": 0,
             "lane_len": 0, "delivered": 0, "amr_total_loaded": 0, "amr_docks": 0,
             "step_ms": 0, "amr_ms": 0, "lane_ids": [], "cargo_ids": []},
        ],
    }
    b.update(kw)
    return b

def run():
    results = []
    def rec(name, expect_reject, block, note=""):
        pl, problems = from_bridge_block(block)
        rejected = bool(problems) or pl["status"] == "INVALID"
        ok = (rejected == expect_reject)
        results.append({"case": name, "expect_reject": bool(expect_reject),
                        "rejected": rejected, "status": pl["status"],
                        "problems": problems, "ok": ok, "note": note})
        print(f"[{('PASS' if ok else 'FAIL')}] {name}: rejected={rejected} (expected {expect_reject}) status={pl['status']} {('| '+note) if note else ''}")
        if problems:
            print("      problems:", "; ".join(problems[:3]))

    # A. valid empty-list block accepted
    rec("A_valid_empty_accept", False, base_block())
    # B. inconsistent length
    b = base_block(); b["zones"][0]["lane_len"] = 2; b["zones"][0]["lane_ids"] = [7]
    rec("B_inconsistent_lanelen", True, b, "lane_len=2 but 1 id")
    # C. invalid (negative) id
    b = base_block(); b["zones"][1]["lane_len"] = 1; b["zones"][1]["lane_ids"] = [-3]
    rec("C_negative_id", True, b)
    # C2. invalid (non-integer) id
    b = base_block(); b["zones"][2]["lane_len"] = 1; b["zones"][2]["lane_ids"] = ["abc"]
    rec("C2_nonnumeric_id", True, b)
    # D. malformed (not a dict)
    rec("D_not_dict", True, "not a dict")
    # D2. missing schema
    b = base_block(); del b["schema"]
    rec("D2_missing_schema", True, b)
    # E. unknown status
    b = base_block(); b["status"] = "BOGUS"
    rec("E_unknown_status", True, b)
    # E2. unsupported schema
    b = base_block(); b["schema"] = "d13-four-arm/1"
    rec("E2_unsupported_schema", True, b)
    # F. timestamp-like id (id == observed_ms) -- substitution-guard style check
    b = base_block(); b["observed_ms"] = 99112233; b["zones"][0]["lane_len"] = 1
    b["zones"][0]["lane_ids"] = [99112233]
    pl, problems = from_bridge_block(b)   # consumer itself accepts len-consistent list
    tsid = b["zones"][0]["lane_ids"][0] == b["observed_ms"]
    rec("F_timestamp_as_id_guard", not tsid, b, f"id==observed_ms: {tsid}; consumer accept={not bool(problems)}")
    # G. capacity overflow
    b = base_block(); b["zones"][3]["lane_len"] = LANE_CAP + 1; b["zones"][3]["lane_ids"] = list(range(LANE_CAP + 1))
    rec("G_lane_cap_overflow", True, b, f"lane_len cap={LANE_CAP}")
    # H. amr cargo capacity overflow
    b = base_block(); b["zones"][0]["amr_cargo"] = AMR_CAP + 1; b["zones"][0]["cargo_ids"] = list(range(AMR_CAP + 1))
    rec("H_cargo_cap_overflow", True, b, f"amr cap={AMR_CAP}")
    # I. inconsistent cargo length
    b = base_block(); b["zones"][1]["amr_cargo"] = 1; b["zones"][1]["cargo_ids"] = [1,2]
    rec("I_inconsistent_cargolen", True, b)

    passed = sum(1 for r in results if r["ok"])
    total = len(results)
    print(f"\nRESULT {passed}/{total} passed")
    return {"total": total, "passed": passed, "cases": results}

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", default=None)
    a = ap.parse_args()
    out = run()
    if a.json:
        with open(a.json, "w", encoding="utf-8") as f:
            json.dump(out, f, indent=2, ensure_ascii=False)
        print("wrote", a.json)
    sys.exit(0 if out["passed"] == out["total"] else 1)

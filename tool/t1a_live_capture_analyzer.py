#!/usr/bin/env python3
"""Task 1A live-capture analyzer (read-only, offline).

Input : raw bridge JSON lines exactly as served by telemetry_bridge on TCP :7777 (one JSON object per line, e.g. the files
        06_*_LIVE_D13_BRIDGE_EVIDENCE.json).  The input is NEVER modified.  Lines that are not JSON objects are counted, not hidden.
Checks: per line   - sanctioned consumer pgrt.four_arm.from_bridge_block accepts the block (status OBSERVED, no problems)
        per zone   - len(lane_ids)==lane_len, len(cargo_ids)==amr_cargo, caps (<=8 / <=6), ids are positive integers,
                     id never equals a timestamp/counter field of the same line (substitution guard), empty list <=> length 0
        stage 3->4 - consumer payload zones carry the SAME lists as the raw JSON (no drop / change by the parser)
        over time  - same snapshot_rev => identical lists; per-zone transitions (enter / leave / replace) between revisions
        context    - protective_state / plant_stopped / completed_cycles, so a frozen plant is reported as such
Verdict words: PASS / FAIL / NOT_EXERCISED (scenario absent from the capture).  NOT_EXERCISED is never reported as PASS.
Usage: t1a_live_capture_analyzer.py capture.jsonl [more.jsonl ...] [--json out.json]
Exit : 0 = no FAIL and every scenario exercised; 1 = FAIL; 3 = no FAIL but at least one scenario NOT_EXERCISED.
"""
import json, os, sys, collections
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "pgrt"))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pgrt import four_arm as fa

LANE_CAP, CARGO_CAP = 8, 6
COUNTER_KEYS = ("timestamp", "plc_snapshot_timestamp", "last_valid_timestamp", "poll_seq", "manager_uptime_ms", "completed_cycles",
                "current_cycle", "cnt_A", "cnt_B", "cnt_C", "cnt_manual", "cnt_reject", "cnt_Y")
FA_COUNTER_KEYS = ("snapshot_rev", "observed_ms", "plant_clock_ms", "age_ms", "cell_session")

def load(path):
    rows, bad = [], 0
    for n, l in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        l = l.strip()
        if not l.startswith("{"):
            if l: bad += 1
            continue
        try: rows.append((n, json.loads(l)))
        except ValueError: bad += 1
    return rows, bad

def analyze(paths):
    R = {"files": paths, "lines": 0, "unparsed_lines": 0, "no_four_arm": 0, "consumer_accepted": 0, "consumer_rejected": 0,
         "rejection_reasons": collections.Counter(), "zone_checks": 0, "zone_mismatches": [], "substitution_hits": [], "bad_id_values": [],
         "stage34_diffs": [], "same_rev_diffs": [], "context": collections.Counter(), "cycles": set(),
         "lane_nonempty_obs": collections.Counter(), "cargo_nonempty_obs": collections.Counter(),
         "lane_ids_seen": set(), "cargo_ids_seen": set(), "transitions": collections.Counter(), "empty_list_ok": 0, "empty_list_bad": 0,
         "warnings": []}
    last = {}          # (file, zone) -> (rev, lane, cargo)
    by_rev = {}        # (file, rev, zone) -> (lane, cargo)
    for path in paths:
        rows, bad = load(path); R["unparsed_lines"] += bad
        for n, d in rows:
            R["lines"] += 1
            b = d.get("four_arm")
            if not isinstance(b, dict): R["no_four_arm"] += 1; continue
            R["context"][(d.get("protective_state"), bool(b.get("plant_stopped")), bool(d.get("fault_active")))] += 1
            R["cycles"].add(d.get("completed_cycles"))
            payload, problems = fa.from_bridge_block(b)
            if problems or payload.get("status") != "OBSERVED":
                R["consumer_rejected"] += 1
                for p in problems or [str(payload.get("status"))]: R["rejection_reasons"][p[:110]] += 1
            else:
                R["consumer_accepted"] += 1
            counters = {str(d.get(k)) for k in COUNTER_KEYS if isinstance(d.get(k), int)} | {str(b.get(k)) for k in FA_COUNTER_KEYS if isinstance(b.get(k), int)}
            rev = b.get("snapshot_rev")
            for i, z in enumerate(b.get("zones") or []):
                R["zone_checks"] += 1
                ll, cl = z.get("lane_len"), z.get("amr_cargo")
                li, ci = z.get("lane_ids"), z.get("cargo_ids")
                where = "%s:%d zone[%d]" % (os.path.basename(path), n, i)
                if not (isinstance(li, list) and isinstance(ci, list) and isinstance(ll, int) and isinstance(cl, int)):
                    R["zone_mismatches"].append(where + " lane/cargo fields missing or not list/int"); continue
                if len(li) != ll: R["zone_mismatches"].append("%s len(lane_ids)=%d != lane_len=%d" % (where, len(li), ll))
                if len(ci) != cl: R["zone_mismatches"].append("%s len(cargo_ids)=%d != amr_cargo=%d" % (where, len(ci), cl))
                if ll > LANE_CAP or cl > CARGO_CAP: R["zone_mismatches"].append(where + " count above capacity")
                for kind, ids in (("lane", li), ("cargo", ci)):
                    if not ids: R["empty_list_ok"] += 1
                    for v in ids:
                        if not (isinstance(v, int) and not isinstance(v, bool) and v > 0): R["bad_id_values"].append("%s %s id %r" % (where, kind, v))
                        elif str(v) in counters and v > 100000: R["substitution_hits"].append("%s %s id %d equals a timestamp/counter field" % (where, kind, v))
                    if len(set(ids)) != len(ids): R["warnings"].append("%s duplicate %s ids %r (not prohibited by the C contract)" % (where, kind, ids))
                if li: R["lane_nonempty_obs"][i] += 1; R["lane_ids_seen"].update(v for v in li if isinstance(v, int))
                if ci: R["cargo_nonempty_obs"][i] += 1; R["cargo_ids_seen"].update(v for v in ci if isinstance(v, int))
                pz = ((payload.get("zones") or [None] * 4) + [None] * 4)[i] if payload.get("zones") else None
                if isinstance(pz, dict) and not problems and (pz.get("lane_ids") != li or pz.get("cargo_ids") != ci):
                    R["stage34_diffs"].append(where + " consumer payload lists differ from raw JSON")
                key = (path, i)
                if isinstance(rev, int):
                    prev = by_rev.get((path, rev, i))
                    if prev is not None and prev != (li, ci): R["same_rev_diffs"].append("%s rev=%d lists differ between observations of the same revision" % (where, rev))
                    by_rev[(path, rev, i)] = (li, ci)
                    if key in last and last[key][0] != rev:
                        _, pl, pc = last[key]
                        for kind, old, new in (("lane", pl, li), ("cargo", pc, ci)):
                            if old != new:
                                R["transitions"]["%s %s" % (kind, "enter" if set(new) - set(old) else "") + ("/leave" if set(old) - set(new) else "")] += 1
                    last[key] = (rev, li, ci)
    return R

def verdicts(R):
    V = []
    frozen = bool(R["context"]) and all(k[1] for k in R["context"])
    allacc = R["lines"] and R["consumer_rejected"] == 0 and R["consumer_accepted"] > 0
    V.append(("Consumer accepts every captured block", "PASS" if allacc else "FAIL", "%d accepted / %d rejected of %d lines" % (R["consumer_accepted"], R["consumer_rejected"], R["lines"])))
    ok_len = not R["zone_mismatches"] and R["zone_checks"] > 0
    V.append(("Empty-list behaviour (empty zone -> [] and length 0)", "PASS" if ok_len and R["empty_list_ok"] else "FAIL", "%d empty lists, mismatches=%d" % (R["empty_list_ok"], len(R["zone_mismatches"]))))
    ne = sum(R["lane_nonempty_obs"].values())
    V.append(("Non-empty lane data live", ("PASS" if ok_len else "FAIL") if ne else "NOT_EXERCISED", "zones with lane_len>0: %s, distinct lane ids %s" % (dict(R["lane_nonempty_obs"]), sorted(R["lane_ids_seen"]))))
    V.append(("Multiple lane package identities", "PASS" if len(R["lane_ids_seen"]) >= 2 else "NOT_EXERCISED", "%d distinct" % len(R["lane_ids_seen"])))
    nc = sum(R["cargo_nonempty_obs"].values())
    V.append(("Non-empty AMR cargo data live", ("PASS" if ok_len else "FAIL") if nc else "NOT_EXERCISED", "zones with amr_cargo>0: %s, distinct cargo ids %s" % (dict(R["cargo_nonempty_obs"]), sorted(R["cargo_ids_seen"]))))
    V.append(("Ids stable within a snapshot revision", "FAIL" if R["same_rev_diffs"] else ("PASS" if (ne or nc) else "NOT_EXERCISED"), "%d differences" % len(R["same_rev_diffs"])))
    V.append(("Enter / leave transitions observed", "PASS" if R["transitions"] else "NOT_EXERCISED", dict(R["transitions"]) or "none"))
    V.append(("No timestamp/counter/garbage as id; ids positive ints", "FAIL" if (R["substitution_hits"] or R["bad_id_values"]) else ("PASS" if (ne or nc) else "NOT_EXERCISED"), "hits=%d bad=%d" % (len(R["substitution_hits"]), len(R["bad_id_values"]))))
    V.append(("Raw JSON -> consumer payload identity (no drop/change)", "FAIL" if R["stage34_diffs"] else ("PASS" if (ne or nc) else "NOT_EXERCISED"), "%d differences" % len(R["stage34_diffs"])))
    return V, frozen

def main(argv):
    out = None; paths = []
    i = 1
    while i < len(argv):
        if argv[i] == "--json": out = argv[i + 1]; i += 2
        else: paths.append(argv[i]); i += 1
    if not paths: print(__doc__); return 2
    R = analyze(paths); V, frozen = verdicts(R)
    print("FILES", ", ".join(os.path.basename(p) for p in paths))
    print("LINES %d (unparsed %d, without four_arm %d)" % (R["lines"], R["unparsed_lines"], R["no_four_arm"]))
    print("CONTEXT (protective_state, plant_stopped, fault_active) -> lines: %s ; completed_cycles seen: %s" % (dict(R["context"]), sorted(c for c in R["cycles"] if c is not None)))
    if frozen: print("NOTE plant_stopped=true in EVERY line: the simulated plant was frozen by the safety state, so package flow cannot be expected in this capture.")
    if R["rejection_reasons"]: print("REJECTION REASONS", dict(R["rejection_reasons"]))
    for m in R["zone_mismatches"][:10]: print("MISMATCH", m)
    for w in R["warnings"][:10]: print("WARNING", w)
    for name, v, det in V: print("%-14s %s :: %s" % (v, name, det))
    if out:
        j = {k: (sorted(v) if isinstance(v, set) else dict(v) if isinstance(v, collections.Counter) else v) for k, v in R.items() if k != "context"}
        j["context"] = {str(k): v for k, v in R["context"].items()}; j["verdicts"] = V
        json.dump(j, open(out, "w"), indent=1, default=str)
    if any(v == "FAIL" for _, v, _ in V): return 1
    return 3 if any(v == "NOT_EXERCISED" for _, v, _ in V) else 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))

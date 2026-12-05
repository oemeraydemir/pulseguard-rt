#!/usr/bin/env python3
"""Export a virtual-factory scenario as a replayable SIMULATION TRACE for the Godot cockpit (schema pulseguard.factory_trace/1).

EVIDENCE CLASS: SIMULATION / SYNTHETIC.  A trace is the recorded output of tool/virtual_factory.py (software plant + software PLC).
It is not a PGRT evidence bundle, not live data, not QNX output and not physical.  The player holds the last recorded frame between
samples and never interpolates.  `frames_sha256` detects accidental or malicious edits of the frames (it is a hash, not an
authority); an optional DEMO-PKI signature binds it to a project-issued identity (DEMO class, never production authentication).

Canonical frame line (identical in Godot, which recomputes the hash):
    t_ms|plc_state|faults|motion|a0a1a2a3|pid:cls:x(3 decimals):code,...      (one line per frame, each terminated by LF)
"""
import argparse, hashlib, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import virtual_factory as vf  # noqa: E402

SCHEMA = "pulseguard.factory_trace/1"
DESCRIPTIONS = {
    "normal_production": "Normal production for 95 s: products are classified, routed to their arm and sorted.",
    "heartbeat_timeout": "The controller stops its heartbeat; the PLC faults and de-energises the belt; recovery needs an accepted reset.",
    "plc_link_loss": "The bus link drops for 2 s: heartbeat and comms faults, belt de-energised, explicit reset to recover.",
    "sensor_fault": "A sensor fault is injected into the PLC: belt de-energised; reset is refused until the fault is cleared.",
    "conveyor_jam": "A product jams on the moving belt; the supervisor latches SAFE_STOP; recovery needs the jam cleared, the demand released and a reset.",
    "close_pair_defer": "Two products for the same arm 0.3 s apart; the controller waits for the arm and sorts both.",
    "close_pair_strict": "Same two products, but the controller sends at once: the PLC refuses (arm busy) and the second product leaves on the reject end.",
    "replay_injection": "An old command and a same-sequence rewrite are injected: the PLC rejects them, no arm moves.",
}
NOT_RECORDED = ["arm kinematics / joint positions", "physical motion", "anything between two recorded frames (held, not interpolated)",
                "real-time timing (the clock is the simulation clock)"]


def frame_line(fr):
    p = fr["plc"]
    prods = ",".join("%d:%d:%.3f:%s" % (q[0], q[1], q[2], q[3]) for q in fr["products"])
    return "%d|%d|%d|%d|%s|%s\n" % (fr["t_ms"], p["state"], p["faults"], 1 if p["motion"] else 0, "".join(str(a) for a in fr["arms"]), prods)


def frames_sha256(frames):
    return hashlib.sha256("".join(frame_line(f) for f in frames).encode()).hexdigest()


def build(name):
    f, checks = vf.SCENARIOS[name]()
    frames = f.frames
    for fr in frames:
        fr["plc"]["motion"] = bool(fr["plc"]["motion"])
    return {
        "schema": SCHEMA, "scenario": name, "description": DESCRIPTIONS.get(name, ""),
        "evidence_class": {"live": False, "recorded_bundle": False, "simulation_trace": True, "grade": "SIMULATION", "physical": False,
                           "meaning": "REPLAY of a software simulation (virtual PLC + virtual plant). Not live, not QNX, not a PGRT bundle, not physical."},
        "provenance": "SIMULATION/SYNTHETIC", "plant": {k: v for k, v in f.params.items() if k != "arm_pick_x"} | {"arm_pick_x": {str(k): v for k, v in f.params["arm_pick_x"].items()}},
        "labels": {"plc_state": list(f.PLC_NAMES), "ack": list(f.ACK_NAMES), "arm_state": ["IDLE", "BUSY", "DONE"], "product_code": {"B": "on belt", "S": "sorted", "R": "reject"}},
        "duration_ms": f.t, "frame_count": len(frames), "trace_sha256": f.trace_hash(), "frames_sha256": frames_sha256(frames),
        "checks": [{"name": n, "ok": bool(ok), "detail": str(d)[:200]} for n, ok, d in checks],
        "not_recorded": NOT_RECORDED, "events": f.elog, "frames": frames,
    }


def problems(tr):
    """Structural + integrity check of a trace dict.  Returns a list of problems (empty = consistent)."""
    pr = []
    if tr.get("schema") != SCHEMA:
        pr.append("schema must be %s" % SCHEMA)
    ec = tr.get("evidence_class") or {}
    if ec.get("physical") is not False or ec.get("live") is not False or ec.get("simulation_trace") is not True:
        pr.append("evidence_class must say simulation_trace=true, live=false, physical=false")
    fr = tr.get("frames")
    if not isinstance(fr, list) or not fr:
        return pr + ["no frames"]
    last = -1
    for i, x in enumerate(fr):
        if x.get("t_ms", -1) < last:
            pr.append("frame %d goes back in time" % i)
            break
        last = x.get("t_ms", -1)
        if len(x.get("arms", [])) != 4:
            pr.append("frame %d does not carry exactly four arms" % i)
            break
    if tr.get("frame_count") != len(fr):
        pr.append("frame_count does not match")
    if frames_sha256(fr) != tr.get("frames_sha256"):
        pr.append("frames_sha256 does not match the frames (edited after export)")
    return pr


def sign(tr, pkidir, identity="PGRT-ROBOT-SIM-001"):
    import demo_pki
    return demo_pki.sign(pkidir, identity, {"subject": "factory_trace", "scenario": tr["scenario"], "frames_sha256": tr["frames_sha256"],
                                            "trace_sha256": tr["trace_sha256"]})


def verify_signature(tr, pkidir, expect="PGRT-ROBOT-SIM-001"):
    import demo_pki
    env = tr.get("signature")
    if not env:
        return {"status": "UNSIGNED", "problems": ["no signature"]}
    with open(os.path.join(pkidir, "root.crt"), "rb") as f:
        root = f.read()
    r = demo_pki.verify(env, root, expect_id=expect)
    if r["status"] == "VERIFIED" and env["payload"].get("frames_sha256") != tr.get("frames_sha256"):
        return {"status": "INVALID", "problems": ["signature covers a different frames_sha256"], "key_class": "DEMO", "production_authenticated": False}
    return r


def main():
    ap = argparse.ArgumentParser(description="Export / verify virtual-factory SIMULATION traces")
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("export"); a.add_argument("outdir"); a.add_argument("--only"); a.add_argument("--sign", metavar="PKIDIR")
    a = sub.add_parser("verify"); a.add_argument("file"); a.add_argument("--pki", metavar="PKIDIR")
    o = ap.parse_args()
    if o.cmd == "export":
        os.makedirs(o.outdir, exist_ok=True)
        index = []
        for n in ([o.only] if o.only else list(vf.SCENARIOS)):
            tr = build(n)
            if o.sign:
                tr["signature"] = sign(tr, o.sign)
            path = os.path.join(o.outdir, n + ".json")
            with open(path, "w") as fh:
                json.dump(tr, fh, separators=(",", ":"))
            index.append({"scenario": n, "file": n + ".json", "description": tr["description"], "frames": tr["frame_count"],
                          "duration_ms": tr["duration_ms"], "checks_ok": all(c["ok"] for c in tr["checks"]), "frames_sha256": tr["frames_sha256"], "signed": bool(o.sign)})
            print("%-20s frames=%-5d events=%-4d checks=%s %s" % (n, tr["frame_count"], len(tr["events"]), "ok" if index[-1]["checks_ok"] else "FAILED", os.path.getsize(path)))
        with open(os.path.join(o.outdir, "index.json"), "w") as fh:
            json.dump({"schema": "pulseguard.factory_trace_index/1", "provenance": "SIMULATION/SYNTHETIC", "traces": index}, fh, indent=1)
        return 0 if all(i["checks_ok"] for i in index) else 1
    with open(o.file) as fh:
        tr = json.load(fh)
    pr = problems(tr)
    sig = verify_signature(tr, o.pki) if o.pki else None
    print(json.dumps({"file": o.file, "status": "CONSISTENT" if not pr else "INCONSISTENT", "problems": pr, "signature": sig}, indent=1))
    return 0 if not pr and (sig is None or sig["status"] == "VERIFIED") else 1


if __name__ == "__main__":
    sys.exit(main())

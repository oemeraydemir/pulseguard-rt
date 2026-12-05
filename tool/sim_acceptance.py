#!/usr/bin/env python3
"""SIMULATION_ACCEPTANCE runner for the virtual factory.

Every measurement is tagged with where it was taken.  Simulation-clock latencies are exact by construction and prove the
fault LOGIC; the Modbus round-trip is a wall-clock loopback sample on this host.  Nothing here is physical acceptance,
target timing, or a hard-real-time result.  A criterion that cannot be evaluated is BLOCKED, never PASS.
"""
import json, os, platform, socket, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import virtual_factory as vf  # noqa: E402
import virtual_plc as vp  # noqa: E402
PROFILE = os.path.join(HERE, "..", "config", "pulseguard", "sim_acceptance.json")


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(q * (len(xs) - 1))))]


def lat(f):
    off = f.marks.get("motion_off_1")
    return None if off is None or "cause" not in f.marks else off - f.marks["cause"]


def modbus_rtt(n):
    plc = vp.VirtualPLC()
    srv = vp.ModbusServer(plc).start()
    try:
        c = vp.ModbusClient("127.0.0.1", srv.port)
        c.s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        for _ in range(50):                                     # warm-up, not counted
            c.read_input(0, 13)
        xs = []
        for i in range(n):
            t0 = time.perf_counter()
            c.write_single(vp.H_HB, i & 0xFFFF) if i % 2 else c.read_input(0, 13)
            xs.append((time.perf_counter() - t0) * 1000)
        c.close()
        return xs
    finally:
        srv.stop()


def cmd_to_ack_ms():
    """Scans between writing a command block and seeing its ACK, times the scan period.  Heartbeat kept alive."""
    plc = vp.VirtualPLC(); plc.note_activity(0); plc.write_holding(vp.H_HB, [1], 0)
    t = 0
    for _ in range(20):
        t += 10
        plc.note_activity(t); plc.write_holding(vp.H_HB, [t], t); plc.step(t)
    plc.write_holding(vp.H_SEQ, [1, 1, 1, 1], t)
    for n in range(1, 6):
        t += 10
        plc.note_activity(t); plc.write_holding(vp.H_HB, [t], t); plc.step(t)
        if plc.read("inp", vp.I_ACKSEQ, 1)[0] == 1:
            return n * plc.scan_ms if plc.read("inp", vp.I_ACK, 1)[0] == vp.ACK_OK else None
    return None


def run(quick=False):
    prof = json.load(open(PROFILE))
    L = prof["limits"]
    rows = []

    def row(cid, what, value, limit, where, op="<="):
        if value is None:
            st = "BLOCKED"
        else:
            st = "PASS" if (value <= limit if op == "<=" else value >= limit) else "FAIL"
        rows.append({"id": cid, "criterion": what, "measured": None if value is None else round(value, 3), "limit": limit,
                     "op": op, "where_measured": where, "status": st})

    sim = "SIMULATION_CLOCK"
    row("SA-1", "heartbeat loss -> belt de-energised (ms)", lat(vf.sc_heartbeat_timeout()[0]), L["heartbeat_loss_to_motion_off_ms"], sim)
    row("SA-2", "link loss -> belt de-energised (ms)", lat(vf.sc_link_loss()[0]), L["link_loss_to_motion_off_ms"], sim)
    row("SA-3", "sensor fault -> belt de-energised (ms)", lat(vf.sc_sensor_fault()[0]), L["sensor_fault_to_motion_off_ms"], sim)
    row("SA-4", "jam -> belt de-energised (ms)", lat(vf.sc_jam()[0]), L["jam_to_motion_off_ms"], sim)
    row("SA-5", "command -> ACK (ms)", cmd_to_ack_ms(), L["command_to_ack_ms"], sim)
    seeds = L["sort_correctness_seeds"] if not quick else 3
    wrong = unsorted = 0
    for s in range(100, 100 + seeds):
        f = vf.Factory(s); f.at(50000, lambda f: setattr(f.plant, "spawning", False)); f.run(85000)
        sm = f.summary(); wrong += sm["wrong_arm"]; unsorted += sm["products"] - sm["states"].get("SORTED", 0)
    row("SA-6", "products sorted by the wrong arm, %d seeds (count)" % seeds, wrong, 0, sim)
    row("SA-7", "products not sorted in normal production, %d seeds (count)" % seeds, unsorted, 0, sim)
    rep = all(vf.SCENARIOS[n]()[0].trace_hash() == vf.SCENARIOS[n]()[0].trace_hash() for n in ("heartbeat_timeout", "conveyor_jam", "close_pair_defer"))
    row("SA-8", "scenario traces bit-reproducible (1 = yes)", 1 if rep else 0, 1, sim, ">=")
    n = max(L["modbus_rtt_min_samples"], 1000)
    xs = modbus_rtt(n)
    host = "HOST_LOOPBACK"
    row("SA-9", "Modbus TCP round trip p99 (ms), n=%d" % len(xs), pct(xs, 0.99), L["modbus_rtt_p99_ms"], host)
    row("SA-10", "Modbus TCP round trip max (ms), n=%d" % len(xs), max(xs), L["modbus_rtt_max_ms"], host)
    try:
        policy = os.sched_getscheduler(0)
        fifo = policy == os.SCHED_FIFO
    except AttributeError:
        fifo = False
    st = [r["status"] for r in rows]
    agg = "FAIL" if "FAIL" in st else ("BLOCKED" if "BLOCKED" in st else "PASS")
    return {"schema": "pulseguard.sim_acceptance_result/1", "scope": "SIMULATION_ACCEPTANCE", "status": agg, "criteria": rows,
            "rtt_ms": {"n": len(xs), "p50": round(pct(xs, .5), 3), "p99": round(pct(xs, .99), 3), "max": round(max(xs), 3)},
            "environment": {"platform": platform.platform(), "python": platform.python_version(), "sched_fifo": fifo,
                            "real_time_target": False},
            "physical_acceptance": "PENDING", "not_proven": "target timing, hard real time, physical PLC/robot behaviour, isolation"}


if __name__ == "__main__":
    r = run(quick="--quick" in sys.argv)
    print(json.dumps(r, indent=1))
    sys.exit(0 if r["status"] == "PASS" else 1)

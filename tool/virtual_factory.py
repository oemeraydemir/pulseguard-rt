#!/usr/bin/env python3
"""PulseGuard Virtual Factory -- deterministic plant + four-arm sorting cell around tool/virtual_plc.py.

EVIDENCE CLASS: SIMULATION / SYNTHETIC.  Everything here is a software model: the conveyor, products, sensors and
arms are simulated; the PLC is tools/virtual_plc.py; the 'supervisor' models the protective-authority ROLE on the
host and is NOT src/safe_state_manager.c (that one runs on QNX).  Plant parameters are project-defined
(config/pulseguard/virtual_plant.json).  Time is an explicit simulation clock, so a scenario run is bit-reproducible:
same seed + same scenario => same trace hash.  Controller <-> PLC traffic goes through the real Modbus PDU codec
(virtual_plc.handle_pdu), not through direct attribute access.
"""
import hashlib
import json
import os
import random
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import virtual_plc as vp  # noqa: E402

DT = 10                                   # ms per simulation tick == PLC scan period
CONFIG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "config", "pulseguard", "virtual_plant.json")


def load_params():
    p = {"conveyor_length_m": 12.0, "conveyor_speed_m_s": 0.5, "arm_pick_x": {1: 4.0, 2: 6.5, 3: 9.0, 4: 11.0},
         "sensor_lead_m": 0.35, "pick_window_m": 0.1, "jam_detect_ms": 1000, "hb_period_ms": 50}
    try:
        cfg = json.load(open(CONFIG))["plant"]
        p["conveyor_length_m"] = float(cfg["conveyor_length_m"]["value"])
        p["conveyor_speed_m_s"] = float(cfg["conveyor_speed_m_s"]["value"])
    except (OSError, KeyError, ValueError):
        pass
    return p


class Bus:
    """Controller-side view of the PLC through the real Modbus PDU codec (no sockets, no wall clock)."""

    def __init__(self, plc):
        self.plc, self.now, self.exceptions = plc, 0, 0

    def _do(self, pdu):
        r = vp.handle_pdu(self.plc, pdu, self.now)
        if r[0] & 0x80:
            self.exceptions += 1
            raise vp.ModbusException(r[1])
        return r

    def read_input(self, a, n):
        r = self._do(struct.pack(">BHH", 4, a, n))
        return list(struct.unpack(">%dH" % n, r[2:]))

    def write_single(self, a, v):
        self._do(struct.pack(">BHH", 6, a, v & 0xFFFF))

    def write_multiple(self, a, vals):
        self._do(struct.pack(">BHHB", 16, a, len(vals), len(vals) * 2) + b"".join(struct.pack(">H", v) for v in vals))


class Product:
    def __init__(self, pid, cls, t_ms):
        self.pid, self.cls, self.t_in, self.x = pid, cls, t_ms, 0.0
        self.state, self.reason, self.stuck, self.sorted_by = "ON_BELT", "", False, None


class Plant:
    def __init__(self, params, rng, spawn_script=None):
        self.p, self.rng, self.products = params, rng, []
        self.next_id, self.spawn_script = 1, spawn_script
        self.next_spawn = int(rng.uniform(1000, 3000)) if spawn_script is None else None
        self.spawning, self.blind = True, set()              # blind = arms whose ident sensor is dead
        self.moved_while_off_m = 0.0

    def spawn(self, t, cls):
        pr = Product(self.next_id, cls, t)
        self.next_id += 1
        self.products.append(pr)

    def step(self, t, belt_on):
        sensed = []
        if self.spawning and belt_on:                          # infeed is interlocked to belt motion: nothing is fed onto a stopped belt
            if self.spawn_script is not None:
                while self.spawn_script and self.spawn_script[0][0] <= t:
                    self.spawn(t, self.spawn_script.pop(0)[1])
            elif t >= self.next_spawn:
                self.spawn(t, self.rng.randint(1, 4))
                self.next_spawn = t + int(self.rng.uniform(1000, 3000))
        v = self.p["conveyor_speed_m_s"] * DT / 1000.0
        for pr in self.products:
            if pr.state != "ON_BELT" or pr.stuck:
                continue
            if not belt_on:
                continue
            old, pr.x = pr.x, pr.x + v
            sx = self.p["arm_pick_x"][pr.cls] - self.p["sensor_lead_m"]
            if old < sx <= pr.x and pr.cls not in self.blind:
                sensed.append(pr)
            if pr.x >= self.p["conveyor_length_m"]:
                pr.state, pr.reason = "REJECT_END", pr.reason or "passed all arms"
        return sensed

    def in_window(self, pr):
        return abs(pr.x - self.p["arm_pick_x"][pr.cls]) <= self.p["pick_window_m"]


class Controller:
    """The cell program: classify -> command the right arm, heartbeat, ACK handling.  policy 'defer' waits for a busy
    arm if the product can still be served in time; 'strict' sends at once and accepts the PLC's rejection."""

    def __init__(self, bus, plant, policy="defer"):
        self.bus, self.plant, self.policy = bus, plant, policy
        self.hb, self.seq, self.queue, self.pending, self.inflight = 0, 0, [], {}, None
        self.hb_enabled, self.link_up, self.snap = True, True, [0] * 13
        self.log = []

    def can_serve(self, pr):
        p = self.plant.p
        need = (self.plant.p["pick_window_m"] + p["arm_pick_x"][pr.cls] - pr.x) / p["conveyor_speed_m_s"] * 1000
        return need >= 500 + 30

    def cycle(self, t):
        if not self.link_up:
            return
        self.bus.now = t
        self.plc_note(t)
        s = self.snap = self.bus.read_input(0, 13)
        if self.hb_enabled and t % self.plant.p["hb_period_ms"] == 0:
            self.hb = (self.hb + 1) & 0xFFFF
            self.bus.write_single(vp.H_HB, self.hb)
        arms = s[vp.I_ARM1:vp.I_ARM1 + 4]
        # judge the command in flight
        if self.inflight and s[vp.I_ACKSEQ] == self.inflight[0]:
            seq, pr, arm = self.inflight
            self.inflight = None
            ack = s[vp.I_ACK]
            if ack == vp.ACK_OK:
                self.pending[arm] = pr
            elif ack == vp.ACK_NOT_RUNNING:
                self.queue.append(pr)                      # wait for RUN
            else:
                pr.state, pr.reason = "REJECT_CMD", {vp.ACK_BUSY: "arm busy", vp.ACK_INVALID: "invalid", vp.ACK_STALE: "stale"}.get(ack, "ack %d" % ack)
        # arms that finished / were aborted
        for arm, pr in list(self.pending.items()):
            st = arms[arm - 1]
            if pr.state != "ON_BELT":
                del self.pending[arm]
            elif st == vp.ARM_DONE:
                if self.plant.in_window(pr):
                    pr.state, pr.sorted_by = "SORTED", arm
                    del self.pending[arm]
                elif pr.x > self.plant.p["arm_pick_x"][arm] + self.plant.p["pick_window_m"]:
                    pr.reason = "arm late"
                    del self.pending[arm]
            elif st == vp.ARM_IDLE:                         # task aborted by a stop/fault: product must be re-evaluated
                del self.pending[arm]
                self.queue.append(pr)
        # send at most one command per tick
        if self.queue and not self.inflight and s[vp.I_STATE] == vp.ST_RUN:
            for pr in list(self.queue):
                if pr.state != "ON_BELT":
                    self.queue.remove(pr)
                    continue
                if not self.can_serve(pr):
                    self.queue.remove(pr)
                    pr.reason = "no time left for arm %d" % pr.cls
                    continue
                if self.policy == "defer" and arms[pr.cls - 1] == vp.ARM_BUSY:
                    continue
                self.queue.remove(pr)
                self.seq = (self.seq + 1) & 0xFFFF
                self.bus.write_multiple(vp.H_SEQ, [self.seq, pr.cls, 1, pr.cls])
                self.inflight = (self.seq, pr, pr.cls)
                break

    def plc_note(self, t):
        self.bus.plc.note_activity(t)

    def reset(self):
        self.bus.write_single(vp.H_RESET, vp.RESET_MAGIC)


class Supervisor:
    """Host model of the protective-authority ROLE: independent jam detector that latches SAFE_STOP in the PLC.
    It does not use the controller's state.  (Real authority on QNX: src/safe_state_manager.c.)"""

    def __init__(self, bus, plant):
        self.bus, self.plant, self.latched, self.last_x, self.still_ms = bus, plant, False, {}, {}
        self.latched_at = None

    def cycle(self, t, belt_on):
        for pr in self.plant.products:
            if pr.state != "ON_BELT":
                continue
            if belt_on and pr.x == self.last_x.get(pr.pid, None):
                self.still_ms[pr.pid] = self.still_ms.get(pr.pid, 0) + DT
            else:
                self.still_ms[pr.pid] = 0
            self.last_x[pr.pid] = pr.x
            if self.still_ms[pr.pid] >= self.plant.p["jam_detect_ms"] and not self.latched:
                self.latched, self.latched_at = True, t
                self.bus.now = t
                self.bus.write_single(vp.H_SAFE, 1)

    def release(self):
        self.latched = False
        self.still_ms.clear()
        self.bus.write_single(vp.H_SAFE, 0)


class Factory:
    def __init__(self, seed=1, policy="defer", spawn_script=None):
        self.params = load_params()
        self.plc = vp.VirtualPLC(scan_ms=DT)
        self.bus = Bus(self.plc)
        self.plant = Plant(self.params, random.Random(seed), spawn_script)
        self.ctl = Controller(self.bus, self.plant, policy)
        self.sup = Supervisor(self.bus, self.plant)
        self.t, self.belt_on, self.events, self.marks, self.timeline = 0, 0, {}, {}, []
        # observation only (never read back by the simulation): replay frames + human-readable event log
        self.elog, self.frames, self._pstate, self._pstate_t = [], [], {}, {}
        self._prev = {"state": None, "faults": None, "belt": None, "ack": None, "latched": False, "hb": True, "link": True}
        self.ctl.plc_note(0)
        self.bus.write_single(vp.H_HB, 0)

    def at(self, t_ms, fn):
        self.events.setdefault(t_ms, []).append(fn)

    def mark(self, name):
        self.marks.setdefault(name, self.t)
        self.elog.append({"t_ms": self.t, "kind": "SCENARIO_MARK", "text": "scenario marker: " + name})

    def run(self, until_ms):
        while self.t < until_ms:
            self.t += DT
            for fn in self.events.pop(self.t, []):
                fn(self)
            x_before = [pr.x for pr in self.plant.products]
            sensed = self.plant.step(self.t, self.belt_on)
            if not self.belt_on:                                # distance travelled while the PLC says motion is off
                self.plant.moved_while_off_m += sum(abs(pr.x - b) for pr, b in zip(self.plant.products, x_before))
            self.ctl.queue.extend(sensed)
            self.ctl.cycle(self.t)
            self.sup.cycle(self.t, self.belt_on)
            self.bus.now = self.t
            self.plc.step(self.t)
            s = self.plc.read("inp", 0, 13)
            prev_on, self.belt_on = self.belt_on, s[vp.I_MOTION]
            if prev_on and not self.belt_on:
                self.mark("motion_off_%d" % (len([k for k in self.marks if k.startswith("motion_off")]) + 1))
            self._observe(s)
            self.timeline.append((self.t, s[vp.I_STATE], s[vp.I_FAULTS], self.belt_on,
                                  tuple(round(p.x, 3) for p in self.plant.products if p.state == "ON_BELT")))
        return self

    # -- observation (replay export) -------------------------------------------------------------------------
    PLC_NAMES = ("INIT", "RUN", "STOPPED", "FAULT")
    ACK_NAMES = ("none", "accepted", "rejected_stale", "rejected_invalid", "rejected_not_running", "rejected_arm_busy")

    @staticmethod
    def fault_names(bits):
        return [n for b, n in ((vp.F_HB, "HB_TIMEOUT"), (vp.F_COMMS, "COMMS_LOST"), (vp.F_SENSOR, "SENSOR_FAULT")) if bits & b]

    def _observe(self, s):
        t, pv, ev = self.t, self._prev, []
        def add(kind, text):
            ev.append({"t_ms": t, "kind": kind, "text": text})
        st, fl, ack = s[vp.I_STATE], s[vp.I_FAULTS], (s[vp.I_ACKSEQ], s[vp.I_ACK])
        if st != pv["state"] and pv["state"] is not None:
            add("PLC_STATE", "PLC %s -> %s" % (self.PLC_NAMES[pv["state"]], self.PLC_NAMES[st]))
        if fl != pv["faults"] and pv["faults"] is not None and fl:
            add("FAULT", "faults latched: " + ", ".join(self.fault_names(fl)))
        if self.belt_on != pv["belt"] and pv["belt"] is not None:
            add("BELT", "belt " + ("running" if self.belt_on else "de-energised (motion output 0)"))
        if ack != pv["ack"] and ack[0] != 0:
            add("COMMAND", "command seq %d judged by PLC: %s" % (ack[0], self.ACK_NAMES[ack[1]]))
        if self.sup.latched != pv["latched"]:
            add("SUPERVISOR", "jam detected: SAFE_STOP latched" if self.sup.latched else "supervisor released the SAFE_STOP demand")
        if self.ctl.hb_enabled != pv["hb"]:
            add("CONTROLLER", "heartbeat " + ("resumed" if self.ctl.hb_enabled else "stopped"))
        if self.ctl.link_up != pv["link"]:
            add("CONTROLLER", "bus link " + ("restored" if self.ctl.link_up else "lost"))
        for pr in self.plant.products:
            if pr.pid not in self._pstate:
                self._pstate[pr.pid] = "ON_BELT"; self._pstate_t[pr.pid] = t
                add("PRODUCT", "product #%d (class %d) entered the belt" % (pr.pid, pr.cls))
            if pr.state != self._pstate[pr.pid]:
                self._pstate[pr.pid], self._pstate_t[pr.pid] = pr.state, t
                if pr.state == "SORTED":
                    add("PRODUCT", "product #%d sorted by arm %d" % (pr.pid, pr.sorted_by))
                else:
                    add("PRODUCT", "product #%d left on the reject end (%s)" % (pr.pid, pr.reason or pr.state))
        pv.update(state=st, faults=fl, belt=self.belt_on, ack=ack, latched=self.sup.latched, hb=self.ctl.hb_enabled, link=self.ctl.link_up)
        self.elog.extend(ev)
        if ev or t % 100 == 0:
            prods = []
            for pr in sorted(self.plant.products, key=lambda q: q.pid):
                if pr.state == "ON_BELT":
                    prods.append([pr.pid, pr.cls, round(pr.x, 3), "B"])
                elif t - self._pstate_t.get(pr.pid, -10**9) <= 1000:
                    prods.append([pr.pid, pr.cls, round(pr.x, 3), "S" if pr.state == "SORTED" else "R"])
            sorted_by = [0, 0, 0, 0]
            rej = 0
            for pr in self.plant.products:
                if pr.state == "SORTED":
                    sorted_by[pr.sorted_by - 1] += 1
                elif pr.state in ("REJECT_END", "REJECT_CMD"):
                    rej += 1
            self.frames.append({"t_ms": t, "plc": {"state": st, "faults": fl, "scan": s[vp.I_SCAN], "motion": self.belt_on,
                                                    "ack_seq": ack[0], "ack": ack[1]},
                                "arms": list(s[vp.I_ARM1:vp.I_ARM1 + 4]), "products": prods,
                                "counters": {"sorted_by_arm": sorted_by, "rejected": rej, "spawned": len(self.plant.products)}})

    def trace_hash(self):
        blob = json.dumps([self.plc.trace_hash(), self.timeline,
                           [(p.pid, p.cls, p.state, p.sorted_by, p.reason) for p in self.plant.products]])
        return hashlib.sha256(blob.encode()).hexdigest()

    def summary(self):
        c = {}
        for p in self.plant.products:
            c[p.state] = c.get(p.state, 0) + 1
        return {"products": len(self.plant.products), "states": c,
                "wrong_arm": sum(1 for p in self.plant.products if p.state == "SORTED" and p.sorted_by != p.cls)}


# ---------------------------------------------------------------------------------------------------------------
# Scenarios.  Each returns (factory, checks) where checks is a list of (name, bool, detail).
# ---------------------------------------------------------------------------------------------------------------
def _terminal_or_moving(f):
    return all(p.state in ("SORTED", "REJECT_END", "REJECT_CMD", "ON_BELT") for p in f.plant.products)


def sc_normal(seed=1):
    f = Factory(seed)
    f.at(60000, lambda f: setattr(f.plant, "spawning", False))
    f.run(95000)
    s = f.summary()
    return f, [("all products sorted by their own class arm", s["states"].get("SORTED", 0) == s["products"] and s["wrong_arm"] == 0, s),
               ("enough traffic to mean something", s["products"] >= 20, s["products"]),
               ("no Modbus exception during normal operation", f.bus.exceptions == 0, f.bus.exceptions)]


def sc_heartbeat_timeout(seed=2):
    f = Factory(seed)
    f.at(20000, lambda f: (setattr(f.ctl, "hb_enabled", False), f.mark("cause")))
    f.at(20600, lambda f: f.ctl.reset())                       # heartbeat still missing -> must be refused
    f.at(20700, lambda f: f.mark("reset_refused_probe"))
    f.at(22000, lambda f: setattr(f.ctl, "hb_enabled", True))
    f.at(22200, lambda f: f.ctl.reset())
    f.at(60000, lambda f: setattr(f.plant, "spawning", False))
    f.run(100000)
    off = f.marks.get("motion_off_1")
    lat = (off - f.marks["cause"]) if off else None
    probe = f.timeline[(20700 // DT) - 1]
    s = f.summary()
    return f, [("PLC faults and de-energises the belt within 150 ms of heartbeat loss", lat is not None and lat <= 150, lat),
               ("reset is refused while the heartbeat is still missing", probe[1] == vp.ST_FAULT, probe[1]),
               ("belt did not move while the PLC reported motion off", f.plant.moved_while_off_m == 0.0, f.plant.moved_while_off_m),
               ("production resumes after an accepted reset", f.timeline[-1][1] == vp.ST_RUN, f.timeline[-1][1]),
               ("no product sorted by the wrong arm", s["wrong_arm"] == 0, s)]


def sc_link_loss(seed=3):
    f = Factory(seed)
    f.at(20000, lambda f: (setattr(f.ctl, "link_up", False), f.mark("cause")))
    f.at(22000, lambda f: setattr(f.ctl, "link_up", True))
    f.at(23000, lambda f: f.ctl.reset())
    f.run(30000)
    fl = [r for r in f.timeline if 21500 <= r[0] <= 21600][0][2]
    off = f.marks.get("motion_off_1")
    return f, [("belt stops after link loss", off is not None and off - 20000 <= 150, off),
               ("both heartbeat and comms faults were raised", (fl & vp.F_HB) and (fl & vp.F_COMMS), fl),
               ("link coming back does not restart motion by itself", [r for r in f.timeline if r[0] == 22500][0][3] == 0, None),
               ("recovered by an explicit reset", f.timeline[-1][1] == vp.ST_RUN and f.timeline[-1][2] == 0, f.timeline[-1][1:3])]


def sc_sensor_fault(seed=4):
    f = Factory(seed)
    f.at(20000, lambda f: (f.plc.inject_sensor_fault(True), f.mark("cause")))
    f.at(21000, lambda f: f.ctl.reset())
    f.at(21500, lambda f: f.mark("probe"))
    f.at(23000, lambda f: f.plc.inject_sensor_fault(False))
    f.at(23100, lambda f: f.ctl.reset())
    f.run(40000)
    probe = [r for r in f.timeline if r[0] == 21500][0]
    off = f.marks.get("motion_off_1")
    return f, [("sensor fault de-energises the belt within 50 ms", off is not None and off - 20000 <= 50, off),
               ("reset refused while the fault is present", probe[1] == vp.ST_FAULT, probe),
               ("reset accepted once the fault is cleared", f.timeline[-1][1] == vp.ST_RUN, f.timeline[-1][1])]


def sc_jam(seed=5):
    f = Factory(seed)

    def jam(f):
        cand = [p for p in f.plant.products if p.state == "ON_BELT" and 1.0 < p.x < 3.5]
        if cand:
            cand[0].stuck = True
            f.jammed = cand[0]
            f.mark("cause")
    f.at(20000, jam)
    f.at(28000, lambda f: f.ctl.reset())                       # SAFE_STOP still demanded -> refused
    f.at(28500, lambda f: f.mark("probe"))
    f.at(30000, lambda f: (setattr(f.jammed, "stuck", False), f.sup.release()))
    f.at(30100, lambda f: f.ctl.reset())
    f.at(55000, lambda f: setattr(f.plant, "spawning", False))
    f.run(100000)
    off = f.marks.get("motion_off_1")
    probe = [r for r in f.timeline if r[0] == 28500][0]
    s = f.summary()
    return f, [("supervisor detects the jam and the belt is de-energised within 1.3 s", off is not None and off - f.marks["cause"] <= 1300, off),
               ("PLC holds STOPPED and refuses reset while SAFE_STOP is demanded", probe[1] == vp.ST_STOPPED, probe[1]),
               ("releasing the demand does not resume production by itself", [r for r in f.timeline if r[0] == 30050][0][3] == 0, None),
               ("production resumes after clearing the jam and an accepted reset", f.timeline[-1][1] == vp.ST_RUN, f.timeline[-1][1]),
               ("the jammed product was not lost and none went to the wrong arm", f.jammed.state in ("SORTED", "REJECT_END", "ON_BELT") and s["wrong_arm"] == 0, f.jammed.state)]


def sc_double_product(policy):
    f = Factory(6, policy=policy, spawn_script=[(2000, 2), (2300, 2)])
    f.run(30000)
    a, b = f.plant.products
    return f, [("first product is sorted", a.state == "SORTED" and a.sorted_by == 2, a.state),
               ("second product close behind: %s policy" % policy,
                (b.state == "SORTED") if policy == "defer" else (b.state == "REJECT_CMD" and b.reason == "arm busy"), (b.state, b.reason))]


def sc_replay_injection(seed=7):
    f = Factory(seed, spawn_script=[(2000, 1), (5000, 1), (8000, 1)])

    def replay_old(f):                                         # a captured, older command is replayed against arm 3
        f.bus.write_multiple(vp.H_SEQ, [1, 3, 1, 3])
        f.mark("replay")

    def same_seq(f):                                           # same sequence value, different payload: must not actuate
        f.bus.write_multiple(vp.H_SEQ, [f.ctl.seq, 4, 1, 4])
    f.at(20000, replay_old)
    f.at(20500, lambda f: f.mark("probe_stale"))
    f.at(21000, same_seq)
    f.run(30000)
    probe = f.plc.trace[(20500 // DT) - 1]
    row = f.plc.read("inp", 0, 13)
    return f, [("replayed old sequence is rejected as stale by the PLC", probe[4] == vp.ACK_STALE, probe[4]),
               ("neither the replay nor the same-sequence rewrite activated an arm", row[vp.I_ARM1 + 2] == vp.ARM_IDLE and row[vp.I_ARM1 + 3] == vp.ARM_IDLE, row[vp.I_ARM1:vp.I_ARM1 + 4]),
               ("legitimate products were all sorted", all(p.state == "SORTED" for p in f.plant.products), [p.state for p in f.plant.products])]


SCENARIOS = {
    "normal_production": sc_normal,
    "heartbeat_timeout": sc_heartbeat_timeout,
    "plc_link_loss": sc_link_loss,
    "sensor_fault": sc_sensor_fault,
    "conveyor_jam": sc_jam,
    "close_pair_defer": lambda: sc_double_product("defer"),
    "close_pair_strict": lambda: sc_double_product("strict"),
    "replay_injection": sc_replay_injection,
}


def run_all(verbose=True):
    out = {}
    for name, fn in SCENARIOS.items():
        f1, checks = fn()
        f2, _ = fn()
        out[name] = {"checks": [(n, bool(ok), d) for n, ok, d in checks], "trace_sha256": f1.trace_hash(),
                     "reproducible": f1.trace_hash() == f2.trace_hash(), "summary": f1.summary()}
        if verbose:
            ok = all(c[1] for c in out[name]["checks"]) and out[name]["reproducible"]
            print("%-20s %s  products=%d  trace=%s" % (name, "PASS" if ok else "FAIL", f1.summary()["products"], f1.trace_hash()[:12]))
            for n, c, d in out[name]["checks"]:
                if not c:
                    print("    FAIL:", n, d)
    return out


if __name__ == "__main__":
    res = run_all()
    sys.exit(0 if all(all(c[1] for c in r["checks"]) and r["reproducible"] for r in res.values()) else 1)

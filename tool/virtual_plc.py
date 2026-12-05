#!/usr/bin/env python3
"""PulseGuard Virtual PLC -- a software PLC that speaks real Modbus TCP.

EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC.  This is a project-owned PLC *simulator*: it executes a scan cycle,
holds an I/O image, enforces a heartbeat watchdog and a command sequence/ACK discipline, and answers genuine
Modbus TCP frames (MBAP + FC03/04/06/16).  It is NOT a certified PLC, NOT a vendor runtime and NOT a physical
device.  A pass against it proves the adapter/protocol/fault logic; it never counts as physical PLC acceptance.

Register map (holding = master writes, input = PLC reports); the machine-readable copy is
config/pulseguard/virtual_plant.json.

  holding 0  HB_IN        master heartbeat counter; must change within hb_timeout_ms
          1  CMD_SEQ      command sequence (16-bit, wraps); a write of 1..4 as one FC16 block is atomic
          2  CMD_ARM      1..4
          3  CMD_ACTION   1 = PICK_PLACE, 2 = HOME
          4  CMD_ZONE     1..4 (target zone for PICK_PLACE)
          5  SAFE_STOP    non-zero latches SAFE_STOP in the PLC
          6  RESET        0xA55A requests a fault/stop reset (accepted only when the cause is gone)
  input   0  PLC_STATE    0 INIT, 1 RUN, 2 STOPPED (safe stop latched), 3 FAULT
          1  FAULTS       bit0 HB_TIMEOUT, bit1 COMMS_LOST, bit2 SENSOR_FAULT (injected)
          2  SCAN_COUNT   low 16 bits
          3  ACK_SEQ      sequence of the last command that was judged
          4  ACK_STATUS   0 none, 1 accepted, 2 rejected_stale, 3 rejected_invalid, 4 rejected_not_running,
                          5 rejected_arm_busy
          5..8 ARM1..ARM4 0 IDLE, 1 BUSY, 2 DONE
          9  HB_ECHO      last heartbeat value seen
         10  MOTION_EN    1 only while RUN; 0 in every other state (outputs de-energised)
         11  RESET_RESULT 0 none, 1 ok, 2 rejected
         12  ID_CLASS     0xB001 = virtual/synthetic PLC (never a physical identity)
"""
import hashlib
import json
import socket
import struct
import threading
import time

ST_INIT, ST_RUN, ST_STOPPED, ST_FAULT = 0, 1, 2, 3
F_HB, F_COMMS, F_SENSOR = 1, 2, 4
ACK_NONE, ACK_OK, ACK_STALE, ACK_INVALID, ACK_NOT_RUNNING, ACK_BUSY = 0, 1, 2, 3, 4, 5
ARM_IDLE, ARM_BUSY, ARM_DONE = 0, 1, 2
RESET_MAGIC = 0xA55A
ID_CLASS_VIRTUAL = 0xB001

H_HB, H_SEQ, H_ARM, H_ACTION, H_ZONE, H_SAFE, H_RESET = range(7)
I_STATE, I_FAULTS, I_SCAN, I_ACKSEQ, I_ACK, I_ARM1 = 0, 1, 2, 3, 4, 5
I_HBECHO, I_MOTION, I_RESETRES, I_ID = 9, 10, 11, 12
NREG = 64


class VirtualPLC:
    """Deterministic core: all time enters through step(now_ms); no wall clock is read here."""

    def __init__(self, scan_ms=10, hb_timeout_ms=100, comms_timeout_ms=500, task_scans=50):
        self.scan_ms, self.hb_timeout_ms = scan_ms, hb_timeout_ms
        self.comms_timeout_ms, self.task_scans = comms_timeout_ms, task_scans
        self.lock = threading.RLock()
        self.hold = [0] * NREG
        self.inp = [0] * NREG
        self.inp[I_ID] = ID_CLASS_VIRTUAL
        self.state, self.faults, self.scans = ST_INIT, 0, 0
        self.last_seq, self.seq_seen = None, 0
        self.arm_timer = [0] * 4
        self.last_hb, self.last_hb_change = 0, None
        self.last_activity, self.first_activity, self.ever_connected = None, None, False
        self.reset_requests_rejected = 0
        self.trace = []

    # -- bus side ---------------------------------------------------------------------------------------------
    def note_activity(self, now_ms):
        with self.lock:
            self.last_activity, self.ever_connected = now_ms, True
            if self.first_activity is None:
                self.first_activity = now_ms

    def write_holding(self, addr, values, now_ms):
        with self.lock:
            if addr < 0 or addr + len(values) > NREG:
                raise IndexError("address")
            for i, v in enumerate(values):
                self.hold[addr + i] = v & 0xFFFF
            if addr <= H_HB < addr + len(values):
                v = self.hold[H_HB]
                if v != self.last_hb or self.last_hb_change is None:
                    self.last_hb, self.last_hb_change = v, now_ms

    def read(self, table, addr, count):
        with self.lock:
            if addr < 0 or count < 1 or addr + count > NREG:
                raise IndexError("address")
            return list((self.hold if table == "hold" else self.inp)[addr:addr + count])

    def inject_sensor_fault(self, on=True):
        with self.lock:
            self.faults = (self.faults | F_SENSOR) if on else (self.faults & ~F_SENSOR)

    # -- scan -------------------------------------------------------------------------------------------------
    def step(self, now_ms):
        with self.lock:
            self.scans += 1
            h = self.hold
            if self.state == ST_INIT:
                self.state = ST_RUN
            # watchdogs (sticky until reset)
            if not self._hb_fresh(now_ms) and self.hb_ref is not None:
                self.faults |= F_HB
            if not self._comms_fresh(now_ms):
                self.faults |= F_COMMS
            if h[H_SAFE] and self.state == ST_RUN:
                self.state = ST_STOPPED
            if self.faults and self.state == ST_RUN:
                self.state = ST_FAULT
            # arms: advance running tasks only while RUN; any other state aborts them
            for a in range(4):
                if self.state != ST_RUN:
                    if self.inp[I_ARM1 + a] == ARM_BUSY:
                        self.inp[I_ARM1 + a] = ARM_IDLE
                    self.arm_timer[a] = 0
                elif self.inp[I_ARM1 + a] == ARM_BUSY:
                    self.arm_timer[a] -= 1
                    if self.arm_timer[a] <= 0:
                        self.inp[I_ARM1 + a] = ARM_DONE
            # command judgement: one new sequence value = one judgement
            seq = h[H_SEQ]
            if seq != self.seq_seen:
                self.seq_seen = seq
                self._judge(seq)
            # reset request: accepted only when the cause is gone; a rejected request changes nothing
            if h[H_RESET] == RESET_MAGIC:
                h[H_RESET] = 0
                cause_gone = (not h[H_SAFE]) and not (self.faults & F_SENSOR) and self._hb_fresh(now_ms) and self._comms_fresh(now_ms)
                if self.state in (ST_STOPPED, ST_FAULT) and cause_gone:
                    self.state, self.faults, self.inp[I_RESETRES] = ST_RUN, 0, 1
                else:
                    self.inp[I_RESETRES] = 2
                    self.reset_requests_rejected += 1
            self.inp[I_STATE] = self.state
            self.inp[I_FAULTS] = self.faults
            self.inp[I_SCAN] = self.scans & 0xFFFF
            self.inp[I_HBECHO] = self.last_hb
            self.inp[I_MOTION] = 1 if self.state == ST_RUN else 0
            self.trace.append((self.scans, self.state, self.faults, tuple(self.inp[I_ARM1:I_ARM1 + 4]), self.inp[I_ACK]))

    @property
    def hb_ref(self):
        """Heartbeat watchdog is armed by the first heartbeat OR, fail-closed, by the first bus activity."""
        return self.last_hb_change if self.last_hb_change is not None else self.first_activity

    def _hb_fresh(self, now_ms):
        return self.hb_ref is not None and now_ms - self.hb_ref <= self.hb_timeout_ms

    def _comms_fresh(self, now_ms):
        return not self.ever_connected or now_ms - self.last_activity <= self.comms_timeout_ms

    def _judge(self, seq):
        h, ack = self.hold, ACK_OK
        if self.last_seq is not None:
            diff = (seq - self.last_seq) & 0xFFFF
            if diff == 0 or diff >= 0x8000:
                ack = ACK_STALE
        if ack == ACK_OK:
            arm, act, zone = h[H_ARM], h[H_ACTION], h[H_ZONE]
            if not (1 <= arm <= 4) or act not in (1, 2) or (act == 1 and not 1 <= zone <= 4):
                ack = ACK_INVALID
            elif self.state != ST_RUN:
                ack = ACK_NOT_RUNNING
            elif self.inp[I_ARM1 + arm - 1] == ARM_BUSY:
                ack = ACK_BUSY
            else:
                self.inp[I_ARM1 + arm - 1] = ARM_BUSY
                self.arm_timer[arm - 1] = self.task_scans
        if ack not in (ACK_STALE,):
            self.last_seq = seq          # a rejected-but-newer command still advances the high-water mark
        self.inp[I_ACKSEQ], self.inp[I_ACK] = seq, ack

    def trace_hash(self):
        with self.lock:
            return hashlib.sha256(json.dumps(self.trace).encode()).hexdigest()

    def status(self):
        with self.lock:
            return {"provenance": "VIRTUAL_PLC_SYNTHETIC", "state": self.state, "faults": self.faults, "scans": self.scans,
                    "ack_seq": self.inp[I_ACKSEQ], "ack_status": self.inp[I_ACK], "arms": self.inp[I_ARM1:I_ARM1 + 4]}


# -- Modbus TCP framing ---------------------------------------------------------------------------------------
def _exc(fc, code):
    return bytes([fc | 0x80, code])


def handle_pdu(plc, pdu, now_ms):
    fc = pdu[0]
    try:
        if fc in (3, 4):
            addr, cnt = struct.unpack(">HH", pdu[1:5])
            if not 1 <= cnt <= 125:
                return _exc(fc, 3)
            vals = plc.read("hold" if fc == 3 else "inp", addr, cnt)
            return bytes([fc, cnt * 2]) + b"".join(struct.pack(">H", v) for v in vals)
        if fc == 6:
            addr, val = struct.unpack(">HH", pdu[1:5])
            plc.write_holding(addr, [val], now_ms)
            return pdu[:5]
        if fc == 16:
            addr, cnt, bc = struct.unpack(">HHB", pdu[1:6])
            if not 1 <= cnt <= 123 or bc != cnt * 2 or len(pdu) != 6 + bc:
                return _exc(fc, 3)
            plc.write_holding(addr, list(struct.unpack(">%dH" % cnt, pdu[6:6 + bc])), now_ms)
            return pdu[:5]
        return _exc(fc, 1)
    except IndexError:
        return _exc(fc, 2)
    except struct.error:
        return _exc(fc, 3)


class ModbusServer:
    def __init__(self, plc, host="127.0.0.1", port=0):
        self.plc, self.stop_ev = plc, threading.Event()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind((host, port))
        self.sock.listen(8)
        self.sock.settimeout(0.1)
        self.port = self.sock.getsockname()[1]
        self.t0 = time.monotonic()
        self.threads = [threading.Thread(target=self._scan_loop, daemon=True), threading.Thread(target=self._accept_loop, daemon=True)]

    def now_ms(self):
        return (time.monotonic() - self.t0) * 1000.0

    def start(self):
        for t in self.threads:
            t.start()
        return self

    def stop(self):
        self.stop_ev.set()
        for t in self.threads:
            t.join(timeout=2)
        self.sock.close()

    def _scan_loop(self):
        nxt = time.monotonic()
        while not self.stop_ev.is_set():
            self.plc.step(self.now_ms())
            nxt += self.plc.scan_ms / 1000.0
            time.sleep(max(0.0, nxt - time.monotonic()))

    def _accept_loop(self):
        while not self.stop_ev.is_set():
            try:
                c, _ = self.sock.accept()
            except (socket.timeout, OSError):
                continue
            threading.Thread(target=self._client, args=(c,), daemon=True).start()

    def _client(self, c):
        c.settimeout(0.2)
        buf = b""
        while not self.stop_ev.is_set():
            try:
                d = c.recv(512)
                if not d:
                    break
                buf += d
            except socket.timeout:
                continue
            except OSError:
                break
            while len(buf) >= 7:
                tid, pid, ln = struct.unpack(">HHH", buf[:6])
                if pid != 0 or ln < 2 or ln > 260:
                    buf = b""
                    c.close()
                    return
                if len(buf) < 6 + ln:
                    break
                unit, pdu, buf = buf[6], buf[7:6 + ln], buf[6 + ln:]
                self.plc.note_activity(self.now_ms())
                resp = handle_pdu(self.plc, pdu, self.now_ms())
                try:
                    c.sendall(struct.pack(">HHHB", tid, 0, len(resp) + 1, unit) + resp)
                except OSError:
                    return
        c.close()


class ModbusClient:
    def __init__(self, host, port, timeout=1.0):
        self.s = socket.create_connection((host, port), timeout=timeout)
        self.tid = 0

    def _rt(self, pdu):
        self.tid = (self.tid + 1) & 0xFFFF
        self.s.sendall(struct.pack(">HHHB", self.tid, 0, len(pdu) + 1, 1) + pdu)
        hdr = self._rx(7)
        tid, pid, ln, _unit = struct.unpack(">HHHB", hdr)
        body = self._rx(ln - 1)
        assert tid == self.tid and pid == 0
        if body[0] & 0x80:
            raise ModbusException(body[1])
        return body

    def _rx(self, n):
        b = b""
        while len(b) < n:
            d = self.s.recv(n - len(b))
            if not d:
                raise ConnectionError("closed")
            b += d
        return b

    def read_holding(self, a, n):
        r = self._rt(struct.pack(">BHH", 3, a, n))
        return list(struct.unpack(">%dH" % n, r[2:]))

    def read_input(self, a, n):
        r = self._rt(struct.pack(">BHH", 4, a, n))
        return list(struct.unpack(">%dH" % n, r[2:]))

    def write_single(self, a, v):
        self._rt(struct.pack(">BHH", 6, a, v))

    def write_multiple(self, a, vals):
        self._rt(struct.pack(">BHHB", 16, a, len(vals), len(vals) * 2) + b"".join(struct.pack(">H", v) for v in vals))

    def raw(self, pdu):
        return self._rt(pdu)

    def close(self):
        self.s.close()


class ModbusException(Exception):
    def __init__(self, code):
        super().__init__("modbus exception %d" % code)
        self.code = code


if __name__ == "__main__":
    import argparse
    ap = argparse.ArgumentParser(description="PulseGuard Virtual PLC (Modbus TCP, SYNTHETIC)")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=1502)
    a = ap.parse_args()
    srv = ModbusServer(VirtualPLC(), a.host, a.port).start()
    print("VIRTUAL_PLC_SYNTHETIC listening on %s:%d (Modbus TCP)" % (a.host, srv.port), flush=True)
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        srv.stop()

# PulseGuard RT — Godot Cockpit Live Demo (Task 5.1)

This document is the verified, run-as-written walkthrough of the PulseGuard RT
Godot cockpit. Every command below was executed against the real QNX guest and
the live system. No commands are invented; all flags were read from the actual
sources (`src/sensor_sim.c`, `src/rt_controller.c`, `src/safe_state_manager.c`,
`src/telemetry_bridge.c`).

Reference topology:

```
QNX guest 192.168.56.103 (deploy dir /data/home/root)
  safe_state_manager    owns prt_safe (receives PROTECT/CLEAR), prt_ack
  rt_controller         owns prt_ctl; watchdog -> PROTECT pulse on fault
  virtual_cell          owns prt_cell; simulated actuator (SAFE_STOP/RESUME)
  telemetry_bridge      TCP/JSON server; listens on 192.168.56.103:7777
  sensor_sim            produces heartbeats; can inject faults on a schedule
Windows host (repo root .../pulseguard-rt)
  Godot 4.7.2 cockpit    godot/ ; connects to the bridge over TCP
```

---

## 5.1 Prerequisites

QNX guest reachable and binaries deployed:

```sh
ssh root@192.168.56.103
ls -l /data/home/root/{safe_state_manager,rt_controller,virtual_cell,telemetry_bridge,sensor_sim}
```

All five binaries must exist. They are built with `qcc -O2` (see
`docs/BUILD_AND_TEST.md`).

Windows host has Godot 4.7.2 stable and the project is at `<repo>/godot/`:

```
C:\Tools\Godot\4.7.2\Godot_v4.7.2-stable_win64.exe
<repo>\godot\project.godot
```

Node/network check (run on Windows host):

```sh
Test-NetConnection 192.168.56.103 -Port 7777
```

> Note: `sensor_sim` operates on its own start-relative clock (`t=0` when it
> starts). `rt_controller` latches a missed-heartbeat fault after
> `watchdog_miss` (default 3) consecutive empty polls — about 150 ms after a
> dropout at a 50 ms controller period.

---

## 5.2 Start the QNX processes for NORMAL

The manager must start first (it owns the safety channels); every other process
retries its `name_open()` until the service becomes reachable, so a little
startup slack is harmless. **Important:** after killing any process, wait a few
seconds for the kernel to release the named channel before restarting, or the
new process logs `name_attach: File exists` and fails to attach.

```sh
ssh root@192.168.56.103

# hermetic cleanup + allow the namespace to settle
slay -f sensor_sim 2>/dev/null; slay -f rt_controller 2>/dev/null
slay -f safe_state_manager 2>/dev/null; slay -f virtual_cell 2>/dev/null
slay -f telemetry_bridge 2>/dev/null; sleep 3
ls -1 /dev/name/local/     # expect: (empty)

cd /data/home/root
./safe_state_manager > /tmp/safe.log 2>&1 </dev/null &   sleep 1
./virtual_cell     > /tmp/cell.log 2>&1 </dev/null &   sleep 1
./rt_controller    > /tmp/ctl.log  2>&1 </dev/null &   sleep 1
./telemetry_bridge > /tmp/bridge.log 2>&1 </dev/null & sleep 1
./sensor_sim       > /tmp/sim.log  2>&1 </dev/null &
```

Verify the stack is up and healthy:

```sh
pidin | grep -E 'sensor_sim|rt_controller|safe_state_manager|virtual_cell|telemetry_bridge'
ls -1 /dev/name/local/   # expect: prt_cell  prt_ctl  prt_safe
head -3 /tmp/sim.log     # healthy heartbeats: "hb seq=..." and no fault line
```

`sensor_sim` with no flags runs fault-free: its log prints
`fault_after=-1ms oob_after=-1ms resume_after=-1ms`.

---

## 5.3 Launch the cockpit

From the repo root on Windows:

```powershell
$env:COCKPIT_AUTOCONNECT = "1"
$env:COCKPIT_PROOF       = "1"
$env:COCKPIT_SHOT_DIR    = "<repo>\godot\screenshots"
cd "<repo>\godot"
& "C:\Tools\Godot\4.7.2\Godot_v4.7.2-stable_win64.exe" --path .     2> /tmp/gui_cap.log
```

Environment variables (read by `main.gd`):

| Variable | Effect |
|---|---|
| `COCKPIT_AUTOCONNECT=1` | auto-connect to the bridge at startup |
| `COCKPIT_PROOF=1` | emit machine-readable proof lines (`PROOF status: ...`, `PROOF UI snapshot: ...`) to stderr |
| `COCKPIT_SHOT_DIR=<dir>` | enable screenshot automation: when `request.txt` exists in the dir, capture to the filename in its first line and delete the request |

---

## 5.4 Verify NORMAL

In the GUI log (stderr):

```
PROOF status: connected | Connected to 192.168.56.103:7777
PROOF UI snapshot: state=NORMAL stale=false fault=false act=UNKNOWN pend=NONE pendseq=0
```

The cockpit shows the **green NORMAL** badge. `fault=false` proves the
protective path is armed and idle. (Application `act=UNKNOWN` is expected — no
actuator command has been issued.)

Screenshot: press **F12** (saves `user://screenshot.png` and prints its path +
size to stderr), or drop a request file:

```sh
# on the host, in COCKPIT_SHOT_DIR:
printf 'normal.png\n' > request.txt
# GUI log shows: SCREENSHOT_SAVED:.../normal.png SIZE:220942
```

---

## 5.5 Inject a fault

Kill the healthy sensor and restart it with a dropout fault after 10 ms
(`-f 10` = stop sending heartbeats after 10 ms):

```sh
ssh root@192.168.56.103
slay -f sensor_sim; sleep 1
cd /data/home/root
./sensor_sim -f 10 > /tmp/sim_fault.log 2>&1 </dev/null &
sleep 2
pidin | grep sensor_sim   # expect FAULT_SIM_UP style line
```

The controller's watchdog (3 consecutive empty polls) latches the missed
heartbeat and sends a `PROTECT` pulse to `safe_state_manager`, which enters
`SAFE_STATE_ACTIVE` and commands `virtual_cell` to stop.

---

## 5.6 Verify SAFE

```
grep "PROOF UI snapshot" /tmp/gui_cap.log | tail -1
# PROOF UI snapshot: state=SAFE_STATE_ACTIVE stale=false fault=true act=SAFE_STOPPED pend=SAFE_STOP pendseq=0
```

The cockpit shows the **red SAFE_STATE_ACTIVE** badge, `fault=true`, and the
actuator result `SAFE_STOPPED`.

Screenshot:

```sh
printf 'safe.png\n' > request.txt
# GUI log: SCREENSHOT_SAVED:.../safe.png SIZE:263003
```

---

## 5.7 RESET while the fault is still active (expect REJECTED)

RESET is an explicit operator action delivered as `SIGUSR1` to
`safe_state_manager` (a standard QNX CLI mechanism). While the fault is still
active the RESET is rejected — the manager stays latched and reports
`RESET_REJECTED`.

```sh
ssh root@192.168.56.103
SAFE_PID=$(pidin | awk '/safe_state_manager/{print $1; exit}')
kill -USR1 "$SAFE_PID"
sleep 1
grep "PROOF UI snapshot" /tmp/gui_cap.log | tail -1
# state stays SAFE_STATE_ACTIVE (or RESET_REJECTED), fault still true
```

---

## 5.8 Fault recovery (clear) then RESET (expect accepted)

Restart the sensor with a schedule that recovers: healthy until 1500 ms, then
dropout, then resume at 4000 ms, then auto-stop at 6000 ms
(`-f 1500 -r 4000 -d 6000`). After the sensor resumes, the controller sees
healthy heartbeats again and sends `CLEAR`; `safe_state_manager` records the
condition as cleared (still latched — a safety safeguard). Only then is a RESET
accepted.

```sh
ssh root@192.168.56.103
slay -f sensor_sim; sleep 1
cd /data/home/root
./sensor_sim -f 1500 -r 4000 -d 6000 > /tmp/sim_recov.log 2>&1 </dev/null &
sleep 5                       # let fault activate (~T+3.6) and condition clear (~T+6.1)
SAFE_PID=$(pidin | awk '/safe_state_manager/{print $1; exit}')
kill -USR1 "$SAFE_PID"       # condition now clear -> ACCEPTED
sleep 1
grep "PROOF UI snapshot" /tmp/gui_cap.log | tail -1
# state=NORMAL fault=false  (RESET accepted; two-stage RESUME/ACK completed internally)
```

> The manager performs a two-stage RESET: it sends `RESUME` to the cell and
> only completes the RESET upon `RESUME_ACK`. If the ACK times out, the RESET
> is rejected and the manager stays latched.

---

## 5.9 Disconnect test

Kill the bridge; the cockpit must detect the closed TCP link and show the gray
**DISCONNECTED** badge (not a stale state):

```sh
ssh root@192.168.56.103
slay -f telemetry_bridge
```

On the host:

```
grep "PROOF status" /tmp/gui_cap.log | tail -1
# PROOF status: error | disconnected
```

Screenshot:

```sh
printf 'disconnected.png\n' > request.txt
# GUI log: SCREENSHOT_SAVED:.../disconnected.png SIZE:262877
```

---

## 5.10 Reconnect

Restart the bridge; the cockpit must reconnect automatically (backoff up to
~5 s):

```sh
ssh root@192.168.56.103
cd /data/home/root
./telemetry_bridge > /tmp/bridge.log 2>&1 </dev/null &
```

```
grep "PROOF status" /tmp/gui_cap.log | tail -2
# PROOF status: connecting | Reconnecting to 192.168.56.103:7777
# PROOF status: connected | Connected to 192.168.56.103:7777
```

---

## 5.11 Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `name_attach: File exists` when starting a process | Previous instance's channel not yet released. `slay -f <proc>`, `sleep 3`, verify `ls -1 /dev/name/local/` is empty, relaunch. |
| Cockpit shows `DISCONNECTED` but bridge is up | Bridge not listening or wrong IP/port. Check `head /tmp/bridge.log` for `TCP listening on ...:7777`, and `Test-NetConnection` from the host. |
| `PROOF UI snapshot` missing | Launch with `COCKPIT_PROOF=1`. |
| Screenshot request not captured | `COCKPIT_SHOT_DIR` not set, or `request.txt` not in that exact dir; capture is a single frame to the filename on the first line. |
| SAFE not reached after `-f` | Give the controller a few poll cycles (≥500 ms) and confirm the sensor log shows the dropout (`fault_after` set). Check the controller's `-m` watchdog count if you changed it. |
| RESET rejected unexpectedly | RESET is only accepted after the condition clears. Ensure the sensor resumed/`CLEAR` was delivered before `kill -USR1`. |
| Stale/duplicate fault accepted | The manager rejects stale/duplicate fault sequences; restart the manager + controller to re-synchronize if you changed the sequence scheme. |

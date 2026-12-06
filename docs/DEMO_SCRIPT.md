# 3-minute demo video script (must show the project running on QNX 8.0)

Canonical timed narration: `docs/DEMO_NARRATION.md` (+ `docs/demo_narration.srt`). Commands to record each real shot: `docs/RECORDING_RUNBOOK.md`.

| Time | Show | Say |
|---|---|---|
| 0:00 | Title card + QNX guest terminal (`uname -a` → QNX 8.0) | "PulseGuard RT: the stop decision lives on QNX, not in the PLC." |
| 0:15 | `sh pulseguard_ctl.sh up` → five processes registered (`pidin`) | "Five native processes, each on its own named channel." |
| 0:30 | Cockpit: Connect → NORMAL, arm cycling, PLC LEDs | "Everything you see is driven by live telemetry; arm pose = real PLC state." |
| 0:55 | Cockpit camera presets: ROBOT → PLC CABINET → OVERVIEW | "Digital twin: robot, PLC cabinet, light curtain." |
| 1:10 | Inject fault (dropout / OOB via sensor_sim) | "We cut the heartbeat." |
| 1:20 | Terminal log: watchdog fault → PROTECT → SAFE_STOP → ACK; cockpit turns red, arm freezes | "Detected by the watchdog, stop confirmed by ACK handshake." |
| 1:50 | Try RESET while condition active → REJECTED | "Reset is refused until the condition clears." |
| 2:05 | Clear → RESET accepted → RESUME → arm moves | "Authority-confirmed recovery; the controller re-arms for the next fault." |
| 2:25 | Kill `telemetry_bridge`; cockpit goes neutral/frozen, stop stays latched | "Observer failure can never un-stop the cell." |
| 2:40 | `rt_bench` default vs FIFO, **unloaded** (numbers from `docs/RT_EVIDENCE.md` on screen, labelled VM measurement) | "Measured on a VM, not a guarantee: the FIFO request is honoured and tightens the tail." |
| 2:55 | Repo URL + license | "Open source, MIT, with a codelab." |

### Optional extended cut (+40 s, only if the 3-minute limit allows; label it as simulation on screen)

| Time | Shot | Point being made |
|---|---|---|
| +0:00 | Cockpit page 17, scenario `heartbeat_timeout`, 3D view, scrub to the fault | the PLC faults and the belt is de-energised; recovery needs an accepted reset (SIMULATION REPLAY banner visible) |
| +0:15 | Scenario `close_pair_strict` then `close_pair_defer` | the same two products: refused (arm busy) vs sorted when the controller waits |
| +0:30 | Hover the "Not recorded" list | what the recording does not contain: arm kinematics, physical motion, real-time timing |

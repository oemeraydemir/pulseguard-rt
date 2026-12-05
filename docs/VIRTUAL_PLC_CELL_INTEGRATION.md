# virtual_cell <-> Virtual PLC (Modbus TCP) — integration of component 10 on the software side

EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC. Provenance stays SIMULATED. Not a physical PLC. The QNX build and guest run below are scoped to one guest and the recorded binaries; they are not timing, physical-PLC or isolation evidence.

## What was added
- `src/plca_vplc.h` — a `plca_ops_t` backend ("virtual-plc-modbus") behind the existing PLC adapter boundary. Selected only with `virtual_cell -P vplc`
  (peer address from `$PRT_VPLC_ADDR`, `host:port`, default `127.0.0.1:1502`). The default (`-P sim`) is unchanged.
- `src/plc_adapter.h` — `plca_select("vplc")`; `"sim"` never selects the vplc backend.
- `src/virtual_cell.c` — registers the backend, wires `-P vplc`, health log prints the active backend name.
- `tool/test_vplc_cell_integration.py` — 6 tests, real five processes + real `virtual_plc` (+ a stuck-PLC fake), Linux host. Added to S18's suite list (not a CORE suite).

## Behaviour (tee over the cell's own model)
| Request | Result |
|---|---|
| READ_STATUS | model status (unchanged) + PLC must be reachable, identify as 0xB001, and — while a stop is presented — report motion output 0; otherwise REJECTED |
| SET_STOP_INPUT 1 | write holding[5]=1, wait <=120 ms for motion 0; not seen -> REJECTED |
| SET_STOP_INPUT 0 | write holding[5]=0; if the model accepted a resume, gated RESET (0xA55A) and the PLC must return to RUN, else REJECTED and the stop is re-presented |
| ACCEPT_RESUME | the model decides; the PLC is not asked until the stop input is released |
| heartbeat | separate thread + separate connection, holding[0] every 25 ms (`virtual_plc --hb-ms` must be > 25) |

## Safety properties (what must never change)
- SAFE_STOP is still applied to the cell model first and directly; the adapter can only withhold the SAFE_STOPPED ACK (manager times out -> actuator UNKNOWN -> RESET rejected). It cannot delay or cancel a stop.
- The adapter has no request that clears a protective fault; a reconnect never resumes (`needs_resync`).
- Unreachable / wrong-identity / malformed / exception / timeout = link failure. An unreachable PLC is never reported healthy (`plc_data_available=false`).
- No change to `prt_proto.h`, IPC, wire protocol or telemetry schema. `safe_state_manager` does not include any of this.
- A virtual PLC fault (e.g. its own heartbeat watchdog) is OBSERVED and logged only; it does not trigger a protective action by itself (that would be a new protective trigger and needs an owner decision).

## Evidence status
- Linux host: `python tool/test_vplc_cell_integration.py` -> 6/6. Mutation check: removing both confirmation gates in `plca_vplc.h` makes `test_plc_that_ignores_the_stop_is_never_confirmed` fail.
- QNX build: `tool/build_qnx_all.sh` compiled `virtual_cell` with `-lsocket` via `qcc -Vgcc_ntox86_64` into `build/qnx-cross/x86_64/20261205T2342/` (all six binaries ELF64, build identity recorded).
- QNX guest: `tool/guest_vplc_cell_check.sh` ran the native `virtual_plc` plus all five processes with `virtual_cell -P vplc` on `QNX noname 8.0.0 x86pc x86_64`. **13/13 checks PASS, 0 failed.** It observed backend `virtual-plc-modbus`, PLC RUN with motion 1 while healthy, then `SAFE STATE ACTIVATED` + `ACK RECEIVED`, PLC state 2 with motion 0 after the injected sensor fault.
- Evidence: `evidence/vplc_cell_guest/20261205T2342/vplc_cell_guest_check.json`, with guest hash manifest and build identity. `python tool/check_vplc_cell_guest_result.py <file> --require-bound` returns `QNX_GUEST_OBSERVED` + `binding BOUND`.
- Harness honesty: the run uses a fresh persistent-latch record (`-l <run_dir>/latch.json`) and starts `sensor_sim` immediately after `rt_controller`; the read-only state probe is called only after the cell heartbeat is active, because the first TCP connection itself arms the PLC watchdog.
- Register-label clarification: in the state-probe JSON the field named `safe` is input register 5 (`VPLC_I_ARM1`, arm #1 status), **not** the SAFE_STOP command. The command is holding register 5 (`VPLC_H_SAFE`). A one-off guest follow-up (`evidence/vplc_cell_guest/20261206T0036_h5_followup/`) used a qcc-built FC3 probe and observed `safe_cmd_h5=1` while the state probe reported `state:2, motion:0, safe:0`; 14/14 checks PASS. The follow-up is **not hash-bound** and does not replace the 13-check evidence above.
- NOT established: physical PLC/robot behaviour, real-time timing, isolation, or a certified safety function. `virtual_cell` still uses its own model as the plant; the PLC is a second-party confirmation, not the protective authority.

# Native Virtual PLC for the QNX guest

**Evidence class: VIRTUAL_PLC / SYNTHETIC.** A software PLC *simulator* in C (`src/vplc_core.h`, `src/virtual_plc.c`). It is not a certified PLC, not a
vendor runtime and not a physical device. It is **not** one of the five protective-path processes and is not in the S08 build set, so it cannot change the
verdict of Components 3 or 6.

## What exists (host-verified)
| Part | Role | Verification on the host |
|---|---|---|
| `src/vplc_core.h` | scan cycle, heartbeat/comms watchdogs, SAFE_STOP latch, gated RESET, seq/ACK judgement, Modbus PDU (FC 3/4/6/16); header-only, C99, no allocation, no I/O | differential test vs the Python reference: 150 random scripts x 400 operations, identical output after every operation (`test_vplc_c_parity.py`); coverage check that every PLC state, ACK status, reset outcome and Modbus exception is reached; 5 core mutations each make the scripts diverge |
| `src/virtual_plc.c` | Modbus TCP server: single thread, `poll()`, loopback by default, fail-closed (clock unreadable -> exit 2; unanswerable client dropped) | `test_vplc_c_server.py` (13): framing, fragmented/pipelined frames, 8-client limit, malformed frames, disconnects, SIGTERM, bad options, byte-for-byte equivalence with the Python server on time-independent registers; 7 server mutations each caught |
| `tool/t_vplc_wire_probe.c` | 12-check end-to-end probe in plain C (identity, command round trip, exceptions, stale sequence, heartbeat loss, refused reset, no auto-recovery, explicit reset, non-Modbus frame) | `test_vplc_probe.py` (13): passes on the real server, **fails** on 6 deliberately broken servers |
| `tool/check_vplc_guest_result.py` | classifies a probe result: `QNX_GUEST_OBSERVED` only for a PASS whose recorded `uname.sysname` is `QNX`; a Linux run is `HOST_ONLY` | tested incl. look-alike names (`qnx`, `QNX-like`) |
| `tool/build_virtual_plc_qnx.sh`, `tool/guest_virtual_plc_check.sh` | optional qcc build; guest runner (plain `/bin/sh`) | guard rails tested; the qcc build itself needs the SDP |

All C is built with `-std=c99 -pedantic -Wall -Wextra -Werror`.

## QNX evidence now recorded (2026-12-05)
* `build_virtual_plc_qnx.sh` ran with the QNX 8.0 SDP `qcc` for x86_64 under `-std=c99 -pedantic -Wall -Wextra -Werror -lsocket`:
  both `virtual_plc` and `t_vplc_wire_probe` compiled and linked as ELF64. Artifacts: `build/qnx-cross-vplc/x86_64/20261205T1740/`.
* The two binaries and `tool/guest_virtual_plc_check.sh` were copied to the QNX 8.0 guest (`uname` recorded `QNX noname 8.0.0 x86pc x86_64`)
  and the guest script ran there: **12/12 checks PASS, 0 failed**. The probe result is at
  `evidence/vplc_guest/20261205T1740/vplc_guest_check.json`; host-read guest binary hashes match `SHA256SUMS.txt`.
* `python tool/check_vplc_guest_result.py evidence/vplc_guest/20261205T1740/vplc_guest_check.json` returns
  **`QNX_GUEST_OBSERVED`**. Only that classification permits the submission text to say the native Virtual PLC ran on a QNX guest;
  `tool/check_submission_claims.py` rejects the claim without it.
* Scope of the claim: that guest, those binaries, those 12 checks. A `qcc` build and a guest run are **not** physical PLC evidence,
  not a real-time result and not isolation evidence. Probe latencies are informational loopback samples. `virtual_cell` still uses
  its in-process PLC model; wiring it to this server by Modbus is not done.

## Doing the QNX part (on the SDP machine)
```
./tool/build_virtual_plc_qnx.sh                      # build/qnx-cross-vplc/<arch>/<stamp>/{virtual_plc,t_vplc_wire_probe,SHA256SUMS.txt}
# copy virtual_plc, t_vplc_wire_probe and tool/guest_virtual_plc_check.sh to the guest (same way as the five processes), then ON THE GUEST:
./guest_virtual_plc_check.sh .                       # writes vplc_guest_check.json with uname
# back on the host, put the file under evidence/vplc_guest/<stamp>/ and classify it:
python tool/check_vplc_guest_result.py evidence/vplc_guest/<stamp>/vplc_guest_check.json     # exit 0 only for QNX_GUEST_OBSERVED
```
Only after that may the text say the native Virtual PLC "ran on a QNX 8.0 guest" - scoped to that guest, that binary (hash in `SHA256SUMS.txt`) and those 12 checks.

## Security note
Modbus TCP has no authentication. The server binds `127.0.0.1` by default and prints a warning for any other address; do not expose it on a shared network.

## Keeping the two implementations aligned
`tool/virtual_plc.py` is the reference; `src/vplc_core.h` must not change without it (and vice versa). `test_vplc_c_parity.py` is the guard, and it is part of
master stage S18 (it needs only a C compiler, no sockets).

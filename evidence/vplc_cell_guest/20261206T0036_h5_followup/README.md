# One-off follow-up: SAFE_STOP latch on the QNX guest

EVIDENCE CLASS: `VIRTUAL_PLC_CELL_SYNTHETIC` — one QNX 8.0 guest, software PLC.
This is a **follow-up observation**, not a replacement for the hash-bound 13-check run in
`../20261205T2342/`. It does not add physical, real-time, isolation or production evidence.

## Why this exists

The state probe (`tool/t_vplc_state_probe.c`) prints a field called `safe`. That field is
input register 5, which the register map defines as `VPLC_I_ARM1` (arm #1 status), **not**
the SAFE_STOP command. The SAFE_STOP command is `holding[5]` (`VPLC_H_SAFE`), which the
state probe does not read. So `state:2, motion:0, safe:0` after a stop is consistent with
`holding[5]=1`; the `safe` label is misleading, not a failed latch.

## What was run on the guest

`guest_vplc_h5_check.sh` is the previously verified guest harness with one extra read-only
check after the stop confirmation. A qcc-built FC3 probe read `holding[5]` while the cell
was latched. Result: **14/14 checks PASS, 0 failed** on `QNX noname 8.0.0 x86pc x86_64`.
The new check returned `{"schema":"pulseguard.vplc_holding5/1","safe_cmd_h5":1}` while the
state probe still reported `state:2, motion:0, safe:0`.

## Files

- `vplc_h5_followup_check.json` — 14-check result from the guest.
- `checks.jsonl` — raw per-check lines.
- `uname.txt` — guest identity captured by the harness.

The binaries used were copied from the same guest build as the bound 13-check run; the
one-off FC3 probe was compiled separately with qcc and used only for this observation.

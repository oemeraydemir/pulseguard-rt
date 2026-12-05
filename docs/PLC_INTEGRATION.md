# PLC model integration into `virtual_cell.c` — design, arbitration, evidence

Evidence labels follow `docs/EVIDENCE_LABELS.md` §5. **QNX runtime validation: NOT RUN** (no authorized QNX runtime was exercised in that environment).

## 1. What changed

| Item | Before | After |
|---|---|---|
| Production sequence | independent inline state machine in `virtual_cell.c` (`plc_next`, deadline timer) | **one** implementation: `plc_scan()` in `src/plc_model.h` |
| Glue | — | new `src/cell_plc.h` (thin adapter, no state machine, pure C, no locks/time) |
| Model config | fixed | two **backward-compatible** fields added to `plc_cfg_t`: `idle_dwell_ms`, `loop_skips_idle` (both default 0 = original model behaviour) |
| Wire / IPC / telemetry | — | **unchanged** (`prt_proto.h` untouched, SAFE_STOP/RESUME/ACK/query formats untouched) |

Why the two config fields: the existing Task-3 guest tests (`tool/guest_run_task3_tests.sh`) assert the log lines `state=RETURN -> APPROACH`, `SIMULATED RESUME from state=STOPPED -> IDLE; cycle=1`, a separate `IDLE -> APPROACH` after RESUME, and a 5 s window for the first cycle. The unmodified model goes `RETURN -> IDLE` with a 500 ms IDLE dwell, which would have silently changed the observable cell behaviour. The knobs preserve the existing behaviour without a second state machine.

`PLC_*` enumerators exist in both `prt_proto.h` (`cell_plc_state_t`) and `plc_model.h` (`plc_step_t`). `cell_plc.h` renames the model's copies to `PLCM_*` for the duration of that one `#include` and `_Static_assert`s that the values are identical. Neither header is edited for this.

## 2. Protective arbitration (protective path always wins)

Existing authority is kept: the manager's SAFE_STOP/RESUME pulses are handled by `virtual_cell`'s **receiver thread**; the cell's `stopping` flag means "SAFE_STOP pending or latched".

1. `stopping` is passed to **every** PLC scan as `safe_stop_cmd` (OR-ed; nothing in the cell ever clears it except the existing RESUME path). The model cannot leave STOPPED, nor command motion (`motion_enable`), while it is set.
2. On SAFE_STOP the receiver thread sets `stopping=1` and immediately runs `cell_plc_scan(dt=0)` **under the world mutex**. The model is therefore `STOPPED` with `motion_enable=0` *before* any ACK can be built. If that invariant were ever violated the cell logs `BUG`, does not send the immediate ACK and falls back to the deferred path.
3. The SAFE_STOPPED ACK is only sent when (a) simulated velocity is verified zero (unchanged mechanism), (b) the model is STOPPED with `motion_enable` low, (c) `pending_stop_seq` matches. Stale/mismatched ACK handling lives in the manager and is untouched.
4. RESUME keeps its existing meaning: STOPPED → IDLE, production restarts separately, cycle counters preserved, ACK is receipt-only (`RESUME_ACK_RECEIVED`). It is handed to the model through the model's own `resume_req`; a later SAFE_STOP discards a not-yet-scanned RESUME.
5. **Two separate latches.** The model's `plc.faults` is never cleared by the cell (`plc_reset_faults` is not called anywhere). A RESUME while `plc.faults != 0` is still ACKed (receipt only, existing semantics) but the model stays STOPPED (fail-closed). The manager's protective latch lives in another process and is neither read nor written here. No CLEAR/RESET/RESUME semantics were invented.

## 3. Thread / synchronization review (source inspection — not measured)

| Thread | Touches | Lock |
|---|---|---|
| PLC thread (`plc_thread`, 20 ms absolute-time loop) | `cp` (model+plant), velocity, flags | `world.lock` for the whole scan; ACK send **after** unlock |
| Receiver thread (`main`: `handle_cmd`, `handle_query`, COIDDEATH) | same fields | same `world.lock` |

* One mutex only (`prt_mutex_init_pi` → `PTHREAD_PRIO_INHERIT`), so there is no lock-ordering problem. `send_ack()` → `cell_connect()` takes the same lock *separately*, never nested.
* A scan is a few dozen instructions; `printf` under the lock pre-existed.
* The PLC thread is created after `prt_rt_setup()` in `main` with default attributes. **UNVERIFIED on QNX:** whether it inherits SCHED_FIFO 40 from `main` (QNX default is inherit-scheduling) — WorkBuddy should confirm with `pidin` (see §6). Priority is per thread, so process-level priority alone proves nothing.
* A PLC scan cannot race a protective command: both run under `world.lock`; whichever takes it first, the other observes a consistent `stopping`/model state. Worst case a scan that started just before SAFE_STOP completes with the old input, then the dt=0 scan stops the model before the receiver releases the lock to ACK.
* Priority inversion: the manager (prio 54) sends SAFE_STOP with a non-blocking `MsgSendPulse`, so it never waits on the cell. The cell's two threads share one PI mutex at equal priority. The telemetry bridge's read-only query is served by the receiver thread and only holds the lock for a copy.
* Scan time uses the **nominal** period as `dt` (not measured). After a scheduling stall the cell simply runs "slower than wall-clock" rather than raising spurious interlock timeouts. Previously dwell was wall-clock based. This is a deliberate, documented difference.

## 4. Behavioural differences / design gaps (honest list)

1. **`core_alive` is hard-wired to 1.** The cell protocol carries no protective-core heartbeat *to the cell*; `PLC_F_COMM` supervision is therefore **inactive** in the cell. Minimum follow-up (not implemented — would add a new dependency): periodic `PRT_QUERY_MANAGER_STATE` from the cell, or a heartbeat pulse; needs an architecture decision.
2. **Field side is the model's SIMULATED plant** (`plant_t`), no fault injection enabled in production (adding a hook just for tests was explicitly out of scope). Model-internal faults (gripper/part/gate/e-stop/cycle) are therefore unreachable at runtime today; they are covered only by host tests.
3. **PLC fault mask is not observable** through the unchanged `prt_cell_snapshot_t`/JSON. A model-internal stop appears as `plc_state=STOPPED` with `protective_state=NORMAL`. Proposed additive field: see `docs/EDGE_IOT_AI_PROPOSAL.md` §2. *Not implemented (protocol change needs approval).*
4. **No runtime path to clear a PLC fault** (no existing semantics; process restart only). Left as-is on purpose.
5. Timing: transitions land on the same 20 ms grid as before (host oracle comparison below), but the model's `STOPPED` entry is now synchronous in the receiver thread.
6. Log lines `PLC cycle=…`, `SIMULATED SAFE_STOP …`, `SIMULATED motion verified zero`, `SIMULATED RESUME …` are preserved verbatim; new lines (`PLC model stopped itself…`, `RESUME not applied by PLC…`) do not contain `PLC cycle=` so the `no_production_after` test helper is unaffected.

## 5. Evidence levels

| Level | Status |
|---|---|
| Source implementation | IMPLEMENTED (`src/cell_plc.h`, `src/virtual_cell.c`, `src/plc_model.h` knobs) |
| Host compilation of `virtual_cell.c` | **syntax-only** with throw-away QNX API stubs in `/tmp` (not part of the repo), exit 0 — NOT a real build |
| Host unit tests | `tool/t_plc_model.c` 21/21 (unchanged file), `tool/t_cell_plc.c` 56/56 (new). These test the adapter+model contract with the cell's call pattern, **not** `virtual_cell.c` itself, threads, mutex, IPC or ACKs |
| Mutation controls | 2 deliberate breakages of `cell_plc.h` made `t_cell_plc` fail (so the tests can fail) |
| QNX cross-compilation (`qcc`) | NOT RUN (no SDP in this environment) |
| QNX guest runtime | **NOT RUN** (no authorized QNX runtime) |
| Live bridge / Godot / visual acceptance | NOT RUN |

"Deterministic replay" here means only: identical ordered model inputs ⇒ identical model outputs/trace hash (tested). No claim about thread scheduling, end-to-end timing or hard real-time behaviour.

## 6. Minimum WorkBuddy validation (QNX 8.0 guest)

1. `qcc -O2 -Wall -Wextra -o src/virtual_cell src/virtual_cell.c` — expect only the known `type-limits` warning from `prt_proto.h`. Rebuild and re-run `tool/t_plc_model.c` (model header changed; previous 21/21 QNX result referred to the old header).
2. `tool/run_task3_tests.sh` (existing suite: normal cycle incl. `RETURN -> APPROACH`/`cycle=2` within 5 s, stop in each of 7 states, zero-verify-before-ACK, RESUME→IDLE→APPROACH).
3. `tool/run_task2_tests.sh` / `-d S|R|A` ACK-drop cases (B4 timeout/stale ACK was never run before) and the Task-6 driver scenarios A–D.
4. `PRT_RT=1`: `pidin -p virtual_cell` / `pidin ... threads` to confirm **both** cell threads run SCHED_FIFO 40 and the PI mutex attribute was accepted (no `[rt] WARNING`).
5. Live: SAFE_STOP at several PLC states, confirm cockpit shows STOPPED, RESUME → IDLE → APPROACH, cycle counter monotonic. Do **not** repeat the loaded `rt_bench -L>=1` run (it wedged the guest).

Host reproduction: `gcc -O2 -Wall -Wextra -Itool/host_shim -Isrc -o /tmp/t_cell_plc tool/t_cell_plc.c && /tmp/t_cell_plc`

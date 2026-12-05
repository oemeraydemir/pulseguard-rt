# INTERFACE_CONTRACTS — PulseGuard RT shared technical contract

This document is the **shared technical contract** between all agents. It is authoritative for wire formats, channel ownership, sequence/correlation semantics, timeout/failure behavior, and evidence for actuator state. Any agent that adds or changes an interface must first update this contract.

Status: existing interfaces are marked `EXISTING`; new interfaces are `PROPOSED` and are not implemented until approved and built.

---

## 0. Cross-cutting conventions

- **Timestamp fields** (all in integer milliseconds from the shared `CLOCK_MONOTONIC` reference, via `clock_gettime(CLOCK_MONOTONIC, ...)` converted to ms):
  - `epoch_id` — identifies the producer/system execution epoch. Defined at process startup (implementation chooses whether from CLOCK_MONOTONIC at start, a persistent counter, or an explicit attach handshake). The epoch is **NOT** carried in pulse payloads (the 32-bit pulse is saturated by sequence + fields; adding epoch would break the signed-int proofs). A consumer treats its peer's epoch as **known from the most recent §7 attach/re-attach**; on every successful re-attach, the consumer resets its per-producer high-water mark. Pulse-level epoch rejection (rejecting an old-epoch pulse by inspecting the pulse itself) is **PROPOSED for a future version** and is **NOT claimed** for the demo scope.
  - `event_ts` — producer-side event timestamp at **production time**.
  - `arrival_ts` — receiver-side timestamp captured when the event/ACK **arrives**, using the same clock reference.
  - `stale_threshold` — an explicitly configured maximum age for the relevant message type. It is set per message type; do not invent one universal value for all event types.
  - Demo-scope default values (PROPOSED, chosen so implementation is unambiguous; adjust only via an approved amendment):
    - `ack_timeout` (ACK freshness for §4): 200 ms
    - `stale_threshold(ack)` (§4): 500 ms
    - `stale_threshold(heartbeat)` (§1): 2000 ms
    - `link_stale_ms` (telemetry §5): 1000 ms (STALE threshold)
    - `link_disconnect_ms` (telemetry §5): 2000 ms (DISCONNECTED threshold)
    - Retry backoff (§7): start at 100 ms, double up to a cap of 2000 ms, retry indefinitely
    - Simulation epsilon (§4, for zero-motion proof): a configurable value chosen at implementation; MUST be documented in the module and MUST be small enough that residual motion is unambiguously 'stopped' (do not pick an arbitrary number in the contract)
- Ordering and freshness are determined by **sequence validation within the producer's current attach**: duplicate/stale are detected via the monotonic sequence. Timestamps measure **age** and support timeline ordering; they are not the freshness authority. The epoch is established at attach time (§7); on re-attach the consumer resets that producer's sequence/high-water state. Pulse-level epoch validation/rejection is NOT applied or guaranteed in the current demo contract; the guarantee is limited to 'monotonic sequence within the current attach'.
- `event_ts` and `arrival_ts` are **not interchangeable**: `arrival_ts` reflects transport latency and receiver-side capture; `event_ts` reflects producer time.
- If an epoch change is observed (via §7 re-attach), the consumer must reset its sequence state for that producer; the pulse-level guarantee is 'monotonic sequence within a producer's current attach', not 'epoch-verified pulse'.
- Cross-process comparability: we adopt `CLOCK_MONOTONIC` as the shared reference. Comparability across processes depends on both sides using the same clock object and a common kernel epoch. **Confirm this on the actual QNX 8.0.0 guest before relying on it for decisions** (currently `UNVERIFIED` pending that confirmation).
- **Sequence/correlation:** every stream carries a monotonic sequence. Duplicate = same sequence already processed; stale = lower/older; both are ignored/rejected without state change.
- **Distinction of semantics:**
  - **Command** — an action request (e.g., `SAFE_STOP`).
  - **Acknowledgement** — confirmation (e.g., actuator ACK).
  - **Observation** — state/status that never changes a state machine by itself (e.g., heartbeat, CLEAR, telemetry).
  - **Operator request** — human intent (recovery), never an override.

---

## 1. Sensor heartbeat — `EXISTING`

- Producer: `sensor_sim`. Consumer: `rt_controller`.
- Channel/service owner: `rt_controller` owns `prt_ctl` (receives). `sensor_sim` connects as sender via `name_open("prt_ctl")`.
- Transport: QNX pulse (MsgSendPulse is non-blocking by QNX API contract — VERIFIED-BY-DOCUMENTATION).
- Payload (implemented source layout, `prt_hb_pack`): 32-bit pulse value: `seq` bits 0..14 (15-bit field), `status` bits 15..17 (3-bit field; bit 15 = SAMPLE_VALID), `val` bits 18..25 (8-bit field; 0xFF = OOB sentinel), `epoch` bits 26..30 (5-bit session epoch), bit 31 reserved = 0. **Bit 31 is never set, so the maximum packed value is `0x7FFFFFFF` = INT_MAX and every valid pulse fits the signed-`int` parameter; see §9.0 for the full range proof.**
- Sequence/correlation: `seq` monotonic; controller rejects duplicate/stale.
- Timeout: watchdog arms after the first valid heartbeat; fault after `watchdog_miss` (default 3) consecutive empty polls.
- Duplicate handling: stale/duplicate `seq` ignored (not counted as valid).
- Stale handling: rejected by sequence check.
- Connection failure: `name_open` failure or `MsgSendPulse` failure → controller logs; controller's local latch still applies.
- Recovery behavior: healthy heartbeats resume normal counting; the controller's fault latch is unaffected (CLEAR is a separate observation).

---

## 2. PROTECT / CLEAR notification — `EXISTING`

- Producer: `rt_controller`. Consumer: `safe_state_manager`.
- Channel/service owner: `safe_state_manager` owns `prt_safe` (receives). `rt_controller` connects as sender.
- Transport: QNX pulse (MsgSendPulse is non-blocking by QNX API contract — VERIFIED-BY-DOCUMENTATION).
- Payload (current source layout, `prt_fault_pack`): `((uint32_t)fault_seq << 8) | (reason & 0xFF)` — `fault_seq` uint32 at bits 8..31 (24-bit field), `reason` uint8 at bits 0..7. **This layout can exceed `INT_MAX` and is superseded by the corrected proposed contract below (see §9.2).**
- Payload (corrected proposed contract): `reason` at bits 24..31, `fault_seq` at bits 0..23; construction `uint32_t packed = ((uint32_t)reason << 24) | (fault_seq & UINT32_C(0x00FFFFFF))`. Allowed `reason` ∈ {1 = missed heartbeat, 2 = out-of-bounds}; reserved reason values are rejected. See §9.2 for the full signed-`int` proof and the required source change (tracked in `DECISIONS.md` Decision 13).
- Sequence/correlation: `fault_seq` is the fault-instance id; CLEAR must carry the same `fault_seq` as the active PROTECT.
- Timeout: none required at the manager (pulses are queued; manager drains).
- Duplicate handling: equal sequence → duplicate PROTECT ignored.
- Stale handling: manager keeps a monotonic high-water mark `highest_fault_seq`; PROTECT accepted only if `fault_seq > highest_fault_seq`. Lower → stale, rejected, state unchanged.
- Connection failure: if `safe_state_manager` is unavailable, `rt_controller` latches locally and logs the failed notification.
- Recovery behavior: CLEAR is an observation, not a reset; it sets `condition_cleared` only when its `fault_seq` matches the active fault. RESET is separate (see §6).

---

## 3. SAFE_STOP / RESUME command — `PROPOSED`

- Producer: `safe_state_manager`. Consumer: `virtual_cell` (actuator command receiver).
- Channel/service owner: `virtual_cell` owns `prt_cell` (receives). `safe_state_manager` connects as sender.
- Transport: QNX pulse (MsgSendPulse is non-blocking by QNX API contract — VERIFIED-BY-DOCUMENTATION).

### 3.1 Pulse encoding constraints (must be validated before implementation)
- QNX `MsgSendPulse()` takes an **integer pulse value**. **Do not send arbitrary structures through a pulse.**
- Proposed command encoding: `value = (cmd << 28) | (cmd_seq & 0x07FFFFFF)`, where `cmd = 1` for SAFE_STOP, `cmd = 2` for RESUME, and `cmd_seq` is a **27-bit** sequence (max `0x07FFFFFF`), matching the ACK correlation width.
- **This is a proposed encoding.** Before use, verify the exact C types, signed integer range, conversion behavior, and the QNX implementation. Never perform an unsafe signed shift; never assume a `uint32_t` value can be passed to an `int` parameter without validating the range (e.g., cast through `uint32_t` and ensure `< 0x80000000` or use unsigned bitwise construction, then convert explicitly).
- Exact types & max: build the value as a `uint32_t` (e.g. `(uint32_t)(cmd & 0xF) << 28 | (uint32_t)(cmd_seq & 0x07FFFFFF)`). `cmd` ∈ {1=SAFE_STOP, 2=RESUME} (uint4 field, bits 28..31); `cmd_seq` ∈ [0, 0x07FFFFFF] (27 bits). Maximum valid `(2U << 28) | 0x07FFFFFFU = 0x27FFFFFF = 671,088,639 < INT_MAX`. Range-check before converting to `int` (build unsigned, verify ≤ `INT_MAX`, then cast explicitly). See §9.1 for the full proof.
- Define behavior **before sequence exhaustion**: do not silently wrap `cmd_seq`. Choose a policy (e.g., stop issuing commands and report an internal error, or negotiate a new epoch) — documented, not silent wrap.

- Sequence/correlation: `cmd_seq` monotonic per manager episode; the actuator echoes it in the ACK (see §4).
- Timeout: no awaited reply from the manager side. Delivery is fire-and-forget; the ACK is the observation.
- Duplicate handling: same `cmd_seq` already processed → no-op at the cell; a re-try uses a new `cmd_seq`.
- Stale handling: a command whose `cmd_seq` is not newer than the last processed is ignored.
- Connection failure: `name_open("prt_cell")` fails or send fails → manager logs "actuator interface unavailable", stays latched; actuator state = `ACTUATOR_STATE_UNKNOWN`.
- Recovery behavior: `RESUME` is only issued after an accepted RESET (see §6).

---

## 4. Actuator acknowledgement — `PROPOSED`

- Producer: `virtual_cell`. Consumer: `safe_state_manager` (sole receiver).
- Channel/service owner: **`safe_state_manager` owns its ACK receiving channel `prt_ack`.** `virtual_cell` connects to `prt_ack` as a sender. The manager must **not** attempt to receive on a channel owned by another process. ACK delivery and channel lifecycle (attach/detach on startup/teardown) are defined as part of the manager's ownership.
- Observation relay: the manager is the **only** receiver of `prt_ack`; it does not forward ACKs to the bridge over that channel. It may publish an actuator-state/ACK observation into its own telemetry ring (§5). There is no second consumer/receiver of the ACK channel.
- Transport: QNX pulse (MsgSendPulse is non-blocking by QNX API contract — VERIFIED-BY-DOCUMENTATION).
- Payload: proposed `value = (achieved_state << 27) | (zero_motion_flag << 29) | (cmd_seq & 0x07FFFFFF)`, built as a `uint32_t` and range-checked before casting to `int`. `cmd_seq` bits 0..26 (27 bits, max `0x07FFFFFF`) echoes the command's `cmd_seq` (identical width/semantics); `achieved_state` bits 27..28 (`STOP_ACK_RECEIVED`=1, `SAFE_STOPPED`=2, `RESUME_ACK_RECEIVED`=3); `zero_motion_flag` bit 29 (meaningful only for SAFE_STOP; must be 0 for RESUME); bits 30..31 reserved and must be 0. Maximum valid `(2U << 27) | (1U << 29) | 0x07FFFFFFU = 0x37FFFFFF = 939,524,095 < INT_MAX`. See §9.3 for the full proof.
- Sequence/correlation: echoes `cmd_seq` of the command being acknowledged.
- **Zero-motion proof (simulated):** `virtual_cell` evaluates its own simulated actuator state after receiving `SAFE_STOP`; it reports `SAFE_STOPPED` only when every simulated motion component is below the configured simulation epsilon. It sets `zero_motion_flag=1` only in that case; otherwise (command received but zero motion not established) it reports `STOP_ACK_RECEIVED` with `zero_motion_flag=0`.
- Valid/invalid ACK combinations (both directions):
  | achieved_state         | zero_motion_flag | Verdict | Manager action |
  |------------------------|------------------|---------|----------------|
  | STOP_ACK_RECEIVED(1)   | 0                | Valid   | SAFE_STOP observed; SAFE_STOPPED NOT established; remain at STOP_COMMAND_SENT; if ack_timeout expires → ACTUATOR_STATE_UNKNOWN |
  | STOP_ACK_RECEIVED(1)   | 1                | Invalid | Reject; ACTUATOR_STATE_UNKNOWN |
  | SAFE_STOPPED(2)        | 0                | Invalid | Reject; ACTUATOR_STATE_UNKNOWN |
  | SAFE_STOPPED(2)        | 1                | Valid   | SAFE_STOPPED established |
  | RESUME_ACK_RECEIVED(3) | 0                | Valid   | RESUME observed; command receipt only; does NOT establish SAFE_STOPPED or RUNNING |
  | RESUME_ACK_RECEIVED(3) | 1                | Invalid | Reject; motion flag inapplicable to RESUME; ACTUATOR_STATE_UNKNOWN |
- RESUME acknowledgement (distinct from SAFE_STOP): `virtual_cell` responds to `RESUME` with `RESUME_ACK_RECEIVED(3)` and `zero_motion_flag=0`. This proves command receipt only. It does NOT establish `SAFE_STOPPED` (the opposite command) and does NOT assert production has resumed. There is no `RUNNING` value in the ACK encoding (the 2-bit `achieved_state` field is fully allocated: 0 reserved, 1/2/3 used); the running/resumed state is a simulator/telemetry observation of the PLC sequence, not an ACK assertion.
- ACK timing semantics (both thresholds apply, no contradiction):
  - `ack_timeout` (200 ms) is the command-episode deadline: the manager starts the timer when SAFE_STOP/RESUME is sent, and if no valid matching ACK arrives within 200 ms, the manager transitions to ACTUATOR_STATE_UNKNOWN for that command episode.
  - `stale_threshold(ack)` (500 ms) is the maximum absolute age of an ACK message from production time to receipt; it is a validity check on the message, not a command-success check.
  - If an ACK for the current cmd_seq arrives AFTER ack_timeout has expired (e.g., at 300 ms), it is logged but does NOT retroactively establish SAFE_STOPPED. The manager remains at ACTUATOR_STATE_UNKNOWN for that command episode.
  - Only a NEW command with a NEW cmd_seq can open a fresh ack_timeout window and re-attempt the transition.
  - The 200 ms `ack_timeout` applies identically to SAFE_STOP and RESUME episodes. After a RESUME timeout (no valid matching ACK within 200 ms), the manager reports ACTUATOR_STATE_UNKNOWN for that command episode and does NOT claim production resumed; a new RESUME (new cmd_seq) re-opens the window.
  - Rationale: once the manager has declared UNKNOWN, accepting a late ACK would create a race condition. Safe default = require a fresh command.
- **Manager evaluation:** `safe_state_manager` establishes `SAFE_STOPPED` **only** from a fresh, correlated ACK with matching `cmd_seq`, `achieved_state == SAFE_STOPPED`, and `zero_motion_flag == 1`. Missing, stale, malformed, inconsistent, or mismatched ACK ⇒ `ACTUATOR_STATE_UNKNOWN`. Telemetry may display the manager's ACK-derived observation, but telemetry is **not** a prerequisite for the protective-state decision. This is simulated actuator-state evidence — not independent physical measurement and not proof of real-world robot safety.
- **Manager evaluation (RESUME):** a `RESUME_ACK_RECEIVED` ACK is never interpreted as `SAFE_STOPPED`; it only confirms RESUME command receipt. It does not alter the protective latch (latch clearance is governed by RESET acceptance, §6) and does not assert production has resumed.
- Timeout: manager does not block; the ACK is a valid observation only if fresh (within `ack_timeout`) and its `cmd_seq` matches the current command.
- Duplicate handling: repeated ACK for the same `cmd_seq` is a no-op.
- Stale handling: ACK older than `stale_threshold`, or with a non-matching `cmd_seq`, is invalid → `ACTUATOR_STATE_UNKNOWN`.
- Connection failure: missing ACK → `ACTUATOR_STATE_UNKNOWN`; the manager latch remains.
- Recovery behavior: the manager never uses an ACK to clear a latch; it is an observation only.

---

## 5. Telemetry events — `PROPOSED`

- Producer: `sensor_sim` (optional), `rt_controller`, `safe_state_manager`, `virtual_cell`. Consumer: `telemetry_bridge` (→ Godot).
- Channel/service owner: `telemetry_bridge` owns `prt_telemetry` (receives notification pulses). Producers own send-only connections and their own ring slots.
- Transport: **shared-memory event rings + notification pulses — PROPOSED until QNX 8.0.0 shared-memory support and implementation details are verified.** Each producer writes fixed-size event records `(seq, ts, src, type, payload)` into its own ring region and then sends a small notification pulse to `prt_telemetry` to wake the bridge.
- **Do not assume `/dev/shm` or a particular POSIX shared-memory path.** The actual QNX 8.0.0 shared-memory mechanism and path (whether `posix_shm`/`shm_open`+`mmap` is provided and how it is named) must be verified before this design is claimed as supported. Until then the whole mechanism is `PROPOSED`/`UNVERIFIED`.
- Shared-memory ownership and isolation: each producer owns its own ring slot/region and the write side; the bridge owns read access. Producers must not write into another producer's ring; producer writes must not corrupt manager/controller state.
- Ring synchronization and blocking: per-producer write head, advanced only by that producer; the bridge reads via a per-producer high-water mark. The concrete synchronization primitive (atomic counter, futex, or pulse-driven read) and whether a producer write can ever block must be validated on QNX 8.0.0; non-blocking is not claimed without evidence.
- Overflow: when a producer ring is full, drop the oldest record and increment a `dropped` counter; producers must never block on a full ring unless verified otherwise.
- Notification-pulse payload: records live in the ring; the pulse carries `(src_id << 16) | seq`. With naive 16-bit `src_id` + 16-bit `seq` the maximum `0xFFFFFFFF` exceeds `INT_MAX`, so the valid range must be constrained (reserve bits 30..31 = 0; `src_id` 14 bits max `0x3FFF`; `seq` 16 bits max `0xFFFF` → maximum `0x3FFFFFFF = 1,073,741,823 < INT_MAX`) — see §9.4. A single pulse cannot carry rich records (32-bit limit).
- Sequence/correlation: `seq` monotonic per producer; bridge tracks a per-producer high-water mark.
- Timeout (two-tier): fresh state expected every 500 ms; no fresh record for `link_stale_ms` (1000 ms) → cockpit marks the source STALE (yellow); no fresh record for `link_disconnect_ms` (2000 ms) → cockpit marks the source DISCONNECTED (red). Both are PROPOSED demo defaults; adjust only by approved amendment.
- Duplicate handling: bridge skips records already read (high-water mark).
- Stale handling: old records are skipped; a source whose ring stops advancing for `link_disconnect_ms` is marked disconnected.
- Connection/failure behavior: bridge down → producers' notification pulses fail (log once), rings fill and drop oldest with a `dropped` counter; protective path and actuator commands unaffected. Producer dead → its ring stops advancing; bridge marks it stale.
- Recovery behavior: reconnection re-syncs from the high-water mark.
- **No authority:** the bridge/cockpit never influence protective decisions or actuator commands.

### 5.1 Ring bootstrap and restart lifecycle — `PROPOSED`/`UNVERIFIED`
The following must be verified on QNX 8.0.0 before this design is claimed as supported:
- Shared-memory object creator/owner: TBD (bridge or a designated owner) — not assumed.
- Object naming/discovery: TBD; do **not** assume `/dev/shm` or POSIX `shm_open()` support without checking the QNX 8.0.0 documentation and the installed environment.
- Producer registration: how producers discover the object and register their slot/region.
- Producer ring ownership: each producer owns its own ring region and write side.
- Reader ownership: the bridge owns read access to all producer rings.
- Initialization and readiness handshake: how a producer knows the ring is initialized and safe to write; how the bridge knows all expected producers are registered.
- Object lifetime and cleanup: who removes the shared object and when (bridge teardown, process exit).
- Producer restart behavior: ring identity/generation so a restarted producer does not write into a stale mapping.
- Bridge restart behavior: the bridge re-creates/reattaches, re-discovers producers, and re-reads from a consistent starting point.
- Stale mapping detection and reattachment: detecting that a producer died and reattaching/remapping on restart.
- Generation/epoch identification: an epoch/generation token stored in the shared header so old mappings are detected and rejected.
- Behavior when the bridge is absent: producers' notification pulses fail; without a valid shared object producers must not write into a bogus mapping.

### 5.2 Memory ordering and real-time behavior — `PROPOSED`/TBD
- Selected synchronization primitive: **TBD until verified**.
- x86_64 memory-ordering assumptions: x86_64 provides TSO (total store order); this is not assumed to hold for other architectures.
- AArch64 memory-ordering requirements: AArch64 has a weaker memory model; explicit acquire/release atomics or barriers are required if the target ever includes AArch64. Do not assume x86_64 TSO makes the design portable to AArch64.
- Whether explicit acquire/release atomics or barriers are needed: TBD depending on the chosen primitive.
- Whether the selected QNX atomic primitives can block, contend, or cause unacceptable preemption in the producer path: to be evaluated on the target.
- Overflow handling: drop-oldest with a `dropped` counter.
- How producer writes are proven not to block: must be demonstrated with evidence on QNX 8.0.0.
- The ring is **not** called lock-free, wait-free, or non-blocking unless implemented and evidenced.

---

## 6. Operator recovery request — `PROPOSED`

- Producer: operator (Godot/host). Consumer: `telemetry_bridge` (control socket) → `safe_state_manager`.
- Channel/service owner: the bridge's control socket is a relay; the manager owns the recovery decision.
- Transport: TCP control socket on the bridge → forwarded to the manager as a **typed recovery request** on a dedicated channel/pulse (distinct from raw `SIGUSR1`).
- Payload/fields: `request_id`, `source` (operator identity/instance), `request` = RECOVERY_ALLOWED, `ts`.
- Sequence/correlation: `request_id` monotonic per operator; the manager echoes it in the verdict.
- Timeout: the UI waits for a verdict; on timeout, show "no verdict".
- Duplicate/stale handling: duplicate `request_id` ignored; stale requests (after a newer fault) rejected.
- Connection failure: bridge down → recovery request cannot be delivered (safe side); the manager is unaffected.
- Recovery behavior: the manager returns `ACCEPTED`/`REJECTED` with reason. **An operator request never overrides an active fault or clears a protective latch.** The manager is the sole authority.

### 6.1 Recovery distinctions (must be kept separate)
| Term | Meaning |
|---|---|
| Fault clearance | The sensor condition is gone; recorded as `condition_cleared` observation (CLEAR). |
| Protective latch | The safe state remains latched until a valid recovery is accepted. |
| RESET request | A request to leave the latched safe state. |
| RESET acceptance/rejection | The manager's verdict; only when `state==SAFE_STATE_ACTIVE && condition_cleared`. |
| RESUME command | Issued by the manager to `virtual_cell` after accepted RESET. |
| Production restart | The PLC resumes its sequence after RESUME. |

- **Do not use SIGUSR1 as the final operator authorization protocol.** It may remain a prototype/test mechanism until a proper request interface is implemented.
- **Do not treat a `source` field as authentication by itself.** It is an identifier; the manager's state check is what gates recovery.
- **Trusted demo/test interface:** this recovery interface is a **trusted demo/test interface** within the simulation. No real authentication or authorization mechanism is claimed; the `source` field identifies an operator instance but is not a credential. A production product would require a genuine authenticated/authorized channel.

---

## 7. Startup ordering and connection lifecycle — `PROPOSED`/`UNVERIFIED`

Defines how processes start, attach channels, advertise readiness, retry, and synchronize state. Rules apply to `safe_state_manager`, `rt_controller`, `virtual_cell`, and `telemetry_bridge`.

1. A receiving process creates/attaches its own channel **before** advertising that service as ready.
2. `safe_state_manager` must establish **both** owned receiving channels (`prt_safe`, `prt_ack`) before it advertises readiness.
3. A producer whose `name_open()` fails must **not** busy-loop; it logs and retries on an interval.
4. Retry policy: bounded backoff (e.g., start near 100 ms, double up to a cap ~2 s) and **continue retrying indefinitely**, so a service that starts later becomes reachable; do not stop after a small fixed number of attempts.
5. A failed connection must never suppress `rt_controller`'s local protective detection/latch.
6. When `rt_controller` (re)connects to a manager that started later, it must synchronize current fault state safely: replay the current active PROTECT if latched (preserving the correct fault sequence and epoch); if the condition has already cleared, deliver the corresponding CLEAR **only after** the matching PROTECT is established.
7. Manager restart and controller restart are handled explicitly: do **not** assume process-local sequence counters remain globally valid after either side restarts; re-synchronize epoch/sequence on reconnect.
8. `safe_state_manager` must reconnect to `virtual_cell` if the cell starts later or restarts.
9. A failed cell connection or missing ACK leaves the protective latch active and actuator state `ACTUATOR_STATE_UNKNOWN`.
10. Startup ordering must not introduce a dependency on Godot, telemetry, or the host.

Connection state is tracked distinctly:
- **service unavailable** — the peer is not yet reachable;
- **connection retrying** — `name_open()` pending/failing, backoff active;
- **service connected** — `name_open()` succeeded (send-side connection exists);
- **state synchronization complete** — required application-level synchronization is done.

A connection is **not** described as ready merely because `name_open()` succeeded if required state synchronization has not completed.

---

## 8. Host–guest communication — `PROPOSED` (only if Hypervisor is approved)

- Only defined if the Hypervisor feasibility track succeeds and is approved. Not part of main delivery.
- Intended: QNX host ↔ Ubuntu 22.04 Linux guest over the hypervisor's shared channels / virtio-serial; observable guest-failure scenario while the QNX host and protective process remain operational.
- Status: `UNVERIFIED` / not designed in detail until feasibility is proven.

---

## 9. Pulse encoding & signed-int range proofs

Every pulse value is passed as the `int value` parameter of `MsgSendPulse(int coid, int priority, int code, int value)`. Only values in the supported non-negative `int` range (0 .. `INT_MAX` = `INT32_MAX` = 2,147,483,647) may be passed. All encodings below assemble bits with **unsigned** `uint32_t` operands, so there is no signed-shift undefined behavior; the only concern is that the resulting value fits the non-negative `int` range. Where a naive layout could exceed `INT_MAX`, the contract constrains the layout so the maximum is bounded, and a range check is performed before conversion.

> Note on C semantics: shifting/casting unsigned operands is well-defined. Converting an out-of-range `uint32_t` to `int` is **implementation-defined** (not undefined behavior), but it still yields a value unsuitable for the API. The proofs below therefore bound the maximum strictly below `INT_MAX` for all valid inputs.

Sequence exhaustion (unified across all encoding sections): every sequence field (§9.0 seq, §9.1 cmd_seq, §9.2 fault_seq, §9.3 inherited cmd_seq, §9.4 seq) has a defined maximum. On reaching the maximum, the producer MUST stop issuing new sequence values and MUST NOT silently wrap. Recovery requires an explicit epoch change: bump `epoch_id` (see §0), which the consumer observes via §7 re-attach and uses to reset its high-water mark. **Pulse-level epoch enforcement is PROPOSED, not claimed.** The consumer trusts 'sequence is monotonic within the current attach'.

A zero packed value is valid only for §9.0 and §9.4 (where all fields may be zero). For §9.1, §9.2, and §9.3 a zero packed value must be rejected as invalid because the required command/reason/state fields cannot be zero.

All encodings below follow a strict order: (1) validate every input field against its permitted range, (2) reject on any out-of-range value, (3) pack only validated values using the unsigned C expression, (4) range-check the packed value against INT_MAX, (5) cast to int only after the check passes. Masks in the C expressions are defensive field placement — they are NOT a substitute for step 1. A masked value that was never validated is a silent protocol bug.

### 9.0 Sensor heartbeat (interface §1; `EXISTING`, IMPLEMENTED)
- Bit layout (implemented source, `prt_hb_pack`): `seq` bits 0..14 (15 bits), `status` bits 15..17 (3 bits; bit 15 = SAMPLE_VALID), `val` bits 18..25 (8 bits), `epoch` bits 26..30 (5-bit session epoch), bit 31 reserved = 0.
- Validation (must precede packing): reject if seq > 0x7FFF; reject if status > 0x07; reject if val > 0xFF; reject if epoch > 0x1F; reject if reserved bit 31 would be set. Do NOT silently mask; masks in the C expression below are defensive field placement, not input validation.
- C construction expression (implemented): `uint32_t packed = (((uint32_t)epoch & 0x1Fu) << 26) | (((uint32_t)val & 0xFFu) << 18) | (((uint32_t)status & 0x07u) << 15) | ((uint32_t)seq & 0x7FFFu);` (unsigned operands)
- Field masks / permitted input ranges: `seq` ∈ [0, 0x7FFF]; `status` ∈ [0, 0x07]; `val` ∈ [0, 0xFF]; `epoch` ∈ [0, 0x1F]; reserved bit 31 must be 0.
- Minimum packed value: 0 (all fields may be zero).
- Maximum packed value: `(0x1F << 26) | (0xFF << 18) | (0x07 << 15) | 0x7FFF = 0x7FFFFFFF = 2,147,483,647`.
- INT_MAX comparison: `0x7FFFFFFF == INT_MAX (2,147,483,647)`; bit 31 is never set, so no valid value exceeds the signed `int` range.
- Safe conversion: build unsigned → range-check `packed <= INT_MAX` → cast to `int`.
- Test vectors:
  - (seq=0, status=0x00, val=0x00, epoch=0) → 0
  - (seq=1, status=0x01, val=0x00, epoch=0) → 0x00008001 = 32,769
  - (seq=0x7FFF, status=0x07, val=0xFF, epoch=0x1F) → 0x7FFFFFFF = 2,147,483,647
- Invalid/reserved-field rejection: reserved bit 31 nonzero → reject; `status` > 0x07 → reject; `val` > 0xFF → reject; `epoch` > 0x1F → reject; do not silently mask.
- Sequence exhaustion: applies the unified §9 policy — max `seq` = 0x7FFF.
- Current source vs original: the original source `prt_hb_pack` used `((uint32_t)seq << 16) | ((uint32_t)status << 8) | val` (max `0xFFFFFFFF` > INT_MAX, 16-bit seq, no epoch). The corrected and IMPLEMENTED layout above has max `0x7FFFFFFF` = INT_MAX and adds the 5-bit session epoch (taking one bit from the status field, so status is 3 bits, not 4). The change is tracked in `DECISIONS.md` Decision 13.

### 9.1 SAFE_STOP / RESUME command (interface §3; `PROPOSED`)
- Bit layout: `cmd` bits 28..31; `cmd_seq` bits 0..26 (27 bits).
- Validation (must precede packing): reject if cmd ∉ {1, 2}; reject if cmd_seq > 0x07FFFFFF; reject if packed would exceed INT_MAX. Do NOT silently mask.
- C construction expression: `uint32_t packed = ((uint32_t)cmd << 28) | ((uint32_t)cmd_seq & UINT32_C(0x07FFFFFF));` (unsigned operands)
- Field masks / permitted input ranges: `cmd` ∈ {1 = SAFE_STOP, 2 = RESUME}; `cmd_seq` ∈ [0, 0x07FFFFFF]; other `cmd` values rejected.
- Minimum packed value: 0x10000000 = 268,435,456 (cmd=1, cmd_seq=0).
- Maximum packed value: `(2U << 28) | 0x07FFFFFFU = 0x27FFFFFF = 671,088,639`.
- INT_MAX comparison: `671,088,639 < INT_MAX (2,147,483,647)`.
- Safe conversion: build unsigned → range-check `packed <= INT_MAX` → cast to `int`.
- Test vectors:
  - (cmd=1 (SAFE_STOP), cmd_seq=0) → 0x10000000 = 268,435,456
  - (cmd=2 (RESUME), cmd_seq=0) → 0x20000000 = 536,870,912
  - (cmd=2 (RESUME), cmd_seq=0x07FFFFFF) → 0x27FFFFFF = 671,088,639
  - Invalid: (cmd=0) or (cmd=3..15) → reject
- Invalid/reserved-field rejection: `cmd` ∉ {1, 2} → reject; a zero packed value (cmd=0) is rejected as invalid.
- Sequence exhaustion: applies the unified §9 policy — max `cmd_seq` = 0x07FFFFFF.

### 9.2 PROTECT / CLEAR (interface §2; `EXISTING` source, corrected contract)
- Bit layout (corrected proposed contract): `reason` bits 24..31; `fault_seq` bits 0..23 (24 bits).
- Validation (must precede packing): reject if reason ∉ {1, 2}; reject if fault_seq > 0x00FFFFFF; reject if packed would exceed INT_MAX. Do NOT silently mask.
- C construction expression (corrected contract): `uint32_t packed = ((uint32_t)reason << 24) | ((uint32_t)fault_seq & UINT32_C(0x00FFFFFF));` (unsigned operands)
- Field masks / permitted input ranges: `reason` ∈ {1 = missed heartbeat, 2 = out-of-bounds}; `fault_seq` ∈ [0, 0x00FFFFFF]; other `reason` values rejected.
- Minimum packed value: 0x01000000 = 16,777,216 (reason=1, fault_seq=0).
- Maximum packed value: `(2U << 24) | 0x00FFFFFFU = 0x02FFFFFF = 50,331,647`.
- INT_MAX comparison: `50,331,647 < INT_MAX (2,147,483,647)`.
- Safe conversion: build unsigned → range-check `packed <= INT_MAX` → cast to `int`.
- Test vectors:
  - (reason=1 (missed-hb), fault_seq=0) → 0x01000000 = 16,777,216
  - (reason=2 (OOB), fault_seq=0) → 0x02000000 = 33,554,432
  - (reason=2 (OOB), fault_seq=0x00FFFFFF) → 0x02FFFFFF = 50,331,647
  - Invalid: (reason=0) or (reason=3..255) → reject
- Invalid/reserved-field rejection: `reason` ∉ {1, 2} → reject; a zero packed value (reason=0) is rejected as invalid.
- Sequence exhaustion: applies the unified §9 policy — max `fault_seq` = 0x00FFFFFF.
- Current source vs proposed: the current source `prt_fault_pack` uses `((uint32_t)fault_seq << 8) | (reason & 0xFF)` (max `0xFFFFFFFF` > INT_MAX). The corrected contract above has max `0x02FFFFFF` < INT_MAX. The corrected contract is NOT implemented; the source change is tracked in `DECISIONS.md` Decision 13, and existing test scripts (`tool/guest_test_state_machine.sh`) will need updating before the corrected contract is relied upon.

### 9.3 Actuator ACK with zero-motion flag (interface §4; `PROPOSED`)
- Bit layout: `cmd_seq` bits 0..26 (27 bits, identical width/semantics to the command's `cmd_seq`); `achieved_state` bits 27..28; `zero_motion_flag` bit 29; bits 30..31 reserved and must be 0.
- Validation (must precede packing): reject if achieved_state ∉ {1, 2, 3}; reject if zero_motion_flag ∉ {0, 1}; reject if achieved_state=3 (RESUME) and zero_motion_flag=1 (motion flag inapplicable to RESUME); reject if cmd_seq > 0x07FFFFFF; reject if any reserved bit (30..31) would be set; reject if packed would exceed INT_MAX. Do NOT silently mask.
- C construction expression: `uint32_t packed = ((uint32_t)achieved_state << 27) | ((uint32_t)zero_motion_flag << 29) | ((uint32_t)cmd_seq & UINT32_C(0x07FFFFFF));` (unsigned operands)
- Field masks / permitted input ranges: `cmd_seq` ∈ [0, 0x07FFFFFF]; `achieved_state` ∈ {1 = STOP_ACK_RECEIVED, 2 = SAFE_STOPPED, 3 = RESUME_ACK_RECEIVED}; `zero_motion_flag` ∈ {0, 1} (meaningful only for SAFE_STOP; must be 0 for RESUME); bits 30..31 must be 0.
- Minimum packed value: 0x08000000 = 134,217,728 (achieved_state=1, zero_motion_flag=0, cmd_seq=0).
- Maximum packed value: `(2U << 27) | (1U << 29) | 0x07FFFFFFU = 0x37FFFFFF = 939,524,095` (from the SAFE_STOPPED combination). The RESUME combination maximum is `(3U << 27) | 0x07FFFFFFU = 0x1FFFFFFF = 536,870,911`, which is lower.
- INT_MAX comparison: `939,524,095 < INT_MAX (2,147,483,647)`.
- Safe conversion: build unsigned → range-check `packed <= INT_MAX` → cast to `int`.
- Test vectors:
  - (achieved_state=1 (STOP_ACK_RECEIVED), zero_motion_flag=0, cmd_seq=0) → 0x08000000 = 134,217,728
  - (achieved_state=2 (SAFE_STOPPED), zero_motion_flag=1, cmd_seq=0) → 0x30000000 = 805,306,368
  - (achieved_state=2 (SAFE_STOPPED), zero_motion_flag=1, cmd_seq=0x07FFFFFF) → 0x37FFFFFF = 939,524,095
  - (achieved_state=3 (RESUME_ACK_RECEIVED), zero_motion_flag=0, cmd_seq=0) → 0x18000000 = 402,653,184
  - (achieved_state=3 (RESUME_ACK_RECEIVED), zero_motion_flag=0, cmd_seq=0x07FFFFFF) → 0x1FFFFFFF = 536,870,911
  - Invalid: (achieved_state=0) → reject
  - Invalid combination: any of (STOP_ACK_RECEIVED + zero_motion_flag=1) OR (SAFE_STOPPED + zero_motion_flag=0) OR (RESUME_ACK_RECEIVED + zero_motion_flag=1) → reject ⇒ ACTUATOR_STATE_UNKNOWN.
- Invalid/reserved-field rejection: `achieved_state` ∉ {1, 2, 3} → reject; bits 30..31 nonzero → reject; contradictory/inapplicable combinations (as above) → reject ⇒ `ACTUATOR_STATE_UNKNOWN`; a zero packed value (achieved_state=0) is rejected as invalid.
- Sequence exhaustion: applies the unified §9 policy — inherited `cmd_seq` max = 0x07FFFFFF.
- Note: there is no `RUNNING` value in the ACK encoding; the 2-bit `achieved_state` field is fully allocated (0 reserved, 1/2/3 used). The running/resumed state is a simulator/telemetry observation, not an ACK assertion.

### 9.4 Telemetry notification pulse (interface §5; `PROPOSED`)
- Bit layout: `seq` bits 0..15 (16 bits); `src_id` bits 16..29 (14 bits); bits 30..31 reserved and must be 0.
- Validation (must precede packing): reject if src_id > 0x3FFF; reject if seq > 0xFFFF; reject if any reserved bit (30..31) would be set; reject if packed would exceed INT_MAX. Do NOT silently mask.
- C construction expression: `uint32_t packed = ((uint32_t)(src_id & 0x3FFFu) << 16) | (uint32_t)(seq & 0xFFFFu);`
- Input validation before packing: reject if `src_id > 0x3FFFu`, `seq > 0xFFFFu`, or any reserved bit (30..31) would be set. Invalid inputs are not silently masked — reject and log.
- Field masks / permitted input ranges: `src_id` ∈ [0, 0x3FFF]; `seq` ∈ [0, 0xFFFF]; bits 30..31 must be 0.
- Minimum packed value: 0 (src_id=0, seq=0).
- Maximum packed value: `(0x3FFF << 16) | 0xFFFF = 0x3FFFFFFF = 1,073,741,823`.
- INT_MAX comparison: `1,073,741,823 < INT_MAX (2,147,483,647)`.
- Safe conversion: build unsigned → range-check `packed <= INT_MAX` → cast to `int`.
- Test vectors:
  - (src_id=0, seq=0) → 0
  - (src_id=1, seq=0) → 0x00010000 = 65,536
  - (src_id=0x3FFF, seq=0xFFFF) → 0x3FFFFFFF = 1,073,741,823
  - Invalid: src_id > 0x3FFF → reject
- Invalid/reserved-field rejection: `src_id` > 0x3FFF or `seq` > 0xFFFF or bits 30..31 set → reject (not silently masked).
- Sequence exhaustion: applies the unified §9 policy — max `seq` = 0xFFFF.
- This whole transport is `PROPOSED`/`UNVERIFIED` until QNX 8.0.0 shared-memory support is verified (see §5.1).

---

## 10. Summary table

| # | Interface | Kind | Producer → Consumer | Owner (receives) | Transport | Correlation |
|---|---|---|---|---|---|---|
| 1 | Sensor heartbeat | obs | `sensor_sim` → `rt_controller` | `rt_controller` (`prt_ctl`) | pulse | hb `seq` |
| 2 | PROTECT/CLEAR | cmd/obs | `rt_controller` → `safe_state_manager` | `safe_state_manager` (`prt_safe`) | pulse | `fault_seq` |
| 3 | SAFE_STOP/RESUME | cmd | `safe_state_manager` → `virtual_cell` | `virtual_cell` (`prt_cell`) | pulse | `cmd_seq` |
| 4 | Actuator ACK | ack | `virtual_cell` → `safe_state_manager` | `safe_state_manager` (`prt_ack`) | pulse | echoes `cmd_seq` |
| 5 | Telemetry events | obs | producers → bridge | bridge (`prt_telemetry`) | ring + notif. pulse → TCP JSON | producer `seq` |
| 6 | Operator recovery | op-request | operator → bridge → manager | manager (authority) | TCP control → typed request | `request_id` |
| 7 | Host–guest | mix | (hypervisor track) | TBD | TBD | TBD |

## D13 four-arm extension `d13-four-arm/2` (2026-11-27) — evidence label: IMPLEMENTED (source only; not compiled, not executed, not verified)

* **Query:** `query_type = PRT_QUERY_CELL_FOUR_ARM (3)` in the unchanged `prt_state_query_t`. Legacy `PRT_QUERY_CELL_STATE` and `prt_cell_snapshot_t` are unchanged. A legacy cell answers `ENOSYS`, a cell whose adapter cannot deliver answers `ENODATA`; neither is ever read as an arm state.
* **Reply (`FAR1`, version 2, 440 bytes on the verified host build; QNX target ABI NOT verified, see `docs/D13_ABI_VERIFICATION_20261128.md`; historical: 216 bytes in the first v2 draft, 176 in v1):** four independent zone entries (RED/BLUE/GREEN/YELLOW = zone index = arm index) with step, hand package, AMR state, lane/cargo depth, counters and timers, plus `legacy` — the legacy-compatible scalar fields (`plc_state`, `completed_cycles`, `plc_fault_mask`, legacy `sorting_step`, focus package, `cnt_zone[4]`, `cnt_manual`, `cnt_reject`) read from the **same adapter status read under the same world lock**, hence bound to the same `cell_session` and `snapshot_rev`.
* **Version 1** of this extension (176 bytes) was never deployed or run; a v1 consumer reads a v2 reply as `UNSUPPORTED_VERSION` (INVALID, no values).
* **Validation (`prt_four_arm_validate`)** additionally checks the legacy block range, `cnt_zone[i] == zone[i].delivered`, `plc_state == STOPPED` ⇔ plant-stop flag, and that the legacy step equals the plant's definition over the four arms (stopped → SAFE_STOPPED, else first non-idle arm, else DWS step).
* **Consistency rule:** scalar and per-arm values are compared **only inside one snapshot (same session + revision)**. The bridge's top-level scalar fields come from the revision-less legacy query and are `toplevel_legacy_binding: NOT_ESTABLISHED` relative to the `four_arm` block. A difference between two polls is never a plant fault.
* **Not in the plant model, therefore not carried:** arm position, joint angles, velocity, package colour. Package IDs ARE carried (`lane_id[]`, `cargo_id[]`, held `hand_package_id`) and the Godot twin labels them on each carton (absent/mismatched/invalid ids render as "ID n/a", never invented; see `docs/GODOT_PACKAGE_ID_RENDERING_20261128.md`). Motion is `NOT_AVAILABLE`; any 3D pose is derived from the step name and is labelled as such.
* **Provenance:** always SIMULATED (native plant model through the SIMULATED PLC adapter); `physical=false`; `authority=NONE`; no protective authority.

## Legacy PLC view of the four-zone pipeline and the heartbeat watchdog — evidence label: IMPLEMENTED and PROVEN ON THE QNX TARGET (2026-11-29)

* **`cell_plc_state()` (`cell_pipeline_plc.h`) reaches all nine wire states.** `SS_ROBOT_PLACE` → PLACE; `SS_DESTINATION_VERIFY` (the hand is released onto the AMR cargo) → RELEASE; `SS_PACKAGE_COMPLETE` (the arm returning home, one dwell) → RETURN. It is a coarse VIEW of the pipeline; the authoritative per-arm state is the D13 four-arm block. RELEASE and RETURN each last one robot dwell, so a harness that polls for them can miss them: the Task-3 runner waits for the transition **line**, not the state.
  * Proven on the QNX guest: `tool/t_pipeline_release_return.c` 28/28; `stop_during_every_state(RELEASE)` and `(RETURN)` both PASS with zero motion verified before the ACK; `tool/t_cell_pipeline_plc.c` asserts every non-STOPPED wire state is reachable (14/14).
  * Before 2026-11-29 the arm sequencer jumped `SS_DESTINATION_VERIFY → SS_IDLE`, so RELEASE and RETURN were **unreachable**. Any older document that says the model has only seven reachable wire states describes that earlier tree.

* **Heartbeat watchdog (`rt_controller.c`, `prt_watchdog.h`) measures silence in monotonic time, not loop ticks.** Expiry = no accepted valid heartbeat for `watchdog_miss × period_ms` (default 5 × 50 ms = 250 ms), evaluated every tick. Invalid parameters fail closed; a backwards clock yields "not expired" for that evaluation only. Reason: after a controller stall the absolute schedule replays the missed ticks back-to-back, so a tick counter counts them as missed heartbeats although the producer kept beating.
  * Nominal detection bound unchanged. Measured on the QNX guest: real heartbeat loss detected at **251 ms**; **0 false positives** across 90 s (87 heartbeats); a producer restart in a new epoch re-anchors with no fault; `tool/t_watchdog.c` 18/18.

* **Known open defect (see the engineering audit record).** If the cell's RESUME receipt-ACK is lost, the cell has already applied the resume in its receiver thread before sending that ACK, while the manager rejects the RESET and stays `SAFE_STATE_ACTIVE`. The manager does not re-assert SAFE_STOP on timeout, so the two disagree until an operator acts. Reproduced on the QNX guest. Not fixed; requires a design decision.

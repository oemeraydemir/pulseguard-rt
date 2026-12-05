# DECISION13_COMPATIBILITY_REVIEW — PulseGuard RT wire-encoding correction review

Status: compatibility review of Decision 13 (signed-int pulse encoding corrections). **This is a review, not an implementation.** The proposed wire-format change has **not** been implemented. No source code is changed by this document, and the existence of this review does **not** authorize any source-code modification. Owner decision D4: D4 implementation approval is still required before any source change proceeds. This document serves as the prepared compatibility review.

> **IMPLEMENTATION STATUS UPDATE (2026-11-27):** the sensor-heartbeat correction (§9.0, item 1 below) has since been **IMPLEMENTED** in source (`src/prt_proto.h` `prt_hb_pack`/`prt_hb_unpack`) with the layout recorded in item 1: seq bits 0..14 (15-bit), status 15..17 (3-bit; bit 15 = SAMPLE_VALID), val 18..25 (8-bit), epoch 26..30 (5-bit session epoch), bit 31 reserved = 0, max `0x7FFFFFFF` = INT_MAX. This review remains the historical record of the compatibility analysis for all five encodings; the heartbeat correction in particular is now verified against the implemented source (see §7 test requirements and the heartbeat-ordering tests).

---

## 1. Current behavior

The existing source encodings pass a packed 32-bit value as the `int value` parameter of `MsgSendPulse(int coid, int priority, int code, int value)`. Two encodings can produce values **greater than `INT_MAX` (2,147,483,647)**, which cannot be passed safely as the signed `int` parameter:

- **Heartbeat** (`prt_hb_pack`, `src/prt_proto.h`): `((uint32_t)seq << 16) | ((uint32_t)status << 8) | val`. With 16-bit `seq` the maximum `0xFFFFFFFF` > `INT_MAX`. **Source section:** `src/prt_proto.h`; call sites in `src/rt_controller.c`/`src/sensor_sim.c`.
- **PROTECT/CLEAR** (`prt_fault_pack`): `((uint32_t)fault_seq << 8) | (reason & 0xFF)` — `fault_seq` uint32 at bits 8..31 (24-bit field). Maximum can exceed `INT_MAX`. **Source section:** `src/prt_proto.h`; use in `src/rt_controller.c` and unpack in `src/safe_state_manager.c`.

Additional related gaps:
- `safe_state_manager` has a single receive loop on `prt_safe` that also answers queries; a **separate `prt_ack` receiver thread is not present** (`IMPLEMENTATION_STATUS.md` §3).
- Test scripts (`tool/guest_test_state_machine.sh`, heartbeat-ordering tests) assert the **current** log/wire behavior and must be updated if the contract changes.
- Pulse-level epoch enforcement is **PROPOSED**, not claimed; epoch is established at attach time (§7) and reset on re-attach.

## 2. Proposed behavior (from `INTERFACE_CONTRACTS.md` §9)

Corrected layouts bound the maximum below `INT_MAX`, unify command/ACK correlation on a **27-bit `cmd_seq`**, and require validation before packing:

1. **§9.0 Heartbeat (IMPLEMENTED):** `seq` 0..14 (15-bit max `0x7FFF`), `status` 15..17 (3-bit; bit 15 = SAMPLE_VALID), `val` 18..25 (8-bit), `epoch` 26..30 (5-bit session epoch), bit 31 reserved=0. Max `0x7FFFFFFF` = INT_MAX. (The correction takes one bit from the status field to enlarge the session epoch to 5 bits, so status is 3 bits, not 4.) Construction uses unsigned operands and a pre-pack field validation.
2. **§9.1 Command (SAFE_STOP/RESUME):** `cmd` 28..31 ∈ {1,2}; `cmd_seq` 0..26 (27-bit). Max `0x27FFFFFF = 671,088,639 < INT_MAX`.
3. **§9.2 PROTECT/CLEAR (corrected):** `reason` 24..31 ∈ {1,2}; `fault_seq` 0..23 (24-bit). Max `0x02FFFFFF = 50,331,647 < INT_MAX`.
4. **§9.3 Actuator ACK:** `cmd_seq` 0..26, `achieved_state` 27..28 ∈ {1,2,3}, `zero_motion_flag` bit 29, 30..31 reserved=0. Max `0x37FFFFFF = 939,524,095 < INT_MAX`. Reject contradictions (e.g. `SAFE_STOPPED`+flag 0).
5. **§9.4 Telemetry notification pulse:** `seq` 0..15 (16-bit), `src_id` 16..29 (14-bit max `0x3FFF`), 30..31 reserved=0. Max `0x3FFFFFFF = 1,073,741,823 < INT_MAX`.

Unified §9 policy: validate inputs before packing; never silently mask; range-check the packed value against `INT_MAX` before casting to `int`. A zero packed value is invalid for §9.1/§9.2/§9.3 (required fields cannot be zero) and valid only for §9.0/§9.4.

## 3. Affected interfaces

- Interface §1 (sensor heartbeat): `sensor_sim` → `rt_controller`.
- Interface §2 (PROTECT/CLEAR): `rt_controller` → `safe_state_manager`.
- Interface §3 (SAFE_STOP/RESUME): `safe_state_manager` → `virtual_cell`.
- Interface §4 (actuator ACK): `virtual_cell` → `safe_state_manager`.
- Interface §5 (telemetry notification pulse): producers → `telemetry_bridge`.

## 4. Source locations affected

| File | Change |
|---|---|
| `src/prt_proto.h` | rewrite `prt_hb_pack/unpack`, `prt_fault_pack/unpack` to corrected layouts; add validation + range-check |
| `src/rt_controller.c` | update pack sites and sequence-exhaustion handling |
| `src/safe_state_manager.c` | update unpack/validation to corrected layout; add `prt_ack` handling (separate concern) |
| `src/virtual_cell.c` | update command/ACK pack to unified 27-bit `cmd_seq` |
| `src/sensor_sim.c` | update heartbeat pack |
| `tool/guest_test_state_machine.sh` (+ heartbeat-ordering tests) | update for new wire layout |
| `src/telemetry_bridge.c` | update notification-pulse pack (src_id/seq) |

## 5. Compatibility risks

1. **Wire-format breaking:** changing packing changes the binary protocol on all affected channels; old and new binaries must not mix within one run.
2. **Sequence-exhaustion behavior:** current code wraps silently (documented limitation); proposal adds a defined stop-and-recover policy requiring an epoch change.
3. **Test oracle breakage:** existing guest tests assert current log/wire behavior; they must be updated in lockstep.
4. **`prt_ack` receiver absence:** ACK handling path is not implemented as a separate receiver; encoding correction alone does not close that gap.
5. **Epoch not in pulse:** pulse-level epoch rejection remains PROPOSED; consumers rely on "monotonic sequence within current attach."

## 6. Migration requirements

- Implement all five corrected layouts in one change set (avoid mixed-version deployment).
- Update test scripts and ordering tests to the new wire format.
- Update `IMPLEMENTATION_STATUS.md` (and this review) after implementation.
- Re-run host unit tests before any target execution.

## 7. Test requirements

- Host unit tests for each packing function: min/max boundary, invalid field rejection, reserved bits, INT_MAX range-check, zero-payload validity per §9.
- State-machine ordering cases (1–9) re-run on updated wire.
- If target authorized: cross-build + guest run to confirm ACK/protective behavior unchanged.

## 8. Recommendation

Implement the five corrected layouts together, with validation-before-pack and range checks, and update test scripts in the same change set. Do not implement pulse-level epoch enforcement now. Do not change `authorized_isolated`.

## 9. Owner approval requirement

Status (Decision 13):

- The compatibility review has been prepared (this document).
- The proposed wire-format change has **not** been implemented.
- **D4 implementation approval is still required** before any source change.
- The existence of this review does **not** authorize any source-code modification; only explicit owner approval of D4 authorizes implementation.

Owner decision D4: "Decision 13 encoding change left to a separate design/compatibility review." This document is that review. Additional explicit approval (D4) is required before any source implementation proceeds.

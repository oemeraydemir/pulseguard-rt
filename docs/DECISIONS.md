# DECISIONS — PulseGuard RT architecture decisions

Each decision records **Decision / Reason / Consequence / Reopenable / Approval required to change**. This is the authoritative record of why the architecture is shaped as it is.

---

## Decision 1 — PulseGuard RT is one integrated product
- **Decision:** The virtual cell, Virtual PLC, QNX protective core, virtual actuator, cockpit, telemetry, and (later) AI assistant are parts of a single product, not separate projects.
- **Reason:** A coherent observable end-to-end fault response requires one shared architecture and vocabulary; separate "products" would fragment ownership and protocol.
- **Consequence:** One contract set (`docs/INTERFACE_CONTRACTS.md`) governs all components; components must interoperate within one system.
- **Reopenable:** Yes, with an approved architecture change.
- **Approval required:** Project owner + architecture review.

## Decision 2 — The robotic cell and Virtual PLC are the main product experience
- **Decision:** The virtual robotic cell and its production sequence are the primary stage for the demonstration.
- **Reason:** The product is about virtual commissioning and an independent protective response *in a cell*, so the cell is the visible subject.
- **Consequence:** `virtual_cell` (PLC + actuator) is a first-class Sprint-2 component; the demo is built around a pick-and-place cycle.
- **Reopenable:** Yes (scope decision).
- **Approval required:** Project owner.

## Decision 3 — QNX protective path remains independent of PLC, Godot, AI and telemetry
- **Decision:** Safe-state activation must not depend on the PLC, the cockpit, AI, telemetry, or human approval.
- **Reason:** That independence is the product's core value; a protective decision that needs the very system it protects is not protective.
- **Consequence:** `safe_state_manager` is the sole authority for the latched protective state, recovery acceptance, and the actuator command decision; `rt_controller` retains its own local fault-latch authority (independent detection/latching, protected baseline). Observers are read-only; operator input can only request recovery after the fault clears.
- **Reopenable:** No (core invariant).
- **Approval required:** Project owner + architecture review; changing this re-defines the product.

## Decision 4 — Main delivery does not depend on Hypervisor
- **Decision:** The main product must work without QNX Hypervisor.
- **Reason:** Hypervisor support is unproven on the target; the main demo must not be blocked by an unverified extension.
- **Consequence:** All core interfaces are plain QNX IPC (pulses, channels, shared memory). The demo is fully presentable without Hypervisor.
- **Reopenable:** No for the main delivery; the extension can evolve separately.
- **Approval required:** Project owner.
- **AMENDED BY DECISION 15 (2026-12-02):** the *scope-exclusion* consequence above is superseded — QNX Hypervisor is
  now a mandatory deliverable (component 14 in scope). The architectural statement on the **protective path not
  depending on Hypervisor** remains fully in force. "Main delivery" in this historical text must not be read as
  excluding the Hypervisor from the expanded delivery scope.

## Decision 5 — Hypervisor is a conditional extension
- **Decision:** Hypervisor (QNX Hypervisor 8.0, supported host, Ubuntu 22.04 guest, host–guest comms, observable guest-failure scenario) is a separate feasibility track, not a main requirement.
- **Reason:** Feasibility is unproven; it must not block the main product.
- **Consequence:** Feasibility evidence must be produced before any hypervisor architecture is adopted. BSP availability ≠ hypervisor support; VirtualBox/QEMU is not proof of a supported physical target.
- **Reopenable:** Yes (conditional).
- **Approval required:** Project owner + demonstrated feasibility evidence.
- **AMENDED BY DECISION 15 (2026-12-02):** Hypervisor is **no longer a conditional extension**; it is an in-scope
  deliverable with its own prerequisites (A2) and gate M5. The requirements below — supported platform, licence,
  BSP/firmware compatibility, `qvm`, host/guest images, isolation evidence — are now mandatory, not Investigational.
  The statement that a VirtualBox/QEMU guest is not proof of a supported physical target remains fully in force.

## Decision 6 — AI is non-critical
- **Decision:** The optional AI assistant is a later phase and never a dependency of the core demo.
- **Reason:** AI is not required for the protective demonstration and must not gate safety behavior.
- **Consequence:** AI may explain/summarize/suggest, but never decide protection, clear latches, or control actuators.
- **Reopenable:** Yes.
- **Approval required:** Project owner.
- **AMENDED BY DECISION 15 (2026-12-02):** AI (component 15) is **in delivery scope**, so "later phase / optional" no
  longer excludes it from planning. The safety boundary below is unchanged and absolute: AI may explain, summarise and
  suggest, but never makes a protective decision, clears a latch or controls an actuator. Its evidence prerequisites
  are A5 and approved incident data/model.

## Decision 7 — `virtual_cell` has no process-level isolation from its own PLC thread
- **Decision:** PLC and actuator simulation are combined in one process (`virtual_cell`); this provides thread-level separation only.
- **Reason:** Minimizes process count for the hackathon window while keeping the safety/mechanical model on one node.
- **Consequence:** A crash/deadlock in `virtual_cell` can stop both production sequencing and actuator command handling → actuator state reported `ACTUATOR_STATE_UNKNOWN`; the manager's latch stays independent. If hard process-level isolation is later required, PLC and actuator become separate processes.
- **Reopenable:** Yes (architecture decision at M3/M6, or when isolation becomes a requirement).
- **Approval required:** Architecture review + project owner.

## Decision 8 — Actuator command and actuator acknowledgement are different events
- **Decision:** `SAFE_STOP`/`RESUME` (command) and the actuator ACK are separate, correlated messages; a command is not an acknowledgement. `SAFE_STOPPED` is established only from a fresh, correlated ACK carrying matching `cmd_seq`, `achieved_state == SAFE_STOPPED`, and `zero_motion_flag == 1` (an ACK-derived observation).
- **Reason:** "Command sent" says nothing about whether the cell actually stopped; the ACK is the sole evidence (telemetry is display-only, not a prerequisite).
- **Consequence:** The manager tracks command vs. observed actuator state independently and evaluates the ACK directly on its own channel `prt_ack`. `virtual_cell` reports `SAFE_STOPPED` only when every simulated motion component is below the configured simulation epsilon; otherwise it reports `STOP_ACK_RECEIVED` with `zero_motion_flag=0`. Telemetry may display the manager's ACK-derived observation but is never a prerequisite for the protective-state decision. This is simulated actuator evidence, not an independent physical measurement.
- **Reopenable:** No (interface correctness).
- **Approval required:** Architecture review.

## Decision 9 — Missing acknowledgement means actuator state UNKNOWN
- **Decision:** If the ACK is missing, stale, malformed, inconsistent, mismatched, or contradictory (e.g., `SAFE_STOPPED` + `zero_motion_flag=0`), the actuator state is `ACTUATOR_STATE_UNKNOWN`, not "stopped".
- **Reason:** Presence can never be inferred from silence; claiming stopped without proof is unsafe for a demo of protection.
- **Consequence:** Telemetry/cockpit show UNKNOWN; the manager's protective latch is unaffected.
- **Reopenable:** No.
- **Approval required:** Architecture review.

## Decision 10 — Recovery is separate from fault clearance and protective action
- **Decision:** Fault clearance (observation), the protective latch, the RESET request, RESET acceptance/rejection, the RESUME command, and production restart are distinct stages.
- **Reason:** Mixing them would allow an observation or an operator request to override protective action.
- **Consequence:** The manager is the sole authority for acceptance/rejection; operator requests never override an active fault or clear the latch. `SIGUSR1` remains a prototype/test trigger, not the final operator protocol; a `source` field is not authentication.
- **Reopenable:** No.
- **Approval required:** Project owner + architecture review.

## Decision 11 — No physical safety or certification claims
- **Decision:** PulseGuard RT is a simulation/virtual-commissioning demonstration; we claim no physical robot safety, SIL, IEC 61508, or production safety certification.
- **Reason:** The simulated actuator evidence is not an independent physical safety measurement.
- **Consequence:** All marketing/docs use "simulated observation" phrasing; no certification language.
- **Reopenable:** No (integrity).
- **Approval required:** Project owner.

## Decision 12 — Existing QNX core must not be casually rewritten
- **Decision:** `sensor_sim`, `rt_controller`, `safe_state_manager` are the protected baseline; the Sprint-1/1.5/1.5.2 behavior is preserved.
- **Reason:** It is implemented and execution-tested; rewriting introduces regression risk and violates multi-agent preservation.
- **Consequence:** Extensions (cell command output, ACK observation) are additive and must not change existing acceptance semantics. Any change requires documented architecture approval.
- **Reopenable:** Yes, but only through the documented change/approval process (see `docs/EVIDENCE_LABELS.md`).
- **Approval required:** Project owner + architecture review.

## Decision 13 — Wire-encoding corrections required in source before M1 (PROTECT/CLEAR + heartbeat)
- **Status:** PENDING — source not modified. Documentation change only.
- **Problem:** the existing source encodings for PROTECT/CLEAR (`prt_fault_pack`: `(fault_seq << 8) | reason`) and heartbeat (`prt_hb_pack`: `(seq << 16) | (status << 8) | val`) can produce values greater than `INT_MAX`, which cannot be passed safely as the `int` parameter of `MsgSendPulse()`. The corrected proposed contract layouts (see `INTERFACE_CONTRACTS.md` §9) bound the maximum below `INT_MAX`; command/ACK correlation is unified on a 27-bit `cmd_seq`.
- **Required changes before M1 (not performed here):**
  - `src/prt_proto.h` — rewrite `prt_fault_pack/unpack` and `prt_hb_pack/unpack` to the corrected layouts (fault `reason` at bits 24..31, `fault_seq` at bits 0..23; heartbeat constrained so max ≤ `INT_MAX`).
  - `src/rt_controller.c` — update the pack sites and sequence-exhaustion handling.
  - `src/safe_state_manager.c` — update unpack/validation to the corrected layout.
  - Test scripts — `tool/guest_test_state_machine.sh` (and any heartbeat-ordering tests) will need updating for the new wire layout.
- **Consequence:** until these source changes are made and execution-tested, the corrected contract is `PROPOSED`; the existing source encoding remains the implemented one (and retains the overflow caveat). Documentation must not claim the source is fixed.
- **Reopenable:** Yes (source work is a separate, later task).
- **Approval required:** Project owner + architecture review.
- **Pulse-level epoch enforcement:** NOT claimed. Epoch is established at attach time (§7) and reset on re-attach. Adding epoch to pulse payloads is PROPOSED for a future version, not required for M1. Reason: 32-bit pulse is saturated by sequence + fields; adding epoch would break the signed-int proofs.

---

## Decision 14 — Constitution documents are FROZEN for M1 after this pass

- **Decision:** After this documentation pass, the seven constitution documents are frozen for the M1 implementation milestone. No further consistency passes, stylistic cleanups, or speculative refinements will be accepted without a formal amendment.
- **Status:** PROPOSED — AWAITING PROJECT-OWNER APPROVAL. The constitution is NOT yet frozen. Until the project owner records explicit approval below, the freeze is a proposal, not an active rule.
- **Owner approval record:** (to be completed by the project owner — date + signature)
- **Reason:** Seven rounds of documentation iteration have consumed calendar time that must now go to implementation. The contract is functionally complete; remaining imperfections are cosmetic or PROPOSED-for-future.
- **Consequence:** Any change to the contract requires (a) a new DECISIONS.md entry with reason and impact, (b) project-owner approval, (c) an update to IMPLEMENTATION_STATUS.md if the change affects verification status. Day-to-day edits are not permitted.
- **Reopenable:** Only through the formal amendment process.
- **Approval required:** Project owner.

---

## Decision 15 — Expanded Scope is the delivery decision

- **Decision (recorded 2026-12-02, project-owner message 01:26 CET):** Expanded Scope is accepted as the delivery
  decision. QNX Hypervisor, physical PLC/robot/HIL, and production-class evidence infrastructure are deliverable
  parts of the product, not optional side tracks. All 15 components are in scope.
- **Reason:** the owner requires the integrated industrial platform, not only the virtual-commissioning demo; the
  earlier Core Scope recommendation is superseded.
- **Impact on earlier decisions:** the *scope-exclusion* consequences of Decisions 4, 5 and 6 are amended — components
  14 and 15 are no longer excluded from delivery planning. Their *architectural* consequences remain unchanged: the
  core protective path does not depend on the Hypervisor, and AI never makes a protective decision, clears a latch or
  commands an actuator. Decision 11 remains absolute: Expanded Scope is not a SIL / IEC 61508 / certification claim.
- **Consequence:** completion has three independent outcomes — (1) code and design completion, (2) real-system
  acceptance, (3) production evidence. Completing one never completes another. Five infrastructure prerequisites
  (A1 QNX runtime, A2 Hypervisor platform, A3 physical cell/HIL, A4 POSIX verification, A5 production key/PKI) must
  be supplied; code cannot substitute for any of them. Delivery gates are M0–M7 in
  the project status record and are not calendar estimates.
- **Corrections adopted with this decision:** A1 opens the runtime integration gate but does not prove the 10-step
  chain; A4 is verification infrastructure and not a substitute for QNX acceptance; B2/B5/B6 and the Component 1
  `open_decision` are governance items independent of A1. "Single critical path A1" applies only to the runtime
  integration chain.
- **Status:** OWNER DECISION RECORDED. Implementation status is unaffected by this entry; no component label changes.
- **Reopenable:** Yes, only by a further owner decision recorded here.
- **Approval required:** Project owner — recorded in the 2026-12-02 01:26 CET message.

---

## Consistency note

These decisions are consistent with `docs/ARCHITECTURE.md`, `docs/INTERFACE_CONTRACTS.md`, `docs/PRODUCT_VISION.md`, `docs/IMPLEMENTATION_STATUS.md`, and `docs/BUILD_AND_TEST.md`. Proposed items are labeled `PROPOSED`; nothing proposed is asserted as implemented.

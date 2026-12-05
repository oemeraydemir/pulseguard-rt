# PRODUCT_VISION — PulseGuard RT

## Product identity

**PulseGuard RT — Virtual Commissioning & Independent Protective Control for Robotic Cells.**

PulseGuard RT is **one integrated product**, not two unrelated projects. It combines:

1. A virtual robotic cell.
2. A Virtual PLC and production sequence.
3. A QNX independent protective core.
4. A virtual actuator interface.
5. A Godot Virtual Cockpit / operator HMI.
6. Event and telemetry visualization.
7. (Later, optional) an AI diagnostic assistant.

The product demonstrates **virtual commissioning** and an **independent protective response** in a simulated robotic cell.

## Problem being addressed

In real automated cells, the control system (PLC) and the independent protective/safety path must be kept separate: the production controller should not be the sole authority over safety. PulseGuard RT demonstrates this separation in a simulated environment:

- A Virtual PLC drives **normal** production.
- A QNX-based protective core independently monitors sensor inputs and can force the cell into a safe state **without** depending on the PLC, the cockpit, telemetry, AI, or human approval.
- The cell visibly responds: sensor fault → QNX detection → protective latch → SAFE_STOP command → virtual actuator state transition → correlated acknowledgement → controlled recovery.

This is a **virtual commissioning and simulation** demonstration, not a certified safety system.

## Target audience and hackathon context

- **Primary:** hackathon judges and QNX/automation engineers evaluating an observable end-to-end fault response.
- **Secondary:** operators and integrators exploring virtual commissioning workflows and independent protective architecture on QNX.
- **Context:** designed to be demonstrated and reproduced within a hackathon window on a QNX 8.0.0 VirtualBox guest + host toolchain.

## Core product narrative

A simulated robotic pick-and-place cell runs a normal production cycle under a Virtual PLC. A QNX protective core independently watches the sensor stream. When a sensor fault occurs during an operation, the protective core latches a safe state and issues a stop command that reaches the virtual actuators; the robot and conveyor visibly stop. The operator can observe the whole chain in the cockpit and, only after the fault condition has cleared, request an authorized recovery. A deliberate loss of the cockpit link demonstrates that the protective path — including receipt and evaluation of the actuator acknowledgement — continues to work without the operator interface.

## Main user/operator experience

The operator interacts with the **Godot Virtual Cockpit**:
- 3D visualization of the robotic cell (arm, gripper, conveyor, product, sensors).
- Live status: PLC production state, sensor/fault status, QNX protective state, actuator command/acknowledgement status.
- An **event timeline** and connection status.
- An **operator recovery request** control that only takes effect after the fault is cleared.

The operator is an **observer/operator**, never the safety controller. The protective decision is made by the QNX core and is visible in the timeline; the operator can only request recovery, never override an active fault.

## Virtual commissioning scenario

A single coherent scenario (the main demonstration):

1. Normal pick-and-place cycle (arm, gripper, conveyor advancing).
2. The cockpit link is deliberately interrupted **before** any fault, to establish that the protective path is independent of the operator interface.
3. Sensor fault injected during an operation (dropout or out-of-bounds).
4. QNX detects the fault (watchdog / value check) and issues PROTECT.
5. QNX protective core latches the safe state and issues `SAFE_STOP`.
6. The virtual actuator transitions to `SAFE_STOPPED` (zero motion) and acknowledges with a correlated ACK (`achieved_state == SAFE_STOPPED`, `zero_motion_flag = 1`). Because the cockpit link is unavailable, the manager receives and evaluates this ACK **directly** on its own channel — demonstrating that the protective/actuator path does not depend on the telemetry bridge or cockpit.
7. A RESET requested while the fault is still active is **rejected**.
8. The sensor recovers; the controller sends CLEAR (observation).
9. The operator authorizes recovery; the manager accepts it and issues `RESUME`; production resumes under the defined simulation rules.
10. The cockpit reconnects and displays the recorded event history, including every protective event that occurred while it was unavailable.

## Success criteria

- The complete observable chain is demonstrated: sensor fault → detection → protective latch → `SAFE_STOP` → virtual actuator state transition → correlated acknowledgement → controlled recovery.
- The producer is reproducible with a scripted/deterministic run.
- The protective path works with the cockpit disconnected, including direct evaluation of the actuator ACK (`zero_motion_flag`) by `safe_state_manager` independent of the bridge.
- The demo is understandable **without mentioning Hypervisor**.

## Scope boundaries

- Simulation and virtual commissioning only.
- QNX protective core remains independent of PLC, Godot, AI, and telemetry.
- Exactly three existing product processes (`sensor_sim`, `rt_controller`, `safe_state_manager`) remain the protected baseline; `virtual_cell` and `telemetry_bridge` are proposed additions.

## Explicit non-goals

- No physical robot safety, SIL, IEC 61508, or production safety certification.
- No real industrial hardware.
- No Modbus or other real PLC fieldbus protocols unless a concrete necessity is demonstrated.
- No advanced physics/kinematics beyond what the demo needs.
- No AI assistant in the core demo (deferred to a later optional phase).
- No Hypervisor dependency for the main delivery.

## Hypervisor conditional extension

- **Main delivery does not require QNX Hypervisor.**
- A separate feasibility track may investigate QNX Hypervisor 8.0 on a supported host platform with an Ubuntu 22.04 Linux guest, host–guest communication, and an observable guest-failure scenario while the QNX host remains operational.
- Raspberry Pi 5 BSP availability does **not** imply Hypervisor support. VirtualBox/QEMU experimentation is not proof of a supported physical Hypervisor target.
- If Hypervisor feasibility cannot be demonstrated within the agreed window, the main product continues without it.
- The main demonstration is presented **without** the Hypervisor extension.

## AI diagnostic assistant boundaries

A later optional AI assistant may:
- Explain events.
- Summarize fault timelines.
- Suggest diagnostic checks.

It must **not**:
- Make protective decisions.
- Auto-clear latches.
- Control actuators directly.

AI is non-critical to the product's core demonstration.

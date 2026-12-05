# SPRINT 0 — QNX 8.0 ENVIRONMENT & TECHNICAL FEASIBILITY

**Project:** PulseGuard RT — Context-Aware Real-Time Recovery Orchestrator
**Target:** QNX Global Hackathon · Robotics & Medical · Deadline **2026-12-15 20:00 CET**
**Sprint window:** 2026-11-14 → 2026-11-18 · Hard decision date 2026-11-18 (latest 2026-11-20)
**Report produced:** 2026-11-13 (execution environment: sandbox, no QNX SDP installed)
**Implementation language:** C (chosen — this sprint targets QNX native C APIs; no Rust in scope)

## 0. Executive summary

| Question | Answer |
|---|---|
| Is the technical approach feasible? | **Yes, per official documentation.** All required QNX 8.0 APIs exist, have verified signatures, and the documented workflows (host setup, build, binary transfer, boot) are coherent. |
| Was anything executed by the end? | **Yes.** The Follow-up and Final Closure sprints executed everything on the live QNX 8.0.0 VirtualBox guest: license (`mkqnximage` build), `qcc` toolchain, hello-world transfer, and all four probes (G1–G4, D1–D4). See §0.5, §4.2, and `docs/EVIDENCE_G3_G4.md`. |
| GO / NO-GO | **`CONDITIONAL GO`.** G1–G4 PASS on the live guest; S1–S4 verified by execution. Conditional because timings are VM-relative (not hard real-time) and S5 (self-assessment) is still TBD. See the decision matrix in §8. |
| Biggest risk | Blocking `MsgSend` in a control loop — **solved and proven at execution level**: `TimerTimeout()` bounds `MsgSend`; a hung server returns `ETIMEDOUT` (~504 ms here), a dead server fails fast (`EBADF`). |

**Evidence labels used throughout** (per sprint rule 3):
- `VERIFIED-BY-DOCUMENTATION` — confirmed against an official QNX page (URL cited)
- `VERIFIED-BY-EXECUTION` — confirmed by actually building/running
- `UNVERIFIED` — not yet confirmed either way

---

## 0.5 Sprint 0 Follow-up — Execution evidence (G1–G4)

> This subsection is appended by the **Sprint 0 Follow-up execution sprint**. It records
> what was actually built/run on the host and the QNX 8.0.0 guest. The full transcript is
> in [`docs/EVIDENCE_G3_G4.md`](EVIDENCE_G3_G4.md).

**Result summary**

| Gate | Result | Evidence (captured) |
|---|---|---|
| G1 license | ✅ MET | License present at `$HOME/.qnx\license\`; a full `mkqnximage` disk build succeeded only after pointing `QNX_CONFIGURATION` there (previously "license check failed"). |
| G2 toolchain | ✅ MET | `qcc -O2 -o probe_pulse probe_pulse.c` etc. produced QNX x86_64 ELF binaries (`file`: *ELF 64-bit LSB pie executable, x86-64 … /usr/lib/ldqnx-64.so.2*). |
| G3 hello-world | ✅ PASS | Transfer via SCP over SSH key auth; run → `Hello QNX from PulseGuard RT!`, exit 0. |
| G4 IPC | ✅ PASS | Two separate processes. Pulses: server received **500/500**. `MsgSend/MsgReceive` echo: **1000/1000** round trips; RTT min ≈ 3.48 µs, avg ≈ 8.84 µs, p99 ≈ 140 µs. |

> **⚠️ VM TIMING DISCLAIMER.** All timing numbers above and below (RTT, pulse counts,
> timer jitter, send-wall) were measured on a **VirtualBox-hosted QNX 8.0.0 guest**.
> VirtualBox is a *virtualized* environment: these figures reflect **relative IPC and
> scheduler overhead inside the VM**, and are **not hard real-time guarantees**. They are
> a baseline for relative comparison and for validating the control-loop design, not
> timing guarantees for any physical target. Real-time assurance would require running
> on the actual target hardware (or a deterministic hypervisor) and a full timing
> analysis.

**How G3 was unblocked (root cause of the SSH blocker):**
- The earlier image had been built with a mangled `--ssh-ident` path (`<user-home>
  so the root public key was never injected into `authorized_keys`.
- Rebuilt the VirtualBox image with the corrected option **and** migrated the build to the
  SDP-bundled MSYS2 bash (`host/win64/x86_64/usr/bin/bash.exe`) — required because the QNX
  hosted tools use `/cygdrive/c/...` paths that Git Bash's `/c/...` style breaks.
- Post-boot, `root` SSH login with `id_ed25519` succeeds; SCP works.

**Probe fixes found by actual execution (not visible from reading the docs):**
- `msg_t` collided with the QNX kernel typedef (`typedef _Uint16t msg_t;`) → renamed to `prt_msg_t`.
- `probe_pulse.c`: app pulse matched on `msg.pulse.type` instead of `msg.pulse.code`
  → first run showed `received=0`; fixed → `500/500`.
- `probe_msg.c`: union aliasing (`type`/`data` overlapped) → sender clobbered the message
  kind → restructured to a struct + separate receive union → `1000/1000`.

---

## 1. Task A — Host workflow selection (FIRST)

Two distinct workflows exist. They are not conflated here.

### 1.1 Path A — Windows 11 host + SDP 8.0 + qcc cross-compile → transfer → QEMU/VM target

Documented flow (official Quickstart: "Using the command line to develop your program",
QNX SDP 8.0):
```
1. base_directory\qnxsdp-env.bat      # set QNX env (Windows)
2. mkdir qnx-vm && cd qnx-vm
3. mkqnximage --type=vmware           # generate a target VM image
4. mkqnximage --run                    # start the VM target
5. mkqnximage --getip                  # retrieve target IP
6. ping 192.168.91.128                 # verify connectivity
7. qcc -o hello hello.c                # cross-compile with qcc
8. scp hello root@192.168.91.128:/tmp  # transfer binary to target
9. cd /tmp; ./hello                    # run on target -> "Hello QNX!"
```
`VERIFIED-BY-DOCUMENTATION` (URL: `https://www.qnx.com/developers/docs/8.0/com.qnx.doc.qnxsdp.quickstart/topic/your_program.html`).

**Critical question — how does the binary reach the target?**
**Answer: `scp` over SSH, as `root@<target-ip>`, to `/tmp`.** This is explicitly the
documented step 8. Verified by documentation. The target also runs an SSH server
(remote SSH terminal is mentioned for running the program). This removes the "hidden
time sink" fear: transfer is plain SCP, not a custom image rebuild. Still, Path A
carries cross-compile + environment + transfer steps, and the target VM on Windows is
built with `mkqnximage` (VMware/VirtualBox/QEMU are all listed as supported target
types in the Installation chapter).

### 1.2 Path B — Ubuntu + self-hosted QNX Developer Desktop (QEMU image), native build inside QNX

- **QNX Developer Desktop** is a self-hosted XFCE desktop that lets you build QNX apps
  **natively inside QNX** — "without the need for cross-compilation" — with "minimal
  setup and friction". It ships inside the **Quick Start Target Image (QSTI) for QEMU**
  (and RPi / Custom Target Image). `VERIFIED-BY-DOCUMENTATION`
  (URL: `https://www.qnx.com/developers/docs/qnxeverywhere/com.qnx.doc.qdd/topic/about.html`).
- **The QSTI for QEMU runs on Ubuntu 22.04 or 24.04** (official install command:
  `sudo apt install qemu qemu-system-x86 qemu-kvm ...`). `VERIFIED-BY-DOCUMENTATION`
  (URL: `https://www.qnx.com/developers/docs/qnxeverywhere/com.qnx.doc.target_images/topic/qsti_qemu/about.html`).
- Because you compile on the target itself, the binary-transfer question **disappears**
  (no SCP step, no cross toolchain path issues). Trade-off: requires an Ubuntu 22.04/24.04
  environment on the host (VM or WSL2), and the self-hosted desktop is a larger image.

### 1.3 Host OS support (Windows 10 vs 11)

- Official Quickstart: development host must be supported **x86 Windows or Linux**; QNX
  SDP is **not supported on ARM hosts** and **does not support macOS**. Exact version
  matrix is in the Release Notes, which are behind the QNX Support Portal login —
  `UNVERIFIED` from a primary official page here.
- Secondary source (community, not official) states "supports Windows 10/11 and Linux
  (Ubuntu 20.04+)". `UNVERIFIED` (non-authoritative).
- **Host confirmed in this environment:** Windows 11 Pro (build 10.0.26300, AMD64),
  git 2.56.0, 30.6 GB free disk. This is a reasonable, current, x86-64 host.

### 1.4 Selection priority + reliability evidence

| Priority | Path A (Windows) | Path B (Ubuntu QSTI/QEMU) |
|---|---|---|
| 1. Target boots | VM via `mkqnximage --run`; documented | QSTI-for-QEMU; documented, specially built for QEMU |
| 2. Native binary executes | Cross-compile + SCP + run; documented | Native compile inside QNX; documented |
| 3. Two processes communicate | Same QNX IPC on target | Same QNX IPC on target |
| 4. Repeatable from clean | Re-run `mkqnximage` steps; requires VM software | Re-boot QSTI image (canned) |
| 5. Steps/time | More steps (env + compile + transfer) | Fewer env/transfer concerns |

**Reliability evidence:** Both are officially supported. Path B is the *productized*
"Developer Desktop" path: the image is a first-class artifact, boots in QEMU, and
eliminates the cross-toolchain/transfer layer — the two most fragile parts for a
TypeScript/Dart developer new to QNX and C. Path A keeps everything on the existing
Windows 11 machine (no second OS) but adds VM provisioning and relies on SCP networking.

**CHOICE: Path A as primary** (matches the current Windows 11 host, uses the official
Quickstart flow verbatim, SCP transfer is documented), **with Path B as the documented
fallback** if cross-compile/transfer friction appears. If license/toolchain friction
blocks Path A within a day, fall back to Path B (Ubuntu QSTI/QEMU + Developer Desktop)
rather than burning the sprint. Either way, the *target-side* QNX IPC work is identical.

---

## 2. Task B — Environment setup (reproducible)

### 2.1 Licensing (QNX Everywhere, non-commercial)

1. Create a **myQNX account** at `https://www.qnx.com/account/login.html`.
2. Complete the **QNX Everywhere license form** (`https://www.qnx.com/getqnx`).
3. **Receive the license** — "After we've successfully processed your request ... you
   will receive your QNX SDP 8.0 evaluation license shortly thereafter." → **approval
   delay is expected; do not wait until the last day.** Accept and deploy the license via
   the myQNX License Manager.
`VERIFIED-BY-DOCUMENTATION` (QNX Everywhere page + SDP product page).

**Non-commercial scope note (for submission/demo):** the license covers learning,
academic/non-commercial prototyping, hobbyist/maker builds, and interoperable OSS. It
does **not** cover commercialization or production use. A hackathon prototype + demo
video fits the non-commercial scope, but verify the exact EULA at
`https://licensing.qnx.com/` for the submission/demo terms — `UNVERIFIED` until read.

### 2.2 Install SDP 8.0 (Windows host)

1. Install **QNX Software Center** (QSC).
2. In QSC, install **QNX SDP 8.0** and **QNX Momentics IDE** or **QNX Toolkit for VS Code**.
3. Open a command prompt, run `base_directory\qnxsdp-env.bat` to set `QNX_HOST`/`QNX_TARGET`
   and put `qcc` on `PATH`.
`VERIFIED-BY-DOCUMENTATION` (`install_host.html`, `your_program.html`).

### 2.3 Target image

- **Path A:** `mkqnximage --type=vmware|qemu` → `mkqnximage --run` → `--getip`
  (cross-compile + SCP flow).
- **Path B:** download QSTI for QEMU (Ubuntu 22.04/24.04), boot with QEMU, use the
  self-hosted Developer Desktop. The QSTI for QEMU guide is Ubuntu-only.
- **Raspberry Pi 5:** a ready-made SDP 8.0 image exists
  (`https://gitlab.com/qnx/quick-start-images/raspberry-pi-qnx-8.0-quick-start-image`),
  and the FAQ references Raspberry Pi 5. **Availability only, note extra steps:** flash
  SD card + physical board; not needed for this feasibility sprint.

### 2.4 Hello-world on target

```
qcc -o hello hello.c
scp hello root@<target-ip>:/tmp
ssh root@<target-ip> "cd /tmp && ./hello"   # -> Hello QNX!
```
(Path B alternative: simply compile and run inside the Developer Desktop.)

### 2.5 Execution status in THIS sprint

- None of §2.1–2.4 was executed in this sandbox (no license, no SDP, no QEMU).
  **G1 (license), G2 (toolchain), G3 (hello-world) remain BLOCKED / UNVERIFIED.**
- Blocker: license acquisition is a human step with approval delay; cannot be automated here.

---

## 3. Task C — API verification matrix

Legend: **Sig** = exact signature (verified against the cited 8.0 page);
**Hdr** = required header; **Ver** = verification status. All pages are under
`https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/`.

| API | Exact signature (verified) | Hdr | Ver | Notes / limitations |
|---|---|---|---|---|
| `clock_gettime` | `int clock_gettime(clockid_t clock_id, struct timespec *tp)` | `<time.h>` | ✅ doc | `CLOCK_MONOTONIC` = constant rate, not adjustable. `CLOCK_REALTIME` is wall clock. |
| `clock_nanosleep` | `int clock_nanosleep(clockid_t clock_id, int flags, const struct timespec *rqtp, struct timespec *rmtp)` | `<time.h>` | ✅ doc | `flags=TIMER_ABSTIME` ⇒ absolute sleep → the basis for drift-free periodic loops. Returns 0 on elapsed; EINTR on signal. |
| `timer_create` | `int timer_create(clockid_t clock_id, struct sigevent *evp, timer_t *timerid)` | `<signal.h><time.h>` | ✅ doc | Per-process timer; created disabled. Max 50 timer events per clock tick. `evp=NULL` → `SIGALRM`. |
| `timer_settime` | `int timer_settime(timer_t timerid, int flags, const struct itimerspec *value, struct itimerspec *ovalue)` | `<time.h>` | ✅ doc | `TIMER_ABSTIME` ⇒ absolute. `it_interval` nonzero ⇒ periodic re-arm. Rounds UP to clock resolution. |
| `ClockCycles` | `uint64_t ClockCycles(void)` | `<sys/neutrino.h><inttypes.h>` | ✅ doc | x86 → RDTSC; ARM → CNTVCT_EL0. Frequency via `SYSPAGE_ENTRY(qtime)->cycles_per_sec`. **On x86_64 the determined frequency can vary per boot** — calibrate via syspage / startup `-f`. |
| `ChannelCreate` | `int ChannelCreate(unsigned flags)` | `<sys/neutrino.h>` | ✅ doc | Non-blocking. Flags incl. `_NTO_CHF_UNBLOCK` (server gets a pulse when a REPLY-blocked client unblocks), `_NTO_CHF_DISCONNECT`, `_NTO_CHF_PRIVATE`. |
| `ConnectAttach` | `int ConnectAttach(uint32_t reserved, pid_t pid, int chid, unsigned index, int flags)` | `<sys/neutrino.h>` | ✅ doc | Returns a `coid`. Use `_NTO_SIDE_CHANNEL` in `index`. `pid=0` ⇒ self. Connections persist until `ConnectDetach`. |
| `MsgSend` | `long MsgSend(int coid, const void *smsg, size_t sbytes, void *rmsg, size_t rbytes)` | `<sys/neutrino.h>` | ✅ doc | Synchronous; blocks in `STATE_SEND`/`STATE_REPLY`. Errors incl. `ESRCH` (server died) and `ETIMEDOUT` (kernel timeout). |
| `MsgReceive` | `rcvid_t MsgReceive(int chid, void *msg, size_t bytes, struct _msg_info *info)` | `<sys/neutrino.h>` | ✅ doc | Returns +rcvid for a message, **0 for a pulse**. Buffer MUST be ≥ `struct _pulse`. |
| `MsgReply` | `int MsgReply(rcvid_t rcvid, long status, const void *msg, size_t bytes)` | `<sys/neutrino.h>` | ✅ doc | Unblocks sender's `MsgSend` app `status`. Reply once per receive. |
| `MsgSendPulse` | `int MsgSendPulse(int coid, int priority, int code, long value)` | `<sys/neutrino.h>` | ✅ doc | Non-blocking, small payload. `priority=-1` ⇒ caller priority. Use `_PULSE_CODE_MINAVAIL..MAXAVAIL` for app codes. `EAGAIN` if no queue memory. |
| `MsgReceivePulse` | `int MsgReceivePulse(int chid, void *pulse, size_t bytes, struct _msg_info *info)` | `<sys/neutrino.h>` | ✅ doc | Returns 0 on pulse; `EFAULT` if buffer < `_pulse`. |
| `MsgDeliverEvent` | `int MsgDeliverEvent(rcvid_t rcvid, const struct sigevent *event)` | `<sys/neutrino.h>` | ✅ doc | Async event delivery (server→client). +rcvid requires prior `MsgRegisterEvent`; 0 = to self; <0 = TID. Basis for async IO without deadlock. |
| `name_attach` | `name_attach_t *name_attach(dispatch_t *dpp, const char *path, unsigned flags)` | `<sys/iofunc.h><sys/dispatch.h>` | ✅ doc | Registers `/dev/name/local/<path>`, returns struct with `chid`/`dpp`. Note `_NTO_CHF_UNBLOCK`+`_NTO_CHF_DISCONNECT` auto-set when `dpp=NULL`. |
| `name_open` | `int name_open(const char *name, int flags)` | `<sys/iofunc.h><sys/dispatch.h>` | ✅ doc | Returns a `coid` to a named server. `ENOENT` if name doesn't exist. |
| `TimerTimeout` | `int TimerTimeout(clockid_t id, uint32_t flags, const struct sigevent *notify, const uint64_t *ntime, uint64_t *otime)` | `<sys/neutrino.h>` | ✅ doc | **`_NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY` + `SIGEV_UNBLOCK` bounds `MsgSend` → `ETIMEDOUT`.** One-shot; must be followed by the bounded kernel call; only one timeout/thread. |
| `TraceEvent` | `TraceEvent(cmd, ...)` e.g. `_NTO_TRACE_START/_STOP`, class/event filters | `<sys/trace.h>` | ✅ doc* | Controls kernel instrumentation. (`*` verified against official IDE kernel-trace guide; 8.0 lib_ref page path `.../t/traceevent.html`.) |
| `tracelogger` | CLI utility (modes: `-c`, `-d1`, `-r`, `-s`, `-n`) | — | ✅ doc* | Writes `.kev` kernel-event files; `procnto*-instr` required. Parse with traceprinter / System Profiler / IDE. |

### 3.1 Simplest viable IPC topology recommendation (for the future 5-process design)

**Recommendation (design-level, NOT implemented this sprint):** a **star/one-hop**
topology around `rt_controller`, using **named channels** (`name_attach`/`name_open`)
for discovery, and a **pulse/send hybrid**:

- `sensor_sim → rt_controller`: `MsgSend` (data + reply) or `MsgSendPulse` for fast
  telemetry ticks.
- `rt_controller → safe_state_manager`: **`MsgSendPulse`** for urgent protective
  triggers (non-blocking ⇒ cannot stall the controller; bounded by nature).
- `rt_controller → policy_gate`: synchronous `MsgSend` **wrapped in `TimerTimeout`**
  so a hung policy engine cannot stall the loop.
- `rt_controller → audit_recorder`: fire-and-forget pulses or a low-priority send queue.

Rationale: named-channel discovery is the simplest documented mechanism; pulses are
non-blocking and ideal for the *protective* path (Task E), and every synchronous send
on a critical thread uses `TimerTimeout` (Task D4). This is the minimal topology that
satisfies the independence requirement without introducing sockets.

---

## 4. Task D — Minimal executable probes

All probes are authored in `probes/` and are **< 150 lines, heavily commented** for a
TypeScript/Dart developer. They target the verified signatures above.

| Probe | File | What it proves | Build / run |
|---|---|---|---|
| D1 | `probes/probe_timer.c` | Absolute periodic loop (`TIMER_ABSTIME`+`CLOCK_MONOTONIC`), 1000 iterations; reports min/avg/max/p95/p99 jitter | `qcc -O2 -o probe_timer probe_timer.c && ./probe_timer` |
| D2 | `probes/probe_pulse.c` | **Two separate processes**, name_attach/name_open discovery, pulses; sender prints sent count, receiver prints received count | `qcc -O2 -o probe_pulse probe_pulse.c` then `./probe_pulse -s &` + `./probe_pulse -c` |
| D3 | `probes/probe_msg.c` | **Two separate processes**, 1000 `MsgSend`/`MsgReceive`/`MsgReply` round trips; RTT stats (clockCycles) | `qcc -O2 -o probe_msg probe_msg.c` then `./probe_msg -s &` + `./probe_msg -c` |
| D4 | `probes/probe_send_timeout.c` | **Bounded send**: server-hung / server-died / server-reply scenarios; `TimerTimeout`+`_NTO_TIMEOUT_SEND|_REPLY` | `qcc -O2 -o probe_send_timeout probe_send_timeout.c` (+ scenario args) |

### 4.1 D4 — Can a blocking `MsgSend` be bounded? (critical)

**Yes — proven by documentation (`VERIFIED-BY-DOCUMENTATION`):**
```
struct sigevent event; SIGEV_UNBLOCK_INIT(&event);
uint64_t bound_ns = 500000000;                /* 500 ms */
TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY,
             &event, &bound_ns, NULL);
r = MsgSend(coid, smsg, sbytes, rmsg, rbytes);
```
- If the server is **hung** (never replies): the thread is unblocked after the bound;
  `MsgSend` returns `-1`, `errno == ETIMEDOUT`. **The control loop can then take its own
  protective action instead of stalling.**
- If the server **died** after the connection was made: `MsgSend` returns `-1`,
  `errno == ESRCH` (fail-fast).
- **Caveats (documented):** the timeout is **one-shot**; only one `TimerTimeout` per
  thread; the bounded kernel call **must directly follow** `TimerTimeout`; and if the
  server has *received* the message with `_NTO_CHF_UNBLOCK` set, the kernel sends an
  UNBLOCK pulse to the server rather than unblocking the client immediately.

**Design consequence (this sprint's conclusion):** never place a bare synchronous
`MsgSend` in a critical control loop; either use pulses (non-blocking) or wrap every
send in `TimerTimeout`. If `TimerTimeout` were absent, the alternative would be to keep
synchronous sends out of the critical loop entirely — but it exists, so we can bound sends.

### 4.2 Execution status

All four probes (D1–D4) are now **`VERIFIED-BY-EXECUTION`** on the QNX 8.0.0 guest —
see §0.5 and `docs/EVIDENCE_G3_G4.md` for full transcripts.

- **D2 (pulses):** server received **500/500** pulses (two separate processes).
- **D3 (`MsgSend`/`MsgReceive` round-trip):** **1000/1000** round trips; RTT min ≈
  3.48 µs, avg ≈ 8.84 µs, max ≈ 893 µs, p95 ≈ 5.58 µs, p99 ≈ 140 µs.
- **D1 (timer jitter, 10 ms periods, 1000 iterations):** min ≈ 92 ns, avg ≈ 1.96 ms,
  max ≈ 15.6 ms, p95 ≈ 3.13 ms, p99 ≈ 7.87 ms.
- **D4 (bounded send, 500 ms bound):**
  - `server-hung` → `MsgSend` returns `-1` after **~504 ms**, `errno=260`
    (`ETIMEDOUT`) — **BOUNDED**, caller unblocked.
  - `server-died` (preconnect) → `MsgSend` returns `-1` after **0 ms**, `errno=9`
    (`EBADF`) — fail-fast, no hang.
  - `server-reply` (control) → `MsgSend` returns `0` — normal.

> **⚠️ VM TIMING DISCLAIMER.** These timings were measured on a VirtualBox/QNX 8.0.0
> guest. They reflect **relative IPC and scheduler overhead inside the VM** — **not
> hard real-time guarantees**. Use them as a baseline for relative comparison and
> control-loop design, not as timing guarantees for a physical target.

Probe fixes discovered and validated during execution: `msg_t` rename; pulse `code`
vs `type` bug; `probe_msg.c` union-aliasing bug; D4 raw `ChannelCreate(0)` (no
`_NTO_CHF_UNBLOCK`) so the kernel unblocks a hung caller directly. Details in §0.5.

---

## 5. Task E — Safety architecture critique (analysis only, no implementation)

### E1 — Core architectural principle (independence)

The proposed separation is **architecturally sound and necessary**: the PROTECTIVE
path must not depend on `policy_gate`, host, or Godot. Critique and obligations:

- **Who issues the safe-state command if `policy_gate` crashes?**
  it must be **`safe_state_manager`** — an independent process that owns the protective
  state machine and the *interlock logic itself*, not merely a relay that asks
  `policy_gate` for permission. If `safe_state_manager` only executes commands produced
  by `policy_gate`, then `policy_gate` is a single point of failure on the protective
  path → schema violation.
- **Single points of failure in the protective path:** if `sensor_sim → rt_controller →
  safe_state_manager` is the only chain, then **`rt_controller` is also a SPOF** on
  the protective path (it dies ⇒ detection dies). For this hackathon sim, either (a)
  `safe_state_manager` reads the highest-integrity inputs (interlock, e-stop) via its
  **own direct connections**, or (b) accept `rt_controller` as the single sim owner and
  document that as a known simplification (acceptable for simulation, not for a real
  safety case).
- Host/Godot links are explicitly non-critical → their loss must not affect QNX
  control. This is satisfied simply by keeping them off the protective path.

**Verdict:** the independence principle is valid, but the proposed topology must make
`safe_state_manager` the ultimate authority on the protective path and must not route
interlock signals through `policy_gate`. `rt_controller` remains a documented sim-level
SPOF unless direct links are added.

### E2 — State machine critique

- NORMAL → AUTO_ALLOW (within envelope): fine. **Critique:** add hysteresis so the
  system doesn't flap at the envelope boundary; treat repeated AUTO_ALLOW at the very
  edge as a "sustained" signal, not a success.
- NORMAL → SAFE STATE (immediate, automatic, via protective path) → REQUIRE_CONFIRMATION:
  good — the system is *already safe* while awaiting the authorized recovery decision.
  **Critique:** REQUIRE_CONFIRMATION must be **time-boxed** (an operator who never
  confirms leaves a working robot parked indefinitely; that may be acceptable, but it
  should be explicit and monitored). Human approval must NEVER override an immediate
  protective action or interlock — enforce this in code order (protective path runs
  first, decisions are advisory).
- NORMAL → BLOCK (LATCHED): correct and important. **Critique:** make the reset
  sequence explicit and mechanical (fault clearance + explicit reset + re-validation),
  and never allow "operator approval" alone to clear a BLOCK. The latched block is the
  last line of defense; guard it against a single stuck bit by requiring the re-validation
  pass to confirm the fault is truly gone.

### E3 — Fault taxonomy (8 classes) critique

The 8-class split (separating host/Godot loss from sensor loss) is **good**. Thresholds
are declared as configurable simulation parameters — correct; do not propose production
values without machine-specific hazard analysis. Specific critiques:

1. Transient jitter → log + continue: acceptable *only within this simulation scenario*;
   ensure a single miss never silently feeds a worse state before it's logged.
2. Sustained degradation (e.g. 3 misses in 10): good; make the sliding window and the
   reduction action (speed/feed) explicit and testable.
3. Hard tolerance violation (miss > 2× period OR 3 consecutive): this is the "go to
   safe state" trigger — verify the threshold logic is monotone (no missed increments).
4. Critical interlock → latched BLOCK: correct; make interlock inputs direct and
   fail-open (missing signal = block).
5. Critical sensor data loss → defined protective action: define what "loss" means (no
   valid sample in N ms) and which protective action runs; don't leave it TBD.
6. Critical QNX IPC loss → defined protective action: **be careful** — detecting IPC
   loss must not itself depend on the dead IPC. Use a watchdog that runs in the
   *surviving* process. This is exactly the D4 concern.
7. Host/Godot link loss → visualization degraded; control unaffected: correct; log the
   disconnection. If in REQUIRE_CONFIRMATION, stay in the safe state — good.
8. Policy engine unavailable → fail-closed via the independent protective path (not via
   `policy_gate` itself): correct; this is E1 made concrete.

### E4 — Safe-state profile (Cartesian robot + conveyor) critique

The profile (controlled deceleration, gripper maintains grip, conveyor stop, power
maintained, position preserved, gradual restart) is a reasonable **simulation
assumption**, explicitly labelled as such. Its limits:

- "Maintain grip" is **dangerous as a universal rule**: for a robot holding a payload,
  holding can be *more* dangerous than releasing (e.g., thermal creep, actuator drift,
  or a payload that becomes a projectile). The safe state must be chosen per payload and
  per fault.
- "Power maintained, position preserved" requires the servos/brakes to keep holding;
  this assumption fails ( actuator failure, momentary power loss, or brake wear.
- "Safe state = power off" is the classic dangerous assumption for payload-handling
  machines (a dropped or swinging load). Cutting power can drop a payload; the profile
  correctly avoids power-off for the gripper-conveyor scenario — but this must be
  re-justified by the machine's own hazard analysis, not assumed.
- **What a functional-safety engineer would demand:** a documented hazard analysis
  (hazard log), verified failure modes, independence of the protective channel, a
  defined safe state per fault (not one global answer), and evidence of timing/coverage
  (via the probes). No certification is claimed in this sprint.

---

## 6. Task F — Local baseline repository (status)

- **Created:** `<repo>` (new, local-only).
- **Contents:** `README.md` (honest status: "feasibility phase, not yet functional"),
  `LICENSE` (MIT — detectable at root), `.gitignore` (C/QNX artifacts), `docs/`,
  `probes/` (D1–D4), `src/`, `tests/`, `tool/` (build script).
- **No fabricated outputs committed:** probe binaries/outputs are not committed; the
  report states execution is pending. No placeholder "passed" reports.
- **Baseline commit:** performed locally (git init, `-b main`). **Not pushed** to
  GitHub — per sprint rules, explicit permission is required first.
- No existing project repository was touched.

---

## 7. Task G — Risk register

| # | Risk | Severity | Likelihood | Mitigation |
|---|---|---|---|---|
| 1 | Chosen host path stability (Windows 11 SDP) | Med | Med | Keep Path B (Ubuntu QSTI) as ready fallback; pin versions. |
| 2 | Binary transfer reliability (Path A) | Med | Low | SCP is documented; verify IP + SSH once; else use Path B (no transfer). |
| 3 | C learning curve (TS/Dart dev) | Med | High | Heavy comments in probes; small single-purpose probes; use QNX Toolkit for VS Code for hints. |
| 4 | QEMU timing fidelity vs hardware | High | High | QEMU is NOT a real-time guarantee (sprint rule 6). Use probes to measure jitter; keep control-loop periods tolerant; treat timings as relative only. |
| 5 | Blocking MsgSend in control loop | High | Med | **Solved at design level:** `TimerTimeout` bound (D4). Never use bare synchronous sends in the critical loop; use pulses. |
| 6 | Protective-path independence | High | Med | `safe_state_manager` owns interlock logic; direct protective inputs; document rt_controller as sim-level SPOF. |
| 7 | Non-commercial license constraints on submission/demo | Med | Med | Keep demo non-commercial; read EULA at licensing.qnx.com before publishing anything; use only QNX Everywhere-licensed artifacts. |
| 8 | IPC complexity across five processes | Med | Med | Named channels + star topology (3.1); start with 3–4 processes if complexity grows. |
| 9 | Godot integration (deferred) | Med | High | Defer to Sprint 1+; conditional on core IPC working. |
| 10 | Host↔QNX transport (plain TCP+JSON; Modbus deferred) | Med | Med | Keep JSON over TCP for the host link; it's non-critical to safety; reuse on QNX. |
| 11 | Remaining implementation days | High | Med | Decision locked 2026-11-20 → 25 days to 12-15. Scope slimming available (decision matrix). |
| 12 | Credible product by 2026-12-15 | High | Med | Conditional GO with scope control; if gates still red on 11-18/20 → NO-GO. |
| 13 | Host disk (30.6 GB free) vs SDP+image (est. 15–25 GB) | Low | Med | Free space before install; store ISO/image on external/NAS if needed. |

---

## 8. Task H — GO / NO-GO

### Mandatory gates (any failure = NO-GO)

| Gate | Criterion | Status now | Comment |
|---|---|---|---|
| G1 | Non-commercial license obtained + activated | **MET** | License on host at `~/.qnx/license/`; proven by a successful `mkqnximage` disk build (see §0.5). |
| G2 | SDP 8.0 toolchain functional on chosen host | **MET** | `qcc` cross-compiled D2/D3 probes to QNX x86_64 ELF (`file` confirms). |
| G3 | Hello world compiled + executed on target, output visible | **PASS** | `Hello QNX from PulseGuard RT!`, exit 0 (see §0.5). |
| G4 | IPC between TWO SEPARATE OS PROCESSES, sent+received counts visible | **PASS** | Pulse 500/500; MsgSend/MsgReceive 1000/1000 (see §0.5). |

As of the Final Closure execution sprint, **all four mandatory gates (G1–G4) pass** on
the live QNX 8.0.0 VM, and **S1–S4 are verified by execution** (see §0.5 and §4.2).
Only S5 (developer self-assessment) remains TBD. The formal decision is
**CONDITIONAL GO** — see the decision matrix below.

### Soft criteria

| Soft | Criterion | Status |
|---|---|---|
| S1 | probe_timer: 1000 iterations, jitter measured | **PASS** — 1000 iterations, 10 ms period; avg jitter ≈ 1.96 ms, p95 ≈ 3.13 ms, p99 ≈ 7.87 ms (VM-relative) |
| S2 | Second IPC method (pulses) between separate processes | **PASS** — 500 pulses sent & received (two processes) |
| S3 | probe_msg: 1000 round trips, latency measured | **PASS** — 1000/1000 round trips, RTT ~3.5 µs min / ~8.8 µs avg |
| S4 | Bounded-send behavior determined | **PASS** — `TimerTimeout` bound confirmed by execution: hung server → `ETIMEDOUT` at ~504 ms; dead server → `EBADF` fail-fast; control → normal |
| S5 | Developer can read/explain pointer/struct/IPC code | TBD (self-assessment after studying probes) |
| S6 | ≥ 25 days remain from decision date | **YES — 25 days from 2026-11-20** (32 days from today to 12-15) |

### Decision matrix result

- **Final verdict: `CONDITIONAL GO`.** G1–G4 are **PASS** on the live QNX 8.0.0 VM;
  S1–S4 are verified by execution; the project is **viable**. The "conditional" qualifier
  is retained for two reasons: (1) all timings were measured in a **virtualized
  VirtualBox environment** and are relative IPC/scheduler overhead, not hard real-time
  guarantees (see the VM timing disclaimers in §0.5 and §4.2) — a physical-target timing
  check remains; and (2) **S5** (developer self-assessment of pointer/struct/IPC code)
  is still TBD. Neither is a blocker: the design is sound and every execution gate passes.
- **Recommended next step:** proceed to **Sprint 1** with the minimal architecture
  (§9), keeping the VM timing caveat as a standing note and re-checking timings if a
  physical target is used. Scope lever remains: drop Godot or reduce to 3–4 processes if
  the remaining 25 days require it.

---

## 9. Recommended minimal architecture for Sprint 1 (design only — not started)

- **Processes (start with 4, add `policy_gate` only after core works):**
  `sensor_sim`, `rt_controller`, `safe_state_manager` (protective authority), `audit_recorder`.
- **IPC:** named channels (`name_attach`/`name_open`); **pulses** on the protective
  edge (`rt_controller → safe_state_manager`); all synchronous sends wrapped in
  `TimerTimeout` (D4); event delivery via `MsgDeliverEvent` for async notifications.
- **Protective path independent** of `policy_gate` and host/Godot (E1).
- **Host link:** plain TCP+JSON from `audit_recorder`/`rt_controller` to Host/Godot
  (non-critical; Modbus deferred).
- **Buffers/messages:** every message starts with a `uint16_t type` > `_IO_MAX`; receive
  buffers sized ≥ `struct _pulse` (per documented examples).
- **Timing:** absolute periodic loop via `clock_nanosleep(TIMER_ABSTIME)`; profile with
  `ClockCycles` and `tracelogger`/`traceprinter`; remember QEMU timings are relative only.

---

## Appendix — Key official URLs

- Quickstart: `https://www.qnx.com/developers/docs/8.0/com.qnx.doc.qnxsdp.quickstart/topic/install_host.html`, `.../your_program.html`
- Developer Desktop: `https://www.qnx.com/developers/docs/qnxeverywhere/com.qnx.doc.qdd/topic/about.html`
- QSTI for QEMU: `https://www.qnx.com/developers/docs/qnxeverywhere/com.qnx.doc.target_images/topic/qsti_qemu/about.html`
- QNX Everywhere: `https://blackberry.qnx.com/en/products/qnx-everywhere`; licensing: `https://qnx.software/en/developers/get-started/qnx-everywhere/licensing`
- Lib ref root: `https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/` (pages cited in §3)
- RPi image: `https://gitlab.com/qnx/quick-start-images/raspberry-pi-qnx-8.0-quick-start-image`

*End of Sprint 0 report. STOP per sprint rules: no Sprint 1 implementation, no product
features, no Godot course, no further action until explicit approval.*

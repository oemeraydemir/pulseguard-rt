# Sprint 0 Follow-up — G3/G4 Execution Evidence

Recorded on the **QNX 8.0.0** VirtualBox guest (image rebuilt in this sprint, Ethernet
host-only `192.168.56.0/24`). All labels below are `VERIFIED-BY-EXECUTION`.

Environment:
- Host: Windows 11 Pro, VirtualBox 7.2.22, OpenSSH 10.5p1 / OpenSSL 3.5.8.
- Guest: QNX `noname` 8.0.0, `x86pc x86_64`, guest SSH server OpenSSH_10.4.
- Guest IP observed after this boot: `192.168.56.103` (DHCP; previously `.102`).

---

## 1. Root cause of the G3 blocker (SSH auth)

The prior image was built with a **mangled `--ssh-ident` path** (`<user-home>
— backslashes stripped), so the root public key was never written into the guest's
`authorized_keys`. Rebuild with the corrected option and the SDP-bundled bash:

```
# Git Bash path style (/c/...) breaks the QNX-hosted tools, which use /cygdrive/c/...
# Run the build under the SDP's own MSYS2 bash:
"$QNX_HOST/usr/bin/bash.exe" /cygdrive/c/qnx-vm/build_wrapper.sh
```

`build_wrapper.sh` sets (Windows-form so the toolchain derives `/cygdrive/...` paths):

```
export QNX_HOST=$HOME/qnx800/host/win64/x86_64
export QNX_TARGET=$HOME/qnx800/target/qnx
export QNX_CONFIGURATION=$HOME/.qnx   # license lives here
```

Key result: without `QNX_CONFIGURATION` pointing at the real `~/.qnx`, `mkqnximage`
failed at `license check failed`; after pointing it at the real license, the full disk
build succeeded (system + data + ifs + boot partitions).

## 2. G3 — hello world

Compiled earlier (toolchain sanity): `C:/qnx-vm/hello`
(`ELF 64-bit LSB pie executable, x86-64 … /usr/lib/ldqnx-64.so.2`).

Transfer + execute:

```
$ scp -i ~/.ssh/id_ed25519 C:/qnx-vm/hello root@192.168.56.103:/data/home/root/hello
$ ssh -i ~/.ssh/id_ed25519 root@192.168.56.103 \
    'cd /data/home/root && chmod +x hello && ./hello'
Hello QNX from PulseGuard RT!
$ echo $?      # 0
```

## 3. G4 — IPC between two separate OS processes

Cross-compiled with `qcc` (host toolchain):

```
$ qcc -O2 -o probe_pulse probe_pulse.c     # exit 0
$ qcc -O2 -o probe_msg probe_msg.c          # exit 0
$ file probe_pulse probe_msg
probe_pulse: ELF 64-bit LSB pie executable, x86-64, … /usr/lib/ldqnx-64.so.2
probe_msg:   ELF 64-bit LSB pie executable, x86-64, … /usr/lib/ldqnx-64.so.2
```

### 3.1 Pulses (`probe_pulse` — D2)

Two processes: receiver `-s` registers `prt_pulse` via `name_attach`; sender `-c`
opens it via `name_open` and sends 500 pulses, then a `done` message.

```
# host
$ scp -i ~/.ssh/id_ed25519 probe_pulse probe_msg root@192.168.56.103:/data/home/root/

# guest
$ ./probe_pulse -s > /tmp/pulse_srv.log 2>&1 &   # receiver (background)
$ ./probe_pulse -c                                # sender
[client] connected to 'prt_pulse' coid=1073741825
[client] sent=500 pulses
[client exit=0]

# receiver log (cat /tmp/pulse_srv.log)
[server] attached name 'prt_pulse' chid=1
[server] received=500 pulses (sender said 500)
```

⇒ **500 sent / 500 received** — pulse IPC intact between two processes.

### 3.2 Synchronous `MsgSend`/`MsgReceive` round-trip (`probe_msg` — D3)

Echo server + 1000 round trips, timed with `ClockCycles()`.

```
$ ./probe_msg -s > /tmp/msg_srv.log 2>&1 &   # receiver (background)
$ ./probe_msg -c                              # sender
[client] cycles_per_sec=1999810031
[client] sent=1000 received=1000
[client] RTT min=3480 ns avg=8843 ns max=893094 ns
[client] RTT p95=5580 ns p99=140653 ns
[client exit=0]
```

⇒ **1000/1000 round trips**, no mismatches. RTT ≈ 3.5 µs min, ≈ 8.8 µs avg.

## 4. Probe fixes required (found by execution, not by reading docs)

| Probe | Bug | Fix | After |
|---|---|---|---|
| `probe_pulse.c` / `probe_msg.c` | `msg_t` collided with QNX typedef `typedef _Uint16t msg_t;` | renamed to `prt_msg_t` | compiles |
| `probe_pulse.c` | app pulse checked on `msg.pulse.type` instead of `msg.pulse.code` | compare `msg.pulse.code == _PULSE_CODE_MINAVAIL+1` | received 500/500 (was 0/500) |
| `probe_msg.c` | `type` and `data` were union members → writing `.data` clobbered `.type` | struct payload + separate receive union | 1000/1000 (was mismatch at 1) |

## 5. Hygiene

- All guest probe processes stopped after measurement (`slay -f probe_msg` etc.);
  `/dev/name/local/` empty afterwards.

---

## 6. D1 — Timer jitter (`probe_timer`, `VERIFIED-BY-EXECUTION`)

Absolute periodic loop: `clock_nanosleep(TIMER_ABSTIME)` on `CLOCK_MONOTONIC`,
10 ms period, 1000 iterations (the drift-free periodic loop pattern for the control
loop). Cross-compiled with `qcc -O2`, transferred via SCP, executed on the guest:

```
$ ./probe_timer; echo "exit=$?"
probe_timer: iterations=1000 period_ns=10000000
  jitter min        : 92171 ns
  jitter avg        : 1959993 ns
  jitter max        : 15580682 ns
  jitter p95        : 3134915 ns
  jitter p99        : 7873732 ns
exit=0
```

Interpretation (relative, virtualized): the absolute periodic loop keeps the **average**
wake-up jitter ≈ 1.96 ms on this VirtualBox/QNX 8.0.0 guest, with p95 ≈ 3.1 ms and
p99 ≈ 7.9 ms. These numbers are relative IPC/scheduler overhead inside a VM, NOT hard
real-time guarantees (see the VM timing disclaimer in the main report). They are the
baseline to measure the 5-process design against in Sprint 1.

## 7. D4 — Bounded `MsgSend` (`probe_send_timeout`, `VERIFIED-BY-EXECUTION`)

Proves a synchronous `MsgSend` can be bounded with `TimerTimeout` +
`_NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY` + `SIGEV_UNBLOCK_INIT`, 500 ms bound.
Raw `ChannelCreate(0)` server (no `_NTO_CHF_UNBLOCK`) so the kernel unblocks the
caller directly. Three scenarios, all executed on the guest:

**Scenario 1 — server-hung (server receives, never replies):**
```
$ ./probe_send_timeout server-hung &
[server-hung] pid=4902938 chid=1; receiving but NEVER replying
$ ./probe_send_timeout client 4902938 1
[client] MsgSend returned -1 after 504 ms; errno=260 (Connection timed out)
[client] => BOUNDED: server did not reply in time -> ETIMEDOUT, caller unblocked. Loop can take protective action.
client exit=0
```
⇒ The client was unblocked **after ~504 ms** (the 500 ms bound) with `ETIMEDOUT`
(errno 260), instead of hanging forever. **BOUNDED.** The control loop can take its
own protective action.

**Scenario 2 — server-died after connection (client-preconnect):**
```
$ ./probe_send_timeout server-died &
[server-died] pid=5247003 chid=1; dying in 2s
$ ./probe_send_timeout client-preconnect 5247003 1    # attaches, sleeps 3s (server dies at 2s)
[client] MsgSend returned -1 after 0 ms; errno=9 (Bad file descriptor)
client exit=0
[server-died] server now dead
```
⇒ Fail-fast: after the server process died, the next `MsgSend` returned immediately
(0 ms) with `EBADF` (errno 9), no hang.

**Scenario 3 — server-reply (control):**
```
$ ./probe_send_timeout server-reply &
[server-reply] pid=5025818 chid=1; echoing normally
$ ./probe_send_timeout client 5025818 1
[client] MsgSend returned 0 after 0 ms; errno=25 (Inappropriate I/O control operation)
[client] => server replied normally (control).
client exit=0
```
⇒ Control passes: a healthy server gets a normal `MsgSend`/`MsgReply` round-trip
(return 0). The 500 ms bound did not fire for a working server.

**Conclusion (D4):** blocking `MsgSend` **is** bounded with `TimerTimeout`. A hung
server cannot stall the control loop beyond the configured bound (`ETIMEDOUT`); a dead
server fails fast (`EBADF`/`ESRCH`). This removes the "blocking MsgSend in the control
loop" risk (risk #5 in the main report).

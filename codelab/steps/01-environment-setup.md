# Step 1 — Environment setup

This Codelab requires a host with the QNX Software Development Platform (SDP)
and a reachable QNX guest. Everything below was verified in the environment
used to produce this Codelab.

---

## 1.1 Host prerequisites

| Requirement | Version used here |
|-------------|-------------------|
| QNX SDP | 8.0.0 |
| `qcc` cross-toolchain | GCC 12.2.0, target `gcc_ntox86_64` (default) |
| Host shell | Bash (Git Bash on Windows; Linux works too) |
| SSH client | With key auth configured to the guest |
| `cygpath` | Only used on Windows hosts to convert paths (optional) |

On this host the SDP root is at:

```
$HOME/qnx800
```

It contains `qnxsdp-env.sh`, which sets `QNX_HOST`, `QNX_TARGET`, and puts
`qcc` on `PATH`.

Verify the SDK is installed and which target is available:

```bash
source ~/qnx800/qnxsdp-env.sh
qcc -V
```

Expected output (excerpt):

```
cc: targets available in .../etc/qcc:
    12.2.0,gcc_ntoaarch64le
    12.2.0,gcc_ntox86_64  (default)
```

We compile for **`gcc_ntox86_64`** (the default).

---

## 1.2 QNX guest

A QNX 8.0.0 guest is reachable over the network. In this Codelab:

- Guest IP / user: `root@192.168.56.103`
- The guest hostname/version reports `QNX noname 8.0.0 ... x86pc x86_64`
- SSH key authentication is used (no password prompt).

Check reachability:

```bash
ssh root@192.168.56.103 "uname -a"
```

Expected (excerpt): `QNX noname 8.0.0 2026/10/30-09:10:05EDT x86pc x86_64`

---

## 1.3 Project layout

The Codelab lives under `codelab/` in the repository root:

```
pulseguard-rt/
├── CODELAB.md
└── codelab/
    ├── README.md
    ├── code/        prt_proto.h, sensor_sim.c, rt_controller.c, safe_state_manager.c
    ├── scripts/     build.sh, run_demo.sh
    └── steps/       this file and the rest of the tutorial
```

The code is **standalone**: it does not include production sources, and it
does not modify them.

---

## 1.4 Hello QNX (first cross-compiled program)

Before running the full Codelab, confirm the toolchain can cross-compile a
trivial program for the QNX target:

```bash
echo 'int main(void){return 0;}' > /tmp/t.c
qcc -o /tmp/t /tmp/t.c
file /tmp/t
```

Expected: `ELF 64-bit LSB pie executable, x86-64 ... interpreter /usr/lib/ldqnx-64.so.2`.

> **Note:** The `file` output shows the QNX dynamic loader
> (`ldqnx-64.so.2`), confirming the binary targets QNX, not the host. This is
> your "Hello QNX" check — if this works, the toolchain is correctly set up.

You are ready to continue to
[Step 2 — QNX IPC primer](02-qnx-ipc-primer.md).

# Step 10 — Validation and evidence

This Codelab follows an evidence convention so that only **real** observations
are presented as tested.

---

## 10.1 Evidence labels

| Label | Meaning |
|-------|---------|
| `EXECUTION-TESTED` | Verified by executing the real binaries on the live QNX guest |
| `SOURCE-VERIFIED` | Verified by inspecting the source code |
| `PROPOSED` | Suggested but not executed here |
| `UNVERIFIED` | Not yet verified |
| `NOT RUN` | Explicitly not performed in this environment |

Never fabricate output or invent test counts. A claim is labeled according to
what was actually done.

---

## 10.2 What is EXECUTION-TESTED in this Codelab

The following were executed on **QNX 8.0.0** (`192.168.56.103`, x86_64) using
binaries built from `codelab/code/` with `qcc` (GCC 12.2.0):

| Item | Evidence |
|------|----------|
| The three processes cross-compile with `qcc -O2 -Wall` | Build succeeds with no warnings; outputs are QNX x86_64 ELF |
| Full normal → fault → safe-state → clear → reset cycle | Transcript in [Step 8](08-run-demo.md); driver exit 0 |
| CLEAR keeps the state latched | `state UNCHANGED (SAFE_STATE_ACTIVE)` after CLEAR |
| RESET rejected while fault active | `RESET REJECTED: condition still active` |
| RESET accepted after clear | `RESET ACCEPTED -> NORMAL` |
| Clean shutdown | Channels `prt_ctl` / `prt_safe` absent after `slay` |
| Source files present and complete | All four `code/` files exist and are self-contained |

## 10.3 What is NOT claimed

- No certification (SIL / IEC 61508 / ISO 13849).
- No physical robot safety.
- No hard real-time guarantee from VM observations.
- No actuator ACK / physical-stop proof (the educational manager omits the
  actuator handshake).

---

## 10.4 How to reproduce

```bash
# from the repository root
./codelab/scripts/build.sh
GUEST=root@192.168.56.103 ./codelab/scripts/run_demo.sh
```

If you change the code, rebuild and re-run; then re-capture the transcript for
your evidence.

---

## 10.5 Independent validation practice

The code in this Codelab was validated from a **temporary directory outside the
repository** (no production files touched) and deployed to a fresh guest
directory. This is the recommended pattern: keep the tutorial code self-
contained, and verify in an isolated location.

Next: [Step 11 — next steps](11-next-steps.md).

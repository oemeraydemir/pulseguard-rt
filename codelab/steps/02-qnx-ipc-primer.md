# Step 2 — QNX IPC primer: named channels and non-blocking pulses

All cross-process communication in this Codelab uses **named channels** and
**non-blocking pulses**. This page covers the QNX concepts and the API calls
you will see in the three processes.

---

## 2.1 Named channels

A process can create a channel and publish it by name under `/dev/name/local/`:

```c
name_attach_t *attach = name_attach(NULL, "prt_safe", 0);
```

Now any process can open that channel by name:

```c
int coid = name_open("prt_safe", 0);
```

`name_attach` returns a descriptor; `attach->chid` is the channel ID the owner
receives on. `name_open` returns a connection ID (`coid`) used for sending.

> You can see the registered names on the guest with:
> `ls -1 /dev/name/local/`

---

## 2.2 Pulses

A **pulse** is a small, fixed-size message. The most important properties for
us:

- You can send it **non-blocking** with `MsgSendPulse`, so the sender never
  waits for a reply.
- It carries two pieces of user data: a **code** (int) and a **value**
  (a 32-bit value passed as a `long`).
- The receiving side gets it via `MsgReceive`, which returns `0` (rcvid) for
  a pulse.

Pulse codes we use are above `_PULSE_CODE_MINAVAIL`:

```c
#define PRT_PULSE_HEARTBEAT (_PULSE_CODE_MINAVAIL + 10)  /* sensor -> ctl  */
#define PRT_PULSE_PROTECT   (_PULSE_CODE_MINAVAIL + 11)  /* ctl -> safe     */
#define PRT_PULSE_CLEAR     (_PULSE_CODE_MINAVAIL + 12)  /* ctl -> safe     */
```

Sending a heartbeat pulse (example):

```c
uint32_t packed = prt_hb_pack(seq, status, val);
MsgSendPulse(coid, -1, PRT_PULSE_HEARTBEAT, (long)packed);
```

Receiving pulses:

```c
struct _pulse p;
int rcvid = MsgReceive(chid, &p, sizeof(p), NULL);
if (rcvid == 0) {
    /* it's a pulse */
    if (p.code == PRT_PULSE_HEARTBEAT) {
        uint32_t packed = (uint32_t)p.value.sival_int;
        /* unpack... */
    }
}
```

---

## 2.3 Kernel pulses you must handle

The kernel delivers two special pulse codes into the same buffer:

- `_PULSE_CODE_DISCONNECT` — the remote end closed (or the connection was
  detached). The receiver should release the connection with
  `ConnectDetach(p.scoid)`.
- `_PULSE_CODE_UNBLOCK` — a client that was blocked on a reply timed out.

Every receiver in this Codelab handles `_PULSE_CODE_DISCONNECT`.

---

## 2.4 Bounded receive via `TimerTimeout`

`MsgReceive` can block forever. To avoid unbounded waits, the code uses
`TimerTimeout` so the receive wakes up periodically even when no message
arrives:

```c
struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
uint64_t timeout_ns = 500u * 1000000u;   /* 500 ms */
TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE, &ublk, &timeout_ns, NULL);
rcvid = MsgReceive(chid, &p, sizeof(p), NULL);
if (rcvid == -1) continue;   /* timed out */
```

This is the mechanism the controller's receiver thread uses to keep refreshing
a liveness timestamp even when no heartbeats are arriving.

---

## 2.5 Why pulses (not request/reply) here

Request/reply (`MsgSend`/`MsgReply`) makes the sender block until the receiver
replies. For a high-rate periodic heartbeat and a protective path, that would
couple the sender to the receiver's reply latency. Pulses are **fire-and-
forget**: the sender never waits, which keeps the simulator and the controller
decoupled. This is a design choice for the tutorial; it is not a claim of
real-time guarantees (see the safety boundaries in the README).

Continue to [Step 3 — heartbeat encoding](03-heartbeat-encoding.md).

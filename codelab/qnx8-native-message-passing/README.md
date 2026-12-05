# QNX 8.0 Native Message Passing — named service, request/reply

A minimal, standalone example of the QNX native message-passing model:

- **named service** — `name_attach()` publishes a service under
  `/dev/name/local/<name>`, and `name_open()` connects to it by name;
- **fixed-size request/reply** — the client sends a fixed-size struct with
  `MsgSend()` and blocks for a fixed-size reply; the server receives it with
  `MsgReceive()` and answers with `MsgReply()`.

This is conceptually the foundation behind most QNX services (a client sends a
request message, the server processes it and replies).

## Files

| File | What it does |
|------|--------------|
| `server.c` | Creates a named service `prt_demo.svc`, loops on `MsgReceive()`, computes a result, replies with `MsgReply()`. |
| `client.c` | Connects via `name_open()`, sends several fixed-size requests with `MsgSend()`, prints replies. |
| `README.md` | This file. |

## The fixed-size messages

```c
typedef struct {
    uint32_t op;   /* 0=add 1=sub 2=mul 3=div */
    int32_t  a;
    int32_t  b;
} prt_req_t;

typedef struct {
    int32_t status;   /* 0 = ok, 1 = divide-by-zero, 2 = unknown op */
    int32_t result;
} prt_resp_t;
```

Messages are passed **by value, fixed-size** on the stack of the IPC call; no
shared memory is involved.

## Build (on the host, QNX SDP toolchain)

```bash
qcc -O2 -Wall -o server server.c
qcc -O2 -Wall -o client client.c
```

Requires the QNX SDP environment (`qcc` on `PATH`, and `QNX_HOST` /
`QNX_TARGET` set), e.g. by sourcing `qnxsdp-env.sh`.

## Run (on the QNX guest)

Transfer `server` and `client` to the guest, then:

```bash
./server &          # shell 1
sleep 1
./client            # shell 2
```

Expected client output:

```
[client] connected to 'prt_demo.svc' coid=...
[client] 0: 20 + 7 = 27
[client] 1: 20 - 7 = 13
[client] 2: 6 * 7 = 42
[client] 3: 20 / 5 = 4
[client] 3: error status=1
[client] 9: error status=2
[client] done
```

The server keeps running after the client finishes. To stop it cleanly, send
it a `SIGTERM` (the server exits the receive loop and detaches the name):

```bash
kill -TERM <server_pid>
```

## API notes (verified against QNX SDP 8.0 headers)

| Call | Header | Notes |
|------|--------|-------|
| `name_attach_t *name_attach(dispatch_t *, const char *, unsigned)` | `<sys/dispatch.h>` | Creates a channel and registers the name; `attach->chid` is the receive channel. |
| `int name_detach(name_attach_t *, unsigned)` | `<sys/dispatch.h>` | Removes the name and destroys the channel. |
| `int name_open(const char *, int)` | `<sys/dispatch.h>` | Returns a connection ID used for sending. |
| `int name_close(int)` | `<sys/dispatch.h>` | Closes a `name_open()` connection (alternative: `ConnectDetach`). |
| `long MsgSend(int coid, const void *smsg, _Sizet sbytes, void *rmsg, _Sizet rbytes)` | `<sys/neutrino.h>` | Sends a request and blocks for a reply. |
| `rcvid_t MsgReceive(int chid, void *msg, _Sizet bytes, struct _msg_info *)` | `<sys/neutrino.h>` | Receives a message; returns 0 for a pulse, positive rcvid for a client message. |
| `int MsgReply(rcvid_t rcvid, long status, const void *msg, _Sizet bytes)` | `<sys/neutrino.h>` | Replies to the client identified by rcvid. |

## Scope / safety

This is an **educational** micro-example. It makes **no** safety,
certification, or real-time claims. It is independent of the PulseGuard RT
protective-path Codelab (see `../`).

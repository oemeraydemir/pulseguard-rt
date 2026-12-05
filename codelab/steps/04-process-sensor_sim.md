# Step 4 — Process: `sensor_sim` (heartbeat producer)

`sensor_sim` is a periodic generator that opens the controller's channel and
sends a heartbeat pulse every period. It also supports **deterministic fault
injection** from the command line so a demo never needs manual typing at an
unpredictable moment.

Source: [`code/sensor_sim.c`](../code/sensor_sim.c)

---

## 4.1 What it does

1. Opens the controller's named channel (`prt_ctl`).
2. Every `period_ms` (default 100), sends a heartbeat pulse carrying `(seq,
   status, sensor_value)`.
3. On a fault-injection trigger it either stops sending (dropout) or sends an
   out-of-bounds value.
4. Stops cleanly on `SIGTERM`/`SIGINT` or after `-d` duration.

---

## 4.2 The absolute periodic loop

The generator uses an **absolute** monotonic schedule, so period drift does
not accumulate:

```c
struct timespec target;
clock_gettime(CLOCK_MONOTONIC, &target);
...
target.tv_nsec += (long)(period_ms * 1000000L);
while (target.tv_nsec >= 1000000000L) {
    target.tv_nsec -= 1000000000L;
    target.tv_sec++;
}
clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
```

> **Note:** This gives a drift-free *periodic interval* in the simulation. It
> is not a hard real-time guarantee. Jitter on a VirtualBox guest is
> software/VM-relative.

---

## 4.3 Command-line options

```
-n NAME   controller named channel (default prt_ctl)
-p MS     heartbeat period in ms   (default 100)
-f MS     fault-after-ms: stop sending heartbeats after MS ms (dropout)
-o MS     out-of-bounds-after-ms: send a bad value after MS ms
-r MS     resume-after-ms: restore normal heartbeats after MS ms
-d MS     duration-ms: auto-stop after MS ms (0 = run until killed)
-h        help
```

---

## 4.4 Fault injection semantics

- `-f` fires **once**: at that timestamp the simulator stops sending
  heartbeats (`seq` does not advance).
- `-o` fires once: it sends a sample with value `0xFF` and the valid bit
  cleared.
- `-r` permanently clears any injected condition (so the fault does not
  re-fire).

---

## 4.5 Build

```bash
qcc -O2 -Wall -o sensor_sim sensor_sim.c
```

---

## 4.6 What to observe

When run normally, you see:

```
[sim] connected to controller 'prt_ctl' coid=1073741825; period=100ms
[sim] hb seq=0 t=0ms val=0
[sim] hb seq=1 t=102ms val=1
...
```

Next: [Step 5 — rt_controller](05-process-rt_controller.md).

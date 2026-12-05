# Step 9 — Fault-injection exercises

Once the base demo works, try these variations. Each one exercises a different
part of the path. Run them by editing the sensor's command line in the guest
driver, or by starting the processes manually on the guest.

---

## 9.1 Out-of-bounds (OOB) fault

Start the same three processes, but make the sensor send an out-of-bounds
value instead of dropping out:

```bash
./sensor_sim -o 1200 -r 3500 -d 5000
```

Expected observations:

- The controller logs `FAULT DETECTED: out-of-bounds value=255 seq=...`.
- It sends `PROTECT(OOB)` (reason 2).
- The manager logs `SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR`.
- On recovery the controller sends `CLEAR`; the manager stays latched until an
  explicit RESET.

---

## 9.2 No fault at all

Run the sensor with no injection:

```bash
./sensor_sim -d 5000
```

The manager should never log SAFE STATE ACTIVATED. The controller should log
`hb ok` the whole time.

---

## 9.3 Harder watchdog

Raise the watchdog threshold to see that a single missed beat does not fault:

```bash
./rt_controller -m 5
```

With a short dropout this could remain below threshold and never fault.

---

## 9.4 RESET while still normal

Send a RESET when the manager is `NORMAL`:

```bash
kill -USR1 <safe_pid>
```

Expected: `reset: already NORMAL, nothing to clear`.

---

## 9.5 Stale / duplicate PROTECT after RESET

Because the high-water mark survives RESET, a duplicate PROTECT for the same
fault sequence after a successful RESET is ignored:

```
[safe] duplicate PROTECT ignored (fault seq N; high-water N; state=NORMAL)
```

This is the monotonic freshness guarantee.

---

## 9.6 Manager unavailable

Start only `sensor_sim` and `rt_controller` (no manager). The controller should
still detect the fault, fail its notify, and remain latched locally:

```
[ctl] PROTECT(missed-hb) FAILED: safe_state_manager unavailable (...) —
       protection remains latched locally
```

This demonstrates independence: detection and local latching do not depend on
the manager being present.

---

## 9.7 Changing periods

Use `-p` on the sensor and controller to explore how the watchdog behaves with
different cadences. Remember: these timings are simulation/VM-relative, not
hard real-time.

Next: [Step 10 — validation and evidence](10-validation-and-evidence.md).

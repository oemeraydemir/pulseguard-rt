# Step 3 — Heartbeat encoding

A heartbeat is a 32-bit value packed into a pulse's `value` field. This page
explains the layout in `code/prt_proto.h` and the helpers you will use.

---

## 3.1 The 32-bit heartbeat layout

```
   bit 31     27    26...19   18...15   14...0
      ┌───────┬───────────┬─────────┬───────────┐
      │reserved│ sensor val │  status  │ sequence   │
      │ (5)   │  8 bits   │ 4 bits  │ 15 bits    │
      └───────┴───────────┴─────────┴───────────┘
```

| Field | Bits | Meaning |
|-------|------|---------|
| sequence | 0..14 | Monotonic heartbeat number (15-bit) |
| status | 15..18 | Flags; bit 0 = `PRT_STATUS_VALID` |
| sensor value | 19..26 | Raw `uint8` reading; `0xFF` = out-of-bounds sentinel |
| reserved | 27..31 | Must be 0 |

Constants in `prt_proto.h`:

```c
#define PRT_HB_SEQ_MASK    UINT32_C(0x00007FFF)
#define PRT_HB_STATUS_MASK UINT32_C(0x0000000F)
#define PRT_HB_VAL_MASK    UINT32_C(0x000000FF)
#define PRT_HB_SEQ_SHIFT   0
#define PRT_HB_STATUS_SHIFT 15
#define PRT_HB_VAL_SHIFT   19
#define PRT_STATUS_VALID   0x01u
```

---

## 3.2 Helpers

Validate before packing (rejects out-of-range sequence, bad status bits, or
an out-of-range sensor byte):

```c
int prt_hb_valid(uint16_t seq, uint8_t status, uint8_t val);
```

Pack:

```c
uint32_t prt_hb_pack(uint16_t seq, uint8_t status, uint8_t val);
```

Unpack:

```c
void prt_hb_unpack(uint32_t v, uint16_t *seq, uint8_t *status, uint8_t *val);
```

Example use in `sensor_sim.c`:

```c
uint32_t packed = prt_hb_pack(seq, status, val);
MsgSendPulse(coid, -1, PRT_PULSE_HEARTBEAT, (long)packed);
```

And in `rt_controller.c`'s receiver thread:

```c
prt_hb_unpack((uint32_t)p.value.sival_int, &seq, &status, &val);
```

---

## 3.3 Sequence monotonicity

The sequence number is the **freshness** signal. The controller keeps an
`expected_seq` and rejects any heartbeat whose sequence is not exactly the next
expected one — i.e. it rejects duplicates and stale samples. This is what lets
the watchdog ignore a re-delivered or out-of-order heartbeat.

---

## 3.4 Sensor validity

`PRT_STATUS_VALID` (bit 0 of status) is set for a normal sample. The
controller treats a sample as **out-of-bounds (OOB)** if either:

- the sensor value `> PRT_SENSOR_VALUE_MAX` (200), or
- the valid bit is not set.

An OOB sample is an immediate fault trigger (see the controller step).

Continue to [Step 4 — sensor_sim](04-process-sensor_sim.md).

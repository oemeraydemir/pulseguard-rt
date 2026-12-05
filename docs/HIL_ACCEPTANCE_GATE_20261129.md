# Robot-HIL acceptance gate (2026-11-29)

**Status: SOURCE IMPLEMENTED, HOST TESTED (17 unit tests, 7 mutation checks). No rig exists, no HIL evidence exists, component 11 stays INCOMPLETE (hardware column).**
`tool/hil_gate.py` makes the rule of `HIL_ROBOT_CONDITIONAL_WORKSTREAM.md` §4 ("independent physical measurement of zero-motion; not software-simulated") **mechanical**.
It is observational: it reads three files and prints a verdict. It has no connection to `safe_state_manager`, the cell, any actuator or any protective path, and cannot stop, resume or authorise anything.

## Verdicts (first failing check wins; only the first one passes)
| exit | verdict | meaning |
|---|---|---|
| 0 | `HIL_PHYSICAL_PASS` | attested physical measurement meets the owner-approved criteria **for the one stop request it references** |
| 2 | `HIL_INVALID` | malformed / expired sensor calibration / non-monotonic time / reference is not a `SAFE_STOP_SENT` event |
| 3 | `HIL_NOT_PHYSICAL` | provenance is not exactly `PHYSICAL_INDEPENDENT_MEASUREMENT` (SIMULATED, SYNTHETIC, ACK-flag derived, missing, wrong case) — judged **first** |
| 4 | `CRITERIA_NOT_DEFINED` | no owner-approved criteria file; any missing/null/zero value; **no default is ever assumed** |
| 5 | `HIL_PHYSICAL_UNAUTHENTICATED` | no key, wrong key id, missing attestation, or HMAC-SHA256 mismatch (record altered) |
| 6 | `STOP_REF_NOT_CROSS_CHECKED` | no events file, or the referenced `(run_id, seq)` is not in it |
| 7 | `ORDERING_NOT_ESTABLISHED` | rig-clock sync not verified / no `max_offset_us` bound: host/target/rig time is never compared without verified sync |
| 8 | `HIL_PHYSICAL_FAIL` | criteria not met (never settles, settles too late, does not hold, moves again, too few samples, missing axis, no sample strictly before **and** after the request) |

## Inputs
* **Measurement** `hil-zero-motion/1` (rig side): `rig_id`, `provenance`, `measured_utc`, `sensor{id,kind,calibration_ref,calibration_valid_until_utc}`, `stop_ref{run_id,seq,event_type:"SAFE_STOP_SENT"}`,
  `clock{domain:"rig",sync{method,verified,max_offset_us,reference_domain}}`, `t_stop_request_rig_ns`, `samples[{axis,t_ns,speed_mm_s}]`, `attestation{alg:"HMAC-SHA256",kid,mac}`.
  MAC = HMAC-SHA256(key, canonical JSON of the record **without** `attestation`; `sort_keys`, separators `(",",":")`, UTF-8). Key file and `kid` (first 8 hex of sha256(key)) follow `pgrt/probe_binding.py`.
* **Criteria** `hil-criteria/1`: template `config/hil/criteria.template.json` (all values null on purpose). Needs `approved_by`, `approved_utc`, `max_stop_latency_ms`, `max_residual_speed_mm_s`, `min_hold_ms`, `min_samples_per_axis`, `required_axes`.
* **Events** — PGRT `events.jsonl` containing the referenced `SAFE_STOP_SENT`. `STOP_RECEIVED`, `STATE_STOPPED` and simulated ACK / `zero_motion_flag` are **not** accepted as the reference or as proof of motion.
* **Key** — `--key FILE` or `PRT_HIL_KEY_FILE`.

## Latency rule (conservative)
Settle point = the first sample after which **every later sample** is ≤ the residual-speed limit (a bounce moves it later). Latency upper bound = (settle − stop request) + `max_offset_us`; the clock uncertainty is always **added**.

## What a PASS is not
Not certification, not SIL / IEC 61508 evidence, not a statement about any other stop, axis, speed, payload or configuration. Its trust equals the trust in **key custody** and **rig calibration**: anyone holding the key can attest anything. The unit-test fixtures use a test-only key and invented numbers and are not evidence.

## What the owner must supply before this can produce a real verdict (none exists today)
1. Approval of the HIL workstream (D6) and the rig itself (controller/robot or real-I/O plant interface; independent speed/position sensor with calibration records).
2. The numeric criteria (the six values above) — a safety decision, deliberately not defaulted here.
3. Key custody for attestation (the same open decision that blocks component 8's authenticated binding).
4. A verified clock-synchronisation method between rig and target with a stated bound.
Run: `python3 tool/hil_gate.py --measurement m.json --criteria c.json --events events.jsonl --key KEYFILE --json` · tests: `cd tool && python3 -m unittest test_hil_gate`.

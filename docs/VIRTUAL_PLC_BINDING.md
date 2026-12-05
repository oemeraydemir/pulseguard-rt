# Binding the QNX guest result to the built binaries

`check_vplc_guest_result.py` answers two separate questions about a probe result:

1. **Classification** (`QNX_GUEST_OBSERVED` / `HOST_ONLY` / `FAILED` / `INVALID`): the probe passed and *reported* `uname.sysname == QNX`.
   Both facts are written by the probe itself. A hand-edited JSON would classify the same way, so on its own this is a self-report.
2. **Binding** (`BOUND` / `MISMATCH` / `UNBOUND`): the hashes of `virtual_plc` and `t_vplc_wire_probe` **read on the guest**
   (`vplc_guest_hashes.txt`, written by `guest_virtual_plc_check.sh`) equal the hashes the **build** recorded (`SHA256SUMS.txt`).
   `BOUND` ties the result to the binaries that were built; `MISMATCH` means the guest ran something else; `UNBOUND` means the identity was not recorded.

For a claim in the submission, use the strongest form:
```
python tool/check_vplc_guest_result.py evidence/vplc_guest/<stamp>/vplc_guest_check.json --require-bound     # exit 0 only if QNX_GUEST_OBSERVED and BOUND
```
Neither question makes the result more than it is: it is still a software PLC simulator observed on one guest, not a physical PLC, not real-time and not isolation.

The 2026-12-05 result (`evidence/vplc_guest/20261205T1740/`) is classified `QNX_GUEST_OBSERVED` and **BOUND**. The updated
`guest_virtual_plc_check.sh` used the guest's `/system/bin/openssl dgst -sha256` (this QNX image has no `sha256sum`), and the recorded
`vplc_guest_hashes.txt` matches the build's `SHA256SUMS.txt`. Verify with:
`python tool/check_vplc_guest_result.py evidence/vplc_guest/20261205T1740/vplc_guest_check.json --require-bound`.

## Skipped suites no longer read as PASS (master stage S18)
`apply_factory_replay_patch.py` now also records `skipped` per suite in S18 and turns S18 into **BLOCKED** when a core suite
(`test_virtual_plc`, `test_virtual_factory`, `test_vplc_c_parity`) was skipped, e.g. when no C compiler is on `PATH`. Checked both ways: with a compiler
S18 = PASS (16 + 12 + 11 + 6 tests, 0 skipped); with the compiler hidden S18 = BLOCKED, `skipped_core = ['test_vplc_c_parity']`.

# Errata — round 5b reports (2026-12-04)

Found while re-checking `CIKAN/KOMPONENT14_*` and the master summary against the master manifest on a Linux host.
Nothing here changes a label; it corrects wording so the records agree with each other.

1. **"15 of 15 components have every stage PASS" is wrong.** Component 14 has S17f_hv_boot = BLOCKED and
   S17g_hv_service = SKIPPED, and its "Software" column in `SUMMARY.md` is correctly `—`. The accurate statement is:
   all required stages PASS for 14 of 15 components; Component 14 stops at boot.
2. **Seven components are held open, not six.** 1, 2, 4, 8, 9, 10, 11 (the table in `SUMMARY.md` lists all seven).
3. **S06b_host_posix_integration is BLOCKED in the Windows master run** ("needs a Linux/POSIX host"). It is not a
   required stage of any component. Run on Linux it passes (9 tests, OK), so the BLOCKED is an environment limit,
   not a defect. It remains HOST_POSIX_EMULATION evidence: not QNX, not physical.
4. The Linux re-check of round 5b (no SDP) reproduced: hypervisor suites 62+12+55+18+13 OK (2 SDP-only tests
   skipped), 23 Godot headless suites OK (`headless_bridge_test` needs a live guest), 80 of 80 evidence bundles VERIFIED.
   Integrity VERIFIED is not execution on a QNX target.

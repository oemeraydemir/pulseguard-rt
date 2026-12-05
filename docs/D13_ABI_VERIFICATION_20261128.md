# D13 four-arm ABI verification — 2026-11-28

## What the protocol is (inspected)
`prt_four_arm_snapshot_t` / `_zone_t` / `_legacy_t` are COMPILER-NATIVE structs, no packing, no serializer, no byte-order conversion; sent as raw bytes with `MsgReply(&fa, sizeof fa)` between processes built by the same compiler/target. Contract = "same ABI on both sides", not a portable wire format. Cross-platform encoding = the bridge's JSON only. The heartbeat is a uint32 built by shifts/masks (layout-independent): seq 0-14, status 15-17, value 18-25, epoch 26-30, bit 31 reserved, max 0x7FFFFFFF. Unchanged.

## Host verification (HOST COMPILED, HOST TESTED)
Host: Ubuntu x86_64, GCC 13.3.0, little-endian, LP64. `src/prt_proto_abi_check.h` (opt-in, not included by production code) asserts at compile time: integer widths, sizes zone 88 / legacy 40 / snapshot 440, alignments 4/4/8, every field offset, lane_id[8]/cargo_id[6], PRT_FA_ERR_COHERENCE=21, PRT_FA_ERR_IDS=22, version 2, heartbeat shifts/masks/non-overlap/0x7FFFFFFF. Included by `tool/t_wire_format.c` (58/58 pass) and `tool/t_abi_report.c` (7/7 runtime checks: byte-copy round trip incl. id 0, heartbeat boundaries, reserved bit). Full report: `t_abi_report_host_output.txt` (deliverable dir).
Expected offsets are the natural-alignment consequence of the declared field order, not extra contract text. No packing directive was added.

## QNX target verification — BLOCKED
No QNX SDP / `qcc` in this environment. Nothing here is QNX evidence (not MinGW, not GCC host).
To complete: with an SDP installed and environment sourced, from the project root:
`qcc -V<variant> -Isrc -o t_abi_report tool/t_abi_report.c` (variants per target, e.g. x86_64 and aarch64le), run on the target, and diff its `sizeof/alignof/offset` lines against `t_abi_report_host_output.txt`; record `qcc -V` output, target arch, flags. Compile `tool/t_wire_format.c` the same way (its host shim is not needed on QNX). Producer/consumer test: run `prt_cell` and the bridge on the target and compare a captured 440-byte reply.

## Unresolved ABI risks
1. Offsets/alignment on QNX (x86_64, aarch64) unverified; 32-bit targets would change uint64 alignment inside the snapshot (size would stay 440 only by coincidence of offsets — unverified).
2. Raw struct IPC across differing compilers/endianness is unsupported by design and unguarded except `struct_size`/`version`/`magic`.
3. `struct_size` alone does not prove offsets; the opt-in asserts only protect builds that include them.

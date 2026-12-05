#!/usr/bin/env bash
# run_resume_ack_convergence.sh — host-side wrapper (Windows Git Bash / Linux), same conventions as run_test_state_machine.sh.
# Builds the DEFAULT and the Option A (-DPRT_REASSERT_STOP_ON_REJECTED_RESET) safe_state_manager with qcc, builds virtual_cell + t_state_machine,
# deploys to the guest, runs tool/guest_run_resume_ack_convergence.sh and copies the logs back to $OUT.  Exit code = guest verdict.
# NOT run in the session that wrote it (no QNX SDP / guest there): its first execution is the evidence.
set -u
QNX_BASE="${QNX_BASE:-$HOME/qnx800}"
QNX_HOST="${QNX_BASE}/host/win64/x86_64"; QNX_TARGET="${QNX_BASE}/target/qnx"; QNX_CONFIGURATION="${QNX_CONFIGURATION:-$HOME/.qnx}"
GUEST="${GUEST:-root@192.168.56.103}"; SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; OUT="${OUT:-$ROOT/audit/RESUME_ACK_CONVERGENCE_RUN_$(date +%Y%m%dT%H%M%S)}"
# Pin the POSIX mkdir BEFORE the QNX host tools are prepended to PATH.  Their
# native mkdir.exe does not understand MSYS /c/... paths; the old ordering made
# qcc fail with "cannot open output file ... No such file or directory" even
# though mkdir returned 0 (same defect class fixed in run_rt_component4.sh).
POSIX_MKDIR="$(command -v mkdir)"
export QNX_HOST QNX_TARGET QNX_CONFIGURATION
if command -v cygpath >/dev/null 2>&1; then export PATH="$(cygpath -u "${QNX_HOST}/usr/bin"):$PATH"; else export PATH="${QNX_HOST}/usr/bin:$PATH"; fi
SSHOPTS="-i $SSH_KEY -o StrictHostKeyChecking=no"; BLD="$ROOT/build/resume_ack_convergence"
probe_ok=0
for attempt in 1 2 3; do
  "$POSIX_MKDIR" -p "$BLD" "$OUT" 2>/dev/null || continue
  if : > "$BLD/.visibility_probe" 2>/dev/null && : > "$OUT/.visibility_probe" 2>/dev/null; then probe_ok=1; break; fi
done
[ "$probe_ok" = 1 ] || { echo "OUTPUT DIRECTORY FAILED: $BLD / $OUT"; exit 1; }
FLAGS="-O2 -Wall -Wextra"
b() { echo "build: $*"; qcc $FLAGS "$@" || { echo "BUILD FAILED: $*"; exit 1; }; }
b -o "$BLD/safe_state_manager"      "$ROOT/src/safe_state_manager.c"
b -DPRT_REASSERT_STOP_ON_REJECTED_RESET -o "$BLD/safe_state_manager_optA" "$ROOT/src/safe_state_manager.c"
b -o "$BLD/virtual_cell"            "$ROOT/src/virtual_cell.c" -lsocket   # -P vplc backend uses BSD sockets on QNX
b -o "$BLD/t_state_machine"         "$ROOT/tool/t_state_machine.c"
{ echo "qcc: $(qcc --version 2>&1 | head -n 1)"; echo "flags: $FLAGS (+ -DPRT_REASSERT_STOP_ON_REJECTED_RESET for safe_state_manager_optA only)"
  for f in safe_state_manager safe_state_manager_optA virtual_cell t_state_machine; do echo "$(sha256sum "$BLD/$f" | cut -d' ' -f1)  $f"; done; } | tee "$OUT/BUILD_RECORD.txt"
ssh $SSHOPTS "$GUEST" 'slay -f virtual_cell 2>/dev/null; slay -f safe_state_manager 2>/dev/null; slay -f safe_state_manager_optA 2>/dev/null; rm -f /data/home/root/safe_state_manager /data/home/root/safe_state_manager_optA /data/home/root/virtual_cell /data/home/root/t_state_machine; true'
scp $SSHOPTS "$BLD/safe_state_manager" "$BLD/safe_state_manager_optA" "$BLD/virtual_cell" "$BLD/t_state_machine" "$ROOT/tool/guest_run_resume_ack_convergence.sh" "${GUEST}:/data/home/root/" || { echo "SCP FAILED"; exit 1; }
ssh $SSHOPTS "$GUEST" 'chmod +x /data/home/root/safe_state_manager /data/home/root/safe_state_manager_optA /data/home/root/virtual_cell /data/home/root/t_state_machine /data/home/root/guest_run_resume_ack_convergence.sh' || exit 1
ssh $SSHOPTS "$GUEST" 'sh /data/home/root/guest_run_resume_ack_convergence.sh' | tee "$OUT/guest_run.txt"; RC=${PIPESTATUS[0]}
for L in default optA; do for K in mgr cell drv; do scp $SSHOPTS "${GUEST}:/tmp/ra_${L}_${K}.log" "$OUT/" 2>/dev/null; done; done
echo "guest exit=$RC ; logs in $OUT"; exit $RC

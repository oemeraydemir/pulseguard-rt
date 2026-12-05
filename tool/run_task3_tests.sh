#!/bin/bash
# run_task3_tests.sh — host wrapper: verified cross-built binaries + run the Virtual PLC integration
# suite on the QNX guest (reuses run_task2 conventions).
#
# DEPLOY INTEGRITY (2026-12-02): no longer compiles into src/ and no longer deploys src/<proc>.
# Artifacts come from tool/deploy_artifacts.py (identity + hash verified) and the script aborts if no
# verified build of this source tree exists.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GUEST="${GUEST:-root@192.168.56.103}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
SSHOPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=no -o ConnectTimeout=15)

cd "$ROOT"
. "$ROOT/tool/deploy_env.sh"

echo "== [host] building the test harness (not a deployed process) =="
qcc -O2 -Wall -Wextra -o "$DEPLOY_BIN/tools/t_cell_ack" "$ROOT/tool/t_cell_ack.c" \
    || { echo "BUILD FAILED: t_cell_ack"; exit 1; }

# Stop any leftover cell/manager processes and remove stale deployed binaries so
# scp can replace them (a running ELF is still mapped and cannot be overwritten).
ssh "${SSHOPTS[@]}" "$GUEST" \
    "for p in \$(pidin | grep -iE 'virtual_cell|safe_state_manager|t_cell_ack' | awk '{print \$1}' | sort -u); do kill -9 \$p 2>/dev/null; done; \
     sleep 1; rm -f /data/home/root/virtual_cell /data/home/root/safe_state_manager \
     /data/home/root/t_cell_ack /data/home/root/guest_run_task3_tests.sh; true"

echo "== [deploy] build $DEPLOY_STAMP -> $GUEST (manifest $DEPLOY_MANIFEST) =="
scp "${SSHOPTS[@]}" "$DEPLOY_BIN/safe_state_manager" "$DEPLOY_BIN/virtual_cell" \
    "$DEPLOY_BIN/tools/t_cell_ack" "$ROOT/tool/guest_run_task3_tests.sh" \
    "$GUEST":/data/home/root/

ssh "${SSHOPTS[@]}" "$GUEST" \
    "chmod +x /data/home/root/guest_run_task3_tests.sh \
     /data/home/root/safe_state_manager /data/home/root/virtual_cell \
     /data/home/root/t_cell_ack && cd /data/home/root && ./guest_run_task3_tests.sh"

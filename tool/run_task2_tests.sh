#!/bin/bash
# run_task2_tests.sh — host wrapper: verified cross-built binaries + run on the QNX guest.
#
# DEPLOY INTEGRITY (2026-12-02): this wrapper used to run
#     qcc -o src/safe_state_manager src/safe_state_manager.c
# and then scp `src/safe_state_manager` — i.e. it compiled the protective authority INTO the source
# directory and deployed whatever happened to be there, with no stamp, no build identity and no hash.
# It also hardcoded REPO to a different tree (IHK/QNX/pulseguard-rt).  Both are fixed:
#   * ROOT is derived from this script's location;
#   * the five binaries come from tool/deploy_artifacts.py (BUILD_IDENTITY.json must match the
#     current src/ tree, every binary hash-verified, staged copies re-hashed);
#   * no build output and no fallback -> the script aborts before connecting to anything.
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

echo "== [deploy] build $DEPLOY_STAMP -> $GUEST (manifest $DEPLOY_MANIFEST) =="
scp "${SSHOPTS[@]}" "$DEPLOY_BIN/safe_state_manager" "$DEPLOY_BIN/virtual_cell" \
    "$DEPLOY_BIN/tools/t_cell_ack" "$ROOT/tool/guest_run_task2_tests.sh" \
    "$GUEST":/data/home/root/

ssh "${SSHOPTS[@]}" "$GUEST" \
    "chmod +x /data/home/root/guest_run_task2_tests.sh \
     /data/home/root/safe_state_manager /data/home/root/virtual_cell \
     /data/home/root/t_cell_ack && cd /data/home/root && ./guest_run_task2_tests.sh"

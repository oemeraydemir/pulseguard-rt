#!/usr/bin/env bash
# run_test_state_machine.sh — host-side wrapper (Windows Git Bash / Linux).
# ============================================================================
# Sprint 1.5.1: build + deploy + run the state-machine ordering tests on the
# QNX guest.  Builds the safe_state_manager and the t_state_machine driver,
# transfers them (plus the guest runner) and executes the guest runner.
# ============================================================================

set -u

# ---- configuration -------------------------------------------------------------
QNX_BASE="${QNX_BASE:-$HOME/qnx800}"
QNX_HOST="${QNX_BASE}/host/win64/x86_64"
QNX_TARGET="${QNX_BASE}/target/qnx"
QNX_CONFIGURATION="${QNX_CONFIGURATION:-$HOME/.qnx}"
GUEST="${GUEST:-root@192.168.56.103}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export QNX_HOST QNX_TARGET QNX_CONFIGURATION
if command -v cygpath >/dev/null 2>&1; then
  export PATH="$(cygpath -u "${QNX_HOST}/usr/bin"):$PATH"
else
  export PATH="${QNX_HOST}/usr/bin:$PATH"
fi
SSHOPTS="-i $SSH_KEY -o StrictHostKeyChecking=no"

# DEPLOY INTEGRITY (2026-12-02): this wrapper used to compile safe_state_manager straight into
# src/ and deploy that file.  The protective authority now comes from the identity-verified build
# staged by tool/deploy_artifacts.py; no verified build means no deployment.
echo "== resolving the verified build (no src/ fallback) =="
. "$ROOT/tool/deploy_env.sh"

echo "== building the state-machine test driver (not a deployed process) =="
qcc -O2 -Wall -Wextra -o "$DEPLOY_BIN/tools/t_state_machine" "$ROOT/tool/t_state_machine.c" || { echo "BUILD FAILED: t_state_machine"; exit 1; }
echo "OK: built (deploying build $DEPLOY_STAMP)."

echo "== deploying to guest $GUEST =="
scp $SSHOPTS "$DEPLOY_BIN/safe_state_manager" "$DEPLOY_BIN/tools/t_state_machine" \
    "$ROOT/tool/guest_test_state_machine.sh" \
    "${GUEST}:/data/home/root/" || { echo "SCP FAILED"; exit 1; }
ssh $SSHOPTS "$GUEST" "chmod +x /data/home/root/safe_state_manager /data/home/root/t_state_machine /data/home/root/guest_test_state_machine.sh" || exit 1

echo "== running state-machine tests on guest =="
ssh $SSHOPTS "$GUEST" "sh /data/home/root/guest_test_state_machine.sh"
echo "== test driver exit=$? =="

#!/usr/bin/env bash
# deploy_env.sh — shared deploy preflight for the legacy host wrappers.
# ============================================================================
# SOURCE this file, do not execute it:
#
#   ROOT="$(cd "$(dirname "$0")/.." && pwd)"
#   . "$ROOT/tool/deploy_env.sh"        # sets DEPLOY_BIN, DEPLOY_MANIFEST, DEPLOY_STAMP
#
# What it guarantees before any `scp` happens:
#   1. ROOT is derived from the caller's script location, never hardcoded.  Four wrappers used to
#      hardcode `<repo>` — a DIFFERENT tree — so they built and
#      deployed from the wrong sources no matter what this tree contained.
#   2. A build is selected through tool/deploy_artifacts.py: BUILD_IDENTITY.json must match the
#      current src/ tree and every binary must hash-verify.  If no build qualifies, the script
#      BUILDS ONCE (tool/build_qnx_all.sh) and re-selects.  If it still does not qualify, it exits
#      non-zero.  It never falls back to `src/<proc>`.
#   3. The five binaries are copied into $DEPLOY_BIN and re-hashed there; $DEPLOY_MANIFEST records
#      the exact path + SHA-256 of every deployed file.
#
# Exit codes: 0 ready, 1 no verified build / staging failure, 2 build failed.
set -u

: "${ROOT:?deploy_env.sh: ROOT must be set by the caller before sourcing}"

QNX_BASE="${QNX_BASE:-$HOME/qnx800}"
QNX_HOST="${QNX_HOST:-${QNX_BASE}/host/win64/x86_64}"
QNX_TARGET="${QNX_TARGET:-${QNX_BASE}/target/qnx}"
QNX_CONFIGURATION="${QNX_CONFIGURATION:-$HOME/.qnx}"
export QNX_HOST QNX_TARGET QNX_CONFIGURATION
if command -v cygpath >/dev/null 2>&1; then
  export PATH="$(cygpath -u "${QNX_HOST}/usr/bin"):$PATH"
else
  export PATH="${QNX_HOST}/usr/bin:$PATH"
fi

PY="${PYTHON:-python}"
command -v "$PY" >/dev/null 2>&1 || PY=python3
DEPLOY_BIN="${DEPLOY_BIN:-$ROOT/build/deploy/staged}"
DEPLOY_MANIFEST="$DEPLOY_BIN/DEPLOY_MANIFEST.json"

select_once() {
  "$PY" "$ROOT/tool/deploy_artifacts.py" select --root "$ROOT" --arch "${ARCH:-x86_64}" \
        --stage "$DEPLOY_BIN" --manifest "$DEPLOY_MANIFEST"
}

echo "== [deploy-env] verifying build artifacts (no src/ fallback) =="
if ! select_once; then
  echo "== [deploy-env] no verified build matches this source tree; building once ==" >&2
  bash "$ROOT/tool/build_qnx_all.sh" >/dev/null 2>&1 || { echo "BUILD FAILED: tool/build_qnx_all.sh" >&2; exit 2; }
  if ! select_once; then
    echo "DEPLOY ABORTED: still no verified build for this source tree." >&2
    echo "Refusing to fall back to a prebuilt binary in src/.  Run tool/build_qnx_all.sh and check its output." >&2
    exit 1
  fi
fi

[ -f "$DEPLOY_MANIFEST" ] || { echo "DEPLOY ABORTED: $DEPLOY_MANIFEST missing" >&2; exit 1; }
DEPLOY_STAMP="$("$PY" - "$DEPLOY_MANIFEST" <<'PYEOF'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
print("%s %s" % (m.get("stamp"), m.get("identity_sha256", "")[:16]))
PYEOF
)"
export DEPLOY_BIN DEPLOY_MANIFEST DEPLOY_STAMP
mkdir -p "$DEPLOY_BIN/tools"
echo "== [deploy-env] deploying from $DEPLOY_BIN (build $DEPLOY_STAMP) =="

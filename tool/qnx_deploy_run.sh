#!/usr/bin/env bash
# qnx_deploy_run.sh  —  HOST-side deploy + lifecycle run for the five QNX
# processes, using the EXISTING connection configured in
# config/pulseguard/targets.json ("qnx-qemu" target).  It deliberately does NOT
# hard-code any host/IP/key: all connection details are read from targets.json.
# ============================================================================
# Behaviour:
#   * ARCH-gate: if the target is not marked authorized_isolated=true, the
#     script REFUSES to connect and prints a BLOCKED reason (exit 42).  This
#     mirrors the pgrt probe gate and is never weakened.
#   * Architecture maps to the correct binary directory (build/qnx-cross/<ARCH>)
#     which was built with the matching qcc variant.  Only the five intended
#     binaries + the guest runner are deployed.  If any intended binary is
#     missing, the deploy ABORTS before any connection (exit 1).
#   * Runs the guest lifecycle via SSH and pulls raw guest logs back into a NEW
#     unique local results directory.  Log collection is reported as complete /
#     partial / missing — never silently assumed.
#   * A non-zero guest exit, or a deploy failure, stops the procedure and is
#     never reported as a successful execution.
#
# Usage:
#   bash tool/qnx_deploy_run.sh [BUILD_DIR] [DURATION]
#     BUILD_DIR   local dir containing the five QNX binaries.  Default: the
#                 build selected by tool/deploy_artifacts.py, i.e. the newest
#                 build under build/qnx-cross/<ARCH> whose BUILD_IDENTITY.json
#                 matches the current src/ tree and whose binaries hash-verify.
#                 An explicitly given BUILD_DIR is verified with the same rules;
#                 there is no fallback to a prebuilt binary in src/.
#     DURATION    guest run duration in whole seconds (default 8).  An explicit
#                 positional argument wins; otherwise DURATION from the
#                 environment is honoured (needed by scenario runners).
#
# Environment:
#   ARCH           x86_64 (default) or aarch64le; selects the build subdir.
#   DURATION       guest run duration when no positional DURATION is given.
#                  Fix: the 10-step scenario passed DURATION=75 as an env var,
#                  but the old `${2:-8}` silently ran only 8 s.  The lifecycle
#                  then stopped rt_controller BEFORE the 12 s fault injection,
#                  which appeared as a false sensor_sim reconnect defect.
#   SENSOR_ARGS   extra args passed to the guest sensor_sim (optional).
#
# Exit codes:
#   0  success (guest lifecycle exit 0 AND logs collected)
#   42 target not authorized/isolated (BLOCKED; nothing executed)
#   1  configuration / deploy / run / pull failure
# ============================================================================
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGETS="$ROOT/config/pulseguard/targets.json"
TARGET_NAME="qnx-qemu"
ARCH="${ARCH:-x86_64}"
PROCS=(sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge)
CLOCK_HELPER="prt_rt_clock"
GUEST_RUNNER="$ROOT/tool/guest_qnx_run_5proc.sh"

if [ ! -f "$TARGETS" ]; then
  echo "error: targets config not found: $TARGETS" >&2
  exit 1
fi

# ---- read the target block from targets.json (python) ----------------------
# NOTE: fields are joined with a printable sentinel (|) and `read` is given
# IFS='|' explicitly.  With the DEFAULT IFS, a tab is IFS *whitespace*, so a run
# of tabs collapses into ONE separator and an empty middle field (port is unset
# for this target) silently shifted every following field left — DEPLOY_DIR
# landed in T_PORT ("Bad port '/data/home/root'").  A non-whitespace IFS does
# NOT collapse: "a||b" yields an EMPTY second field, which is what we want.
# The sentinel is stripped from each value beforehand so a value can never
# contain the delimiter itself.
IFS='|' read -r AUTH_ISOLATED T_HOST T_USER T_KEY T_PORT DEPLOY_DIR <<EOF
$(python3 - "$TARGETS" "$TARGET_NAME" <<'PY'
import json, sys
t = json.load(open(sys.argv[1], encoding="utf-8"))["targets"].get(sys.argv[2], {})
c = t.get("connection", {})
d = t.get("deploy", {})
def f(v):
    return str(v).replace("|", "")   # sentinel must not appear inside a value
print(
    "|".join((
        "true" if t.get("authorized_isolated") is True else "false",
        f(c.get("host", "")), f(c.get("user", "")), f(c.get("key", "")),
        f(c.get("port", "")), f(d.get("dir", "")),
    ))
)
PY
)
EOF

if [ "$AUTH_ISOLATED" != "true" ]; then
  echo "BLOCKED: target '$TARGET_NAME' is not marked authorized_isolated=true."
  echo "The tool does not connect. To authorize, set authorized_isolated=true in"
  echo "config/pulseguard/targets.json ONLY under explicit owner approval."
  exit 42
fi
if [ -z "$T_HOST" ] || [ -z "$T_USER" ]; then
  echo "error: target '$TARGET_NAME' connection is incomplete in $TARGETS" >&2
  exit 1
fi
case "$ARCH" in
  x86_64|aarch64le) : ;;
  *) echo "error: unsupported ARCH '$ARCH' (x86_64 or aarch64le)" >&2; exit 1 ;;
esac

# ---- resolve the local build dir for the selected ARCH ----------------------
# Selection goes through tool/deploy_artifacts.py, which requires BUILD_IDENTITY.json to match the
# CURRENT src/ tree and every binary to hash-verify.  The previous default (`ls -1dt | head -1`)
# picked whichever directory was touched last — which can be a build made from older sources, or a
# literal stamp like LIVE_FIX_20261128.  There is NO fallback to a prebuilt binary in src/.
BUILD_DIR="${1:-}"
PY="${PYTHON:-python}"
command -v "$PY" >/dev/null 2>&1 || PY=python3
if [ -z "$BUILD_DIR" ]; then
  BUILD_DIR="$("$PY" "$ROOT/tool/deploy_artifacts.py" select --root "$ROOT" --arch "$ARCH" --print-path 2>/dev/null)" || BUILD_DIR=""
  if [ -z "$BUILD_DIR" ]; then
    echo "error: no identity-verified build for ARCH=$ARCH — refusing to deploy." >&2
    "$PY" "$ROOT/tool/deploy_artifacts.py" select --root "$ROOT" --arch "$ARCH" >&2 || true
    echo "No deployment attempted (nothing connected).  Run tool/build_qnx_all.sh first." >&2
    exit 1
  fi
fi
if [ -z "$BUILD_DIR" ] || [ ! -d "$BUILD_DIR" ]; then
  echo "error: no build dir for ARCH=$ARCH (set BUILD_DIR or run tool/build_qnx_all.sh)" >&2
  exit 1
fi
STAMP="$(basename "$BUILD_DIR")"
DURATION="${2:-${DURATION:-8}}"

# ---- fail fast: every intended binary must exist locally ---------------------
MISSING=""
for p in "${PROCS[@]}"; do
  [ -f "$BUILD_DIR/$p" ] && [ -s "$BUILD_DIR/$p" ] || MISSING="$MISSING $p"
done
# The clock helper is optional for LIFECYCLE operation but required for the
# guest to emit target-monotonic timestamps; if it is absent in the build dir,
# the run proceeds and the guest observations will record null timestamps.
if [ -f "$BUILD_DIR/$CLOCK_HELPER" ] && [ -s "$BUILD_DIR/$CLOCK_HELPER" ]; then
  HAVE_CLOCK_HELPER=1
else
  HAVE_CLOCK_HELPER=0
  echo "note: $CLOCK_HELPER not found in $BUILD_DIR; guest observations will have null target timestamps" >&2
fi
if [ -n "$MISSING" ]; then
  echo "error: ARCH=$ARCH binary dir $BUILD_DIR is missing/empty:$MISSING" >&2
  echo "No deployment attempted (nothing connected)." >&2
  exit 1
fi
[ -f "$GUEST_RUNNER" ] || { echo "error: guest runner missing: $GUEST_RUNNER" >&2; exit 1; }

# ---- ssh/scp options from the configured connection -------------------------
SSHOPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
if [ -n "$T_KEY" ]; then SSHOPTS+=(-i "$T_KEY"); fi
if [ -n "$T_PORT" ]; then SSHOPTS+=(-p "$T_PORT"); fi
SSHDEST="${T_USER}@${T_HOST}"

# ---- local results dir (unique per run) -------------------------------------
RESULTS="$ROOT/build/deploy/$ARCH/$STAMP/$(date +%Y%m%dT%H%M)"
mkdir -p "$RESULTS" || { echo "error: cannot create results dir $RESULTS" >&2; exit 1; }

echo "== [deploy] target=$TARGET_NAME host=$T_HOST user=$T_USER (ARCH=$ARCH)"
echo "== [deploy] binary dir=$BUILD_DIR (stamp=$STAMP)"
echo "== [deploy] remote dir=${DEPLOY_DIR:-/data/home/root} (results -> $RESULTS)"

# ---- artifact verification + deploy manifest (fail closed) ------------------
# An explicitly passed BUILD_DIR is verified exactly like a selected one: --build-dir is not a way
# to bypass the identity check.  The manifest records the exact path + SHA-256 of every file that is
# about to leave this host.
MANIFEST="$RESULTS/deploy_manifest.json"
if ! "$PY" "$ROOT/tool/deploy_artifacts.py" select --root "$ROOT" --arch "$ARCH" \
        --build-dir "$BUILD_DIR" --manifest "$MANIFEST" >/dev/null; then
  echo "error: build dir $BUILD_DIR failed artifact verification — nothing deployed." >&2
  "$PY" "$ROOT/tool/deploy_artifacts.py" select --root "$ROOT" --arch "$ARCH" --build-dir "$BUILD_DIR" >&2 || true
  exit 1
fi
echo "== [deploy] artifacts verified; manifest -> $MANIFEST"

# ---- deploy the five binaries + guest runner --------------------------------
REMOTE_DIR="${DEPLOY_DIR:-/data/home/root}"
ssh "${SSHOPTS[@]}" "$SSHDEST" "mkdir -p $REMOTE_DIR" || { echo "error: ssh mkdir failed"; exit 1; }
SCP_FILES=()
for p in "${PROCS[@]}"; do SCP_FILES+=("$BUILD_DIR/$p"); done
SCP_FILES+=("$GUEST_RUNNER")
if [ "$HAVE_CLOCK_HELPER" -eq 1 ]; then SCP_FILES+=("$BUILD_DIR/$CLOCK_HELPER"); fi
scp "${SSHOPTS[@]}" "${SCP_FILES[@]}" "${SSHDEST}:${REMOTE_DIR}/" || { echo "error: scp failed"; exit 1; }
# chmod ONLY what was actually transferred.  The clock helper is optional (see HAVE_CLOCK_HELPER above), but the command
# previously named it unconditionally: when the helper was absent, `chmod +x` failed on the missing path, the `||` branch
# fired, and the deploy aborted with "error: chmod failed" - AFTER a fully successful transfer, and with all five product
# binaries already in place.  The stage then reported FAIL and every stage after it was SKIPPED (S11 onward), which turned
# an optional-artifact absence into a false failure of components 3, 5, 7, 9 and 11.  "chmod failed" must mean a real
# permission problem, not "this run has no clock helper".
CHMOD_TARGETS="$REMOTE_DIR/guest_qnx_run_5proc.sh ${PROCS[@]/#/$REMOTE_DIR/}"
if [ "$HAVE_CLOCK_HELPER" -eq 1 ]; then CHMOD_TARGETS="$CHMOD_TARGETS $REMOTE_DIR/$CLOCK_HELPER"; fi
ssh "${SSHOPTS[@]}" "$SSHDEST" "chmod +x $CHMOD_TARGETS" \
  || { echo "error: chmod failed"; exit 1; }
echo "== [deploy] deployed 5 binaries + guest runner (+ clock helper) to $REMOTE_DIR"

# ---- PREPARE_ONLY: stop after the transfer ----------------------------------
# S09 (deployment preparation) uses this mode: it must be able to prove artifact selection, manifest
# and transfer WITHOUT also claiming that the processes started.  Startup is S10's evidence.
if [ "${PREPARE_ONLY:-0}" = "1" ]; then
  echo "== [deploy] PREPARE_ONLY=1: transfer complete, guest lifecycle NOT started"
  echo "PREPARE_OK stamp=$STAMP build=$BUILD_DIR manifest=$MANIFEST remote=$REMOTE_DIR"
  exit 0
fi

# ---- run the guest lifecycle ------------------------------------------------
# A build stamp alone is NOT a run identity: two runs of the same verified
# build reused this directory, so append-mode observation files mixed sessions
# and console logs were overwritten (found 2026-12-02 in the 10-step scenario).
# One invocation must produce one isolated raw-record directory.
REMOTE_RUN_DIR="$REMOTE_DIR/qnx5_logs_${ARCH}_${STAMP}_$(date +%Y%m%dT%H%M%S)"
echo "== [run] executing guest lifecycle (${DURATION}s, ARCH=$ARCH) =="
ssh "${SSHOPTS[@]}" "$SSHDEST" \
  "cd $REMOTE_DIR && RUN_DIR=$REMOTE_RUN_DIR DURATION=$DURATION SENSOR_ARGS='${SENSOR_ARGS:-}' sh ./guest_qnx_run_5proc.sh" \
  | tee "$RESULTS/guest_run.console.txt"
RC=${PIPESTATUS[0]}

# ---- pull the raw guest logs back -------------------------------------------
echo "== [run] collecting guest logs -> $RESULTS =="
COLLECTED=0
for p in safe_state_manager virtual_cell rt_controller sensor_sim telemetry_bridge; do
  if scp "${SSHOPTS[@]}" "${SSHDEST}:${REMOTE_RUN_DIR}/$p.log" "$RESULTS/" 2>/dev/null \
       && [ -s "$RESULTS/$p.log" ]; then
    COLLECTED=$((COLLECTED+1))
    echo "  collected $p.log ($(wc -l < "$RESULTS/$p.log") lines)"
  else
    echo "  MISSING $p.log"
  fi
done
if [ -s "$RESULTS/guest_run.console.txt" ]; then
  echo "  console transcript saved (guest_run.console.txt)"
fi
# Pull the guest's structured observations (if the guest emitted them).
if scp "${SSHOPTS[@]}" "${SSHDEST}:${REMOTE_RUN_DIR}/lifecycle.observations.jsonl" "$RESULTS/" 2>/dev/null \
     && [ -s "$RESULTS/lifecycle.observations.jsonl" ]; then
  echo "  guest structured observations saved (lifecycle.observations.jsonl)"
fi

# Pull the manager's structured command/ACK episode observations (written BY the manager about itself; never parsed from logs).
if scp "${SSHOPTS[@]}" "${SSHDEST}:${REMOTE_RUN_DIR}/manager.observations.jsonl" "$RESULTS/" 2>/dev/null \
     && [ -s "$RESULTS/manager.observations.jsonl" ]; then
  echo "  manager structured observations saved (manager.observations.jsonl)"
fi

# Pull the controller's structured fault/heartbeat observations (written BY the controller about itself; never parsed from logs).
if scp "${SSHOPTS[@]}" "${SSHDEST}:${REMOTE_RUN_DIR}/controller.observations.jsonl" "$RESULTS/" 2>/dev/null \
     && [ -s "$RESULTS/controller.observations.jsonl" ]; then
  echo "  controller structured observations saved (controller.observations.jsonl)"
fi

# Pull the virtual cell's structured PLC-adapter observations (written BY the cell about itself; never parsed from logs).
if scp "${SSHOPTS[@]}" "${SSHDEST}:${REMOTE_RUN_DIR}/cell.observations.jsonl" "$RESULTS/" 2>/dev/null \
     && [ -s "$RESULTS/cell.observations.jsonl" ]; then
  echo "  cell structured observations saved (cell.observations.jsonl)"
fi

# ---- host-side structured observation: record collection facts (metadata; not evidence) ----
python3 - "$RESULTS" <<'PY'
import datetime, hashlib, json, os, sys
res = sys.argv[1]
procs = ["safe_state_manager", "virtual_cell", "rt_controller", "sensor_sim", "telemetry_bridge"]
recs = []
for p in procs:
    f = os.path.join(res, p + ".log")
    exists = os.path.isfile(f)
    digest = ""
    if exists:
        h = hashlib.sha256()
        with open(f, "rb") as fh:
            for b in iter(lambda: fh.read(1 << 20), b""):
                h.update(b)
        digest = h.hexdigest()
    recs.append({"proc": p, "collected": exists,
                 "lines": (sum(1 for _ in open(f, encoding="utf-8", errors="replace")) if exists else 0),
                 "sha256": digest,
                 "size_bytes": (os.path.getsize(f) if exists else 0)})
# Also record the guest structured-observation file (if present) so the host
# adapter can verify it independently.
gj = os.path.join(res, "lifecycle.observations.jsonl")
if os.path.isfile(gj):
    h = hashlib.sha256()
    with open(gj, "rb") as fh:
        for b in iter(lambda: fh.read(1 << 20), b""):
            h.update(b)
    recs.append({"proc": "lifecycle.observations.jsonl", "collected": True,
                 "lines": sum(1 for _ in open(gj, encoding="utf-8", errors="replace")),
                 "sha256": h.hexdigest(),
                 "size_bytes": os.path.getsize(gj)})
cj = os.path.join(res, "cell.observations.jsonl")
if os.path.isfile(cj):
    h = hashlib.sha256()
    with open(cj, "rb") as fh:
        for b in iter(lambda: fh.read(1 << 20), b""):
            h.update(b)
    recs.append({"proc": "cell.observations.jsonl", "collected": True,
                 "lines": sum(1 for _ in open(cj, encoding="utf-8", errors="replace")),
                 "sha256": h.hexdigest(), "size_bytes": os.path.getsize(cj)})
meta = {"kind": "lifecycle_collection",
        "created_host_wall_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "expected": len(procs), "processes": recs}
with open(os.path.join(res, "collection.json"), "w", encoding="utf-8") as o:
    json.dump(meta, o, indent=2)
PY

echo "== [deploy] guest run exit=$RC; log collection: $COLLECTED/5 process logs =="

# ---- optional Hypervisor observations (PGRT_HV_COLLECTOR=none|fixture|<registered real collector>) ----------------
# Default (unset) = nothing.  'none' writes nothing (stage H0).  'fixture' is SYNTHETIC.  A real collector is refused
# while the deployment model has authorized_isolated=false.  This step contacts no target.
if [ -n "${PGRT_HV_COLLECTOR:-}" ]; then
  ( cd "$ROOT" && python3 tool/pulseguard.py hv-collect "$RESULTS" --collector "$PGRT_HV_COLLECTOR" ${PGRT_HV_FIXTURE:+--fixture "$PGRT_HV_FIXTURE"} ) \
    || echo "warning: hv-collect refused or failed; no Hypervisor observations recorded" >&2
fi

# ---- host-side pgrt v2 evidence bundle (NO target contact) ------------------------------------------------
# Built from whatever was collected, including INCOMPLETE runs (the bundle then says incomplete; it never turns
# an incomplete run into PASS).  The bundle is BLOCKED (no QNX_TARGET claim) unless an authenticated probe is
# supplied: PGRT_PROBE_FILE + PGRT_PROBE_KEY_FILE + PGRT_NONCE_LEDGER (see pgrt/probe_binding.py).  A Cockpit
# telemetry capture written to $PGRT_CAPTURE_DIR is imported when present.  Set PGRT_SKIP_BUNDLE=1 to skip.
if [ -z "${PGRT_SKIP_BUNDLE:-}" ]; then
  BUNDLE_ARGS=()
  if [ -n "${PGRT_CAPTURE_DIR:-}" ] && [ -f "$PGRT_CAPTURE_DIR/telemetry.capture.jsonl" ]; then
    BUNDLE_ARGS+=(--telemetry-capture "$PGRT_CAPTURE_DIR/telemetry.capture.jsonl")
  fi
  if [ -n "${PGRT_BUILD_IDENTITY:-}" ] && [ -f "$PGRT_BUILD_IDENTITY" ]; then
    BUNDLE_ARGS+=(--build-identity "$PGRT_BUILD_IDENTITY")
  fi
  if [ -n "${PGRT_PROBE_FILE:-}" ] && [ -n "${PGRT_PROBE_KEY_FILE:-}" ] && [ -n "${PGRT_NONCE_LEDGER:-}" ]; then
    BUNDLE_ARGS+=(--probe "$PGRT_PROBE_FILE" --probe-key-file "$PGRT_PROBE_KEY_FILE" --nonce-ledger "$PGRT_NONCE_LEDGER")
  fi
  echo "== [evidence] building pgrt v2 bundle from $RESULTS (host-side only) =="
  ( cd "$ROOT/tool" && python3 -m pgrt.lifecycle_bundle "$RESULTS" "$ROOT/evidence" ${BUNDLE_ARGS[@]+"${BUNDLE_ARGS[@]}"} ) \
    || echo "warning: pgrt bundle build FAILED; raw results are preserved in $RESULTS" >&2
fi
# ---- final lifecycle state, derived ONLY from the structured lifecycle JSONL (never from free-text logs) ----------
# complete | incomplete_endpoints | aborted_partial_start | interrupted | process_not_alive_observed | no_run_end | missing.
# "complete" means the harness reached its end with every endpoint attached and no process observed not alive; it is
# NOT readiness, health, or safety.  Anything else is reported INCOMPLETE and exits non-zero.
LIFECYCLE_JSONL="$RESULTS/lifecycle.observations.jsonl"
LIFECYCLE_STATE=missing
if [ -s "$LIFECYCLE_JSONL" ]; then
  LIFECYCLE_STATE=no_run_end
  for st in complete incomplete_endpoints aborted_partial_start interrupted; do
    if grep -q "\"event_type\":\"GUEST_RUN_END\".*\"result\":\"$st\"" "$LIFECYCLE_JSONL"; then LIFECYCLE_STATE=$st; fi
  done
  if [ "$LIFECYCLE_STATE" = complete ] && grep -q '"result":"not_alive"' "$LIFECYCLE_JSONL"; then
    LIFECYCLE_STATE=process_not_alive_observed
  fi
fi
echo "== [deploy] lifecycle final state (from lifecycle.observations.jsonl): $LIFECYCLE_STATE =="
if [ "$RC" -ne 0 ]; then
  echo "error: guest lifecycle exited non-zero ($RC); run is INCOMPLETE — not a successful run" >&2
  exit "$RC"
fi
if [ "$LIFECYCLE_STATE" != complete ]; then
  echo "error: lifecycle final state is '$LIFECYCLE_STATE'; run is INCOMPLETE — not a successful run" >&2
  exit 4
fi
if [ "$COLLECTED" -lt 5 ]; then
  echo "error: log collection INCOMPLETE ($COLLECTED/5). Results preserved for inspection." >&2
  exit 1
fi
echo "== [deploy] DONE (guest exit 0, lifecycle complete, 5/5 logs collected; raw logs preserved; NOT a readiness or safety claim) =="
exit 0

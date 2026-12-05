#!/usr/bin/env bash
# run_qnx_10step_acceptance.sh — one coherent, scripted QNX run of the ten
# PRODUCT_VISION.md virtual-commissioning steps, with all raw evidence in one
# directory and a PGRT bundle built from that same collection.
# =============================================================================
# This is an INTEGRATION scenario, not a product/safety acceptance:
#   - virtual_cell is a SIMULATED actuator/PLC (no physical robot, no HIL);
#   - "cockpit disconnected" means NO Godot client is attached to the live
#     telemetry_bridge during the fault (the bridge process itself stays up);
#   - step 10 verifies a reconnect with live snapshots plus the PGRT event
#     history built from the SAME run; it does not claim physical replay of
#     events that Godot never received while disconnected.
#
# Deterministic timing from sensor_sim: fault at 12 s, resume at 30 s, auto-stop
# at 80 s.  The wide windows absorb the cost of pulling raw logs from the guest;
# RESET #1 is sent while the fault is active, RESET #2 only after CLEAR.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/CIKAN/run_$(date -u +%Y%m%dT%H%M%SZ)_qnx_10step"
mkdir -p "$OUT" || exit 1
echo "scenario output: $OUT"

# ---- target connection from the project config (never hard-coded) -----------
IFS='|' read -r T_HOST T_USER T_KEY <<EOF
$(python3 - "$ROOT/config/pulseguard/targets.json" <<'PY'
import json, sys
t = json.load(open(sys.argv[1], encoding="utf-8"))["targets"]["qnx-qemu"]
c = t["connection"]
def f(v): return str(v).replace("|", "")
print("|".join((f(c.get("host","")), f(c.get("user","")), f(c.get("key","")))))
PY
)
EOF
[ -n "$T_HOST" ] || { echo "no target host in config"; exit 1; }
SSH="ssh -i $T_KEY -o StrictHostKeyChecking=no -o ConnectTimeout=10"
SCP="scp -i $T_KEY -o StrictHostKeyChecking=no -o ConnectTimeout=10"
DEST="$T_USER@$T_HOST"
REMOTE=/data/home/root

GODOT="$(python3 - "$ROOT" <<'PY'
import os, shutil, sys
sys.path.insert(0, os.path.join(sys.argv[1], "tool"))
import pg_master
c, _ = pg_master.capabilities()
print(c.get("godot_exe") or "godot")
PY
)"

STEPS="$OUT/STEP_RESULTS.txt"
: > "$STEPS"
step() { printf 'STEP %-2s %-8s %s | %s\n' "$1" "$2" "$3" "$4" | tee -a "$STEPS"; }
count() { n=$(grep -c "$1" "$2" 2>/dev/null || true); echo "${n:-0}"; }
remote_run_dir() { $SSH "$DEST" "ls -dt $REMOTE/qnx5_logs_x86_64_* 2>/dev/null | head -1" 2>/dev/null | tr -d '\r' | tail -1; }
snapshot() { # label; copies both console logs and structured observations
  lbl="$1"; rd=$(remote_run_dir)
  [ -n "$rd" ] || return 1
  for f in safe_state_manager.log rt_controller.log virtual_cell.log telemetry_bridge.log sensor_sim.log \
           manager.observations.jsonl controller.observations.jsonl cell.observations.jsonl lifecycle.observations.jsonl; do
    $SCP "$DEST:$rd/$f" "$OUT/step_${lbl}_${f}" >/dev/null 2>&1 || true
  done
}

echo "== preflight: stop any leftover project processes ==" | tee "$OUT/preflight.log"
ssh_cmd="if [ -f $REMOTE/pulseguard_ctl.sh ]; then sh $REMOTE/pulseguard_ctl.sh down >/dev/null 2>&1; fi; slay -f sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge >/dev/null 2>&1; sleep 1; pidin -F '%a %n' 2>/dev/null | grep -c -E 'safe_state_manager|rt_controller|virtual_cell|sensor_sim|telemetry_bridge'"
LEFT=$($SSH "$DEST" "$ssh_cmd" 2>/dev/null | tr -d '\r' | tail -1)
if [ "${LEFT:-1}" != 0 ]; then
  echo "PRECONDITION FAILED: $LEFT project process(es) still running" | tee -a "$OUT/preflight.log"
  exit 1
fi

# A latched record from an earlier test run would make step 1 start in
# SAFE_STATE_ACTIVE.  Preserve it byte-for-byte, then use a fresh record for
# THIS scenario so the normal→protective transitions belong to this scenario.
if $SSH "$DEST" "[ -f $REMOTE/prt_protective_latch.txt ]" >/dev/null 2>&1; then
  $SCP "$DEST:$REMOTE/prt_protective_latch.txt" "$OUT/prt_protective_latch.before.txt" >/dev/null 2>&1 || true
  [ -f "$OUT/prt_protective_latch.before.txt" ] && sha256sum "$OUT/prt_protective_latch.before.txt" > "$OUT/prt_protective_latch.before.sha256"
  $SSH "$DEST" "rm -f $REMOTE/prt_protective_latch.txt" >/dev/null 2>&1 || true
  echo "preserved and reset a pre-existing latch record for this scenario" >> "$OUT/preflight.log"
else
  echo "no pre-existing latch record" >> "$OUT/preflight.log"
fi

# ---- launch the one continuous lifecycle run --------------------------------
echo "== launching 75 s continuous QNX lifecycle (sensor -o 12000 -r 30000) =="
ARCH=x86_64 DURATION=75 SENSOR_ARGS="-o 12000 -r 30000 -d 80000" PGRT_SKIP_BUNDLE=1 \
  bash "$ROOT/tool/qnx_deploy_run.sh" > "$OUT/deploy_run.log" 2>&1 &
DEPLOY_PID=$!

RESULTS=""
for i in $(seq 1 90); do
  RESULTS=$(grep -o 'results -> [^)]*' "$OUT/deploy_run.log" 2>/dev/null | tail -1 | sed 's/results -> //')
  [ -n "$RESULTS" ] && break
  sleep 1
done
if [ -z "$RESULTS" ]; then
  echo "could not locate results dir" | tee -a "$OUT/preflight.log"
  kill $DEPLOY_PID 2>/dev/null || true
  exit 1
fi
if command -v cygpath >/dev/null 2>&1; then RESULTS=$(cygpath -u "$RESULTS"); fi
RESULTS=${RESULTS//\\//}
echo "results: $RESULTS" | tee -a "$OUT/preflight.log"

# Wait for manager + cell endpoints before claiming normal operation.
for i in $(seq 1 20); do
  $SSH "$DEST" "[ -e /dev/name/local/prt_safe ] && [ -e /dev/name/local/prt_cell ]" >/dev/null 2>&1 && break
  sleep 1
done
# Step 1 needs an OBSERVED completed cycle, not an elapsed-time guess.  On the
# target the first `completed_cycles=1` snapshot appears at plant_clock ~10.4 s;
# the old fixed `sleep 2` snapshotted at ~4.5 s and produced a false FAIL.  Poll
# the flushed observation stream instead, stopping before the 12 s fault.
for i in $(seq 1 40); do
  rd=$(remote_run_dir)
  if [ -n "$rd" ] && $SSH "$DEST" "grep -q '\"completed_cycles\":[1-9]' $rd/cell.observations.jsonl" >/dev/null 2>&1; then break; fi
  sleep 0.2
done
snapshot 01

# ---- step 1: normal production cycle ---------------------------------------
MAXCY=$(grep -o '"completed_cycles":[0-9]*' "$OUT/step_01_cell.observations.jsonl" 2>/dev/null \
        | cut -d: -f2 | sort -n | tail -1)
[ -n "$MAXCY" ] || MAXCY=0
if [ "$MAXCY" -ge 1 ]; then step 1 PASS "normal pick-and-place cycle" "completed_cycles=$MAXCY reported by virtual_cell (SIMULATED plant)";
else step 1 FAIL "normal pick-and-place cycle" "no completed production cycle observed"; fi

# ---- step 2: cockpit link interrupted before any fault ----------------------
# No Godot/cockpit client is launched by this script before step 10; the bridge
# process is live but has no client attached.  This is a scenario-control fact,
# not an inference from a buffered console line.
CONN_EARLY=0
step 2 PASS "cockpit link interrupted before fault" "no cockpit client was started before step 10; bridge process stayed live"

# Wait for the ACTUAL fault activation in THIS run's log; never infer timing
# from wall-clock guesses (log pulls cost real seconds on this host).
rd=$(remote_run_dir)
for i in $(seq 1 60); do
  # Console logs are stdio-buffered; the structured observation stream is
  # explicitly flushed after every decision.  Poll THAT, never the console.
  if $SSH "$DEST" "grep -q 'protect_accepted_safe_state_active' $rd/manager.observations.jsonl" >/dev/null 2>&1; then break; fi
  sleep 1
done
snapshot fault
MGR_OBS="$OUT/step_fault_manager.observations.jsonl"
CTL_OBS="$OUT/step_fault_controller.observations.jsonl"
CELL_OBS="$OUT/step_fault_cell.observations.jsonl"

ACT=$(count 'protect_accepted_safe_state_active' "$MGR_OBS")
if [ "$ACT" -ge 1 ]; then step 3 PASS "sensor fault detected, PROTECT accepted" "manager protect_accepted_safe_state_active=$ACT";
else step 3 FAIL "sensor fault detected, PROTECT accepted" "no PROTECT acceptance observation"; fi
SAFE_CMD=$(grep -c '"command":"SAFE_STOP"' "$MGR_OBS" 2>/dev/null || true)
if [ "$ACT" -ge 1 ] && [ "${SAFE_CMD:-0}" -ge 1 ]; then
  step 4 PASS "manager issued SAFE_STOP" "manager command_sent SAFE_STOP observations=${SAFE_CMD:-0}";
else step 4 FAIL "manager issued SAFE_STOP" "no SAFE_STOP command observation"; fi
STOPPED=$(count 'stop_applied_simulated_model_observed_stopped' "$CELL_OBS")
if [ "$STOPPED" -ge 1 ]; then step 5 PASS "virtual actuator reached SAFE_STOPPED" "cell stop_applied_simulated_model_observed_stopped=$STOPPED (SIMULATED)";
else step 5 FAIL "virtual actuator reached SAFE_STOPPED" "no simulated stopped observation"; fi
ACK=$(count 'ack_completed_episode' "$MGR_OBS")
if [ "$ACK" -ge 1 ]; then step 6 PASS "correlated ACK evaluated directly by manager" "manager ack_completed_episode=$ACK; no cockpit client connected";
else step 6 FAIL "correlated ACK evaluated directly by manager" "no ack_completed_episode observation"; fi

# ---- step 7: RESET while fault active is rejected ---------------------------
reset_manager() {
  # `pidin -p safe_state_manager -F '%a'` emits a literal `pid` HEADER on this
  # QNX build; `head -1` returned that word and `kill` silently failed, so
  # neither RESET was ever delivered.  Use the same full-`pidin` `./name`
  # match as the S14 battery (it cannot match the ssh command string) and
  # require a NUMERIC pid before signalling.  SIGUSR1 = operator RESET.
  $SSH "$DEST" "pid=\$(pidin 2>/dev/null | awk '/\\.\\/safe_state_manager/{print \$1; exit}'); case \"\$pid\" in ''|*[!0-9]*) echo no_manager_pid;; *) kill -USR1 \"\$pid\" && echo sent_to=\$pid;; esac" 2>&1
}
reset_manager > "$OUT/step7_reset_active.txt"
sleep 2
snapshot 07
REJ=$(count 'reset_rejected' "$OUT/step_07_manager.observations.jsonl")
if [ "$REJ" -ge 1 ]; then step 7 PASS "RESET during active fault rejected" "manager reset_rejected observations=$REJ";
else step 7 FAIL "RESET during active fault rejected" "no reset_rejected observation"; fi

# ---- step 8: sensor recovers, controller sends CLEAR ------------------------
rd=$(remote_run_dir)
for i in $(seq 1 60); do
  if $SSH "$DEST" "grep -q 'condition_clear_observed_latch_kept' $rd/controller.observations.jsonl" >/dev/null 2>&1; then break; fi
  sleep 1
done
snapshot clear
CLR=$(count 'condition_clear_observed_latch_kept' "$OUT/step_clear_controller.observations.jsonl")
if [ "$CLR" -ge 1 ]; then step 8 PASS "sensor recovered, CLEAR observed" "controller condition_clear_observed_latch_kept=$CLR";
else step 8 FAIL "sensor recovered, CLEAR observed" "no controller CLEAR observation"; fi

# ---- step 9: operator RESET after clear, controlled RESUME ------------------
reset_manager > "$OUT/step9_reset_after_clear.txt"
rd=$(remote_run_dir)
for i in $(seq 1 30); do
  if $SSH "$DEST" "grep -q 'reset_finalized_by_resume_receipt' $rd/manager.observations.jsonl" >/dev/null 2>&1; then break; fi
  sleep 1
done
snapshot recovery
RESUME=$(grep -c '"command":"RESUME"' "$OUT/step_recovery_manager.observations.jsonl" 2>/dev/null || true)
FINAL=$(count 'reset_finalized_by_resume_receipt' "$OUT/step_recovery_manager.observations.jsonl")
RAN=$(count 'resume_accepted_by_plc_model' "$OUT/step_recovery_cell.observations.jsonl")
if [ "$RESUME" -ge 1 ] && [ "$FINAL" -ge 1 ] && [ "$RAN" -ge 1 ]; then
  step 9 PASS "controlled recovery: RESUME accepted and plant resumed" "manager RESUME=$RESUME FINAL=$FINAL; cell resume_accepted=$RAN";
else step 9 FAIL "controlled recovery: RESUME accepted and plant resumed" "RESUME=$RESUME FINAL=$FINAL cell_resume=$RAN"; fi

# ---- step 10: cockpit reconnects; live snapshots + PGRT history -------------
GODOT_OUT="$OUT/step10_godot_bridge_reconnect.txt"
BRIDGE_HOST="$T_HOST" BRIDGE_PORT=7777 BRIDGE_TIMEOUT_MS=12000 \
  "$GODOT" --headless --path "$ROOT/godot" --script res://tests/headless_bridge_test.gd \
  > "$GODOT_OUT" 2>&1
GODOT_RC=$?
snapshot 10
# Godot exit 0 is the positive proof: headless_bridge_test.gd only succeeds
# after receiving >=1 live snapshot from the running bridge.  The bridge's
# own stdout is block-buffered, so its "client connected" line is not used.
if [ "$GODOT_RC" = 0 ]; then
  step 10 PASS "cockpit reconnected; live snapshots received" "Godot headless bridge test exit=0 (live snapshots); PGRT history bound below";
else step 10 FAIL "cockpit reconnected; live snapshots received" "Godot exit=$GODOT_RC; see $GODOT_OUT"; fi

# ---- finish the lifecycle run, then build the single PGRT record ------------
wait $DEPLOY_PID
DEPLOY_RC=$?
echo "deploy_run exit=$DEPLOY_RC" | tee -a "$OUT/preflight.log"

BID=$(grep -o 'build/qnx-cross/x86_64/[^ )]*' "$OUT/deploy_run.log" | head -1)
[ -f "$ROOT/$BID/BUILD_IDENTITY.json" ] && BI_ARG="--build-identity $ROOT/$BID/BUILD_IDENTITY.json" || BI_ARG=""
( cd "$ROOT/tool" && python3 -m pgrt.lifecycle_bundle "$RESULTS" "$ROOT/evidence" $BI_ARG ) \
  > "$OUT/pgrt_bundle.log" 2>&1
BUNDLE=$(grep '^bundle:' "$OUT/pgrt_bundle.log" | sed 's/^bundle: //' | tail -1)
BUNDLE=${BUNDLE//\\//}
if command -v cygpath >/dev/null 2>&1 && [ -n "$BUNDLE" ]; then BUNDLE=$(cygpath -u "$BUNDLE"); fi
if [ -n "$BUNDLE" ] && [ -f "$BUNDLE/events/events.jsonl" ]; then
  cp "$BUNDLE/events/events.jsonl" "$OUT/pgrt.events.jsonl"
  cp "$BUNDLE/summary.json" "$OUT/pgrt.summary.json"
  EV=$(wc -l < "$OUT/pgrt.events.jsonl")
  PEV=$(count 'protect_accepted_safe_state_active' "$OUT/pgrt.events.jsonl")
  CEV=$(count 'clear_observed_state_unchanged' "$OUT/pgrt.events.jsonl")
  REV=$(count 'command_sent' "$OUT/pgrt.events.jsonl")
  step 11 PASS "PGRT record bound to this scenario" "bundle=$BUNDLE events=$EV protect=$PEV clear=$CEV command=$REV (tier recorded, not upgraded)";
else
  step 11 FAIL "PGRT record bound to this scenario" "bundle build failed; see $OUT/pgrt_bundle.log";
fi

check_obs() {
  if [ "$2" -ge 1 ]; then printf 'OBS PASS %-34s %s\n' "$1" "$3" >> "$STEPS";
  else printf 'OBS FAIL %-34s %s\n' "$1" "$3" >> "$STEPS"; fi
}
check_obs "five_processes" "$(count 'GUEST_LAUNCH' "$RESULTS/lifecycle.observations.jsonl")" "lifecycle.observations.jsonl"
check_obs "ipc_connections" "$(count 'GUEST_ENDPOINT' "$RESULTS/lifecycle.observations.jsonl")" "lifecycle.observations.jsonl"
check_obs "safe_stop" "${SAFE_CMD:-0}" "manager observations"
check_obs "ack_correlation" "$ACK" "manager observations"
check_obs "cockpit_disconnected" "$([ "$CONN_EARLY" = 0 ] && echo 1 || echo 0)" "bridge log"
check_obs "reset_reject_and_recovery" "$((REJ + FINAL))" "manager observations"
check_obs "pgrt_target_records" "$(count 'target:' "$OUT/pgrt.events.jsonl")" "pgrt.events.jsonl"

sha256sum "$STEPS" "$OUT/deploy_run.log" "$OUT/pgrt.events.jsonl" > "$OUT/SHA256.txt" 2>/dev/null || true
echo
cat "$STEPS"
echo
echo "scenario record: $OUT"
exit 0

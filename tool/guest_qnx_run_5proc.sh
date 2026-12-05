#!/bin/sh
# guest_qnx_run_5proc.sh  —  runs ON the QNX guest (POSIX sh).
# ============================================================================
# Software-only startup/shutdown for ALL FIVE PulseGuard RT processes, in
# dependency-compatible order:
#
#   1. safe_state_manager  (safety authority, attaches 'prt_safe')
#   2. virtual_cell        (model, attaches 'prt_cell', opens 'prt_safe')
#   3. rt_controller       (watchdog, attaches 'prt_ctl', opens 'prt_safe')
#   4. sensor_sim          (opens 'prt_ctl' -> feeds the controller)
#   5. telemetry_bridge    (opens 'prt_safe' + 'prt_cell', reads state)
#
# This is a LIFECYCLE harness, NOT a supervisor, NOT an evidence collector.
# It does NOT retry crashed processes, does NOT enforce or claim any safe
# state, does NOT clear or recover safety faults, and does NOT resume
# operation after a fault.  It starts the five processes, lets them run for a
# fixed integer duration, then stops ONLY the processes it started.
#
# HONESTY NOTES
#   - Launching a process (shell background) does not prove it is ready.  No
#     IPC-level readiness protocol exists, so readiness is reported as
#     "LAUNCHED — READINESS NOT CONFIRMED" for every process.  The named
#     channels visible in /dev/name/local are listed as observable info only;
#     their presence is NOT treated as proof of readiness.
#   - Process termination (SIGTERM / slay) proves only that the process was
#     stopped.  It is NOT proof of SAFE_STOP, STOPPED, or
#     ZERO_MOTION_VERIFIED.  A successful SIGTERM is not proof that the
#     process exited; a successful forced termination (slay) is not proof that
#     the process is absent unless a later observation establishes it.
#   - Cleanup is scoped to the PIDs this invocation started.  Pre-existing
#     PulseGuard instances or unrelated processes are NOT terminated, and this
#     script does NOT claim cleanup is globally safe.  If a PID is not owned
#     by this invocation, it is left untouched.
#   - `kill -0` reports liveness only.  It is NOT an IPC-readiness signal and
#     is never treated as proof of readiness.
#
# STRUCTURED OBSERVATIONS (JSON Lines)
#   In addition to the human-readable log, this script appends to a SEPARATE,
#   distinctly-named structured file: $RUN_DIR/lifecycle.observations.jsonl.
#   A line is written ONLY when the corresponding observation actually occurs.
#   Every observation records a TARGET monotonic timestamp from the QNX-native
#   helper `prt_rt_clock` (CLOCK_MONOTONIC on the guest), the clock domain
#   ("target"), the observer provenance (harness:guest_qnx_run_5proc), a
#   per-run session id, and the event fact (process, PID, result).  Success is
#   never emitted before a result is known; a PID is never emitted when absent;
#   if the clock helper cannot run, the timestamp is emitted as null and the
#   observation still records its fact (no wall clock / host / invented value
#   is substituted).  These observations are lifecycle facts only; they never
#   imply SAFE_STOP / STOPPED / ACK / heartbeat / zero motion / recovery /
#   flow resumption / latency, and they are never parsed into safety or
#   protocol events.
#
# The QNX shell sleeps reliably in WHOLE seconds, so all delays are integers.
#
# Env (all optional):
#   RUN_DIR    directory for logs on the guest (default: $PWD/qnx5_logs)
#   DURATION   run seconds (default 8)
#   SENSOR_ARGS extra arguments passed to sensor_sim (default: none -> healthy)
# ============================================================================

RUN_DIR="${RUN_DIR:-$PWD/qnx5_logs}"
DURATION="${DURATION:-8}"
SENSOR_ARGS="${SENSOR_ARGS:-}"

mkdir -p "$RUN_DIR" || { echo "[lifecycle] ERROR: cannot create $RUN_DIR"; exit 1; }
cd /data/home/root || exit 1

SESSION_ID="guest-$$"
JSONL="$RUN_DIR/lifecycle.observations.jsonl"
SEQ=0

echo "[lifecycle] run_dir=$RUN_DIR duration=${DURATION}s session=$SESSION_ID"

SAFE_PID=""; CELL_PID=""; CTL_PID=""; SIM_PID=""; TELEM_PID=""
STOPPED=0

# ---- target monotonic clock (QNX-native helper) ------------------------------
# Calls ./prt_rt_clock (placed on the guest by the deploy step) and returns the
# CLOCK_MONOTONIC reading in ns, or nothing on any failure.  On failure the
# caller emits t_mono_ns:null and never substitutes another clock.
mono_now() {
    out=$(./prt_rt_clock 2>/dev/null)
    [ $? -eq 0 ] || { echo ""; return; }
    case "$out" in
        OK\ *) mono=${out#OK }; ;;
        *) mono="";;
    esac
    case "$mono" in
        ''|*[!0-9]*) echo ""; ;;
        *) echo "$mono"; ;;
    esac
}

# ---- structured JSONL emitter ------------------------------------------------
# emit <event_type> <process> <result> [pid]
# Builds one JSON object with correct escaping of the controlled string fields.
# Clock domain of this guest's timestamps.  Normally "target" (a single QNX guest).  When this guest runs as a VM
# under the QNX Hypervisor, set PGRT_VM_ID to the VM id from the deployment model: events then carry the GUEST
# domain bound to that vm_id (each guest has its own clock).  The id is validated before it is put into JSON.
if [ -n "${PGRT_VM_ID:-}" ]; then
    case "$PGRT_VM_ID" in
        *[!A-Za-z0-9_.-]*|[!A-Za-z0-9]*) echo "[lifecycle] invalid PGRT_VM_ID — refusing to start" >&2; exit 2 ;;
    esac
    CLOCKOBJ='{"source":"CLOCK_MONOTONIC","domain":"guest","vm_id":"'"$PGRT_VM_ID"'"}'
else
    CLOCKOBJ='{"source":"CLOCK_MONOTONIC","domain":"target"}'
fi
emit() {
    ev=$1; proc=$2; res=$3; pid=${4:-}; ex=${5:-}
    SEQ=$((SEQ+1))
    mono=$(mono_now)
    if [ -n "$mono" ]; then
        tm="\"t_mono_ns\":$mono"
    else
        tm="\"t_mono_ns\":null"
    fi
    if [ -n "$pid" ]; then
        pp="\"pid\":$pid"
    else
        pp="\"pid\":null"
    fi
    printf '{"seq":%d,"run_id":"%s","event_type":"%s","source":{"component":"harness:guest_qnx_run_5proc","tier":"QNX_TARGET"},"clock":%s,%s,"payload":{"process":"%s","result":"%s"%s},%s,"note":"guest-side lifecycle observation; does not imply readiness or safety"}\n' \
        "$SEQ" "$SESSION_ID" "$ev" "$CLOCKOBJ" "$tm" "$proc" "$res" "$ex" "$pp" >> "$JSONL"
}

# Kill only a PID this invocation recorded.  Empty PID => nothing to do.
# The first stop is a normal SIGTERM to the PID.  If the process still exists,
# it is force-slain by PID: QNX `slay` matches by process ID or name (see the
# installed SDP doc `.../neutrino.utilities/topic/s/slay.html`), so passing the
# numeric PID targets exactly that process.  We NEVER kill by process name, which
# could terminate another instance or an unrelated process.
kill_if_owned() {
    pid=$1; name=$2
    [ -n "$pid" ] || return 0
    if kill -TERM "$pid" 2>/dev/null; then
        emit GUEST_STOP_SIGTERM "$name" signal_sent "$pid"
    else
        emit GUEST_STOP_SIGTERM "$name" signal_failed "$pid"
    fi
    sleep 1
    if slay -f "$pid" 2>/dev/null; then
        emit GUEST_STOP_FORCE "$name" force_slain "$pid"
    else
        emit GUEST_STOP_FORCE "$name" force_failed "$pid"
    fi
}

stop_all() {
    [ "$STOPPED" -eq 1 ] && return 0
    STOPPED=1
    echo "[lifecycle] stopping processes started by this invocation (SIGTERM + slay by PID)"
    kill_if_owned "$SAFE_PID" safe_state_manager
    kill_if_owned "$CELL_PID" virtual_cell
    kill_if_owned "$CTL_PID" rt_controller
    kill_if_owned "$SIM_PID" sensor_sim
    kill_if_owned "$TELEM_PID" telemetry_bridge
    echo "[lifecycle] /dev/name/local after stop:"
    ls -1 /dev/name/local/ 2>/dev/null || echo "  (empty)"
    # Final presence check after the stop sequence.  kill -0 is liveness only;
    # this establishes that the PID is no longer present if and only if the
    # check fails.  It is NOT proof of any safe stop state.
    for pp in "$SAFE_PID:safe_state_manager" "$CELL_PID:virtual_cell" \
              "$CTL_PID:rt_controller" "$SIM_PID:sensor_sim" \
              "$TELEM_PID:telemetry_bridge"; do
        pid=${pp%%:*}; name=${pp#*:}
        [ -n "$pid" ] || continue
        if kill -0 "$pid" 2>/dev/null; then
            emit GUEST_STOP_FINAL "$name" still_present "$pid"
        else
            emit GUEST_STOP_FINAL "$name" not_present "$pid"
        fi
    done
}

# EXIT trap: run cleanup even on abnormal exit, but never twice (STOPPED guard).
cleanup_on_exit() {
    if [ "$STOPPED" -ne 1 ]; then
        echo "[lifecycle] exiting — cleaning up children of this invocation"
        stop_all
    fi
}

# Signal trap: one-shot.  Traps are cleared while cleaning so a second signal
# cannot re-enter cleanup (no recursion).  Exit 130 = 128 + SIGINT(2);
# SIGTERM/SIGHUP would be 143/129 under the same pattern.
interrupt() {
    trap - INT TERM HUP
    echo "[lifecycle] INTERRUPTED — cleaning up children of this invocation"
    stop_all
    emit GUEST_RUN_END run_5proc interrupted
    echo "[lifecycle] run INCOMPLETE (interrupted). Logs preserved in $RUN_DIR"
    exit 130
}
trap interrupt INT TERM HUP
trap cleanup_on_exit EXIT

# Report observable liveness shortly after launch.  kill -0 succeeds only if the
# PID exists; it is NOT an IPC-readiness signal.
status_of() {
    pid=$1; name=$2
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        echo "  $name: LAUNCHED — READINESS NOT CONFIRMED (pid $pid alive)"
        emit GUEST_LIVENESS "$name" alive "$pid"
    else
        echo "  $name: LAUNCHED — PROCESS NOT ALIVE (startup failure suspected)"
        emit GUEST_LIVENESS "$name" not_alive "$pid"
    fi
}

# ---- endpoint observation (attachment only) ---------------------------------
# wait_endpoint <endpoint> <owner-process> <owner-pid>: poll /dev/name/local/<endpoint> for up to ENDPOINT_WAIT_S
# seconds, stopping early if the owner PID is gone.  Emits GUEST_ENDPOINT present|absent.  A name being attached
# is an ATTACHMENT observation only: NOT readiness, NOT health, NOT proof the owner's logic is functioning.
ENDPOINT_WAIT_S=${ENDPOINT_WAIT_S:-5}
MISSING_ENDPOINTS=""
wait_endpoint() {
    ep=$1; owner=$2; opid=$3; waited=0
    while :; do
        if [ -e "/dev/name/local/$ep" ]; then
            emit GUEST_ENDPOINT "$owner" present "$opid" ",\"endpoint\":\"$ep\""
            return 0
        fi
        kill -0 "$opid" 2>/dev/null || break
        [ "$waited" -ge "$ENDPOINT_WAIT_S" ] && break
        sleep 1; waited=$((waited+1))
    done
    emit GUEST_ENDPOINT "$owner" absent "$opid" ",\"endpoint\":\"$ep\""
    MISSING_ENDPOINTS="$MISSING_ENDPOINTS $ep"
    return 1
}

# Run-time death observation.  Observation ONLY: a dead process is recorded once as not_alive; NOTHING is restarted
# automatically (restarting a protective-path process is an authorized operator action, never a script reflex, and
# a restart is not evidence that the industrial process is safe).
DEAD_LIST=""
watch_pid() {
    wpid=$1; wname=$2
    [ -n "$wpid" ] || return 0
    case " $DEAD_LIST " in *" $wname "*) return 0 ;; esac
    if ! kill -0 "$wpid" 2>/dev/null; then
        DEAD_LIST="$DEAD_LIST $wname"
        emit GUEST_LIVENESS "$wname" not_alive "$wpid"
        echo "[lifecycle] OBSERVED: $wname (pid $wpid) is no longer alive; NOT restarted (observation only)"
    fi
}

# ---- start in dependency order ----------------------------------------------
# Order reflects the endpoint dependencies:  safe_state_manager owns 'prt_ack' (dedicated ACK receiver) and
# 'prt_safe'; virtual_cell (SIMULATED PLC adapter; ACKs go to 'prt_ack') owns 'prt_cell'; rt_controller needs
# 'prt_safe'; sensor_sim needs rt_controller; telemetry_bridge reads 'prt_safe' and 'prt_cell'.
echo "[lifecycle] starting safe_state_manager"
PRT_SESSION_ID="$SESSION_ID" ./safe_state_manager -R -o "$RUN_DIR/manager.observations.jsonl" > "$RUN_DIR/safe_state_manager.log" 2>&1 </dev/null &
SAFE_PID=$!
emit GUEST_LAUNCH safe_state_manager spawned "$SAFE_PID"
sleep 1
# Partial-start gate.  safe_state_manager owns the protective decision and the 'prt_safe'/'prt_ack' endpoints;
# it refuses to start if it cannot establish them.  If its PID is already gone, dependent processes are NOT
# started and the run is recorded as an aborted partial start (never "complete").  kill -0 passing here is
# liveness only, NOT readiness; this gate only prevents launching on top of a definitely-dead authority.
if ! kill -0 "$SAFE_PID" 2>/dev/null; then
    echo "[lifecycle] ABORT: safe_state_manager not alive 1 s after launch — dependent processes NOT started"
    emit GUEST_LIVENESS safe_state_manager not_alive "$SAFE_PID"
    stop_all
    emit GUEST_RUN_END run_5proc aborted_partial_start
    echo "[lifecycle] run INCOMPLETE (aborted partial start). Logs preserved in $RUN_DIR"
    exit 1
fi

# The manager attaches 'prt_ack' BEFORE 'prt_safe' and refuses to start if either fails.  If either endpoint is
# still absent the authority is not usable: abort (never launch dependents on top of it).
if ! wait_endpoint prt_ack safe_state_manager "$SAFE_PID" || ! wait_endpoint prt_safe safe_state_manager "$SAFE_PID"; then
    echo "[lifecycle] ABORT: manager endpoint(s) absent:$MISSING_ENDPOINTS — dependent processes NOT started"
    stop_all
    emit GUEST_RUN_END run_5proc aborted_partial_start
    echo "[lifecycle] run INCOMPLETE (aborted partial start). Logs preserved in $RUN_DIR"
    exit 1
fi

echo "[lifecycle] starting virtual_cell"
PRT_SESSION_ID="$SESSION_ID" ./virtual_cell -o "$RUN_DIR/cell.observations.jsonl" > "$RUN_DIR/virtual_cell.log" 2>&1 </dev/null &
CELL_PID=$!
emit GUEST_LAUNCH virtual_cell spawned "$CELL_PID"
sleep 1
# 'prt_cell' absent does NOT abort (the protective decision does not depend on it) but the run can no longer be
# reported complete: without the cell, no ACK can ever arrive and the actuator result would stay UNKNOWN.
wait_endpoint prt_cell virtual_cell "$CELL_PID" || echo "[lifecycle] WARNING: prt_cell absent — run will be recorded incomplete_endpoints"

echo "[lifecycle] starting rt_controller"
PRT_SESSION_ID="$SESSION_ID" ./rt_controller -o "$RUN_DIR/controller.observations.jsonl" > "$RUN_DIR/rt_controller.log" 2>&1 </dev/null &
CTL_PID=$!
emit GUEST_LAUNCH rt_controller spawned "$CTL_PID"
sleep 1

echo "[lifecycle] starting sensor_sim${SENSOR_ARGS:+ (args: $SENSOR_ARGS)}"
./sensor_sim $SENSOR_ARGS > "$RUN_DIR/sensor_sim.log" 2>&1 </dev/null &
SIM_PID=$!
emit GUEST_LAUNCH sensor_sim spawned "$SIM_PID"
sleep 1

echo "[lifecycle] starting telemetry_bridge"
./telemetry_bridge > "$RUN_DIR/telemetry_bridge.log" 2>&1 </dev/null &
TELEM_PID=$!
emit GUEST_LAUNCH telemetry_bridge spawned "$TELEM_PID"

echo "[lifecycle] recorded PIDs: safe=$SAFE_PID cell=$CELL_PID ctl=$CTL_PID sim=$SIM_PID telem=$TELEM_PID"
echo "[lifecycle] liveness shortly after launch (1, readiness):"
status_of "$SAFE_PID" safe_state_manager
status_of "$CELL_PID" virtual_cell
status_of "$CTL_PID" rt_controller
status_of "$SIM_PID" sensor_sim
status_of "$TELEM_PID" telemetry_bridge
echo "[lifecycle] observable named channels (/dev/name/local). PRESENCE IS NOT READINESS:"
ls -1 /dev/name/local/ 2>/dev/null || echo "  (empty)"

# --- let the system run (observing, never restarting) -------------------------
ELAPSED=0
while [ "$ELAPSED" -lt "$DURATION" ]; do
    sleep 1; ELAPSED=$((ELAPSED+1))
    if [ $((ELAPSED % 5)) -eq 0 ]; then
        watch_pid "$SAFE_PID" safe_state_manager
        watch_pid "$CELL_PID" virtual_cell
        watch_pid "$CTL_PID" rt_controller
        watch_pid "$SIM_PID" sensor_sim
        watch_pid "$TELEM_PID" telemetry_bridge
    fi
done

stop_all

echo "[lifecycle] summary:"
for p in safe_state_manager virtual_cell rt_controller sensor_sim telemetry_bridge; do
    if [ -s "$RUN_DIR/$p.log" ]; then
        echo "  $p: $(wc -l < "$RUN_DIR/$p.log") log lines"
    else
        echo "  $p: NO LOG (did not run)"
    fi
done
if [ -n "$MISSING_ENDPOINTS" ]; then
    emit GUEST_RUN_END run_5proc incomplete_endpoints
else
    emit GUEST_RUN_END run_5proc complete
fi
echo "[lifecycle] structured observations: $JSONL"
echo "[lifecycle] DONE — processes stopped; this is NOT evidence of a safe state."

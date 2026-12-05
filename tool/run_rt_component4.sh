#!/usr/bin/env bash
# run_rt_component4.sh - WorkBuddy entry point for component 4 (RT clock / scheduling / latency).  NOT run by the author (no guest).
# Builds rt_bench with qcc, deploys it, and runs on the QNX guest:
#   A) UNLOADED 100 Hz, scheduling NOT requested   (the historical measurement, kept as unloaded evidence)
#   B) UNLOADED 100 Hz, PRT_RT=1 (SCHED_FIFO requested; the JSON states ACTIVE / REFUSED_EPERM / ...)
#   C) ONLY with --with-duty-load: bounded duty-cycle load (rt_bench -D 20, 10 s, hard-abort 200 ms, watchdog) - explicit opt-in.
# Each run's text output is evaluated on the host with the project's evaluator tool/rt_acceptance.py against
# config/pulseguard/rt_acceptance.json (no owner-approved criterion => ACCEPTANCE_CRITERION_MISSING, exit 2).
# Preconditions it checks on the guest: no leftover prt_* process.  It never touches watchdogs, latches or the five protective processes.
set -u
WITH_DUTY=0; [ "${1:-}" = "--with-duty-load" ] && WITH_DUTY=1
QNX_BASE="${QNX_BASE:-$HOME/qnx800}"
QNX_HOST="${QNX_BASE}/host/win64/x86_64"; QNX_TARGET="${QNX_BASE}/target/qnx"
QNX_CONFIGURATION="${QNX_CONFIGURATION:-$HOME/.qnx}"
GUEST="${GUEST:-root@192.168.56.103}"; SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Pin the POSIX mkdir BEFORE the QNX host tools are prepended to PATH.  Their
# native mkdir.exe does not understand MSYS /c/... paths, and on this Windows
# mount a freshly created directory is sometimes not yet visible to the native
# qcc linker, which then fails with "cannot open output file ... No such file
# or directory" even though mkdir -p returned 0 (found 2026-12-02).
POSIX_MKDIR="$(command -v mkdir)"
export QNX_HOST QNX_TARGET QNX_CONFIGURATION
if command -v cygpath >/dev/null 2>&1; then export PATH="$(cygpath -u "${QNX_HOST}/usr/bin"):$PATH"; else export PATH="${QNX_HOST}/usr/bin:$PATH"; fi
SSHOPTS="-i $SSH_KEY -o StrictHostKeyChecking=no -o ConnectTimeout=10"
OUT="$ROOT/audit/RT_COMPONENT4_$(date -u +%Y%m%dT%H%M%SZ)"
probe_ok=0
for attempt in 1 2 3; do
  "$POSIX_MKDIR" -p "$OUT" 2>/dev/null || continue
  # A successful write from the MSYS side forces the native linker to see the
  # new directory; retry instead of reporting a false "BUILD FAILED".
  if : > "$OUT/.visibility_probe" 2>/dev/null; then probe_ok=1; break; fi
done
[ "$probe_ok" = 1 ] || { echo "OUTPUT DIRECTORY FAILED: $OUT"; exit 1; }
PY="${PYTHON:-python}"; command -v "$PY" >/dev/null 2>&1 || PY=python3
qcc -O2 -Wall -Wextra -o "$OUT/rt_bench" "$ROOT/tool/rt_bench.c" -lm || { echo "BUILD FAILED"; exit 1; }
scp $SSHOPTS "$OUT/rt_bench" "${GUEST}:/data/home/root/" || { echo "SCP FAILED"; exit 1; }
RUNNING=$(ssh $SSHOPTS "$GUEST" "pidin -F '%a %n' 2>/dev/null | grep -c -E 'safe_state_manager|rt_controller|virtual_cell|sensor_sim|telemetry_bridge'")
[ "${RUNNING:-1}" = "0" ] || { echo "PRECONDITION FAILED: ${RUNNING} protective/bridge process(es) still running on the guest - stop them first (guest cleanup rule)"; exit 1; }
run() {  # label, env-prefix, args...
  label="$1"; envp="$2"; shift 2
  ssh $SSHOPTS "$GUEST" "cd /data/home/root && chmod +x rt_bench && $envp ./rt_bench $* " > "$OUT/$label.txt" 2>&1; rc=$?
  echo "[$label] exit=$rc"; echo "$rc" > "$OUT/$label.exit"
  "$PY" "$ROOT/tool/rt_acceptance.py" "$OUT/$label.txt" > "$OUT/$label.decision.json"; echo "[$label] acceptance exit=$? (0 PASS, 1 FAIL, 2 ACCEPTANCE_CRITERION_MISSING, 3 INVALID_MEASUREMENT)"
}
run A_unloaded_sched_not_requested "" -r 100 -d 10 -L 0
run B_unloaded_sched_fifo_requested "PRT_RT=1 PRT_RT_PRIO=56" -r 100 -d 10 -L 0
if [ "$WITH_DUTY" = "1" ]; then
  run C_bounded_duty_load "PRT_BENCH_ALLOW_LOAD=1 PRT_RT=1 PRT_RT_PRIO=56" -r 100 -d 10 -D 20 -A 200000 -W 10
  ssh $SSHOPTS "$GUEST" "echo guest_alive_after_load" || echo "WARNING: guest did not answer after the load run"
fi
echo "Results in $OUT  (JSON per run + decision files). Report exit codes and the decision files; do not summarise numbers by hand."

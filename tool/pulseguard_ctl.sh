#!/bin/sh
# pulseguard_ctl.sh — PulseGuard RT coordinated lifecycle control (guest-side).
# =============================================================================
# usage: pulseguard_ctl.sh {up|down|status|restart}
#
# Provides deterministic startup in dependency order with per-process init
# verification (name registration), duplicate-instance prevention, PID
# tracking, and controlled shutdown that only ever stops this project's
# processes (never unrelated QNX processes).
#
# Start order:  safe_state_manager -> rt_controller -> virtual_cell
#               -> telemetry_bridge -> sensor_sim
#   - Each server's named-channel registration (under /dev/name/local/) is
#     verified before the next process is started.
#   - sensor_sim is a pure client and registers no name; it is started last
#     and retries connecting until the controller is reachable.
#
# PID tracking: /tmp/pg_ctl.pids (one PID per line, written at start).
# Per-process logs: /tmp/pg_ctl_<name>.log

DIR=${PG_DIR:-/data/home/root}
PIDFILE="${PG_PIDFILE:-/tmp/pg_ctl.pids}"
PROCS="sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge"
START_WAIT_S=4

# Real-time hardening is OPT-IN and OFF by default.  src/prt_rt.h returns silently unless
# PRT_RT=1, so without this the five processes run WITHOUT mlockall/SCHED_FIFO while still
# looking "rt" by name.  Set PG_RT=1 to actually request it; each process then prints its
# read-back mask, so a refusal is visible in its log instead of degrading quietly.
if [ "${PG_RT:-0}" = "1" ]; then
    RT_ENV="env PRT_RT=1"
    [ -n "${PG_RT_PRIO:-}" ] && RT_ENV="$RT_ENV PRT_RT_PRIO=$PG_RT_PRIO"
else
    RT_ENV=""
fi

proc_pid() {
    # $1 = basename; prints the first matching pid.
    pidin 2>/dev/null | awk -v n="$1" '
        { for(i=3;i<=NF;i++){ p=$i; sub(/^\.\//,"",p); sub(/^.*\//,"",p);
            if (p==n) { print $1; exit } } }'
}

running_count() {
    pidin 2>/dev/null | awk -v nlist="$PROCS" '
        BEGIN { n=split(nlist,a," "); for(i=1;i<=n;i++) seen[a[i]]=1 }
        { for(i=3;i<=NF;i++){ p=$i; sub(/^\.\//,"",p); sub(/^.*\//,"",p);
            if (seen[p]) c++ } }
        END { print c+0 }'
}

name_registered() {
    # $1 = channel name under /dev/name/local (e.g. prt_safe)
    ls /dev/name/local/ 2>/dev/null | grep -qx "$1"
}

start_one() {
    # $1 = binary basename, $2 = registration name (or "-" to skip check)
    bin="$1"; reg="$2"
    if [ -n "$(proc_pid "$bin")" ]; then
        echo "ERROR: '$bin' already running; refusing to start a duplicate" >&2
        return 1
    fi
    # shellcheck disable=SC2086
    $RT_ENV ./"$bin" >> "/tmp/pg_ctl_${bin}.log" 2>&1 < /dev/null &
    pid=$!
    echo "$pid" >> "$PIDFILE"
    if [ "$reg" != "-" ]; then
        i=0
        while [ $i -lt $START_WAIT_S ]; do
            name_registered "$reg" && return 0
            sleep 1; i=$((i+1))
        done
        echo "ERROR: '$bin' did not register '$reg' within ${START_WAIT_S}s" >&2
        return 1
    fi
    return 0
}

do_up() {
    if [ "$(running_count)" -ne 0 ]; then
        echo "ERROR: one or more PulseGuard processes are already running; " \
             "refusing to start duplicates (use down first)" >&2
        return 1
    fi
    [ -f "$PIDFILE" ] && rm -f "$PIDFILE"
    cd "$DIR" || { echo "cannot cd $DIR" >&2; return 1; }

    start_one safe_state_manager prt_safe       || return 1
    start_one rt_controller prt_ctl             || return 1
    start_one virtual_cell prt_cell             || return 1
    start_one telemetry_bridge -                || return 1
    start_one sensor_sim -                      || return 1
    echo "up: started $(wc -l < "$PIDFILE") processes (see $PIDFILE)"
    return 0
}

do_down() {
    if [ -f "$PIDFILE" ]; then
        # TERM exactly the recorded PIDs (this project's processes only)
        while read -r pid; do
            case "$pid" in ''|*[!0-9]*) continue;; esac
            kill -TERM "$pid" 2>/dev/null
        done < "$PIDFILE"
        sleep 1
        # For any that survived, slay only the recorded same-project name(s)
        while read -r pid; do
            case "$pid" in ''|*[!0-9]*) continue;; esac
            if kill -0 "$pid" 2>/dev/null; then
                p=$PROCS
                for p in $PROCS; do
                    if [ "$(proc_pid "$p")" = "$pid" ]; then
                        slay -f "$p" 2>/dev/null
                    fi
                done
            fi
        done < "$PIDFILE"
        rm -f "$PIDFILE"
    else
        # No PID file: fall back to explicit slay of exactly our project names
        for p in $PROCS; do slay -f "$p" 2>/dev/null; done
        sleep 1
    fi
    echo "down: remaining=$(running_count)"
}

do_status() {
    echo "PulseGuard RT processes:"
    if [ "$(running_count)" -eq 0 ]; then
        echo "  (none running)"
    else
        for p in $PROCS; do
            pid=$(proc_pid "$p")
            [ -n "$pid" ] && printf "  %-20s pid=%s\n" "$p" "$pid"
        done
    fi
    echo "name registrations (/dev/name/local/):"
    ls /dev/name/local/ 2>/dev/null | sed 's/^/  /'
    echo "(no registrations shown => empty)"
}

case "$1" in
    up)      do_up ;;
    down)    do_down ;;
    status)  do_status ;;
    restart) do_down && do_up ;;
    *) echo "usage: $0 {up|down|status|restart}"; exit 2 ;;
esac

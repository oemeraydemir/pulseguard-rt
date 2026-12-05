#!/bin/sh
# guest_task6_driver.sh — runs ON the QNX 8.0 guest (deployment dir /data/home/root).
# Task 6 live protective-path driver (sensor_sim -> rt_controller -> safe_state_manager -> virtual_cell).
# Usage: sh task6_driver.sh <mode>
#   mode = normal | fault | ackdrop | indep
#
# Timings are integer seconds (QNX shell sleep is whole-second reliable).
# Timeline anchor (all modes start base services, settle 2 s, then start sensor):
#   T0 = base services up (safe, ctl, cell, bridge)
#   T0+2 = sensor_sim starts (its own t=0)
#   sensor -f N -> dropout at sensor t=N  (wall T0+2+N)
#   sensor -r N -> resume  at sensor t=N  (wall T0+2+N)

cd /data/home/root || exit 1

cleanup() {
    slay -f sensor_sim 2>/dev/null
    slay -f rt_controller 2>/dev/null
    slay -f safe_state_manager 2>/dev/null
    slay -f virtual_cell 2>/dev/null
    slay -f telemetry_bridge 2>/dev/null
    sleep 1
    rm -f /tmp/t6_*.log /tmp/t6_bridge2.log
}

safe_pid() { pidin 2>/dev/null | awk '/\.\/safe_state_manager/{print $1}' | head -1; }

start_base() {   # $1 = optional extra cell args (e.g. "-d S")
    cell_extra="$1"
    ./safe_state_manager > /tmp/t6_safe.log 2>&1 </dev/null &
    ./rt_controller > /tmp/t6_ctl.log 2>&1 </dev/null &
    ./virtual_cell $cell_extra > /tmp/t6_cell.log 2>&1 </dev/null &
    ./telemetry_bridge > /tmp/t6_bridge.log 2>&1 </dev/null &
}

dump_all() {
    echo "===== [sim] ====="; cat /tmp/t6_sim.log 2>/dev/null
    echo "===== [ctl] ====="; cat /tmp/t6_ctl.log 2>/dev/null
    echo "===== [safe] ====="; cat /tmp/t6_safe.log 2>/dev/null
    echo "===== [cell] ====="; cat /tmp/t6_cell.log 2>/dev/null
    echo "===== [bridge] ====="; cat /tmp/t6_bridge.log 2>/dev/null
    [ -f /tmp/t6_bridge2.log ] && { echo "===== [bridge2] ====="; cat /tmp/t6_bridge2.log; }
}

mode_normal() {
    cleanup
    start_base
    sleep 2
    # sensor stays healthy for 30 s (far beyond the observation window), so no
    # watchdog fault is triggered during this run; we slay before it ends.
    ./sensor_sim -d 30000 > /tmp/t6_sim.log 2>&1 </dev/null &
    sleep 6
    slay -f sensor_sim 2>/dev/null
    slay -f rt_controller 2>/dev/null
    slay -f safe_state_manager 2>/dev/null
    slay -f virtual_cell 2>/dev/null
    slay -f telemetry_bridge 2>/dev/null
    dump_all
}

# start: launch a healthy full protective path and LEAVE IT RUNNING (for an
# external host-side probe of the bridge's fresh JSON / PLC cycling).
mode_start() {
    cleanup
    start_base
    sleep 2
    ./sensor_sim -d 60000 > /tmp/t6_sim.log 2>&1 </dev/null &
    sleep 2
    echo "[driver] full path running (leave running for external probe); "
    echo "        safe=$(safe_pid)"
}

# startfault: launch the path, inject a fault, and LEAVE IT LATCHED for an
# external probe of the bridge's (fresh) protective snapshot.
mode_startfault() {
    cleanup
    start_base
    sleep 2
    ./sensor_sim -f 1500 -d 20000 > /tmp/t6_sim.log 2>&1 </dev/null &
    sleep 4     # fault latched (~T0+2+1.65); cell STOPPED
    echo "[driver] fault latched (leave running for external probe); safe=$(safe_pid)"
}

# oob: out-of-bounds sensor fault (second supported injection type) + recovery.
mode_oob() {
    cleanup
    start_base
    sleep 2
    ./sensor_sim -o 2000 -r 6000 -d 9000 > /tmp/t6_sim.log 2>&1 </dev/null &
    sleep 3     # wall T0+5 : OOB active (starts T0+4), condition not cleared
    SP=$(safe_pid)
    echo "[driver] RESET (fault active) -> expect REJECTED"
    kill -USR1 "$SP"
    sleep 4     # wall T0+9 : OOB cleared (resume at T0+8), condition cleared
    echo "[driver] RESET #2 (condition clear) -> expect ACCEPTED"
    kill -USR1 "$SP"
    sleep 3
    slay -f sensor_sim 2>/dev/null
    slay -f rt_controller 2>/dev/null
    slay -f safe_state_manager 2>/dev/null
    slay -f virtual_cell 2>/dev/null
    slay -f telemetry_bridge 2>/dev/null
    dump_all
}

mode_fault() {
    cleanup
    start_base
    sleep 2
    # sensor: healthy -> dropout @t=2000 -> resume @t=5000 -> end @t=8000
    ./sensor_sim -f 2000 -r 5000 -d 8000 > /tmp/t6_sim.log 2>&1 </dev/null &
    sleep 3     # wall T0+5 : fault latched (~T0+4.15), condition NOT yet cleared (resume T0+7)
    SP=$(safe_pid)
    echo "[driver] RESET #1 (fault active) -> expect REJECTED; safe pid=$SP"
    kill -USR1 "$SP"
    sleep 3     # wall T0+8 : resume occurred (T0+7), condition cleared
    echo "[driver] RESET #2 (condition clear) -> expect ACCEPTED"
    kill -USR1 "$SP"
    sleep 3
    slay -f sensor_sim 2>/dev/null
    slay -f rt_controller 2>/dev/null
    slay -f safe_state_manager 2>/dev/null
    slay -f virtual_cell 2>/dev/null
    slay -f telemetry_bridge 2>/dev/null
    dump_all
}

mode_ackdrop() {
    cleanup
    start_base "-d S"     # cell drops SAFE_STOP ACK (simulated fault injection)
    sleep 2
    ./sensor_sim -f 2000 -d 6000 > /tmp/t6_sim.log 2>&1 </dev/null &
    sleep 5
    slay -f sensor_sim 2>/dev/null
    slay -f rt_controller 2>/dev/null
    slay -f safe_state_manager 2>/dev/null
    slay -f virtual_cell 2>/dev/null
    slay -f telemetry_bridge 2>/dev/null
    dump_all
}

mode_indep() {
    cleanup
    start_base
    sleep 2
    BR=$(pidin 2>/dev/null | awk '/\.\/telemetry_bridge/{print $1}' | head -1)
    echo "[driver] killing observer telemetry_bridge pid=$BR (protective path must survive)"
    kill -TERM "$BR" 2>/dev/null
    sleep 1
    ./sensor_sim -f 1500 -d 5000 > /tmp/t6_sim.log 2>&1 </dev/null &
    sleep 5     # fault latched, cell STOPPED while bridge is dead
    echo "[driver] restarting observer bridge"
    ./telemetry_bridge > /tmp/t6_bridge2.log 2>&1 </dev/null &
    sleep 3
    slay -f sensor_sim 2>/dev/null
    slay -f rt_controller 2>/dev/null
    slay -f safe_state_manager 2>/dev/null
    slay -f virtual_cell 2>/dev/null
    slay -f telemetry_bridge 2>/dev/null
    dump_all
}

case "$1" in
    normal)  mode_normal ;;
    fault)   mode_fault ;;
    ackdrop) mode_ackdrop ;;
    indep)   mode_indep ;;
    start)   mode_start ;;
    startfault) mode_startfault ;;
    oob)      mode_oob ;;
    stop)    cleanup ;;
    *) echo "usage: $0 normal|fault|ackdrop|indep|start|startfault|oob|stop"; exit 2 ;;
esac

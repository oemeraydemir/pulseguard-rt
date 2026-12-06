# Recording runbook — real shots for the demo video (QNX 8.0 guest)

Every command below is taken from scripts that already ran on the guest (`tool/pulseguard_ctl.sh`,
`tool/guest_phase1_tests.sh`). Record each shot once, then cut. Guest directory: `/data/home/root`.
Show the terminal at 120+ columns, font large enough to read at 720p. No third-party music or logos.

## Shot 1 — it is QNX, five processes (0:55-1:20)

```sh
uname -a                                  # QNX ... 8.0.0 ... x86pc x86_64
cd /data/home/root
sh pulseguard_ctl.sh up
sh pulseguard_ctl.sh status               # five lines "pid=..." and the /dev/name/local registrations
pidin | grep -E "sensor_sim|rt_controller|safe_state_manager|virtual_cell|telemetry_bridge"
```

## Shot 2 — fault, SAFE_STOP, ACK (1:20-1:50)

```sh
sh pulseguard_ctl.sh down
./safe_state_manager > /tmp/demo_safe.log 2>&1 </dev/null &
./rt_controller      > /tmp/demo_ctl.log  2>&1 </dev/null &
./virtual_cell       > /tmp/demo_cell.log 2>&1 </dev/null &
./telemetry_bridge   > /tmp/demo_bridge.log 2>&1 </dev/null &
sleep 2
tail -f /tmp/demo_safe.log &              # shows SAFE STATE ACTIVATED / ACK RECEIVED live
./sensor_sim -f 2000 -r 6000 -d 20000 > /tmp/demo_sim.log 2>&1 </dev/null &
# at t=2 s the heartbeat stops -> watchdog -> PROTECT -> SAFE_STOP -> ACK; at t=6 s heartbeats resume
```

Cockpit on the host: connect to `<guest-ip>:7777`; it turns red when the stop is latched.

## Shot 3 — observer is not needed (1:50-2:10)

Close the cockpit window (or press Disconnect). The manager log keeps showing the latched state; the stop stays.

## Shot 4 — reset gate (2:10-2:30)

```sh
SP=$(pidin | awk '/\.\/safe_state_manager/{print $1}' | head -1)
kill -USR1 $SP        # RESET while the condition is active  -> REJECTED (see /tmp/demo_safe.log)
sleep 4
kill -USR1 $SP        # RESET after the heartbeat recovered   -> ACCEPTED
```

For the lost-ACK case, show the recorded result of the receipt-drop battery (master stage S14b: SAFE_STOP is
reasserted exactly once and no reset is finalised without a receipt) instead of re-running it on camera.

## Shot 5 — the stop is confirmed by a second party (2:30-2:45)

Show `evidence/vplc_cell_guest/20261205T2342/vplc_cell_guest_check.json`: `virtual_cell -P vplc`, PLC state 2,
motion 0 after the injected fault, `binding BOUND`. Then the cockpit replay page with the SIMULATION banner visible.

## Cleanup

```sh
slay -f sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge
```

## Do not show or say

An unloaded-only benchmark (`rt_bench -L` is disabled on the guest), "hard real-time", "microseconds" for wake-up
latency, "physical PLC", "Hypervisor ran", "certified", or "all 15 components complete".

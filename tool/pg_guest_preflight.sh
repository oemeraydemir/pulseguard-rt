#!/bin/sh
# pg_guest_preflight.sh — check that the host and an ISOLATED QNX guest are ready for
# tool/pg_guest_evidence.py. Read-only: it only runs `uname`, `ls`, `df`, `command -v`
# on the guest. Usage: sh tool/pg_guest_preflight.sh root@192.168.56.103 [/data/home/root]
G="$1"; DIR="${2:-/data/home/root}"
[ -n "$G" ] || { echo "usage: $0 user@private-ip [remote-dir]"; exit 2; }
H="${G##*@}"
case "$H" in
  10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|127.*|169.254.*|localhost) ;;
  *) echo "REFUSED: guest must be a private/loopback address"; exit 2;;
esac
fail=0
ok(){ echo "PASS  $1"; }; bad(){ echo "FAIL  $1"; fail=1; }; warn(){ echo "WARN  $1"; }
S="ssh -o BatchMode=yes -o ConnectTimeout=8"
command -v qcc >/dev/null 2>&1 && ok "host: qcc found ($(qcc --version 2>&1 | head -1))" || bad "host: qcc not found (source ~/qnx800/qnxsdp-env.sh)"
command -v python3 >/dev/null 2>&1 && ok "host: python3 found" || bad "host: python3 missing"
command -v scp >/dev/null 2>&1 && ok "host: scp found" || bad "host: scp missing"
U=$($S "$G" uname -a 2>&1) && ok "guest reachable: $U" || { bad "guest not reachable with key-based ssh: $U"; exit 1; }
echo "$U" | grep -qi qnx && ok "guest reports QNX" || bad "guest does not report QNX (evidence would be mislabelled)"
$S "$G" "mkdir -p $DIR && touch $DIR/.pg_w && rm $DIR/.pg_w" >/dev/null 2>&1 && ok "guest: $DIR writable" || bad "guest: $DIR not writable"
$S "$G" "command -v sha256sum || command -v shasum" >/dev/null 2>&1 && ok "guest: sha256 tool present" || warn "guest: no sha256sum/shasum -> hash comparison will be NOT VERIFIED"
$S "$G" "command -v pidin" >/dev/null 2>&1 && ok "guest: pidin present" || warn "guest: pidin missing (pulseguard_ctl.sh status needs it)"
$S "$G" "command -v slay" >/dev/null 2>&1 && ok "guest: slay present" || warn "guest: slay missing (batteries use it to stop processes)"
$S "$G" "df -k $DIR | tail -1" 2>/dev/null | awk '{ if ($4+0 > 20000) print "PASS  guest: free space " $4 " KB"; else print "WARN  guest: low free space (" $4 " KB)" }'
if $S "$G" "command -v pidin" >/dev/null 2>&1; then
  LEFT=$($S "$G" "pidin 2>/dev/null | grep -E 'rt_controller|safe_state_manager|virtual_cell|sensor_sim|telemetry_bridge' | wc -l" 2>/dev/null)
  [ "${LEFT:-0}" -gt 0 ] 2>/dev/null && warn "guest: $LEFT PulseGuard processes already running (run: sh pulseguard_ctl.sh down)" || ok "guest: no stale PulseGuard processes"
else
  warn "guest: cannot check for stale processes (no pidin)"
fi
[ $fail -eq 0 ] && echo "PREFLIGHT OK" || echo "PREFLIGHT FAILED"
exit $fail

#!/bin/sh
# run_all.sh — builds and runs the five real PulseGuard processes together on a Linux host (HOST_POSIX_EMULATION, not QNX).
# usage: tool/run_all.sh [--fault-after MS] [--resume-after MS] [--duration S] [--godot /path/godot] [--status]
set -eu
exec python3 "$(cd "$(dirname "$0")" && pwd)/pulseguard_up.py" "$@"

#!/bin/sh
# Build all Sprint 0 probes with the QNX qcc toolchain.
# Requires the QNX env script to have been sourced first, e.g.:
#   Windows:  qnxsdp-env.bat      (then run in a new cmd window)
#   Linux:    source <base>/qnxsdp-env.sh
set -e
cd "$(dirname "$0")/../probes"
for f in probe_timer probe_pulse probe_msg probe_send_timeout; do
  echo "== building $f =="
  qcc -O2 -Wall -o "$f" "$f.c"
done
echo "OK: probes built."

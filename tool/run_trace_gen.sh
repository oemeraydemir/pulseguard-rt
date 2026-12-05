#!/bin/sh
# Regenerate the Godot FIXTURE trace from the AUTHORITATIVE C model (host only; no QNX).
set -e
cd "$(dirname "$0")/.."
gcc -O2 -Wall -Wextra -Isrc -o /tmp/pg_trace_gen tool/trace_gen.c
/tmp/pg_trace_gen > godot/fixtures/sorting_fixture.jsonl
python3 tool/check_fixture.py godot/fixtures/sorting_fixture.jsonl godot/fixtures/sorting_fixture.jsonl

#!/usr/bin/env bash
# Regenerate golden data, compile with Icarus Verilog, run the self-checking testbench.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 "$ROOT/python/golden_model.py"
iverilog -g2012 -Wall -I "$ROOT/mem" -o "$ROOT/sim/tb.vvp" \
    "$ROOT"/rtl/*.v "$ROOT/tb/tb_colon_classifier.v"
cd "$ROOT/mem"              # $readmemh paths are relative to here
vvp -n "$ROOT/sim/tb.vvp" | tee "$ROOT/sim/sim_log.txt"

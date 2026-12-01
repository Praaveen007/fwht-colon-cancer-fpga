#!/usr/bin/env bash
# SystemVerilog testbench run (Icarus Verilog -g2012). Run golden_model.py first if mem/ is empty.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ -f "$ROOT/mem/expected.mem" ] || python3 "$ROOT/python/golden_model.py"
iverilog -g2012 -I "$ROOT/mem" -o "$ROOT/sim/tb_sv.vvp" \
    "$ROOT"/rtl/*.v "$ROOT/tb/tb_colon_classifier_sv.sv"
cd "$ROOT/mem"
vvp -n "$ROOT/sim/tb_sv.vvp" | tee "$ROOT/sim/sim_log_sv.txt"

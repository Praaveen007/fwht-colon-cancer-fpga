#!/usr/bin/env bash
# Compile and run the self-checking testbenches of both AXI IPs with Icarus Verilog.
# Needs mem/ to be populated (run sim/run_sim.sh or python/golden_model.py once).
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ -f "$ROOT/mem/expected.mem" ] || python3 "$ROOT/python/golden_model.py"

iverilog -g2012 -Wall -I "$ROOT/mem" -o "$ROOT/sim/tb_axil.vvp" \
    "$ROOT"/rtl/*.v "$ROOT/axi/ip1_axil_only/rtl/colon_axil_ip.v" \
    "$ROOT/axi/ip1_axil_only/tb/tb_colon_axil_ip.v"
iverilog -g2012 -Wall -I "$ROOT/mem" -o "$ROOT/sim/tb_axis.vvp" \
    "$ROOT"/rtl/*.v "$ROOT/axi/ip2_axis_dma/rtl/colon_axis_ip.v" \
    "$ROOT/axi/ip2_axis_dma/tb/tb_colon_axis_ip.v"

cd "$ROOT/mem"              # $readmemh paths are relative to here
vvp -n "$ROOT/sim/tb_axil.vvp" | tee "$ROOT/sim/sim_log_ip1_axil.txt" | grep -v "^  sample"
vvp -n "$ROOT/sim/tb_axis.vvp" | tee "$ROOT/sim/sim_log_ip2_axis.txt" | grep -v "^  sample"

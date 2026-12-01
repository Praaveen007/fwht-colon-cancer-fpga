#!/usr/bin/env bash
# Copy the shared Python module and the mem/ files into both pynq/ folders, so
# each folder can be uploaded to the board on its own.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
for ip in ip1_axil_only ip2_axis_dma; do
    dst="$ROOT/axi/$ip/pynq"
    mkdir -p "$dst/mem"
    cp "$ROOT/axi/pynq_common/colon_data.py" "$dst/"
    cp "$ROOT"/mem/{samples,labels,split,expected,feat_rom,param_rom}.mem "$ROOT/mem/gnb_consts.vh" "$dst/mem/"
    echo "synced $dst"
done

#!/usr/bin/env bash
# Lint and run the cva5_axi_xbar testbench under Verilator.
#   test_benches/axi/run_xbar.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"

A=third_party/axi/src
C=third_party/common_cells/src
V=examples/fpga/vendor
BUILD=test_benches/axi/build/xbar

if [ ! -f $C/spill_register.sv ] || [ ! -f $A/axi_pkg.sv ]; then
    echo "submodules are missing; run: git submodule update --init --recursive" >&2
    exit 1
fi

# The vendored copies must match the submodules they were generated from.
python3 -I tools/vendor-pulp-sv.py --check

# Compile order matters: packages first, then the design.
# One source of truth with the Vivado packaging script, so what is
# simulated here is exactly what gets synthesised.
DESIGN=$(python3 -I tools/ip-filelist.py cva5_axi_xbar)

# UNOPTFLAT is inherent to struct-bundled AXI: pulp packs each channel's
# forward and backward signals into one struct, so Verilator sees a cycle at
# struct granularity where the individual fields have none. It is a simulation
# scheduling hint, not a combinational loop, and does not affect synthesis.
# The remaining suppressions are upstream style in third_party.
THIRD_PARTY_NOISE="-Wno-UNOPTFLAT -Wno-UNSIGNED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC
                   -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM
                   -Wno-VARHIDDEN -Wno-ASCRANGE -Wno-CASEINCOMPLETE
                   -Wno-PINCONNECTEMPTY -Wno-GENUNNAMED -Wno-CMPCONST"

echo "== lint (our wrapper is held to -Wall) =="
verilator --lint-only -Wall $THIRD_PARTY_NOISE --top-module cva5_axi_xbar $DESIGN

echo "== build =="
rm -rf "$BUILD"
mkdir -p "$BUILD"
verilator --binary -j 0 --timing \
    $THIRD_PARTY_NOISE -Wno-BLKSEQ -Wno-INITIALDLY \
    --top-module tb_axi_xbar \
    -Mdir "$BUILD" -o tb_axi_xbar \
    $DESIGN test_benches/axi/tb_axi_xbar.sv

echo "== run =="
"$BUILD/tb_axi_xbar"

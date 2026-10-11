#!/bin/sh
# Verilator testbench for cva5_mem_bram. Run from the repository root.
set -e
BUILD=test_benches/mem/build
mkdir -p $BUILD
verilator --binary -j 0 --timing \
    -Wno-fatal \
    --top-module tb_mem_bram \
    -Mdir $BUILD \
    -o tb_mem_bram \
    core/types_and_interfaces/cva5_config.sv \
    core/types_and_interfaces/riscv_types.sv \
    core/types_and_interfaces/csr_types.sv \
    core/types_and_interfaces/cva5_types.sv \
    core/types_and_interfaces/external_interfaces.sv \
    examples/xilinx/cva5_mem_bram.sv \
    test_benches/mem/tb_mem_bram.sv
echo "== run =="
$BUILD/tb_mem_bram

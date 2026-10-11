#==============================================================================
# JTAG (TCK) timing constraints for the CVA5 debug module.
#
# riscv-dbg's dmi_bscane_tap clocks the whole DMI/DTM register file from the
# TCK output of a BSCANE2 primitive, which hooks into the Zynq's own JTAG
# scan chain. Vivado does not infer a timing clock on that pin, so without
# this file every flop in i_dmi_jtag reports TIMING-17 ("clock pin is not
# reached by a timing clock") -- 243 critical warnings, and, more to the
# point, a clock domain that is never timed at all.
#
# This file is added with USED_IN {implementation} by pynq_z2_sys.tcl.
# cva5_top is packaged as an IP and synthesised out of context, so during
# top-level synthesis the BSCANE2 sits inside a black box and the pin does
# not exist; only implementation links the netlist. An XDC accepts only
# constraint commands -- no if, foreach or puts -- so the scoping has to be
# done there rather than guarded here.
#
# dmi_bscane_tap instantiates two BSCANE2 cells: i_tap_dtmcs (JTAG_CHAIN 3)
# wires TCK out and is the one below; i_tap_dmi (JTAG_CHAIN 4) leaves TCK
# unconnected. If riscv-dbg ever renames that instance this errors out
# rather than silently dropping the constraint, which is the behaviour to
# want: find the new name with
#   get_cells -hierarchical -filter {REF_NAME == BSCANE2}
#==============================================================================

# ---- The TCK clock ----------------------------------------------------------
# 40 ns = 25 MHz. The OpenOCD configs run the adapter at 10 MHz, so this is
# constrained well above what is used and leaves room to raise the adapter
# speed. It also documents the ceiling: past 25 MHz, raise this and re-check
# timing on the TCK group.
create_clock -name cva5_tck -period 40.000 \
    [get_pins -hierarchical -filter {NAME =~ *i_tap_dtmcs/TCK}]

# ---- TCK is asynchronous to everything else ---------------------------------
# The debug module crosses into the system clock through riscv-dbg's dmi_cdc,
# a two-phase handshake, so these domains must not be timed against each
# other. A single -group declares it asynchronous to every other clock
# without naming the system clock, which keeps this working if the clocking
# changes.
set_clock_groups -asynchronous -group [get_clocks cva5_tck]

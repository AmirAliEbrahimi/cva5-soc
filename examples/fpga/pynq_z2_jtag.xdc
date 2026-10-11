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
#
# Queried through the cell rather than by filtering every pin in the design,
# which is the form the constraints methodology check (XDCB) asks for.
create_clock -name cva5_tck -period 40.000 \
    [get_pins -filter {REF_PIN_NAME == TCK} \
        -of_objects [get_cells -hierarchical i_tap_dtmcs]]

# ---- Crossing between TCK and the system clock ------------------------------
# riscv-dbg crosses the two domains with dmi_cdc, a two-phase handshake: the
# request and acknowledge tokens go through two-flop synchronisers and the
# payload sits in a holding register that is stable for the whole handshake.
# So the two clocks must not be timed against each other -- but the payload
# still has to arrive before the receiver's synchroniser releases it, which a
# clock group would not enforce because it drops the paths from analysis
# altogether.
#
# set_max_delay -datapath_only is the constraint that matches this structure:
# it ignores the clock relationship, as a clock group would, while still
# bounding the data path. 10 ns is one system clock, comfortably inside the
# two system clocks the token synchroniser takes, and trivially met given TCK
# is at least four times slower.
set_max_delay -datapath_only -from [get_clocks cva5_tck] \
    -to [get_clocks -filter {NAME != cva5_tck}] 10.000
set_max_delay -datapath_only -from [get_clocks -filter {NAME != cva5_tck}] \
    -to [get_clocks cva5_tck] 10.000

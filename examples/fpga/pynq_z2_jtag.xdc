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
# This is the constraint cdc_2phase_clearable asks for, in its own words
# (common_cells/src/cdc_2phase_clearable.sv:16):
#
#   CONSTRAINT: Requires max_delay of min_period(src_clk_i, dst_clk_i) through
#   the paths async_req, async_ack, async_data.
#
# min_period here is the 10 ns system clock, not the 40 ns TCK. Those three
# nets carry (* dont_touch = "true" *) (lines 86-88 of that file) precisely so
# that they survive synthesis and can be constrained by name, which is the
# hook this uses. Upstream's own synthesis script does the same thing
# (common_cells/test/cdc_2phase_synth.tcl).
#
# Why this replaced a clock-to-clock constraint: the previous version bounded
# every path between the TCK and system clock domains with
# set_max_delay -datapath_only. The value was right but the scope was far
# wider than the CDC, and it is also what provoked the methodology check --
# "Unknown CDC Logic" fires on a crossing covered by set_false_path,
# set_clock_groups or set_max_delay -datapath_only with no two-flop
# synchroniser on the capture side. A plain set_max_delay on named paths is
# none of those three, so this form should satisfy the module's requirement
# without tripping the check.
#
# On the structure itself: the payload genuinely has no synchroniser, and
# that is correct rather than an omission. dmi_cdc carries a 41-bit
# dm::dmi_req_t; synchronising a bus bit-by-bit would let bits resolve
# independently and latch a word mixing old and new values. Instead the
# handshake holds the payload stable and samples it only on the edge of the
# synchronised request (cdc_2phase_clearable.sv:319-322), after three
# synchroniser stages, while the source cannot change it until the
# acknowledge returns (line 255). Three stages are enforced at elaboration
# (line 92).
#
# If these paths now report setup violations, Vivado is including the
# (meaningless) clock relationship between two unrelated clocks. Adding
# -datapath_only back fixes that and reinstates the methodology warning;
# that is the trade, and it is visible in the same run.
set_max_delay 10.000 \
    -from [get_pins -quiet -of_objects \
              [get_nets -quiet -hierarchical -filter {NAME =~ *i_dmi_cdc/*async_*}] \
              -filter {DIRECTION == OUT}] \
    -to   [get_pins -quiet -of_objects \
              [get_nets -quiet -hierarchical -filter {NAME =~ *i_dmi_cdc/*async_*}] \
              -filter {DIRECTION == IN}]

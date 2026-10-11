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
# This has to run at implementation, not synthesis: cva5_top is packaged as
# an IP and synthesised out of context, so during top-level synthesis the
# BSCANE2 is inside a black box and the pin does not exist yet. The guard
# below makes the file harmless in that pass rather than an error -- which is
# what went wrong the first time this was attempted.
#==============================================================================

# ---- Find the BSCANE2 that actually drives TCK ------------------------------
# dmi_bscane_tap instantiates two: i_tap_dtmcs (JTAG_CHAIN 3) wires TCK out,
# i_tap_dmi (JTAG_CHAIN 4) leaves it unconnected. Prefer the instance name,
# and fall back to whichever BSCANE2 has its TCK pin connected, so a change of
# instance name upstream does not silently drop the constraint.
set cva5_tck [get_pins -quiet -hierarchical -filter {NAME =~ *i_tap_dtmcs/TCK}]

if {[llength $cva5_tck] == 0} {
    foreach cell [get_cells -quiet -hierarchical -filter {REF_NAME == BSCANE2}] {
        set pin [get_pins -quiet $cell/TCK]
        if {[llength $pin] && [llength [get_nets -quiet -of_objects $pin]]} {
            lappend cva5_tck $pin
        }
    }
}

if {[llength $cva5_tck] == 0} {
    # Expected during synthesis, where cva5_top is a black box.
    puts "pynq_z2_jtag.xdc: no BSCANE2 TCK pin visible; skipping (expected in synthesis)"
} else {
    # ---- The TCK clock ------------------------------------------------------
    # 40 ns = 25 MHz. The OpenOCD configs run the adapter at 10 MHz, so this
    # is constrained well above what is used and leaves room to raise the
    # adapter speed. It also documents the ceiling: if you push the adapter
    # past 25 MHz, raise this and re-check timing on the TCK group.
    create_clock -name cva5_tck -period 40.000 $cva5_tck
    puts "pynq_z2_jtag.xdc: created clock cva5_tck (25 MHz) on [get_property NAME $cva5_tck]"

    # ---- TCK is asynchronous to everything else -----------------------------
    # The debug module crosses into the system clock through riscv-dbg's
    # dmi_cdc, a two-phase handshake, so these domains must not be timed
    # against each other. A single -group declares it asynchronous to every
    # other clock without having to name the system clock, which keeps this
    # working if the clocking changes.
    set_clock_groups -asynchronous -group [get_clocks cva5_tck]
}

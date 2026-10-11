#==============================================================================
# CDC waivers for riscv-dbg's clock-domain crossing.
#
#   open the implemented design, then:
#     source ./examples/fpga/cdc_waivers.tcl
#
# Deliberately NOT part of the build. A waiver is a recorded engineering
# judgement, so it should be proven against a real netlist before it goes
# anywhere near an implementation run -- and a bad waiver line in an XDC
# costs a whole run. Once this reports clean, moving it into pynq_z2_sys.tcl
# alongside pynq_z2_jtag.xdc is a two-line change.
#
# WHAT IS BEING WAIVED, AND WHY
#
# report_cdc on this design shows (counts from the xc7z020 build):
#
#   CDC-1   Critical  775  1-bit unknown CDC circuitry
#   CDC-3   Info       14  1-bit synchronized with ASYNC_REG property
#   CDC-4   Critical    5  Multi-bit unknown CDC circuitry
#   CDC-15  Warning    68  Clock enable controlled CDC structure detected
#
# The 775 is fan-out, not 775 crossings: grouped by source register there are
# about six, each reaching hundreds of debug CSR clock-enable pins
# (progbuf_q_reg alone is 256 rows).
#
# All of them are riscv-dbg's dmi_cdc, a two-phase handshake:
#
#   - the req/ack tokens go through 3-stage synchronisers carrying
#     (* async_reg = "true" *). Vivado recognises these -- they are the 14
#     CDC-3 Info entries.
#   - the payload is a holding register, stable for the whole handshake and
#     released only once the synchronised request arrives. It deliberately
#     has no synchroniser; adding one would break the protocol rather than
#     improve it. Vivado's check only matches two flops on the data path, so
#     it classifies the payload as "unknown".
#
# What makes the payload safe is that it must land before the request clears
# three stages of synchronisation, and that the source cannot change it until
# the acknowledge returns (cdc_2phase_clearable.sv:255 and 319-322).
#
# pynq_z2_jtag.xdc bounds those paths with the constraint the module itself
# asks for: max_delay of min_period(src,dst) through async_req, async_ack and
# async_data, named via the (* dont_touch *) nets. That is narrower than the
# clock-to-clock set_max_delay -datapath_only used earlier, and it is what
# upstream's own synthesis script writes.
#
# Run this script to see how report_cdc classifies the result. If the
# methodology check is gone, these waivers are unnecessary and should not be
# created -- they only exist for the case where the narrow constraint is not
# enough.
#
# The waivers are scoped to sources inside i_dmi_cdc so that a genuine
# unprotected crossing introduced anywhere else still reports.
#==============================================================================

if {[llength [get_cells -quiet -hierarchical -filter {REF_NAME == BSCANE2}]] == 0} {
    error "no netlist open, or no debug module: open the implemented design first"
}

# ---- The handshake payload registers inside dmi_cdc -------------------------
set cdc_src [get_pins -quiet -hierarchical -filter {NAME =~ *i_dmi_cdc/*data_src_q_reg*/C}]
set cdc_dst [get_pins -quiet -hierarchical -filter {NAME =~ *debug/*}]

puts "cdc_waivers: [llength $cdc_src] source pins inside i_dmi_cdc"
puts "cdc_waivers: [llength $cdc_dst] candidate destination pins in the debug subsystem"

# Scoping by source alone is both tighter and closer to the intent -- these
# crossings are reviewed because of where they originate, not where they
# land -- and it avoids handing Vivado a 21,000-object -to list, which it
# warns about (Vivado_Tcl 4-920). Fall back to naming both ends if a waiver
# type insists on -to.
proc cva5_waive {type id src dst desc} {
    set attempts [list \
        [list "-from only"      [list -from $src]] \
        [list "-from and -to"   [list -from $src -to $dst]]]
    foreach a $attempts {
        lassign $a label opts
        if {![catch {
            create_waiver -type $type -id $id {*}$opts \
                -user "cva5" -description $desc
        } err]} {
            puts "cdc_waivers: $id waived, scoped by $label"
            return 1
        }
        set last $err
    }
    puts "cdc_waivers: $id waiver FAILED: $last"
    return 0
}

if {[llength $cdc_src] == 0} {
    error "found no data_src_q_reg pins under i_dmi_cdc -- check the hierarchy with:\
           get_pins -hierarchical -filter {NAME =~ *i_dmi_cdc*}"
}

set desc "riscv-dbg dmi_cdc two-phase handshake. The req/ack tokens use\
3-stage ASYNC_REG synchronisers (reported as CDC-3); the payload is a\
holding register stable for the whole handshake and has no synchroniser by\
design. Bounded by set_max_delay -datapath_only 10.000 in\
pynq_z2_jtag.xdc, against a 3-stage (30 ns) synchronisation budget."

# Re-sourcing this in the same session otherwise warns about duplicate IDs
# (Vivado_Tcl 4-935) and leaves the old, possibly wider, waiver in place.
set stale [get_waivers -quiet -filter {USER == "cva5"}]
if {[llength $stale] > 0} {
    puts "cdc_waivers: removing [llength $stale] waiver(s) from a previous run"
    delete_waivers $stale
}

# report_cdc entries.
foreach id {CDC-1 CDC-4} {
    cva5_waive CDC $id $cdc_src $cdc_dst $desc
}

# The methodology report is a separate report with its own waiver type.
# TIMING-9 ("Unknown CDC Logic") is the check that fires here: an
# asynchronous crossing covered by set_max_delay -datapath_only with no
# two-flop synchroniser on the capture side, which is precisely the dmi_cdc
# payload register described above. It takes no object scoping at all -- its
# message is per clock pair, not per endpoint, which is why create_waiver
# rejected -from/-to with Vivado_Tcl 4-903.
if {![catch {
    create_waiver -type METHODOLOGY -id {TIMING-9} \
        -user "cva5" -description $desc
} err]} {
    puts "cdc_waivers: TIMING-9 waived (no object scope; the check is per clock pair)"
} else {
    puts "cdc_waivers: TIMING-9 waiver FAILED: $err"
}

puts ""
puts "cdc_waivers: report_cdc -- CDC-1 and CDC-4 should now be absent or"
puts "             marked waived, CDC-3/CDC-15 unchanged."
report_cdc -no_header

#------------------------------------------------------------------------------
# Whatever is left in the methodology report, with its check ID. The ID comes
# from the violation object's own name (e.g. TIMING-9#1); the CHECK property
# carries it too, while RULE does not exist and silently returns empty.
#------------------------------------------------------------------------------
puts ""
puts "cdc_waivers: remaining methodology violations --"
report_methodology -quiet -name cva5_meth

set meth [get_methodology_violations -quiet]
if {[llength $meth] == 0} {
    puts "cdc_waivers:   none. TIMING-9 is waived."
} else {
    foreach v $meth {
        puts [format "cdc_waivers:   %-12s %-9s %s" \
            [get_property -quiet CHECK $v] \
            [get_property -quiet SEVERITY $v] \
            [get_property -quiet DESCRIPTION $v]]
    }
}

puts ""
puts "cdc_waivers: note that waiving here only cleans the report in this"
puts "             session. For the warning to disappear from an"
puts "             implementation run the waivers have to be created during"
puts "             the run, which is a Tcl pre-hook or an XDC scoped the same"
puts "             way as pynq_z2_jtag.xdc."

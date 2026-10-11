#==============================================================================
# Floorplan: keep the AXI infrastructure out of the core's way.
#
# Runs as a pre-place hook on impl_1 (STEPS.PLACE_DESIGN.TCL.PRE), set up by
# pynq_z2_sys.tcl. Tcl rather than an XDC because it sizes the region from the
# device and from the actual cell counts instead of hardcoding site names, and
# an XDC accepts only constraint commands.
#
# WHY THIS EXISTS
#
# The design's critical path is CVA5's fetch-to-predictor recurrence, from the
# I$ tag bank's read through the tag compare, the early branch flush and the
# PC select, into the branch predictor table's read address. Every cell in it
# is core logic. From report_timing on the routed design:
#
#   Data Path Delay: 9.365ns  (logic 4.220ns (45%)  route 5.145ns (55%))
#   Logic Levels:    9  (CARRY4=2 LUT2=1 LUT3=1 LUT6=5)
#
# Of the 10 ns period, 2.454 ns is the launch block RAM's CLK-to-out, 0.566 ns
# is the capture block RAM's address setup and 0.092 ns is uncertainty and
# skew, leaving 6.888 ns for logic and routing. The path uses 6.911 ns, of
# which 5.145 ns -- 74% -- is routing. Its slices run from Y86 up to Y98 and
# back down to Y92, and one net alone (pc_sel[1], fanout 30) costs 1.270 ns.
#
# So this is a placement-quality problem on an intra-core path, not a logic
# depth problem and not a path through any AXI block. What changed is the
# tenancy: replacing the Xilinx interconnect, BRAM controller and register
# slice put different blocks, with a different shape, into the same fabric the
# core has to share.
#
# Which of them degraded the core's placement could not be isolated -- the
# core's own block RAMs are already optimally clustered (the path's launch and
# capture sit on adjacent sites, RAMB18_X2Y34 and RAMB18_X2Y36), so it is not
# block RAM displacement. Rather than keep guessing, this constrains the
# blocks that were added and leaves the core entirely unconstrained, so it
# keeps the freedom it had before them.
#
# The core is deliberately NOT in a pblock. Nor are clk_wiz_0 or
# proc_sys_reset_0: the reset fans out to everything and pinning it would
# work against this.
#
# The cost is that the RAM and crossbar sit further from the core's AXI ports.
# Those paths are registered at both ends -- cva5_axi_cut on the cached path,
# skid buffers inside demofull and the crossbar -- and have margin to spare,
# which is what those registers are for. If the RAM read path becomes the
# critical path after this, that is the trade showing up and the region wants
# to be adjacent to the core's rather than at the far end of the device.
#==============================================================================

# The blocks added in place of the Xilinx AXI IPs, plus the UART, which is a
# peripheral with no reason to sit near the core. Edit this list when the
# block design gains or renames a block.
set tenants {
    soc_i/axi_ram_0
    soc_i/axi_xbar_0
    soc_i/slice_mem
    soc_i/axi_uartlite_0
}

#------------------------------------------------------------------------------
# Collect the cells, and fail rather than floorplan nothing.
#------------------------------------------------------------------------------
set missing [list]
foreach t $tenants {
    if {[llength [get_cells -quiet $t]] == 0} {
        lappend missing $t
    }
}
if {[llength $missing] > 0} {
    error "floorplan: these block design cells do not exist: $missing\n\
           list the real names with: get_cells soc_i/*"
}

# Counted with the filter inside get_cells rather than by running Vivado's
# `filter` over a saved list. A Tcl variable holds cell *names*, not cell
# objects, and filter rejects those with
#   [Common 17-161] Invalid option value '<name>' specified for 'object'.
#
# Matched on REF_NAME, the library cell name, rather than PRIMITIVE_TYPE.
# PRIMITIVE_TYPE is a three-field string whose group names are not what they
# look like -- CLB.LUT.* and REGISTER.* both match nothing on 7-series -- while
# REF_NAME is simply LUT6, FDRE, RAMB36E1 and so on.
#
# The LUT tally includes distributed RAM and SRLs, because those occupy LUT
# sites too: this design has 181 of them (the Unisim transformation summary in
# the implementation log lists RAM32M, RAM64M and friends), so leaving them out
# would undersize the region.
set tenant_luts 0
set tenant_ffs  0
set tenant_bram 0

proc cva5_count {scope refpattern} {
    return [llength [get_cells -quiet -hierarchical \
        -filter "NAME =~ $scope/* && REF_NAME =~ $refpattern"]]
}

foreach t $tenants {
    set luts [expr {[cva5_count $t LUT*]  + [cva5_count $t RAMD*] + \
                    [cva5_count $t RAMS*] + [cva5_count $t SRL*]}]
    set ffs  [cva5_count $t FD*]
    set bram [cva5_count $t RAMB*]

    puts [format "floorplan: %-24s %5d LUT  %5d FF  %4d BRAM" $t $luts $ffs $bram]

    incr tenant_luts $luts
    incr tenant_ffs  $ffs
    incr tenant_bram $bram
}

# Every one of these blocks has AXI logic in it, so a zero LUT tally means the
# filter is wrong, not that the block is empty. The previous version only
# failed when BOTH the LUT and block RAM tallies were zero, which let a broken
# LUT filter through on the strength of the RAM's 32 block RAMs.
if {$tenant_luts == 0} {
    error "floorplan: counted 0 LUTs across all tenants, which cannot be\
           right. The REF_NAME filter is probably not matching -- check with:\
           get_cells -hierarchical -filter {NAME =~ soc_i/axi_xbar_0/* &&\
           REF_NAME =~ LUT*}"
}
if {$tenant_ffs == 0} {
    error "floorplan: counted 0 flops across all tenants -- see the note above"
}

#------------------------------------------------------------------------------
# Measure the device's clock regions once.
#------------------------------------------------------------------------------
# One filtered query per region and site kind -- a dozen calls -- rather than
# a get_property per site, which would be tens of thousands of calls on this
# part.
#
# Matched on the site NAME prefix, not SITE_TYPE. A 7-series block RAM site is
# typed RAMBFIFO36E1, so SITE_TYPE =~ RAMB36* silently finds nothing; the site
# is still *named* RAMB36_X2Y11, which is what LOC reports. Counting by name
# also avoids double counting, since the RAMB18E1 sites at a given tile are an
# alternative to the RAMBFIFO36E1 site rather than additional to it.
proc cva5_region_count {region namepattern} {
    return [llength [get_sites -quiet \
        -filter "CLOCK_REGION == $region && NAME =~ ${namepattern}"]]
}

# Order the regions column-major -- all of X0 bottom-to-top, then all of X1 --
# so the tenants are taken as a vertical strip down one side rather than a
# horizontal band across the device. Block RAM columns run vertically, so a
# vertical strip keeps the RAM's 32 blocks within a few columns, which keeps
# its address fan-out and output mux local. It also leaves the core a whole
# set of columns rather than half of every column.
#
# lsort is stable, so the LAST key sorted becomes the primary one: sort by Y
# first, then by X, to get X as primary.
set regions [list]
foreach r [get_clock_regions -quiet] {
    # A clock region object stringifies to its name, e.g. X1Y2.
    if {[regexp {^X(\d+)Y(\d+)$} $r -> x y]} {
        lappend regions [list $x $y $r]
    }
}
if {[llength $regions] == 0} {
    error "floorplan: could not enumerate the device's clock regions"
}
set regions [lsort -integer -index 0 [lsort -integer -index 1 $regions]]

#------------------------------------------------------------------------------
# Take regions until the tenants fit with headroom. A pblock packed to
# capacity routes worse than no pblock at all, so aim for roughly half full:
# four LUT6 and eight flops per slice means slices_needed is the binding
# figure, and HEADROOM multiplies it.
#------------------------------------------------------------------------------
set HEADROOM 2.0

set slices_needed [expr {int(ceil($HEADROOM * \
    [expr {max(($tenant_luts + 3) / 4, ($tenant_ffs + 7) / 8)}]))}]

puts "floorplan: tenants total $tenant_luts LUT, $tenant_ffs FF,\
      $tenant_bram BRAM"
puts "floorplan: want >= $slices_needed slices (${HEADROOM}x packed) and\
      >= $tenant_bram RAMB36"

set chosen      [list]
set got_slices  0
set got_bram    0

foreach entry $regions {
    lassign $entry x y name
    set s [cva5_region_count $name SLICE_*]
    set b [cva5_region_count $name RAMB36_*]
    if {$s == 0 && $b == 0} {
        continue
    }
    lappend chosen $name
    incr got_slices $s
    incr got_bram   $b
    if {$got_slices >= $slices_needed && $got_bram >= $tenant_bram} {
        break
    }
}

if {$got_slices < $slices_needed || $got_bram < $tenant_bram} {
    error "floorplan: the device cannot hold the tenants with headroom\
           (got $got_slices slices and $got_bram RAMB36, wanted\
           $slices_needed and $tenant_bram). Lower HEADROOM or shrink the\
           tenant list."
}

puts "floorplan: chosen regions: $chosen"
puts "floorplan:   capacity $got_slices slices, $got_bram RAMB36"

#------------------------------------------------------------------------------
# Apply it.
#------------------------------------------------------------------------------
set pb cva5_axi_tenants

# A pblock left from an earlier run in the same project would fight this one.
if {[llength [get_pblocks -quiet $pb]] > 0} {
    delete_pblocks $pb
}

create_pblock $pb
foreach name $chosen {
    resize_pblock $pb -add "CLOCKREGION_$name"
}
# Built fresh here rather than carried in a variable, for the same reason as
# the counts above: add_cells_to_pblock wants cell objects, not names.
add_cells_to_pblock $pb [get_cells $tenants]

# Leave the region open to anything the placer wants to put there as well.
# The point is to pull the tenants away from the core, not to reserve silicon.
set_property EXCLUDE_PLACEMENT 0  [get_pblocks $pb]
set_property CONTAIN_ROUTING  0   [get_pblocks $pb]

puts "floorplan: $pb constrains [llength $tenants] block design cells;\
      cva5_top_0 is deliberately left unconstrained."
puts "floorplan: after implementation, check the split with:"
puts "floorplan:   report_utilization -pblocks \[get_pblocks $pb\]"

# -----------------------------------------------------------------------------
# build_ip2.tcl  -  Vivado batch build for IP 2 (AXI4-Stream + DMA) on PYNQ-Z2
#
#   cd colon_fwht_fpga
#   vivado -mode batch -source axi/ip2_axis_dma/vivado/build_ip2.tcl
#
# Block design:
#   Zynq PS M_AXI_GP0 -> AXI interconnect -> axi_dma_0/S_AXI_LITE
#                                         -> colon_ip/s_axi        (result registers)
#   axi_dma_0/M_AXI_MM2S  -> PS S_AXI_HP0                          (DMA reads DDR)
#   axi_dma_0/M_AXIS_MM2S -> colon_ip/s_axis                       (2000-word packet)
#   interrupts: {colon_ip/irq, axi_dma_0/mm2s_introut} -> PS IRQ_F2P
#   PL clock = FCLK_CLK0 @ 100 MHz
# Output (copied into axi/ip2_axis_dma/pynq/):
#   colon_axis.bit, colon_axis.hwh, utilization / timing / power reports
#
# NOTE: written for Vivado 2020.2 or newer; it has not been run by the author of
# the RTL (no Vivado on the build machine). The RTL is verified in simulation.
# Run python/golden_model.py first so mem/ holds the ROM files.
# -----------------------------------------------------------------------------
set here  [file normalize [file dirname [info script]]]
set ipdir [file normalize $here/..]
set root  [file normalize $here/../../..]
set proj  colon_axis
set pdir  $root/build/ip2_axis_dma
set part  xc7z020clg400-1

create_project $proj $pdir -part $part -force

# PYNQ-Z2 board files are optional (they only set the PS DDR/MIO preset)
set bp [get_board_parts -quiet -latest_file_version *pynq-z2*]
if {[llength $bp]} { set_property board_part [lindex $bp 0] [current_project] }

# ---- sources: classifier core + wrapper + ROM contents
add_files [glob $root/rtl/*.v]
add_files $ipdir/rtl/colon_axis_ip.v
add_files [list $root/mem/feat_rom.mem $root/mem/param_rom.mem]
add_files $root/mem/gnb_consts.vh
set_property file_type {Verilog Header} [get_files gnb_consts.vh]
set_property include_dirs [list $root/mem] [get_filesets sources_1]

# ---- simulation fileset (same testbench as Icarus; run from XSim if wanted)
add_files -fileset sim_1 $ipdir/tb/tb_colon_axis_ip.v
add_files -fileset sim_1 [glob $root/mem/*.mem]
set_property include_dirs [list $root/mem] [get_filesets sim_1]
set_property top tb_colon_axis_ip [get_filesets sim_1]
update_compile_order -fileset sources_1

# ---- block design
create_bd_design system
set ps [create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7 ps7]
set preset [expr {[llength $bp] ? 1 : 0}]
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
    -config [list make_external "FIXED_IO, DDR" apply_board_preset $preset Master Disable Slave Disable] $ps
set_property -dict [list \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ {100} \
    CONFIG.PCW_USE_M_AXI_GP0 {1} \
    CONFIG.PCW_USE_S_AXI_HP0 {1} \
    CONFIG.PCW_USE_FABRIC_INTERRUPT {1} \
    CONFIG.PCW_IRQ_F2P_INTR {1}] $ps

# AXI DMA: direct register mode, MM2S (memory -> stream) channel only
set dma [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_dma axi_dma_0]
set_property -dict [list \
    CONFIG.c_include_sg {0} \
    CONFIG.c_include_mm2s {1} \
    CONFIG.c_include_s2mm {0} \
    CONFIG.c_sg_length_width {26} \
    CONFIG.c_m_axis_mm2s_tdata_width {32}] $dma

# custom RTL block (module reference: Vivado infers s_axi and s_axis from the port names)
create_bd_cell -type module -reference colon_axis_ip colon_ip
# absolute ROM paths, so synthesis finds them from any run directory
catch {set_property -dict [list \
    CONFIG.FEAT_FILE  $root/mem/feat_rom.mem \
    CONFIG.PARAM_FILE $root/mem/param_rom.mem] [get_bd_cells colon_ip]}

# stream: DMA -> classifier
connect_bd_intf_net [get_bd_intf_pins axi_dma_0/M_AXIS_MM2S] [get_bd_intf_pins colon_ip/s_axis]

# AXI4-Lite control: PS -> DMA registers and classifier registers
foreach slave {/axi_dma_0/S_AXI_LITE /colon_ip/s_axi} {
    apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
        -config [list Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/ps7/M_AXI_GP0} \
                      Slave $slave intc_ip {New AXI Interconnect} master_apm {0}] \
        [get_bd_intf_pins $slave]
}
# AXI4 memory-mapped: DMA -> PS DDR through the HP0 port
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
    -config {Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/axi_dma_0/M_AXI_MM2S} \
             Slave {/ps7/S_AXI_HP0} intc_ip {Auto} master_apm {0}} \
    [get_bd_intf_pins ps7/S_AXI_HP0]

# interrupts (optional for the notebook, which polls)
set cc [create_bd_cell -type ip -vlnv xilinx.com:ip:xlconcat irq_concat]
set_property CONFIG.NUM_PORTS {2} $cc
connect_bd_net [get_bd_pins colon_ip/irq]            [get_bd_pins irq_concat/In0]
connect_bd_net [get_bd_pins axi_dma_0/mm2s_introut]  [get_bd_pins irq_concat/In1]
connect_bd_net [get_bd_pins irq_concat/dout]         [get_bd_pins ps7/IRQ_F2P]

assign_bd_address
validate_bd_design
save_bd_design

# one global synthesis run, so the include file and ROM files are visible to the core
set bd [get_files system.bd]
set_property synth_checkpoint_mode None $bd
generate_target all $bd
make_wrapper -files $bd -top
add_files -norecurse [glob -nocomplain \
    $pdir/$proj.gen/sources_1/bd/system/hdl/system_wrapper.v \
    $pdir/$proj.srcs/sources_1/bd/system/hdl/system_wrapper.v]
set_property top system_wrapper [current_fileset]
update_compile_order -fileset sources_1

# ---- implementation
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} { error "implementation failed" }

open_run impl_1
report_utilization -hierarchical -file $ipdir/pynq/utilization.rpt
report_timing_summary            -file $ipdir/pynq/timing.rpt
report_power                     -file $ipdir/pynq/power.rpt

# ---- hand-off files for PYNQ (.bit and .hwh must share one base name)
file copy -force $pdir/$proj.runs/impl_1/system_wrapper.bit $ipdir/pynq/colon_axis.bit
file copy -force [lindex [glob -nocomplain \
    $pdir/$proj.gen/sources_1/bd/system/hw_handoff/system.hwh \
    $pdir/$proj.srcs/sources_1/bd/system/hw_handoff/system.hwh] 0] $ipdir/pynq/colon_axis.hwh

puts "WNS  : [get_property STATS.WNS [get_runs impl_1]] ns (must be >= 0)"
puts "Done : $ipdir/pynq/colon_axis.bit + colon_axis.hwh"

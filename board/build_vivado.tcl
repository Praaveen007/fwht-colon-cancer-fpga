# Vivado batch build for the PYNQ-Z2 stand-alone demo.
#   cd colon_fwht_fpga
#   vivado -mode batch -source board/build_vivado.tcl
# Output: build/colon_fwht.runs/impl_1/pynqz2_demo_top.bit  + utilization / timing reports

set root  [file normalize [file dirname [info script]]/..]
set proj  colon_fwht
set part  xc7z020clg400-1

create_project $proj $root/build -part $part -force

add_files [glob $root/rtl/*.v]
add_files [list $root/board/btn_pulse.v $root/board/pynqz2_demo_top.v]
# ROM init files ($readmemh finds them by name once they are in the project)
add_files [glob $root/mem/*.mem]
add_files $root/mem/gnb_consts.vh
set_property file_type {Verilog Header} [get_files gnb_consts.vh]
set_property include_dirs [list $root/mem] [get_filesets sources_1]
add_files -fileset constrs_1 $root/board/pynqz2.xdc

# simulation fileset (same testbench as Icarus)
add_files -fileset sim_1 $root/tb/tb_colon_classifier.v
set_property include_dirs [list $root/mem] [get_filesets sim_1]
set_property top tb_colon_classifier [get_filesets sim_1]

set_property top pynqz2_demo_top [current_fileset]
update_compile_order -fileset sources_1

launch_runs synth_1 -jobs 4
wait_on_run synth_1
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1

open_run impl_1
report_utilization    -file $root/build/utilization.rpt
report_timing_summary -file $root/build/timing.rpt
puts "Bitstream: $root/build/$proj.runs/impl_1/pynqz2_demo_top.bit"

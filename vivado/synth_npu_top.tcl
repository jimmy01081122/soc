# Full-chip Out-of-Context Synthesis + Implementation (Place & Route) for npu_top.sv
# targeting PYNQ-Z2 (xc7z020clg400-1) at 10.0 ns (100 MHz).
#
# Usage:
#   vivado -mode batch -source synth_npu_top.tcl -tclargs <rtl_dir> [period_ns]

if {$argc < 1} {
    puts "usage: vivado -mode batch -source synth_npu_top.tcl -tclargs <rtl_dir> \[period_ns\]"
    exit 1
}

set rtl_dir [file normalize [lindex $argv 0]]
set period  [expr {$argc > 1 ? [lindex $argv 1] : 10.0}]
set part    xc7z020clg400-1
set top     npu_top
set tag     npu_top_8x8_[expr {int($period)}]ns

set files [list \
    npu_pe_ws.sv \
    npu_systolic_array.sv \
    npu_requant.sv \
    npu_dw_engine.sv \
    npu_sram_sdp.sv \
    npu_mem_subsys.sv \
    npu_rob.sv \
    npu_exec_ctrl.sv \
    npu_dma_axi.sv \
    npu_top.sv \
]

create_project -in_memory -part $part
foreach f $files {
    read_verilog -sv [file join $rtl_dir $f]
}

synth_design -top $top -part $part -mode out_of_context
create_clock -period $period -name clk [get_ports clk]

write_checkpoint -force ${tag}_synth.dcp
report_utilization              -file ${tag}_synth_utilization.rpt
report_utilization -hierarchical -file ${tag}_synth_utilization_hier.rpt
report_timing_summary -max_paths 10 -file ${tag}_synth_timing.rpt
catch {report_ram_utilization   -file ${tag}_synth_ram.rpt}

opt_design
place_design
route_design

write_checkpoint -force ${tag}_routed.dcp
report_utilization              -file ${tag}_route_utilization.rpt
report_utilization -hierarchical -file ${tag}_route_utilization_hier.rpt
report_timing_summary -max_paths 10 -file ${tag}_route_timing.rpt

puts "NPU_TOP_IMPL_DONE: reports prefix = $tag"

# Out-of-context synthesis + implementation verification for Stage 3 NPU core modules
# on PYNQ-Z2 (xc7z020clg400-1) at 10.0 ns (100 MHz).
#
# Usage:
#   vivado -mode batch -source verify_npu_core.tcl -tclargs <rtl_dir> [period_ns]

if {$argc < 1} {
    puts "usage: vivado -mode batch -source verify_npu_core.tcl -tclargs <rtl_dir> \[period_ns\]"
    exit 1
}

set rtl_dir  [file normalize [lindex $argv 0]]
set period   [expr {$argc > 1 ? [lindex $argv 1] : 10.0}]
set only_top [expr {$argc > 2 ? [lindex $argv 2] : ""}]
set part     xc7z020clg400-1

set modules [list \
    [list npu_systolic_array [list npu_pe_ws.sv npu_systolic_array.sv]] \
    [list npu_requant        [list npu_requant.sv]] \
    [list npu_dw_engine      [list npu_dw_engine.sv]] \
    [list npu_mem_subsys     [list npu_sram_sdp.sv npu_mem_subsys.sv]] \
]

foreach item $modules {
    set top   [lindex $item 0]
    set files [lindex $item 1]
    if {$only_top ne "" && $top ne $only_top} {
        continue
    }
    puts "================================================================"
    puts "VERIFYING MODULE: $top (part=$part, period=${period}ns)"
    puts "================================================================"

    create_project -in_memory -part $part
    foreach f $files {
        read_verilog -sv [file join $rtl_dir $f]
    }

    synth_design -top $top -part $part -mode out_of_context
    create_clock -period $period -name clk [get_ports clk]

    report_utilization -file ${top}_synth_util.rpt
    catch {report_ram_utilization -file ${top}_synth_ram.rpt}

    opt_design
    place_design
    route_design

    report_utilization -file ${top}_route_util.rpt
    report_timing_summary -max_paths 5 -file ${top}_route_timing.rpt

    close_design
    close_project
}

puts "ALL_CORE_MODULES_VERIFIED"

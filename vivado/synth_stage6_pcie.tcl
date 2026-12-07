# Vivado 2025.2 OOC Synthesis for Stage 6 modules on PYNQ-Z2 (xc7z020clg400-1, 100 MHz).
# Synthesizes:
#   1) npu_mmio_ring     (real hardware cost of Config B/C/D MMIO + Descriptor Ring wrapper)
#   2) axi4_pcie_bridge  (verifies synthesizability of the parameterized PCIe timing model)

set part     "xc7z020clg400-1"
set src_dir  [lindex $argv 0]
set out_dir  [lindex $argv 1]
file mkdir $out_dir

proc run_ooc {top sv_file part out_dir} {
    create_project -in_memory -part $part
    read_verilog -sv $sv_file
    synth_design -top $top -part $part -mode out_of_context
    create_clock -name clk -period 10.000 [get_ports clk]
    report_utilization -file "${out_dir}/${top}_10ns_synth_util.rpt"
    report_timing_summary -delay_type max -report_unconstrained -max_paths 5 \
        -file "${out_dir}/${top}_10ns_synth_timing.rpt"
    close_project
}

run_ooc "npu_mmio_ring"    "${src_dir}/npu_mmio_ring.sv"    $part $out_dir
run_ooc "axi4_pcie_bridge" "${src_dir}/axi4_pcie_bridge.sv" $part $out_dir
puts "STAGE6_VIVADO_SYNTH_DONE"

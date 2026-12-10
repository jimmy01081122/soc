# Vivado 2025.2 Full Bitstream Build for Stage 5 on PYNQ-Z2 (xc7z020clg400-1)
#
# Architecture (Config B Real Silicon):
#   Zynq7 PS (ARM Cortex-A9 running PYNQ Ubuntu Linux, 50 MHz crystal, 512 MB DDR3)
#     |-- M_AXI_GP0 (32b @ 100 MHz) --> AXI SmartConnect --> pynq_z2_npu_0/s_axil @ 0x4000_0000 (64K)
#     |<-- S_AXI_HP0 (64b @ 100 MHz) <-- AXI SmartConnect <-- pynq_z2_npu_0/m_axi_dma (128b R/W)
#     |<-- S_AXI_HP1 (64b @ 100 MHz) <-- AXI SmartConnect <-- pynq_z2_npu_0/m_axi_desc (128b R-only)
#     |<-- IRQ_F2P[0]                <-- pynq_z2_npu_0/irq_out
#     `-- External led[3:0]          <-- LD0..LD3 (heartbeat / busy / irq / rst_n)
#
# Usage:
#   vivado -mode batch -source build_pynq_z2_npu.tcl -tclargs <src_dir> <out_dir> [freq_mhz]

if {$argc < 2} {
    puts "usage: vivado -mode batch -source build_pynq_z2_npu.tcl -tclargs <src_dir> <out_dir> \[freq_mhz\]"
    exit 1
}

set src_dir  [file normalize [lindex $argv 0]]
set out_dir  [file normalize [lindex $argv 1]]
set freq_mhz [expr {$argc > 2 ? [lindex $argv 2] : 100}]
set part     xc7z020clg400-1
set proj     pynq_z2_npu_v02
set proj_dir [file join $out_dir proj]

file mkdir $out_dir
create_project -force $proj $proj_dir -part $part

# Add all NPU v0.2 SV sources, MMIO Ring SV source, and Verilog-2001 BD wrapper
set rtl_files [list \
    [file join $src_dir npu_pe_ws.sv] \
    [file join $src_dir npu_systolic_array.sv] \
    [file join $src_dir npu_requant.sv] \
    [file join $src_dir npu_dw_engine.sv] \
    [file join $src_dir npu_sram_sdp.sv] \
    [file join $src_dir npu_mem_subsys.sv] \
    [file join $src_dir npu_rob.sv] \
    [file join $src_dir npu_exec_ctrl.sv] \
    [file join $src_dir npu_dma_axi.sv] \
    [file join $src_dir npu_top.sv] \
    [file join $src_dir npu_mmio_ring.sv] \
    [file join $src_dir pynq_z2_npu_bd_wrapper.v] \
]
add_files -norecurse $rtl_files
add_files -fileset constrs_1 -norecurse [file join $src_dir pynq_z2_leds.xdc]
update_compile_order -fileset sources_1

# -----------------------------------------------------------------------------
# Create Block Design: system.bd
# -----------------------------------------------------------------------------
create_bd_design "system"

# 1. Zynq7 Processing System configured for TUL PYNQ-Z2 (50 MHz crystal, 512 MB DDR3)
create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 ps7
set_property -dict [list \
    CONFIG.PCW_CRYSTAL_PERIPHERAL_FREQMHZ {50} \
    CONFIG.PCW_APU_PERIPHERAL_FREQMHZ {650} \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $freq_mhz \
    CONFIG.PCW_EN_CLK0_PORT {1} \
    CONFIG.PCW_EN_RST0_PORT {1} \
    CONFIG.PCW_USE_M_AXI_GP0 {1} \
    CONFIG.PCW_USE_S_AXI_HP0 {1} \
    CONFIG.PCW_S_AXI_HP0_DATA_WIDTH {64} \
    CONFIG.PCW_USE_S_AXI_HP1 {1} \
    CONFIG.PCW_S_AXI_HP1_DATA_WIDTH {64} \
    CONFIG.PCW_USE_FABRIC_INTERRUPT {1} \
    CONFIG.PCW_IRQ_F2P_INTR {1} \
    CONFIG.PCW_UIPARAM_DDR_PARTNO {MT41K256M16 RE-125} \
    CONFIG.PCW_UIPARAM_DDR_BUS_WIDTH {16 Bit} \
    CONFIG.PCW_UIPARAM_DDR_FREQ_MHZ {525} \
    CONFIG.PCW_UIPARAM_DDR_BOARD_DELAY0 {0.223} \
    CONFIG.PCW_UIPARAM_DDR_BOARD_DELAY1 {0.212} \
    CONFIG.PCW_UIPARAM_DDR_BOARD_DELAY2 {0.085} \
    CONFIG.PCW_UIPARAM_DDR_BOARD_DELAY3 {0.092} \
    CONFIG.PCW_UIPARAM_DDR_DQS_TO_CLK_DELAY_0 {0.040} \
    CONFIG.PCW_UIPARAM_DDR_DQS_TO_CLK_DELAY_1 {0.058} \
    CONFIG.PCW_UIPARAM_DDR_DQS_TO_CLK_DELAY_2 {-0.009} \
    CONFIG.PCW_UIPARAM_DDR_DQS_TO_CLK_DELAY_3 {-0.033} \
    CONFIG.PCW_UART0_PERIPHERAL_ENABLE {1} \
    CONFIG.PCW_UART0_UART0_IO {MIO 14 .. 15} \
    CONFIG.PCW_ENET0_PERIPHERAL_ENABLE {1} \
    CONFIG.PCW_ENET0_ENET0_IO {MIO 16 .. 27} \
    CONFIG.PCW_ENET0_GRP_MDIO_ENABLE {1} \
    CONFIG.PCW_ENET0_GRP_MDIO_IO {MIO 52 .. 53} \
    CONFIG.PCW_SD0_PERIPHERAL_ENABLE {1} \
    CONFIG.PCW_SD0_SD0_IO {MIO 40 .. 45} \
    CONFIG.PCW_SD0_GRP_CD_ENABLE {1} \
    CONFIG.PCW_SD0_GRP_CD_IO {MIO 47} \
    CONFIG.PCW_USB0_PERIPHERAL_ENABLE {1} \
    CONFIG.PCW_USB0_USB0_IO {MIO 28 .. 39} \
    CONFIG.PCW_PRESET_BANK1_VOLTAGE {LVCMOS 1.8V} \
] [get_bd_cells ps7]

# Expose DDR and FIXED_IO ports
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
    -config {make_external "FIXED_IO, DDR" Master "Disable" Slave "Disable"} [get_bd_cells ps7]

# 2. Processor System Reset
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_ps7
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] [get_bd_pins rst_ps7/slowest_sync_clk]
connect_bd_net [get_bd_pins ps7/FCLK_RESET0_N] [get_bd_pins rst_ps7/ext_reset_in]

# 3. Custom NPU v0.2 + MMIO Ring Module Reference
create_bd_cell -type module -reference pynq_z2_npu_bd_wrapper npu_v02_0
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] [get_bd_pins npu_v02_0/aclk]
connect_bd_net [get_bd_pins rst_ps7/peripheral_aresetn] [get_bd_pins npu_v02_0/aresetn]
connect_bd_net [get_bd_pins npu_v02_0/irq_out] [get_bd_pins ps7/IRQ_F2P]

# External LED port
create_bd_port -dir O -from 3 -to 0 led
connect_bd_net [get_bd_pins npu_v02_0/led] [get_bd_ports led]

# 4. AXI SmartConnects:
#    - smc_gp0: ps7/M_AXI_GP0 (32b AXI3) -> npu_v02_0/s_axil (32b AXI4-Lite)
#    - smc_hp0: npu_v02_0/m_axi_dma (128b AXI4) -> ps7/S_AXI_HP0 (64b AXI3)
#    - smc_hp1: npu_v02_0/m_axi_desc (128b AXI4 R-only) -> ps7/S_AXI_HP1 (64b AXI3)
create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smc_gp0
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] [get_bd_cells smc_gp0]

create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smc_hp0
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] [get_bd_cells smc_hp0]

create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smc_hp1
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] [get_bd_cells smc_hp1]

# Clocks & Resets for all AXI buses
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] \
    [get_bd_pins ps7/M_AXI_GP0_ACLK] \
    [get_bd_pins ps7/S_AXI_HP0_ACLK] \
    [get_bd_pins ps7/S_AXI_HP1_ACLK] \
    [get_bd_pins smc_gp0/aclk] \
    [get_bd_pins smc_hp0/aclk] \
    [get_bd_pins smc_hp1/aclk]

connect_bd_net [get_bd_pins rst_ps7/peripheral_aresetn] \
    [get_bd_pins smc_gp0/aresetn] \
    [get_bd_pins smc_hp0/aresetn] \
    [get_bd_pins smc_hp1/aresetn]

# AXI Interface Connections
connect_bd_intf_net [get_bd_intf_pins ps7/M_AXI_GP0]     [get_bd_intf_pins smc_gp0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins smc_gp0/M00_AXI]   [get_bd_intf_pins npu_v02_0/s_axil]

connect_bd_intf_net [get_bd_intf_pins npu_v02_0/m_axi_dma]  [get_bd_intf_pins smc_hp0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins smc_hp0/M00_AXI]      [get_bd_intf_pins ps7/S_AXI_HP0]

connect_bd_intf_net [get_bd_intf_pins npu_v02_0/m_axi_desc] [get_bd_intf_pins smc_hp1/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins smc_hp1/M00_AXI]      [get_bd_intf_pins ps7/S_AXI_HP1]

# 5. Address Assignments
assign_bd_address -target_address_space /ps7/Data [get_bd_addr_segs npu_v02_0/s_axil/reg0] -force
set_property offset 0x40000000 [get_bd_addr_segs {ps7/Data/SEG_npu_v02_0_reg0}]
set_property range  64K        [get_bd_addr_segs {ps7/Data/SEG_npu_v02_0_reg0}]

assign_bd_address -target_address_space /npu_v02_0/m_axi_dma  [get_bd_addr_segs ps7/S_AXI_HP0/HP0_DDR_LOWOCM] -force
assign_bd_address -target_address_space /npu_v02_0/m_axi_desc [get_bd_addr_segs ps7/S_AXI_HP1/HP1_DDR_LOWOCM] -force

validate_bd_design
save_bd_design

# Generate BD output products (including .hwh needed by PYNQ Overlay!)
set bd_file [get_files system.bd]
generate_target all $bd_file
make_wrapper -files $bd_file -top
set wrapper_v [file join $proj_dir ${proj}.gen sources_1 bd system hdl system_wrapper.v]
add_files -norecurse $wrapper_v
set_property top system_wrapper [current_fileset]
update_compile_order -fileset sources_1

# -----------------------------------------------------------------------------
# Full Synthesis, Place & Route, and Bitstream Generation (4 threads)
# -----------------------------------------------------------------------------
set_param general.maxThreads 4
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    puts "ERROR: synth_1 failed!"
    exit 1
}

# Enable post-place phys_opt_design for clean 100 MHz timing closure
set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
    puts "ERROR: impl_1 failed!"
    exit 1
}

# Open routed checkpoint and export reports + .bit + .hwh for PYNQ-Z2
open_run impl_1
report_utilization              -file [file join $out_dir ${proj}_route_utilization.rpt]
report_utilization -hierarchical -file [file join $out_dir ${proj}_route_utilization_hier.rpt]
report_timing_summary -max_paths 10 -file [file join $out_dir ${proj}_route_timing.rpt]

set bit_src [file join $proj_dir ${proj}.runs impl_1 system_wrapper.bit]
set hwh_src [file join $proj_dir ${proj}.gen sources_1 bd system hw_handoff system.hwh]
file copy -force $bit_src [file join $out_dir ${proj}.bit]
file copy -force $hwh_src [file join $out_dir ${proj}.hwh]

puts "PYNQ_Z2_BITSTREAM_DONE: [file join $out_dir ${proj}.bit] + [file join $out_dir ${proj}.hwh]"

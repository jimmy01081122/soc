// Verilog-2001 Top-Level Module Reference for Vivado IP Integrator (PYNQ-Z2 Stage 5).
//
// Instantiates:
//   - npu_mmio_ring.sv (32-bit AXI4-Lite MMIO + 32B Descriptor Prefetch Ring)
//   - npu_top.sv       (Custom SV NPU v0.2: 8x8 WS Systolic + 8-Lane DW + 96KB SRAM)
//
// Exposes two independent 128-bit AXI4 Master interfaces (m_axi_dma -> S_AXI_HP0,
// m_axi_desc -> S_AXI_HP1) so Descriptor Fetch and NPU Load/Store DMA run with zero
// bus contention over Zynq-7020 PS DDR3, plus 4 diagnostic LEDs (LD0..LD3).

`timescale 1ns / 1ps

module pynq_z2_npu_bd_wrapper #(
    parameter integer AXI_ADDR_W = 32,
    parameter integer AXI_DATA_W = 128,
    parameter integer AXI_ID_W   = 4
) (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axil:m_axi_dma:m_axi_desc, ASSOCIATED_RESET aresetn, FREQ_HZ 100000000" *)
    input  wire                     aclk,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                     aresetn,

    // -------------------------------------------------------------------------
    // AXI4-Lite Slave (CPU MMIO via Zynq M_AXI_GP0)
    // -------------------------------------------------------------------------
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil AWADDR" *)
    input  wire [11:0]              s_axil_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil AWPROT" *)
    input  wire [2:0]               s_axil_awprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil AWVALID" *)
    input  wire                     s_axil_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil AWREADY" *)
    output wire                     s_axil_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil WDATA" *)
    input  wire [31:0]              s_axil_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil WSTRB" *)
    input  wire [3:0]               s_axil_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil WVALID" *)
    input  wire                     s_axil_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil WREADY" *)
    output wire                     s_axil_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil BRESP" *)
    output wire [1:0]               s_axil_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil BVALID" *)
    output wire                     s_axil_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil BREADY" *)
    input  wire                     s_axil_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil ARADDR" *)
    input  wire [11:0]              s_axil_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil ARPROT" *)
    input  wire [2:0]               s_axil_arprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil ARVALID" *)
    input  wire                     s_axil_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil ARREADY" *)
    output wire                     s_axil_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil RDATA" *)
    output wire [31:0]              s_axil_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil RRESP" *)
    output wire [1:0]               s_axil_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil RVALID" *)
    output wire                     s_axil_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil RREADY" *)
    input  wire                     s_axil_rready,

    // -------------------------------------------------------------------------
    // AXI4 Master #0: NPU Load/Store DMA (128-bit -> SmartConnect -> S_AXI_HP0)
    // -------------------------------------------------------------------------
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWID" *)
    output wire [AXI_ID_W-1:0]      m_axi_dma_awid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWADDR" *)
    output wire [AXI_ADDR_W-1:0]    m_axi_dma_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWLEN" *)
    output wire [7:0]               m_axi_dma_awlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWSIZE" *)
    output wire [2:0]               m_axi_dma_awsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWBURST" *)
    output wire [1:0]               m_axi_dma_awburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWLOCK" *)
    output wire                     m_axi_dma_awlock,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWCACHE" *)
    output wire [3:0]               m_axi_dma_awcache,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWPROT" *)
    output wire [2:0]               m_axi_dma_awprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWQOS" *)
    output wire [3:0]               m_axi_dma_awqos,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWVALID" *)
    output wire                     m_axi_dma_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma AWREADY" *)
    input  wire                     m_axi_dma_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma WDATA" *)
    output wire [AXI_DATA_W-1:0]    m_axi_dma_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma WSTRB" *)
    output wire [AXI_DATA_W/8-1:0]  m_axi_dma_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma WLAST" *)
    output wire                     m_axi_dma_wlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma WVALID" *)
    output wire                     m_axi_dma_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma WREADY" *)
    input  wire                     m_axi_dma_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma BID" *)
    input  wire [AXI_ID_W-1:0]      m_axi_dma_bid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma BRESP" *)
    input  wire [1:0]               m_axi_dma_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma BVALID" *)
    input  wire                     m_axi_dma_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma BREADY" *)
    output wire                     m_axi_dma_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARID" *)
    output wire [AXI_ID_W-1:0]      m_axi_dma_arid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARADDR" *)
    output wire [AXI_ADDR_W-1:0]    m_axi_dma_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARLEN" *)
    output wire [7:0]               m_axi_dma_arlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARSIZE" *)
    output wire [2:0]               m_axi_dma_arsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARBURST" *)
    output wire [1:0]               m_axi_dma_arburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARLOCK" *)
    output wire                     m_axi_dma_arlock,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARCACHE" *)
    output wire [3:0]               m_axi_dma_arcache,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARPROT" *)
    output wire [2:0]               m_axi_dma_arprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARQOS" *)
    output wire [3:0]               m_axi_dma_arqos,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARVALID" *)
    output wire                     m_axi_dma_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma ARREADY" *)
    input  wire                     m_axi_dma_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma RID" *)
    input  wire [AXI_ID_W-1:0]      m_axi_dma_rid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma RDATA" *)
    input  wire [AXI_DATA_W-1:0]    m_axi_dma_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma RRESP" *)
    input  wire [1:0]               m_axi_dma_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma RLAST" *)
    input  wire                     m_axi_dma_rlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma RVALID" *)
    input  wire                     m_axi_dma_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_dma RREADY" *)
    output wire                     m_axi_dma_rready,

    // -------------------------------------------------------------------------
    // AXI4 Master #1: Descriptor Prefetch Read Master (128-bit -> S_AXI_HP1)
    // -------------------------------------------------------------------------
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARID" *)
    output wire [AXI_ID_W-1:0]      m_axi_desc_arid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARADDR" *)
    output wire [AXI_ADDR_W-1:0]    m_axi_desc_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARLEN" *)
    output wire [7:0]               m_axi_desc_arlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARSIZE" *)
    output wire [2:0]               m_axi_desc_arsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARBURST" *)
    output wire [1:0]               m_axi_desc_arburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARLOCK" *)
    output wire                     m_axi_desc_arlock,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARCACHE" *)
    output wire [3:0]               m_axi_desc_arcache,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARPROT" *)
    output wire [2:0]               m_axi_desc_arprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARQOS" *)
    output wire [3:0]               m_axi_desc_arqos,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARVALID" *)
    output wire                     m_axi_desc_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc ARREADY" *)
    input  wire                     m_axi_desc_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc RID" *)
    input  wire [AXI_ID_W-1:0]      m_axi_desc_rid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc RDATA" *)
    input  wire [AXI_DATA_W-1:0]    m_axi_desc_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc RRESP" *)
    input  wire [1:0]               m_axi_desc_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc RLAST" *)
    input  wire                     m_axi_desc_rlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc RVALID" *)
    input  wire                     m_axi_desc_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi_desc RREADY" *)
    output wire                     m_axi_desc_rready,

    // Completion interrupt -> Zynq IRQ_F2P[0]
    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 irq_out INTERRUPT" *)
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                     irq_out,

    // PYNQ-Z2 Onboard Diagnostic LEDs (LD0..LD3)
    output wire [3:0]               led
);

    // Static AXI4 tie-offs (Normal Non-cacheable Bufferable, Unprivileged Data)
    assign m_axi_dma_awlock  = 1'b0;
    assign m_axi_dma_awcache = 4'b0011;
    assign m_axi_dma_awprot  = 3'b000;
    assign m_axi_dma_awqos   = 4'b0000;
    assign m_axi_dma_arlock  = 1'b0;
    assign m_axi_dma_arcache = 4'b0011;
    assign m_axi_dma_arprot  = 3'b000;
    assign m_axi_dma_arqos   = 4'b0000;

    assign m_axi_desc_arlock  = 1'b0;
    assign m_axi_desc_arcache = 4'b0011;
    assign m_axi_desc_arprot  = 3'b000;
    assign m_axi_desc_arqos   = 4'b0000;

    // Internal Ring <-> NPU command/response wires
    wire        cmd_valid, cmd_ready;
    wire [6:0]  cmd_funct;
    wire [63:0] cmd_rs1, cmd_rs2;
    wire [4:0]  cmd_rd;
    wire        cmd_xd;
    wire        resp_valid, resp_ready;
    wire [4:0]  resp_rd;
    wire [63:0] resp_data;
    wire        npu_busy, npu_interrupt;

    npu_mmio_ring #(
        .AXI_ADDR_W (AXI_ADDR_W),
        .AXI_DATA_W (AXI_DATA_W),
        .AXI_ID_W   (AXI_ID_W),
        .FIFO_DEPTH (4)
    ) u_ring (
        .clk             (aclk),
        .rst_n           (aresetn),
        .s_axil_awaddr   (s_axil_awaddr[7:0]),
        .s_axil_awvalid  (s_axil_awvalid),
        .s_axil_awready  (s_axil_awready),
        .s_axil_wdata    (s_axil_wdata),
        .s_axil_wstrb    (s_axil_wstrb),
        .s_axil_wvalid   (s_axil_wvalid),
        .s_axil_wready   (s_axil_wready),
        .s_axil_bresp    (s_axil_bresp),
        .s_axil_bvalid   (s_axil_bvalid),
        .s_axil_bready   (s_axil_bready),
        .s_axil_araddr   (s_axil_araddr[7:0]),
        .s_axil_arvalid  (s_axil_arvalid),
        .s_axil_arready  (s_axil_arready),
        .s_axil_rdata    (s_axil_rdata),
        .s_axil_rresp    (s_axil_rresp),
        .s_axil_rvalid   (s_axil_rvalid),
        .s_axil_rready   (s_axil_rready),
        .irq_out         (irq_out),
        .m_desc_arid     (m_axi_desc_arid),
        .m_desc_araddr   (m_axi_desc_araddr),
        .m_desc_arlen    (m_axi_desc_arlen),
        .m_desc_arsize   (m_axi_desc_arsize),
        .m_desc_arburst  (m_axi_desc_arburst),
        .m_desc_arvalid  (m_axi_desc_arvalid),
        .m_desc_arready  (m_axi_desc_arready),
        .m_desc_rid      (m_axi_desc_rid),
        .m_desc_rdata    (m_axi_desc_rdata),
        .m_desc_rresp    (m_axi_desc_rresp),
        .m_desc_rlast    (m_axi_desc_rlast),
        .m_desc_rvalid   (m_axi_desc_rvalid),
        .m_desc_rready   (m_axi_desc_rready),
        .cmd_valid       (cmd_valid),
        .cmd_ready       (cmd_ready),
        .cmd_funct       (cmd_funct),
        .cmd_rs1         (cmd_rs1),
        .cmd_rs2         (cmd_rs2),
        .cmd_rd          (cmd_rd),
        .cmd_xd          (cmd_xd),
        .resp_valid      (resp_valid),
        .resp_ready      (resp_ready),
        .resp_rd         (resp_rd),
        .resp_data       (resp_data),
        .npu_busy        (npu_busy),
        .npu_interrupt   (npu_interrupt)
    );

    npu_top #(
        .DIM            (8),
        .ELEM_W         (8),
        .ACC_W          (32),
        .SPAD_BANKS     (4),
        .SPAD_BANK_ROWS (2048),
        .ACC_BANKS      (2),
        .ACC_BANK_ROWS  (512),
        .AXI_ADDR_W     (AXI_ADDR_W),
        .AXI_DATA_W     (AXI_DATA_W),
        .AXI_ID_W       (AXI_ID_W)
    ) u_npu (
        .clk            (aclk),
        .rst_n          (aresetn),
        .cmd_valid      (cmd_valid),
        .cmd_ready      (cmd_ready),
        .cmd_funct      (cmd_funct),
        .cmd_rs1        (cmd_rs1),
        .cmd_rs2        (cmd_rs2),
        .cmd_rd         (cmd_rd),
        .cmd_xd         (cmd_xd),
        .resp_valid     (resp_valid),
        .resp_ready     (resp_ready),
        .resp_rd        (resp_rd),
        .resp_data      (resp_data),
        .busy           (npu_busy),
        .interrupt      (npu_interrupt),
        .m_axi_arid     (m_axi_dma_arid),
        .m_axi_araddr   (m_axi_dma_araddr),
        .m_axi_arlen    (m_axi_dma_arlen),
        .m_axi_arsize   (m_axi_dma_arsize),
        .m_axi_arburst  (m_axi_dma_arburst),
        .m_axi_arvalid  (m_axi_dma_arvalid),
        .m_axi_arready  (m_axi_dma_arready),
        .m_axi_rid      (m_axi_dma_rid),
        .m_axi_rdata    (m_axi_dma_rdata),
        .m_axi_rresp    (m_axi_dma_rresp),
        .m_axi_rlast    (m_axi_dma_rlast),
        .m_axi_rvalid   (m_axi_dma_rvalid),
        .m_axi_rready   (m_axi_dma_rready),
        .m_axi_awid     (m_axi_dma_awid),
        .m_axi_awaddr   (m_axi_dma_awaddr),
        .m_axi_awlen    (m_axi_dma_awlen),
        .m_axi_awsize   (m_axi_dma_awsize),
        .m_axi_awburst  (m_axi_dma_awburst),
        .m_axi_awvalid  (m_axi_dma_awvalid),
        .m_axi_awready  (m_axi_dma_awready),
        .m_axi_wdata    (m_axi_dma_wdata),
        .m_axi_wstrb    (m_axi_dma_wstrb),
        .m_axi_wlast    (m_axi_dma_wlast),
        .m_axi_wvalid   (m_axi_dma_wvalid),
        .m_axi_wready   (m_axi_dma_wready),
        .m_axi_bid      (m_axi_dma_bid),
        .m_axi_bresp    (m_axi_dma_bresp),
        .m_axi_bvalid   (m_axi_dma_bvalid),
        .m_axi_bready   (m_axi_dma_bready)
    );

    // 1.5 Hz heartbeat LED counter @ 100 MHz (bit 25 toggles every ~0.34 s)
    reg [25:0] hb_cnt;
    always @(posedge aclk) begin
        if (!aresetn)
            hb_cnt <= 26'd0;
        else
            hb_cnt <= hb_cnt + 26'd1;
    end

    assign led[0] = hb_cnt[25];  // LD0: 100 MHz PL clock heartbeat
    assign led[1] = npu_busy;    // LD1: NPU active
    assign led[2] = irq_out;     // LD2: Completion IRQ pending
    assign led[3] = aresetn;     // LD3: PL reset released (solid ON when alive)

endmodule

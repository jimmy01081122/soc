// Complete Bus-Attached / PCIe NPU Endpoint (Stage 6: Config B / C / D).
//
// Integrates:
//   - npu_mmio_ring     (AXI4-Lite MMIO control + 32B descriptor prefetch ring)
//   - npu_top           (Stage 3/4 custom 8x8 WS + 8-lane DW SV NPU)
//   - ID-tagged 2:1 AXI4 Read Arbiter (ID=0 descriptor fetch, ID=1 NPU Load DMA),
//     allowing descriptor prefetch and NPU DMA reads to pipeline concurrently over PCIe!
//   - axi4_pcie_bridge  (BYPASS=1 for Config B on-chip bus; BYPASS=0 for Config C/D PCIe)

module npu_pcie_endpoint #(
    parameter int BYPASS              = 0,
    parameter int DIM                 = 8,
    parameter int ELEM_W              = 8,
    parameter int ACC_W               = 32,
    parameter int SPAD_BANKS          = 4,
    parameter int SPAD_BANK_ROWS      = 2048,
    parameter int ACC_BANKS           = 2,
    parameter int ACC_BANK_ROWS       = 512,
    parameter int AXI_ADDR_W          = 32,
    parameter int AXI_DATA_W          = 128,
    parameter int AXI_ID_W            = 4,
    parameter int ONEWAY_LAT_CYC      = 40,
    parameter int BW_BYTES_PER_CYC_Q8 = 4096,
    parameter int MPS_BYTES           = 256,
    parameter int TLP_HDR_BYTES       = 24
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // Host-side AXI4-Lite Slave (CPU MMIO access)
    input  logic [7:0]              host_mmio_awaddr,
    input  logic                    host_mmio_awvalid,
    output logic                    host_mmio_awready,
    input  logic [31:0]             host_mmio_wdata,
    input  logic [3:0]              host_mmio_wstrb,
    input  logic                    host_mmio_wvalid,
    output logic                    host_mmio_wready,
    output logic [1:0]              host_mmio_bresp,
    output logic                    host_mmio_bvalid,
    input  logic                    host_mmio_bready,

    input  logic [7:0]              host_mmio_araddr,
    input  logic                    host_mmio_arvalid,
    output logic                    host_mmio_arready,
    output logic [31:0]             host_mmio_rdata,
    output logic [1:0]              host_mmio_rresp,
    output logic                    host_mmio_rvalid,
    input  logic                    host_mmio_rready,

    output logic                    host_irq,

    // Host-side 128-bit AXI4 Master (to Host DRAM / System Bus or Card DRAM)
    output logic [AXI_ID_W-1:0]     m_axi_arid,
    output logic [AXI_ADDR_W-1:0]   m_axi_araddr,
    output logic [7:0]              m_axi_arlen,
    output logic [2:0]              m_axi_arsize,
    output logic [1:0]              m_axi_arburst,
    output logic                    m_axi_arvalid,
    input  logic                    m_axi_arready,

    input  logic [AXI_ID_W-1:0]     m_axi_rid,
    input  logic [AXI_DATA_W-1:0]   m_axi_rdata,
    input  logic [1:0]              m_axi_rresp,
    input  logic                    m_axi_rlast,
    input  logic                    m_axi_rvalid,
    output logic                    m_axi_rready,

    output logic [AXI_ID_W-1:0]     m_axi_awid,
    output logic [AXI_ADDR_W-1:0]   m_axi_awaddr,
    output logic [7:0]              m_axi_awlen,
    output logic [2:0]              m_axi_awsize,
    output logic [1:0]              m_axi_awburst,
    output logic                    m_axi_awvalid,
    input  logic                    m_axi_awready,

    output logic [AXI_DATA_W-1:0]   m_axi_wdata,
    output logic [AXI_DATA_W/8-1:0] m_axi_wstrb,
    output logic                    m_axi_wlast,
    output logic                    m_axi_wvalid,
    input  logic                    m_axi_wready,

    input  logic [AXI_ID_W-1:0]     m_axi_bid,
    input  logic [1:0]              m_axi_bresp,
    input  logic                    m_axi_bvalid,
    output logic                    m_axi_bready,

    // Hardware telemetry outputs (docs/plan.md §9.4)
    input  logic                    cnt_reset,
    output logic [31:0]             cnt_link_busy,
    output logic [31:0]             cnt_npu_busy,
    output logic [31:0]             cnt_link_npu_overlap,
    output logic [31:0]             cnt_rd_wire_bytes,
    output logic [31:0]             cnt_wr_wire_bytes,
    output logic [31:0]             cnt_rd_payload_bytes,
    output logic [31:0]             cnt_wr_payload_bytes,
    output logic [31:0]             cnt_rd_tlps,
    output logic [31:0]             cnt_wr_tlps,
    output logic [31:0]             cnt_mmio_rd,
    output logic [31:0]             cnt_mmio_wr
);

    // Device-side AXI4-Lite MMIO wires (Bridge -> Ring)
    logic [7:0]  dev_mmio_awaddr;
    logic        dev_mmio_awvalid, dev_mmio_awready;
    logic [31:0] dev_mmio_wdata;
    logic [3:0]  dev_mmio_wstrb;
    logic        dev_mmio_wvalid, dev_mmio_wready;
    logic [1:0]  dev_mmio_bresp;
    logic        dev_mmio_bvalid, dev_mmio_bready;
    logic [7:0]  dev_mmio_araddr;
    logic        dev_mmio_arvalid, dev_mmio_arready;
    logic [31:0] dev_mmio_rdata;
    logic [1:0]  dev_mmio_rresp;
    logic        dev_mmio_rvalid, dev_mmio_rready;
    logic        dev_irq;

    // Ring <-> NPU command/response wires
    logic        cmd_valid, cmd_ready;
    logic [6:0]  cmd_funct;
    logic [63:0] cmd_rs1, cmd_rs2;
    logic [4:0]  cmd_rd;
    logic        cmd_xd;
    logic        resp_valid, resp_ready;
    logic [4:0]  resp_rd;
    logic [63:0] resp_data;
    logic        npu_busy, npu_interrupt;

    // Descriptor Fetch AXI4 Read Master (ID = 0)
    logic [AXI_ID_W-1:0]   desc_arid, desc_rid;
    logic [AXI_ADDR_W-1:0] desc_araddr;
    logic [7:0]            desc_arlen;
    logic [2:0]            desc_arsize;
    logic [1:0]            desc_arburst;
    logic                  desc_arvalid, desc_arready;
    logic [AXI_DATA_W-1:0] desc_rdata;
    logic [1:0]            desc_rresp;
    logic                  desc_rlast, desc_rvalid, desc_rready;

    // NPU DMA AXI4 Master (Read ID = 1, Write ID = 1)
    logic [AXI_ID_W-1:0]   npu_arid, npu_rid, npu_awid, npu_bid;
    logic [AXI_ADDR_W-1:0] npu_araddr, npu_awaddr;
    logic [7:0]            npu_arlen, npu_awlen;
    logic [2:0]            npu_arsize, npu_awsize;
    logic [1:0]            npu_arburst, npu_awburst;
    logic                  npu_arvalid, npu_arready;
    logic [AXI_DATA_W-1:0] npu_rdata;
    logic [1:0]            npu_rresp;
    logic                  npu_rlast, npu_rvalid, npu_rready;
    logic                  npu_awvalid, npu_awready;
    logic [AXI_DATA_W-1:0] npu_wdata;
    logic [AXI_DATA_W/8-1:0] npu_wstrb;
    logic                  npu_wlast, npu_wvalid, npu_wready;
    logic [1:0]            npu_bresp;
    logic                  npu_bvalid, npu_bready;

    // Arbitrated Device-side AXI4 wires (Arbiter -> Bridge)
    logic [AXI_ID_W-1:0]   dev_arid, dev_rid;
    logic [AXI_ADDR_W-1:0] dev_araddr;
    logic [7:0]            dev_arlen;
    logic [2:0]            dev_arsize;
    logic [1:0]            dev_arburst;
    logic                  dev_arvalid, dev_arready;
    logic [AXI_DATA_W-1:0] dev_rdata;
    logic [1:0]            dev_rresp;
    logic                  dev_rlast, dev_rvalid, dev_rready;

    // -------------------------------------------------------------------------
    // ID-Tagged 2:1 AXI4 Read Arbiter (NPU DMA priority, round-robin fairness)
    // -------------------------------------------------------------------------
    logic ar_last_was_npu;
    logic ar_pick_npu;

    always_comb begin
        if (npu_arvalid && desc_arvalid)
            ar_pick_npu = !ar_last_was_npu;
        else
            ar_pick_npu = npu_arvalid;
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            ar_last_was_npu <= 1'b0;
        end else if (dev_arvalid && dev_arready) begin
            ar_last_was_npu <= ar_pick_npu;
        end
    end

    assign dev_arvalid  = npu_arvalid || desc_arvalid;
    assign dev_arid     = ar_pick_npu ? 4'd1 : 4'd0;
    assign dev_araddr   = ar_pick_npu ? npu_araddr  : desc_araddr;
    assign dev_arlen    = ar_pick_npu ? npu_arlen   : desc_arlen;
    assign dev_arsize   = ar_pick_npu ? npu_arsize  : desc_arsize;
    assign dev_arburst  = ar_pick_npu ? npu_arburst : desc_arburst;
    assign npu_arready  = dev_arready && ar_pick_npu;
    assign desc_arready = dev_arready && !ar_pick_npu;

    wire r_to_npu = (dev_rid == 4'd1);
    assign npu_rvalid  = dev_rvalid && r_to_npu;
    assign npu_rid     = '0;
    assign npu_rdata   = dev_rdata;
    assign npu_rresp   = dev_rresp;
    assign npu_rlast   = dev_rlast;

    assign desc_rvalid = dev_rvalid && !r_to_npu;
    assign desc_rid    = '0;
    assign desc_rdata  = dev_rdata;
    assign desc_rresp  = dev_rresp;
    assign desc_rlast  = dev_rlast;

    assign dev_rready  = r_to_npu ? npu_rready : desc_rready;

    // -------------------------------------------------------------------------
    // Instances: Ring Controller, Custom SV NPU, PCIe Timing Bridge
    // -------------------------------------------------------------------------
    npu_mmio_ring #(
        .AXI_ADDR_W (AXI_ADDR_W),
        .AXI_DATA_W (AXI_DATA_W),
        .AXI_ID_W   (AXI_ID_W),
        .FIFO_DEPTH (4)
    ) u_ring (
        .clk             (clk),
        .rst_n           (rst_n),
        .s_axil_awaddr   (dev_mmio_awaddr),
        .s_axil_awvalid  (dev_mmio_awvalid),
        .s_axil_awready  (dev_mmio_awready),
        .s_axil_wdata    (dev_mmio_wdata),
        .s_axil_wstrb    (dev_mmio_wstrb),
        .s_axil_wvalid   (dev_mmio_wvalid),
        .s_axil_wready   (dev_mmio_wready),
        .s_axil_bresp    (dev_mmio_bresp),
        .s_axil_bvalid   (dev_mmio_bvalid),
        .s_axil_bready   (dev_mmio_bready),
        .s_axil_araddr   (dev_mmio_araddr),
        .s_axil_arvalid  (dev_mmio_arvalid),
        .s_axil_arready  (dev_mmio_arready),
        .s_axil_rdata    (dev_mmio_rdata),
        .s_axil_rresp    (dev_mmio_rresp),
        .s_axil_rvalid   (dev_mmio_rvalid),
        .s_axil_rready   (dev_mmio_rready),
        .irq_out         (dev_irq),
        .m_desc_arid     (desc_arid),
        .m_desc_araddr   (desc_araddr),
        .m_desc_arlen    (desc_arlen),
        .m_desc_arsize   (desc_arsize),
        .m_desc_arburst  (desc_arburst),
        .m_desc_arvalid  (desc_arvalid),
        .m_desc_arready  (desc_arready),
        .m_desc_rid      (desc_rid),
        .m_desc_rdata    (desc_rdata),
        .m_desc_rresp    (desc_rresp),
        .m_desc_rlast    (desc_rlast),
        .m_desc_rvalid   (desc_rvalid),
        .m_desc_rready   (desc_rready),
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
        .DIM            (DIM),
        .ELEM_W         (ELEM_W),
        .ACC_W          (ACC_W),
        .SPAD_BANKS     (SPAD_BANKS),
        .SPAD_BANK_ROWS (SPAD_BANK_ROWS),
        .ACC_BANKS      (ACC_BANKS),
        .ACC_BANK_ROWS  (ACC_BANK_ROWS),
        .AXI_ADDR_W     (AXI_ADDR_W),
        .AXI_DATA_W     (AXI_DATA_W),
        .AXI_ID_W       (AXI_ID_W)
    ) u_npu (
        .clk           (clk),
        .rst_n         (rst_n),
        .cmd_valid     (cmd_valid),
        .cmd_ready     (cmd_ready),
        .cmd_funct     (cmd_funct),
        .cmd_rs1       (cmd_rs1),
        .cmd_rs2       (cmd_rs2),
        .cmd_rd        (cmd_rd),
        .cmd_xd        (cmd_xd),
        .resp_valid    (resp_valid),
        .resp_ready    (resp_ready),
        .resp_rd       (resp_rd),
        .resp_data     (resp_data),
        .busy          (npu_busy),
        .interrupt     (npu_interrupt),
        .m_axi_arid    (npu_arid),
        .m_axi_araddr  (npu_araddr),
        .m_axi_arlen   (npu_arlen),
        .m_axi_arsize  (npu_arsize),
        .m_axi_arburst (npu_arburst),
        .m_axi_arvalid (npu_arvalid),
        .m_axi_arready (npu_arready),
        .m_axi_rid     (npu_rid),
        .m_axi_rdata   (npu_rdata),
        .m_axi_rresp   (npu_rresp),
        .m_axi_rlast   (npu_rlast),
        .m_axi_rvalid  (npu_rvalid),
        .m_axi_rready  (npu_rready),
        .m_axi_awid    (npu_awid),
        .m_axi_awaddr  (npu_awaddr),
        .m_axi_awlen   (npu_awlen),
        .m_axi_awsize  (npu_awsize),
        .m_axi_awburst (npu_awburst),
        .m_axi_awvalid (npu_awvalid),
        .m_axi_awready (npu_awready),
        .m_axi_wdata   (npu_wdata),
        .m_axi_wstrb   (npu_wstrb),
        .m_axi_wlast   (npu_wlast),
        .m_axi_wvalid  (npu_wvalid),
        .m_axi_wready  (npu_wready),
        .m_axi_bid     (npu_bid),
        .m_axi_bresp   (npu_bresp),
        .m_axi_bvalid  (npu_bvalid),
        .m_axi_bready  (npu_bready)
    );

    logic bridge_link_busy;

    axi4_pcie_bridge #(
        .BYPASS              (BYPASS),
        .AXI_ADDR_W          (AXI_ADDR_W),
        .AXI_DATA_W          (AXI_DATA_W),
        .AXI_ID_W            (AXI_ID_W),
        .ONEWAY_LAT_CYC      (ONEWAY_LAT_CYC),
        .BW_BYTES_PER_CYC_Q8 (BW_BYTES_PER_CYC_Q8),
        .MPS_BYTES           (MPS_BYTES),
        .TLP_HDR_BYTES       (TLP_HDR_BYTES)
    ) u_bridge (
        .clk                  (clk),
        .rst_n                (rst_n),
        .s_axi_arid           (dev_arid),
        .s_axi_araddr         (dev_araddr),
        .s_axi_arlen          (dev_arlen),
        .s_axi_arsize         (dev_arsize),
        .s_axi_arburst        (dev_arburst),
        .s_axi_arvalid        (dev_arvalid),
        .s_axi_arready        (dev_arready),
        .s_axi_rid            (dev_rid),
        .s_axi_rdata          (dev_rdata),
        .s_axi_rresp          (dev_rresp),
        .s_axi_rlast          (dev_rlast),
        .s_axi_rvalid         (dev_rvalid),
        .s_axi_rready         (dev_rready),
        .s_axi_awid           (npu_awid),
        .s_axi_awaddr         (npu_awaddr),
        .s_axi_awlen          (npu_awlen),
        .s_axi_awsize         (npu_awsize),
        .s_axi_awburst        (npu_awburst),
        .s_axi_awvalid        (npu_awvalid),
        .s_axi_awready        (npu_awready),
        .s_axi_wdata          (npu_wdata),
        .s_axi_wstrb          (npu_wstrb),
        .s_axi_wlast          (npu_wlast),
        .s_axi_wvalid         (npu_wvalid),
        .s_axi_wready         (npu_wready),
        .s_axi_bid            (npu_bid),
        .s_axi_bresp          (npu_bresp),
        .s_axi_bvalid         (npu_bvalid),
        .s_axi_bready         (npu_bready),
        .m_axi_arid           (m_axi_arid),
        .m_axi_araddr         (m_axi_araddr),
        .m_axi_arlen          (m_axi_arlen),
        .m_axi_arsize         (m_axi_arsize),
        .m_axi_arburst        (m_axi_arburst),
        .m_axi_arvalid        (m_axi_arvalid),
        .m_axi_arready        (m_axi_arready),
        .m_axi_rid            (m_axi_rid),
        .m_axi_rdata          (m_axi_rdata),
        .m_axi_rresp          (m_axi_rresp),
        .m_axi_rlast          (m_axi_rlast),
        .m_axi_rvalid         (m_axi_rvalid),
        .m_axi_rready         (m_axi_rready),
        .m_axi_awid           (m_axi_awid),
        .m_axi_awaddr         (m_axi_awaddr),
        .m_axi_awlen          (m_axi_awlen),
        .m_axi_awsize         (m_axi_awsize),
        .m_axi_awburst        (m_axi_awburst),
        .m_axi_awvalid        (m_axi_awvalid),
        .m_axi_awready        (m_axi_awready),
        .m_axi_wdata          (m_axi_wdata),
        .m_axi_wstrb          (m_axi_wstrb),
        .m_axi_wlast          (m_axi_wlast),
        .m_axi_wvalid         (m_axi_wvalid),
        .m_axi_wready         (m_axi_wready),
        .m_axi_bid            (m_axi_bid),
        .m_axi_bresp          (m_axi_bresp),
        .m_axi_bvalid         (m_axi_bvalid),
        .m_axi_bready         (m_axi_bready),
        .host_mmio_awaddr     (host_mmio_awaddr),
        .host_mmio_awvalid    (host_mmio_awvalid),
        .host_mmio_awready    (host_mmio_awready),
        .host_mmio_wdata      (host_mmio_wdata),
        .host_mmio_wstrb      (host_mmio_wstrb),
        .host_mmio_wvalid     (host_mmio_wvalid),
        .host_mmio_wready     (host_mmio_wready),
        .host_mmio_bresp      (host_mmio_bresp),
        .host_mmio_bvalid     (host_mmio_bvalid),
        .host_mmio_bready     (host_mmio_bready),
        .host_mmio_araddr     (host_mmio_araddr),
        .host_mmio_arvalid    (host_mmio_arvalid),
        .host_mmio_arready    (host_mmio_arready),
        .host_mmio_rdata      (host_mmio_rdata),
        .host_mmio_rresp      (host_mmio_rresp),
        .host_mmio_rvalid     (host_mmio_rvalid),
        .host_mmio_rready     (host_mmio_rready),
        .dev_mmio_awaddr      (dev_mmio_awaddr),
        .dev_mmio_awvalid     (dev_mmio_awvalid),
        .dev_mmio_awready     (dev_mmio_awready),
        .dev_mmio_wdata       (dev_mmio_wdata),
        .dev_mmio_wstrb       (dev_mmio_wstrb),
        .dev_mmio_wvalid      (dev_mmio_wvalid),
        .dev_mmio_wready      (dev_mmio_wready),
        .dev_mmio_bresp       (dev_mmio_bresp),
        .dev_mmio_bvalid      (dev_mmio_bvalid),
        .dev_mmio_bready      (dev_mmio_bready),
        .dev_mmio_araddr      (dev_mmio_araddr),
        .dev_mmio_arvalid     (dev_mmio_arvalid),
        .dev_mmio_arready     (dev_mmio_arready),
        .dev_mmio_rdata       (dev_mmio_rdata),
        .dev_mmio_rresp       (dev_mmio_rresp),
        .dev_mmio_rvalid      (dev_mmio_rvalid),
        .dev_mmio_rready      (dev_mmio_rready),
        .dev_irq              (dev_irq),
        .host_irq             (host_irq),
        .cnt_reset            (cnt_reset),
        .link_busy            (bridge_link_busy),
        .cnt_link_busy        (cnt_link_busy),
        .cnt_rd_wire_bytes    (cnt_rd_wire_bytes),
        .cnt_wr_wire_bytes    (cnt_wr_wire_bytes),
        .cnt_rd_payload_bytes (cnt_rd_payload_bytes),
        .cnt_wr_payload_bytes (cnt_wr_payload_bytes),
        .cnt_rd_tlps          (cnt_rd_tlps),
        .cnt_wr_tlps          (cnt_wr_tlps),
        .cnt_mmio_rd          (cnt_mmio_rd),
        .cnt_mmio_wr          (cnt_mmio_wr)
    );

    // Track NPU busy and Link/NPU overlap cycles
    always_ff @(posedge clk) begin
        if (!rst_n || cnt_reset) begin
            cnt_npu_busy         <= 32'd0;
            cnt_link_npu_overlap <= 32'd0;
        end else begin
            if (npu_busy)                      cnt_npu_busy         <= cnt_npu_busy + 32'd1;
            if (bridge_link_busy && npu_busy)  cnt_link_npu_overlap <= cnt_link_npu_overlap + 32'd1;
        end
    end

endmodule

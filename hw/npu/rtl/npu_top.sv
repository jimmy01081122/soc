// Top-Level Custom SystemVerilog NPU (docs/npu_spec.md v0.1).
//
// Interface-agnostic core receiving the unified (funct7, rs1, rs2) command stream
// and exposing a single 128-bit AXI4 Master port:
//   - Stage 4 Configuration A: wrapped by Chisel LazyRoCC + AXI4ToTL
//   - Stage 6 Configurations B/C/D: wrapped by MMIO + descriptor ring adapter
//
// Integrates:
//   - npu_rob            (Bank-level dependency tracker; LD=8, EX=8, ST=4 queues)
//   - npu_dma_axi        (128-bit AXI4 Load/Store DMA + 5-stage TFLite integer requant)
//   - npu_exec_ctrl      (8x8 WS-only DSP48E1 Systolic Array + 8-lane Depthwise Engine)
//   - npu_mem_subsys     (Wide-bank 64 KB Scratchpad + 32 KB Accumulator = 24 RAMB36E1)
//   - Built-in 8x 32-bit performance counters (funct7 = 0x7E)

module npu_top #(
    parameter int DIM            = 8,
    parameter int ELEM_W         = 8,
    parameter int ACC_W          = 32,
    parameter int SPAD_BANKS     = 4,
    parameter int SPAD_BANK_ROWS = 2048,
    parameter int ACC_BANKS      = 2,
    parameter int ACC_BANK_ROWS  = 512,
    parameter int AXI_ADDR_W     = 32,
    parameter int AXI_DATA_W     = 128,
    parameter int AXI_ID_W       = 4
) (
    input  logic                        clk,
    input  logic                        rst_n,

    // Unified command channel (from RoCC or MMIO adapter)
    input  logic                        cmd_valid,
    output logic                        cmd_ready,
    input  logic [6:0]                  cmd_funct,
    input  logic [63:0]                 cmd_rs1,
    input  logic [63:0]                 cmd_rs2,
    input  logic [4:0]                  cmd_rd,
    input  logic                        cmd_xd,

    // Response channel (for counter_op readback)
    output logic                        resp_valid,
    input  logic                        resp_ready,
    output logic [4:0]                  resp_rd,
    output logic [63:0]                 resp_data,

    // Status & interrupt
    output logic                        busy,
    output logic                        interrupt,

    // Single 128-bit AXI4 Master interface
    output logic [AXI_ID_W-1:0]         m_axi_arid,
    output logic [AXI_ADDR_W-1:0]       m_axi_araddr,
    output logic [7:0]                  m_axi_arlen,
    output logic [2:0]                  m_axi_arsize,
    output logic [1:0]                  m_axi_arburst,
    output logic                        m_axi_arvalid,
    input  logic                        m_axi_arready,

    input  logic [AXI_ID_W-1:0]         m_axi_rid,
    input  logic [AXI_DATA_W-1:0]       m_axi_rdata,
    input  logic [1:0]                  m_axi_rresp,
    input  logic                        m_axi_rlast,
    input  logic                        m_axi_rvalid,
    output logic                        m_axi_rready,

    output logic [AXI_ID_W-1:0]         m_axi_awid,
    output logic [AXI_ADDR_W-1:0]       m_axi_awaddr,
    output logic [7:0]                  m_axi_awlen,
    output logic [2:0]                  m_axi_awsize,
    output logic [1:0]                  m_axi_awburst,
    output logic                        m_axi_awvalid,
    input  logic                        m_axi_awready,

    output logic [AXI_DATA_W-1:0]       m_axi_wdata,
    output logic [AXI_DATA_W/8-1:0]     m_axi_wstrb,
    output logic                        m_axi_wlast,
    output logic                        m_axi_wvalid,
    input  logic                        m_axi_wready,

    input  logic [AXI_ID_W-1:0]         m_axi_bid,
    input  logic [1:0]                  m_axi_bresp,
    input  logic                        m_axi_bvalid,
    output logic                        m_axi_bready
);

    localparam int SPAD_ADDR_W = $clog2(SPAD_BANKS * SPAD_BANK_ROWS);
    localparam int ACC_ADDR_W  = $clog2(ACC_BANKS * ACC_BANK_ROWS);
    localparam logic [6:0] FUNCT_COUNTER = 7'h7E;

    // -------------------------------------------------------------------------
    // Counter intercept vs ROB dispatch
    // -------------------------------------------------------------------------
    wire is_counter_cmd = (cmd_funct == FUNCT_COUNTER);

    logic rob_in_valid, rob_in_ready;
    assign rob_in_valid = cmd_valid && !is_counter_cmd;

    logic resp_valid_q;
    logic [4:0]  resp_rd_q;
    logic [63:0] resp_data_q;
    assign resp_valid = resp_valid_q;
    assign resp_rd    = resp_rd_q;
    assign resp_data  = resp_data_q;

    wire counter_ready = !resp_valid_q || resp_ready;
    assign cmd_ready   = is_counter_cmd ? counter_ready : rob_in_ready;

    // -------------------------------------------------------------------------
    // ROB <-> Pipelines
    // -------------------------------------------------------------------------
    logic        ld_valid, ld_ready, ld_done;
    logic [6:0]  ld_funct;
    logic [63:0] ld_rs1, ld_rs2;

    logic        ex_valid, ex_ready, ex_done;
    logic [6:0]  ex_funct;
    logic [63:0] ex_rs1, ex_rs2;

    logic        st_valid, st_ready, st_done;
    logic [6:0]  st_funct;
    logic [63:0] st_rs1, st_rs2;

    logic        rob_busy, ld_busy, ex_busy, st_busy, rob_stall;

    npu_rob #(
        .LD_DEPTH (8),
        .EX_DEPTH (8),
        .ST_DEPTH (8)
    ) u_rob (
        .clk       (clk),
        .rst_n     (rst_n),
        .in_valid  (rob_in_valid),
        .in_ready  (rob_in_ready),
        .in_funct  (cmd_funct),
        .in_rs1    (cmd_rs1),
        .in_rs2    (cmd_rs2),
        .ld_valid  (ld_valid),
        .ld_ready  (ld_ready),
        .ld_funct  (ld_funct),
        .ld_rs1    (ld_rs1),
        .ld_rs2    (ld_rs2),
        .ld_done   (ld_done),
        .ex_valid  (ex_valid),
        .ex_ready  (ex_ready),
        .ex_funct  (ex_funct),
        .ex_rs1    (ex_rs1),
        .ex_rs2    (ex_rs2),
        .ex_done   (ex_done),
        .st_valid  (st_valid),
        .st_ready  (st_ready),
        .st_funct  (st_funct),
        .st_rs1    (st_rs1),
        .st_rs2    (st_rs2),
        .st_done   (st_done),
        .busy      (rob_busy),
        .ld_busy   (ld_busy),
        .ex_busy   (ex_busy),
        .st_busy   (st_busy),
        .rob_stall (rob_stall)
    );

    assign busy = rob_busy || resp_valid_q;

    // Pulse interrupt when transitioning from busy -> idle (for Stage 6 MMIO mode)
    logic busy_d1;
    always_ff @(posedge clk) begin
        if (!rst_n) busy_d1 <= 1'b0;
        else        busy_d1 <= rob_busy;
    end
    assign interrupt = busy_d1 && !rob_busy;

    // -------------------------------------------------------------------------
    // Inter-module SRAM signals & port arbitration
    // Note: ROB guarantees Load/Execute/Store never collide on the same bank,
    // while shared single-port SPAD read / ACC read+write arbitrate cleanly.
    // -------------------------------------------------------------------------
    logic                        dma_spad_wr_en;
    logic [DIM-1:0]              dma_spad_wr_be;
    logic [SPAD_ADDR_W-1:0]      dma_spad_wr_addr;
    logic [DIM*ELEM_W-1:0]       dma_spad_wr_data;

    logic                        dma_spad_rd_en;
    logic [SPAD_ADDR_W-1:0]      dma_spad_rd_addr;
    logic                        ex_spad_rd_en;
    logic [SPAD_ADDR_W-1:0]      ex_spad_rd_addr;
    logic [DIM*ELEM_W-1:0]       mem_spad_rd_data;

    logic                        dma_acc_wr_en;
    logic [DIM*(ACC_W/8)-1:0]    dma_acc_wr_be;
    logic [ACC_ADDR_W-1:0]       dma_acc_wr_addr;
    logic [DIM*ACC_W-1:0]        dma_acc_wr_data;

    logic                        ex_acc_wr_en;
    logic [DIM*(ACC_W/8)-1:0]    ex_acc_wr_be;
    logic [ACC_ADDR_W-1:0]       ex_acc_wr_addr;
    logic [DIM*ACC_W-1:0]        ex_acc_wr_data;

    logic                        dma_ld_acc_rd_en;
    logic [ACC_ADDR_W-1:0]       dma_ld_acc_rd_addr;
    logic                        dma_st_acc_rd_en;
    logic [ACC_ADDR_W-1:0]       dma_st_acc_rd_addr;
    logic                        ex_acc_rd_en;
    logic [ACC_ADDR_W-1:0]       ex_acc_rd_addr;
    logic [DIM*ACC_W-1:0]        mem_acc_rd_data;

    logic [31:0]                 cfg_in_shift;
    logic [31:0]                 cfg_ex_acc_scale;
    logic                        cfg_ex_acc_scale_we;
    logic                        sys_active, dw_active;
    logic [4:0]                  rdma_bytes_inc, wdma_bytes_inc;

    // Execute Controller
    npu_exec_ctrl #(
        .DIM         (DIM),
        .ELEM_W      (ELEM_W),
        .ACC_W       (ACC_W),
        .SPAD_ADDR_W (SPAD_ADDR_W),
        .ACC_ADDR_W  (ACC_ADDR_W)
    ) u_exec (
        .clk                 (clk),
        .rst_n               (rst_n),
        .cmd_valid           (ex_valid),
        .cmd_ready           (ex_ready),
        .cmd_funct           (ex_funct),
        .cmd_rs1             (ex_rs1),
        .cmd_rs2             (ex_rs2),
        .cmd_done            (ex_done),
        .cfg_in_shift        (cfg_in_shift),
        .cfg_ex_acc_scale    (cfg_ex_acc_scale),
        .cfg_ex_acc_scale_we (cfg_ex_acc_scale_we),
        .sys_active          (sys_active),
        .dw_active           (dw_active),
        .spad_rd_en          (ex_spad_rd_en),
        .spad_rd_addr        (ex_spad_rd_addr),
        .spad_rd_data        (mem_spad_rd_data),
        .acc_rd_en           (ex_acc_rd_en),
        .acc_rd_addr         (ex_acc_rd_addr),
        .acc_rd_data         (mem_acc_rd_data),
        .acc_wr_en           (ex_acc_wr_en),
        .acc_wr_be           (ex_acc_wr_be),
        .acc_wr_addr         (ex_acc_wr_addr),
        .acc_wr_data         (ex_acc_wr_data)
    );

    // AXI4 Load/Store DMA + Requantizer
    npu_dma_axi #(
        .DIM         (DIM),
        .ELEM_W      (ELEM_W),
        .ACC_W       (ACC_W),
        .SPAD_ADDR_W (SPAD_ADDR_W),
        .ACC_ADDR_W  (ACC_ADDR_W),
        .AXI_ADDR_W  (AXI_ADDR_W),
        .AXI_DATA_W  (AXI_DATA_W),
        .AXI_ID_W    (AXI_ID_W)
    ) u_dma (
        .clk                 (clk),
        .rst_n               (rst_n),
        .ld_valid            (ld_valid),
        .ld_ready            (ld_ready),
        .ld_funct            (ld_funct),
        .ld_rs1              (ld_rs1),
        .ld_rs2              (ld_rs2),
        .ld_done             (ld_done),
        .st_valid            (st_valid),
        .st_ready            (st_ready),
        .st_funct            (st_funct),
        .st_rs1              (st_rs1),
        .st_rs2              (st_rs2),
        .st_done             (st_done),
        .cfg_in_shift        (cfg_in_shift),
        .cfg_ex_acc_scale    (cfg_ex_acc_scale),
        .cfg_ex_acc_scale_we (cfg_ex_acc_scale_we),
        .rdma_bytes_inc      (rdma_bytes_inc),
        .wdma_bytes_inc      (wdma_bytes_inc),
        .spad_wr_en          (dma_spad_wr_en),
        .spad_wr_be          (dma_spad_wr_be),
        .spad_wr_addr        (dma_spad_wr_addr),
        .spad_wr_data        (dma_spad_wr_data),
        .spad_rd_en          (dma_spad_rd_en),
        .spad_rd_addr        (dma_spad_rd_addr),
        .spad_rd_gnt         (!ex_spad_rd_en),
        .spad_rd_data        (mem_spad_rd_data),
        .acc_wr_en           (dma_acc_wr_en),
        .acc_wr_be           (dma_acc_wr_be),
        .acc_wr_addr         (dma_acc_wr_addr),
        .acc_wr_data         (dma_acc_wr_data),
        .acc_wr_gnt          (!ex_acc_wr_en),
        .ld_acc_rd_en        (dma_ld_acc_rd_en),
        .ld_acc_rd_addr      (dma_ld_acc_rd_addr),
        .ld_acc_rd_gnt       (!ex_acc_rd_en && !dma_st_acc_rd_en),
        .st_acc_rd_en        (dma_st_acc_rd_en),
        .st_acc_rd_addr      (dma_st_acc_rd_addr),
        .st_acc_rd_gnt       (!ex_acc_rd_en),
        .acc_rd_data         (mem_acc_rd_data),
        .m_axi_arid          (m_axi_arid),
        .m_axi_araddr        (m_axi_araddr),
        .m_axi_arlen         (m_axi_arlen),
        .m_axi_arsize        (m_axi_arsize),
        .m_axi_arburst       (m_axi_arburst),
        .m_axi_arvalid       (m_axi_arvalid),
        .m_axi_arready       (m_axi_arready),
        .m_axi_rid           (m_axi_rid),
        .m_axi_rdata         (m_axi_rdata),
        .m_axi_rresp         (m_axi_rresp),
        .m_axi_rlast         (m_axi_rlast),
        .m_axi_rvalid        (m_axi_rvalid),
        .m_axi_rready        (m_axi_rready),
        .m_axi_awid          (m_axi_awid),
        .m_axi_awaddr        (m_axi_awaddr),
        .m_axi_awlen         (m_axi_awlen),
        .m_axi_awsize        (m_axi_awsize),
        .m_axi_awburst       (m_axi_awburst),
        .m_axi_awvalid       (m_axi_awvalid),
        .m_axi_awready       (m_axi_awready),
        .m_axi_wdata         (m_axi_wdata),
        .m_axi_wstrb         (m_axi_wstrb),
        .m_axi_wlast         (m_axi_wlast),
        .m_axi_wvalid        (m_axi_wvalid),
        .m_axi_wready        (m_axi_wready),
        .m_axi_bid           (m_axi_bid),
        .m_axi_bresp         (m_axi_bresp),
        .m_axi_bvalid        (m_axi_bvalid),
        .m_axi_bready        (m_axi_bready)
    );

    // -------------------------------------------------------------------------
    // On-Chip Wide-Bank SRAM Subsystem (24 x RAMB36E1)
    // -------------------------------------------------------------------------
    logic                        mem_spad_rd_en;
    logic [SPAD_ADDR_W-1:0]      mem_spad_rd_addr;
    logic                        mem_acc_rd_en;
    logic [ACC_ADDR_W-1:0]       mem_acc_rd_addr;
    logic                        mem_acc_wr_en;
    logic [DIM*(ACC_W/8)-1:0]    mem_acc_wr_be;
    logic [ACC_ADDR_W-1:0]       mem_acc_wr_addr;
    logic [DIM*ACC_W-1:0]        mem_acc_wr_data;

    // Priority: Execute > DMA Store > DMA Load (disjoint banks via ROB)
    assign mem_spad_rd_en   = ex_spad_rd_en || dma_spad_rd_en;
    assign mem_spad_rd_addr = ex_spad_rd_en ? ex_spad_rd_addr : dma_spad_rd_addr;

    assign mem_acc_rd_en    = ex_acc_rd_en || dma_st_acc_rd_en || dma_ld_acc_rd_en;
    assign mem_acc_rd_addr  = ex_acc_rd_en     ? ex_acc_rd_addr     :
                              dma_st_acc_rd_en ? dma_st_acc_rd_addr : dma_ld_acc_rd_addr;

    assign mem_acc_wr_en    = ex_acc_wr_en || dma_acc_wr_en;
    assign mem_acc_wr_be    = ex_acc_wr_en ? ex_acc_wr_be   : dma_acc_wr_be;
    assign mem_acc_wr_addr  = ex_acc_wr_en ? ex_acc_wr_addr : dma_acc_wr_addr;
    assign mem_acc_wr_data  = ex_acc_wr_en ? ex_acc_wr_data : dma_acc_wr_data;

    npu_mem_subsys #(
        .DIM            (DIM),
        .ELEM_W         (ELEM_W),
        .ACC_W          (ACC_W),
        .SPAD_BANKS     (SPAD_BANKS),
        .SPAD_BANK_ROWS (SPAD_BANK_ROWS),
        .ACC_BANKS      (ACC_BANKS),
        .ACC_BANK_ROWS  (ACC_BANK_ROWS)
    ) u_mem (
        .clk          (clk),
        .rst_n        (rst_n),
        .spad_wr_en   (dma_spad_wr_en),
        .spad_wr_be   (dma_spad_wr_be),
        .spad_wr_addr (dma_spad_wr_addr),
        .spad_wr_data (dma_spad_wr_data),
        .spad_rd_en   (mem_spad_rd_en),
        .spad_rd_addr (mem_spad_rd_addr),
        .spad_rd_data (mem_spad_rd_data),
        .acc_wr_en    (mem_acc_wr_en),
        .acc_wr_be    (mem_acc_wr_be),
        .acc_wr_addr  (mem_acc_wr_addr),
        .acc_wr_data  (mem_acc_wr_data),
        .acc_rd_en    (mem_acc_rd_en),
        .acc_rd_addr  (mem_acc_rd_addr),
        .acc_rd_data  (mem_acc_rd_data)
    );

    // -------------------------------------------------------------------------
    // Built-in 8 x 32-bit Performance Counters (funct7 = 0x7E)
    //   0: total active cycles (rob_busy)
    //   1: systolic active cycles
    //   2: dw engine active cycles
    //   3: load dma busy cycles
    //   4: store dma busy cycles
    //   5: load & execute overlap cycles
    //   6: accurate AXI read bytes
    //   7: accurate AXI write bytes
    // -------------------------------------------------------------------------
    logic [31:0] perf_cnt [0:7];
    logic [31:0] perf_snap [0:7];
    logic        snap_en;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            for (int i = 0; i < 8; i++) begin
                perf_cnt[i]  <= 32'd0;
                perf_snap[i] <= 32'd0;
            end
            snap_en      <= 1'b0;
            resp_valid_q <= 1'b0;
            resp_rd_q    <= 5'd0;
            resp_data_q  <= 64'd0;
        end else begin
            if (resp_valid_q && resp_ready) begin
                resp_valid_q <= 1'b0;
            end

            // Increment live counters
            if (rob_busy)              perf_cnt[0] <= perf_cnt[0] + 32'd1;
            if (sys_active)            perf_cnt[1] <= perf_cnt[1] + 32'd1;
            if (dw_active)             perf_cnt[2] <= perf_cnt[2] + 32'd1;
            if (ld_busy)               perf_cnt[3] <= perf_cnt[3] + 32'd1;
            if (st_busy)               perf_cnt[4] <= perf_cnt[4] + 32'd1;
            if (ld_busy && ex_busy)    perf_cnt[5] <= perf_cnt[5] + 32'd1;
            perf_cnt[6] <= perf_cnt[6] + {27'd0, rdma_bytes_inc};
            perf_cnt[7] <= perf_cnt[7] + {27'd0, wdma_bytes_inc};

            if (cmd_valid && is_counter_cmd && counter_ready) begin
                if (cmd_rs1[0]) begin
                    for (int i = 0; i < 8; i++) perf_cnt[i] <= 32'd0;
                end
                if (cmd_rs1[1]) begin
                    for (int i = 0; i < 8; i++) perf_snap[i] <= perf_cnt[i];
                    snap_en <= 1'b1;
                end
                if (cmd_rs1[2]) begin
                    snap_en <= 1'b0;
                end
                if (cmd_xd) begin
                    logic [2:0] cidx;
                    cidx         = cmd_rs1[6:4];
                    resp_valid_q <= 1'b1;
                    resp_rd_q    <= cmd_rd;
                    resp_data_q  <= {32'd0, snap_en ? perf_snap[cidx] : perf_cnt[cidx]};
                end
            end
        end
    end

endmodule

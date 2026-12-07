// MMIO + Descriptor Ring Interface Wrapper for Custom SV NPU (Stage 6: Config B / C / D).
//
// Adapts the interface-agnostic unified command stream of npu_top.sv to a decoupled
// bus-attached accelerator model:
//   - AXI4-Lite Slave (32-bit): CPU configures ring base/mask, writes RING_TAIL doorbell,
//     polls STATUS or receives MSI-like irq_out, and reads performance counters.
//   - 128-bit AXI4 Read Master: Prefetches 32-byte (2-beat) command descriptors from
//     host/card memory into a 4-entry FIFO and feeds npu_top.cmd_* with zero bubble.
//
// Descriptor layout (32 bytes, 32-byte aligned, little-endian):
//   Beat 0 [127:0]:
//     [6:0]    funct7
//     [11:7]   rd
//     [12]     xd
//     [13]     irq_on_done (optional per-descriptor completion interrupt)
//     [63:14]  reserved
//     [127:64] rs1
//   Beat 1 [127:0]:
//     [63:0]   rs2
//     [127:64] reserved

module npu_mmio_ring #(
    parameter int AXI_ADDR_W = 32,
    parameter int AXI_DATA_W = 128,
    parameter int AXI_ID_W   = 4,
    parameter int FIFO_DEPTH = 4
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // AXI4-Lite Slave (MMIO control registers)
    input  logic [7:0]              s_axil_awaddr,
    input  logic                    s_axil_awvalid,
    output logic                    s_axil_awready,
    input  logic [31:0]             s_axil_wdata,
    input  logic [3:0]              s_axil_wstrb,
    input  logic                    s_axil_wvalid,
    output logic                    s_axil_wready,
    output logic [1:0]              s_axil_bresp,
    output logic                    s_axil_bvalid,
    input  logic                    s_axil_bready,

    input  logic [7:0]              s_axil_araddr,
    input  logic                    s_axil_arvalid,
    output logic                    s_axil_arready,
    output logic [31:0]             s_axil_rdata,
    output logic [1:0]              s_axil_rresp,
    output logic                    s_axil_rvalid,
    input  logic                    s_axil_rready,

    // Interrupt output (level-sensitive, cleared via IRQ_ACK W1C)
    output logic                    irq_out,

    // AXI4 Read-Only Master for Descriptor Ring fetch
    output logic [AXI_ID_W-1:0]     m_desc_arid,
    output logic [AXI_ADDR_W-1:0]   m_desc_araddr,
    output logic [7:0]              m_desc_arlen,
    output logic [2:0]              m_desc_arsize,
    output logic [1:0]              m_desc_arburst,
    output logic                    m_desc_arvalid,
    input  logic                    m_desc_arready,

    input  logic [AXI_ID_W-1:0]     m_desc_rid,
    input  logic [AXI_DATA_W-1:0]   m_desc_rdata,
    input  logic [1:0]              m_desc_rresp,
    input  logic                    m_desc_rlast,
    input  logic                    m_desc_rvalid,
    output logic                    m_desc_rready,

    // Unified command channel to npu_top
    output logic                    cmd_valid,
    input  logic                    cmd_ready,
    output logic [6:0]              cmd_funct,
    output logic [63:0]             cmd_rs1,
    output logic [63:0]             cmd_rs2,
    output logic [4:0]              cmd_rd,
    output logic                    cmd_xd,

    // Response channel from npu_top
    input  logic                    resp_valid,
    output logic                    resp_ready,
    input  logic [4:0]              resp_rd,
    input  logic [63:0]             resp_data,

    // Status from npu_top
    input  logic                    npu_busy,
    input  logic                    npu_interrupt
);

    localparam int PTR_W = $clog2(FIFO_DEPTH);

    // -------------------------------------------------------------------------
    // MMIO Register Map
    // -------------------------------------------------------------------------
    localparam logic [7:0] REG_RING_BASE_LO = 8'h00;
    localparam logic [7:0] REG_RING_BASE_HI = 8'h04;
    localparam logic [7:0] REG_RING_MASK    = 8'h08;
    localparam logic [7:0] REG_RING_HEAD    = 8'h0C;
    localparam logic [7:0] REG_RING_TAIL    = 8'h10;
    localparam logic [7:0] REG_STATUS       = 8'h14;
    localparam logic [7:0] REG_CTRL         = 8'h18;
    localparam logic [7:0] REG_IRQ_ACK      = 8'h1C;
    localparam logic [7:0] REG_PERF_BASE    = 8'h20; // 0x20..0x3C (8 x 32-bit)
    localparam logic [7:0] REG_RESP_LO      = 8'h40;
    localparam logic [7:0] REG_RESP_HI      = 8'h44;

    logic [31:0] reg_ring_base_lo;
    logic [31:0] reg_ring_base_hi;
    logic [31:0] reg_ring_mask;
    logic [31:0] reg_ring_tail;
    logic [31:0] reg_ring_head_fetch; // next index to fetch from memory
    logic [31:0] reg_ring_head_done;  // next index to dispatch to npu_top
    logic        reg_ctrl_enable;
    logic        reg_ctrl_irq_en;
    logic        reg_irq_pending;
    logic [63:0] reg_last_resp;

    // Performance counters
    logic [31:0] perf_cnt [0:7];

    // -------------------------------------------------------------------------
    // Descriptor Prefetch FIFO (depth 4)
    // -------------------------------------------------------------------------
    logic [6:0]  fifo_funct [0:FIFO_DEPTH-1];
    logic [4:0]  fifo_rd    [0:FIFO_DEPTH-1];
    logic        fifo_xd    [0:FIFO_DEPTH-1];
    logic [63:0] fifo_rs1   [0:FIFO_DEPTH-1];
    logic [63:0] fifo_rs2   [0:FIFO_DEPTH-1];
    logic [PTR_W-1:0] fifo_head, fifo_tail;
    logic [PTR_W:0]   fifo_cnt;

    wire fifo_full  = (fifo_cnt == FIFO_DEPTH[PTR_W:0]);
    wire fifo_empty = (fifo_cnt == '0);

    // -------------------------------------------------------------------------
    // Descriptor Fetch FSM (2-beat 128-bit AXI4 read per 32-byte descriptor)
    // -------------------------------------------------------------------------
    typedef enum logic [1:0] {
        F_IDLE = 2'd0,
        F_AR   = 2'd1,
        F_R0   = 2'd2,
        F_R1   = 2'd3
    } fetch_state_t;

    fetch_state_t f_state;
    logic [AXI_ADDR_W-1:0] f_addr_q;
    logic [6:0]            f_funct_q;
    logic [4:0]            f_rd_q;
    logic                  f_xd_q;
    logic [63:0]           f_rs1_q;

    wire ring_has_work = reg_ctrl_enable && (reg_ring_head_fetch != reg_ring_tail);
    wire fetch_active  = (f_state != F_IDLE);
    wire ring_empty_all = (reg_ring_head_done == reg_ring_tail) && fifo_empty && !fetch_active;
    wire endpoint_busy  = !ring_empty_all || npu_busy;

    assign m_desc_arid    = '0;
    assign m_desc_araddr  = f_addr_q;
    assign m_desc_arlen   = 8'd1;    // 2 beats = 32 bytes
    assign m_desc_arsize  = 3'd4;    // 16 bytes/beat
    assign m_desc_arburst = 2'b01;   // INCR
    assign m_desc_arvalid = (f_state == F_AR);
    assign m_desc_rready  = (f_state == F_R0) || (f_state == F_R1);

    // Feed npu_top directly from FIFO head
    assign cmd_valid = reg_ctrl_enable && !fifo_empty;
    assign cmd_funct = fifo_funct[fifo_head];
    assign cmd_rd    = fifo_rd[fifo_head];
    assign cmd_xd    = fifo_xd[fifo_head];
    assign cmd_rs1   = fifo_rs1[fifo_head];
    assign cmd_rs2   = fifo_rs2[fifo_head];

    assign resp_ready = 1'b1;
    assign irq_out    = reg_irq_pending && reg_ctrl_irq_en;

    // -------------------------------------------------------------------------
    // AXI4-Lite Slave Write & Read Handshake
    // -------------------------------------------------------------------------
    logic        aw_seen, w_seen;
    logic [7:0]  aw_addr_q;
    logic [31:0] w_data_q;
    logic        b_valid_q;

    assign s_axil_awready = !aw_seen && !b_valid_q;
    assign s_axil_wready  = !w_seen && !b_valid_q;
    assign s_axil_bvalid  = b_valid_q;
    assign s_axil_bresp   = 2'b00;

    wire wr_fire = (aw_seen || s_axil_awvalid) && (w_seen || s_axil_wvalid) && !b_valid_q;
    wire [7:0]  wr_addr = aw_seen ? aw_addr_q : s_axil_awaddr;
    wire [31:0] wr_data = w_seen  ? w_data_q  : s_axil_wdata;

    logic        r_valid_q;
    logic [31:0] r_data_q;

    assign s_axil_arready = !r_valid_q;
    assign s_axil_rvalid  = r_valid_q;
    assign s_axil_rdata   = r_data_q;
    assign s_axil_rresp   = 2'b00;

    wire fifo_push = (f_state == F_R1) && m_desc_rvalid && m_desc_rready;
    wire fifo_pop  = cmd_valid && cmd_ready;

    logic endpoint_busy_d1;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            reg_ring_base_lo    <= 32'd0;
            reg_ring_base_hi    <= 32'd0;
            reg_ring_mask       <= 32'h0000_03FF; // default 1024 entries
            reg_ring_tail       <= 32'd0;
            reg_ring_head_fetch <= 32'd0;
            reg_ring_head_done  <= 32'd0;
            reg_ctrl_enable     <= 1'b0;
            reg_ctrl_irq_en     <= 1'b0;
            reg_irq_pending     <= 1'b0;
            reg_last_resp       <= 64'd0;

            aw_seen   <= 1'b0;
            w_seen    <= 1'b0;
            aw_addr_q <= 8'd0;
            w_data_q  <= 32'd0;
            b_valid_q <= 1'b0;
            r_valid_q <= 1'b0;
            r_data_q  <= 32'd0;

            f_state   <= F_IDLE;
            f_addr_q  <= '0;
            f_funct_q <= 7'd0;
            f_rd_q    <= 5'd0;
            f_xd_q    <= 1'b0;
            f_rs1_q   <= 64'd0;

            fifo_head <= '0;
            fifo_tail <= '0;
            fifo_cnt  <= '0;
            endpoint_busy_d1 <= 1'b0;

            for (int i = 0; i < 8; i++) perf_cnt[i] <= 32'd0;
        end else begin
            // Capture npu_top response if any
            if (resp_valid) begin
                reg_last_resp <= resp_data;
            end

            // Track busy->idle transition for completion interrupt
            endpoint_busy_d1 <= endpoint_busy;
            if (endpoint_busy_d1 && !endpoint_busy) begin
                reg_irq_pending <= 1'b1;
            end

            // Live performance counters
            if (endpoint_busy)              perf_cnt[0] <= perf_cnt[0] + 32'd1;
            if (fetch_active)               perf_cnt[1] <= perf_cnt[1] + 32'd1;
            if (npu_busy)                   perf_cnt[2] <= perf_cnt[2] + 32'd1;
            if (fetch_active && npu_busy)   perf_cnt[3] <= perf_cnt[3] + 32'd1;
            if (fifo_pop)                   perf_cnt[4] <= perf_cnt[4] + 32'd1;
            if (fifo_push)                  perf_cnt[7] <= perf_cnt[7] + 32'd32;

            // AXI4-Lite Write handling
            if (b_valid_q && s_axil_bready) begin
                b_valid_q <= 1'b0;
            end
            if (wr_fire) begin
                aw_seen   <= 1'b0;
                w_seen    <= 1'b0;
                b_valid_q <= 1'b1;
                case (wr_addr)
                    REG_RING_BASE_LO: reg_ring_base_lo <= wr_data;
                    REG_RING_BASE_HI: reg_ring_base_hi <= wr_data;
                    REG_RING_MASK:    reg_ring_mask    <= wr_data;
                    REG_RING_TAIL: begin
                        reg_ring_tail <= wr_data;
                        perf_cnt[5]   <= perf_cnt[5] + 32'd1;
                    end
                    REG_CTRL: begin
                        reg_ctrl_enable <= wr_data[0];
                        reg_ctrl_irq_en <= wr_data[1];
                        if (wr_data[2]) begin
                            // Soft reset of ring pointers and FIFO
                            reg_ring_head_fetch <= 32'd0;
                            reg_ring_head_done  <= 32'd0;
                            reg_ring_tail       <= 32'd0;
                            fifo_head           <= '0;
                            fifo_tail           <= '0;
                            fifo_cnt            <= '0;
                            f_state             <= F_IDLE;
                            reg_irq_pending     <= 1'b0;
                        end
                        if (wr_data[3]) begin
                            for (int i = 0; i < 8; i++) perf_cnt[i] <= 32'd0;
                        end
                    end
                    REG_IRQ_ACK: begin
                        if (wr_data[0]) reg_irq_pending <= 1'b0;
                    end
                    default: ;
                endcase
            end else begin
                if (s_axil_awvalid && s_axil_awready) begin
                    aw_seen   <= 1'b1;
                    aw_addr_q <= s_axil_awaddr;
                end
                if (s_axil_wvalid && s_axil_wready) begin
                    w_seen   <= 1'b1;
                    w_data_q <= s_axil_wdata;
                end
            end

            // AXI4-Lite Read handling
            if (r_valid_q && s_axil_rready) begin
                r_valid_q <= 1'b0;
            end
            if (s_axil_arvalid && s_axil_arready) begin
                r_valid_q <= 1'b1;
                case (s_axil_araddr)
                    REG_RING_BASE_LO: r_data_q <= reg_ring_base_lo;
                    REG_RING_BASE_HI: r_data_q <= reg_ring_base_hi;
                    REG_RING_MASK:    r_data_q <= reg_ring_mask;
                    REG_RING_HEAD:    r_data_q <= reg_ring_head_done;
                    REG_RING_TAIL:    r_data_q <= reg_ring_tail;
                    REG_STATUS: begin
                        r_data_q    <= {24'd0, {1'b0, fifo_cnt}, npu_busy, reg_irq_pending, ring_empty_all, endpoint_busy};
                        perf_cnt[6] <= perf_cnt[6] + 32'd1;
                    end
                    REG_CTRL:         r_data_q <= {30'd0, reg_ctrl_irq_en, reg_ctrl_enable};
                    REG_RESP_LO:      r_data_q <= reg_last_resp[31:0];
                    REG_RESP_HI:      r_data_q <= reg_last_resp[63:32];
                    8'h20:            r_data_q <= perf_cnt[0];
                    8'h24:            r_data_q <= perf_cnt[1];
                    8'h28:            r_data_q <= perf_cnt[2];
                    8'h2C:            r_data_q <= perf_cnt[3];
                    8'h30:            r_data_q <= perf_cnt[4];
                    8'h34:            r_data_q <= perf_cnt[5];
                    8'h38:            r_data_q <= perf_cnt[6];
                    8'h3C:            r_data_q <= perf_cnt[7];
                    default:          r_data_q <= 32'd0;
                endcase
            end

            // Descriptor Fetch FSM
            case (f_state)
                F_IDLE: begin
                    // Reserve space: allow fetch if FIFO has room (accounting for pop)
                    if (ring_has_work && (!fifo_full || fifo_pop)) begin
                        logic [31:0] idx_masked;
                        idx_masked = reg_ring_head_fetch & reg_ring_mask;
                        f_addr_q   <= reg_ring_base_lo[AXI_ADDR_W-1:0] + {idx_masked[AXI_ADDR_W-6:0], 5'b00000};
                        f_state    <= F_AR;
                    end
                end

                F_AR: begin
                    if (m_desc_arvalid && m_desc_arready) begin
                        f_state <= F_R0;
                    end
                end

                F_R0: begin
                    if (m_desc_rvalid && m_desc_rready) begin
                        f_funct_q <= m_desc_rdata[6:0];
                        f_rd_q    <= m_desc_rdata[11:7];
                        f_xd_q    <= m_desc_rdata[12];
                        f_rs1_q   <= m_desc_rdata[127:64];
                        f_state   <= F_R1;
                    end
                end

                F_R1: begin
                    if (m_desc_rvalid && m_desc_rready) begin
                        reg_ring_head_fetch <= reg_ring_head_fetch + 32'd1;
                        f_state             <= F_IDLE;
                    end
                end

                default: f_state <= F_IDLE;
            endcase

            // FIFO updates (skip if soft_reset just cleared them)
            if (!(wr_fire && wr_addr == REG_CTRL && wr_data[2])) begin
                if (fifo_push) begin
                    fifo_funct[fifo_tail] <= f_funct_q;
                    fifo_rd[fifo_tail]    <= f_rd_q;
                    fifo_xd[fifo_tail]    <= f_xd_q;
                    fifo_rs1[fifo_tail]   <= f_rs1_q;
                    fifo_rs2[fifo_tail]   <= m_desc_rdata[63:0];
                    fifo_tail             <= fifo_tail + 1'b1;
                end
                if (fifo_pop) begin
                    fifo_head          <= fifo_head + 1'b1;
                    reg_ring_head_done <= reg_ring_head_done + 32'd1;
                end
                fifo_cnt <= fifo_cnt + {{PTR_W{1'b0}}, fifo_push} - {{PTR_W{1'b0}}, fifo_pop};
            end
        end
    end

endmodule

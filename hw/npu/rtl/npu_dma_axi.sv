// 128-bit AXI4 Master Load/Store DMA Engine with Integrated 5-Stage Integer Requantizer
// (docs/npu_spec.md §4.3, §4.6).
//
// Full-duplex independent Load (AR/R) and Store (AW/W/B) channels:
//   - Load  (config_ld, mvin, mvin2, mvin3): DRAM -> Scratchpad (int8) or Accumulator (int32/int8)
//       * Supports dram_addr == 0 zero-fill, multi-block cols > DIM via block_stride,
//         unaligned DRAM offsets (any byte offset 0..15), and accumulate=1 RMW.
//   - Store (config_st, ext_config_requant, mvout): Scratchpad or Accumulator -> DRAM
//       * Supports SPAD int8, ACC raw int32 (read_full_acc_row=1), and ACC requantized int8
//         via npu_requant (both Gemmini compat mode and TFLite 32x31-bit integer mode).
//   - Uses 0 DSPs for address calculation (pure counter/adder stepping).
//   - Reports exact AXI transferred bytes on RVALID&RREADY and WVALID&WREADY.

module npu_dma_axi #(
    parameter int DIM         = 8,
    parameter int ELEM_W      = 8,
    parameter int ACC_W       = 32,
    parameter int SPAD_ADDR_W = 13,
    parameter int ACC_ADDR_W  = 10,
    parameter int AXI_ADDR_W  = 32,
    parameter int AXI_DATA_W  = 128,
    parameter int AXI_ID_W    = 4
) (
    input  logic                        clk,
    input  logic                        rst_n,

    // Load command channel from ROB
    input  logic                        ld_valid,
    output logic                        ld_ready,
    input  logic [6:0]                  ld_funct,
    input  logic [63:0]                 ld_rs1,
    input  logic [63:0]                 ld_rs2,
    output logic                        ld_done,

    // Store command channel from ROB
    input  logic                        st_valid,
    output logic                        st_ready,
    input  logic [6:0]                  st_funct,
    input  logic [63:0]                 st_rs1,
    input  logic [63:0]                 st_rs2,
    output logic                        st_done,

    // Compat-mode config inputs from Execute Controller
    input  logic [31:0]                 cfg_in_shift,
    input  logic [31:0]                 cfg_ex_acc_scale,
    input  logic                        cfg_ex_acc_scale_we,

    // Accurate DMA byte counter pulses
    output logic [4:0]                  rdma_bytes_inc,
    output logic [4:0]                  wdma_bytes_inc,

    // Scratchpad ports (Load writes, Store reads)
    output logic                        spad_wr_en,
    output logic [DIM-1:0]              spad_wr_be,
    output logic [SPAD_ADDR_W-1:0]      spad_wr_addr,
    output logic [DIM*ELEM_W-1:0]       spad_wr_data,

    output logic                        spad_rd_en,
    output logic [SPAD_ADDR_W-1:0]      spad_rd_addr,
    input  logic                        spad_rd_gnt,
    input  logic [DIM*ELEM_W-1:0]       spad_rd_data,

    // Accumulator ports (Load writes & RMW reads, Store reads)
    output logic                        acc_wr_en,
    output logic [DIM*(ACC_W/8)-1:0]    acc_wr_be,
    output logic [ACC_ADDR_W-1:0]       acc_wr_addr,
    output logic [DIM*ACC_W-1:0]        acc_wr_data,
    input  logic                        acc_wr_gnt,

    output logic                        ld_acc_rd_en,
    output logic [ACC_ADDR_W-1:0]       ld_acc_rd_addr,
    input  logic                        ld_acc_rd_gnt,
    output logic                        st_acc_rd_en,
    output logic [ACC_ADDR_W-1:0]       st_acc_rd_addr,
    input  logic                        st_acc_rd_gnt,
    input  logic [DIM*ACC_W-1:0]        acc_rd_data,

    // AXI4 Master Read Channels (AR, R)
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

    // AXI4 Master Write Channels (AW, W, B)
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

    localparam logic [6:0] FUNCT_CONFIG      = 7'h00;
    localparam logic [6:0] FUNCT_MVIN2       = 7'h01;
    localparam logic [6:0] FUNCT_MVIN        = 7'h02;
    localparam logic [6:0] FUNCT_MVOUT       = 7'h03;
    localparam logic [6:0] FUNCT_MVIN3       = 7'h0E;
    localparam logic [6:0] FUNCT_EXT_REQUANT = 7'h20;

    function automatic logic is_garbage(input logic [31:0] raw);
        is_garbage = raw[13] || (raw[25:14] == 12'hFFF);
    endfunction

    // =========================================================================
    // PART 1: LOAD DMA (AR / R -> Scratchpad / Accumulator)
    // =========================================================================
    typedef enum logic [2:0] {
        LD_IDLE     = 3'd0,
        LD_AR       = 3'd1,
        LD_R        = 3'd2,
        LD_ACC_READ = 3'd3,
        LD_WRITE    = 3'd4
    } ld_state_t;

    ld_state_t ld_state;

    // 3 LoadConfig banks (id 0=mvin, 1=mvin2, 2=mvin3)
    logic [AXI_ADDR_W-1:0] ld_cfg_stride [0:2];
    logic [12:0]           ld_cfg_bstride [0:2];
    logic                  ld_cfg_shrink [0:2];

    // Active mvin state
    logic [AXI_ADDR_W-1:0] ld_blk_dram_base;
    logic [AXI_ADDR_W-1:0] ld_row_dram_addr;
    logic [AXI_ADDR_W-1:0] ld_cur_stride;
    logic [12:0]           ld_cur_bstride;
    logic                  ld_zero_fill;
    logic                  ld_is_acc;
    logic                  ld_accum;
    logic                  ld_elem4;          // 1 = 4 bytes/elem (ACC full), 0 = 1 byte/elem
    logic [12:0]           ld_blk_local_base;
    logic [12:0]           ld_cur_local_addr;
    logic [6:0]            ld_cols_rem;
    logic [3:0]            ld_blk_cols;       // 1..8
    logic [3:0]            ld_rows_total;
    logic [3:0]            ld_row_cnt;

    // 3-beat (384-bit = 48-byte) read assembly & line-reuse buffer (v0.2)
    logic [383:0]            ld_rbuf;
    logic [1:0]              ld_beat_cnt;
    logic [1:0]              ld_beats_needed;   // 1..3
    logic [5:0]              ld_byte_off;       // 0..47 byte offset inside ld_rbuf
    logic [5:0]              ld_nbytes;         // 1..32
    logic                    ld_buf_valid;
    logic [AXI_ADDR_W-5:0]   ld_buf_base_beat;
    logic [1:0]              ld_buf_beats;      // 1..3 valid beats cached in ld_rbuf

    // Helper: choose fetch beats (1..3), prefetching up to 48B for dense strides without crossing 4KB page
    function automatic logic [1:0] calc_ld_beats(
        input logic [AXI_ADDR_W-1:0] addr,
        input logic [5:0]            nbytes,
        input logic [AXI_ADDR_W-1:0] stride,
        input logic [3:0]            rows_after
    );
        logic [5:0] eo;
        logic [1:0] rb;
        logic [1:0] pb;
        begin
            eo = {2'b00, addr[3:0]} + nbytes + 6'd15;
            rb = eo[5:4];
            pb = rb;
            if (stride != '0 && stride <= 32'd16 && rows_after != 4'd0) begin
                if (rows_after >= 4'd2 && addr[11:4] <= 8'hFD)
                    pb = 2'd3;
                else if (addr[11:4] <= 8'hFE && rb < 2'd2)
                    pb = 2'd2;
            end
            calc_ld_beats = pb;
        end
    endfunction

    // Aligned extracted payload (256-bit max = 8 x int32), 2-step shallow shift for 100 MHz
    logic [383:0]          ld_beat_win;
    logic [383:0]          ld_shifted;
    logic [DIM*ELEM_W-1:0] ld_spad_payload;
    logic [DIM*ACC_W-1:0]  ld_acc_payload;

    always_comb begin
        case (ld_byte_off[5:4])
            2'd0:    ld_beat_win = ld_rbuf;
            2'd1:    ld_beat_win = {128'd0, ld_rbuf[383:128]};
            default: ld_beat_win = {256'd0, ld_rbuf[383:256]};
        endcase
    end
    assign ld_shifted = ld_beat_win >> ({ld_byte_off[3:0], 3'b000});

    always_comb begin
        ld_spad_payload = '0;
        ld_acc_payload  = '0;
        for (int c = 0; c < DIM; c++) begin
            if (!ld_zero_fill && c[3:0] < ld_blk_cols) begin
                ld_spad_payload[c*8 +: 8] = ld_shifted[c*8 +: 8];
                if (ld_elem4) begin
                    ld_acc_payload[c*32 +: 32] = ld_shifted[c*32 +: 32];
                end else begin
                    // Sign-extend int8 to int32 when shrink=1 into ACC
                    ld_acc_payload[c*32 +: 32] = {{24{ld_shifted[c*8 + 7]}}, ld_shifted[c*8 +: 8]};
                end
            end
        end
    end

    // AXI Read Channel assignments
    assign m_axi_arid    = '0;
    assign m_axi_araddr  = {ld_row_dram_addr[AXI_ADDR_W-1:4], 4'b0000};
    assign m_axi_arlen   = {6'd0, (ld_beats_needed - 2'd1)};
    assign m_axi_arsize  = 3'd4;  // 16 bytes/beat
    assign m_axi_arburst = 2'b01; // INCR
    assign m_axi_arvalid = (ld_state == LD_AR);
    assign m_axi_rready  = (ld_state == LD_R);

    assign ld_ready = (ld_state == LD_IDLE);

    // Accurate RX byte counting
    assign rdma_bytes_inc = (m_axi_rvalid && m_axi_rready) ? 5'd16 : 5'd0;

    // SRAM Write & ACC RMW Read outputs for Load
    assign ld_acc_rd_en   = (ld_state == LD_ACC_READ);
    assign ld_acc_rd_addr = ld_cur_local_addr[ACC_ADDR_W-1:0];

    assign spad_wr_en   = (ld_state == LD_WRITE) && !ld_is_acc;
    assign spad_wr_be   = {DIM{1'b1}};
    assign spad_wr_addr = ld_cur_local_addr[SPAD_ADDR_W-1:0];
    assign spad_wr_data = ld_spad_payload;

    logic [DIM*ACC_W-1:0] ld_acc_final;
    genvar gl;
    generate
        for (gl = 0; gl < DIM; gl++) begin : gen_ld_acc_add
            assign ld_acc_final[gl*32 +: 32] = ld_accum
                ? ($signed(acc_rd_data[gl*32 +: 32]) + $signed(ld_acc_payload[gl*32 +: 32]))
                : ld_acc_payload[gl*32 +: 32];
        end
    endgenerate

    assign acc_wr_en   = (ld_state == LD_WRITE) && ld_is_acc;
    assign acc_wr_be   = {(DIM*(ACC_W/8)){1'b1}};
    assign acc_wr_addr = ld_cur_local_addr[ACC_ADDR_W-1:0];
    assign acc_wr_data = ld_acc_final;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            ld_state         <= LD_IDLE;
            ld_done          <= 1'b0;
            for (int k = 0; k < 3; k++) begin
                ld_cfg_stride[k]  <= '0;
                ld_cfg_bstride[k] <= DIM[12:0];
                ld_cfg_shrink[k]  <= 1'b0;
            end
            ld_blk_dram_base  <= '0;
            ld_row_dram_addr  <= '0;
            ld_cur_stride     <= '0;
            ld_cur_bstride    <= DIM[12:0];
            ld_zero_fill      <= 1'b0;
            ld_is_acc         <= 1'b0;
            ld_accum          <= 1'b0;
            ld_elem4          <= 1'b0;
            ld_blk_local_base <= '0;
            ld_cur_local_addr <= '0;
            ld_cols_rem       <= 7'd0;
            ld_blk_cols       <= 4'd0;
            ld_rows_total     <= 4'd0;
            ld_row_cnt        <= 4'd0;
            ld_rbuf           <= '0;
            ld_beat_cnt       <= 2'd0;
            ld_beats_needed   <= 2'd1;
            ld_byte_off       <= 6'd0;
            ld_nbytes         <= 6'd0;
            ld_buf_valid      <= 1'b0;
            ld_buf_base_beat  <= '0;
            ld_buf_beats      <= 2'd0;
        end else begin
            ld_done <= 1'b0;

            case (ld_state)
                LD_IDLE: begin
                    if (ld_valid) begin
                        if (ld_funct == FUNCT_CONFIG) begin
                            logic [1:0] cid;
                            cid = ld_rs1[4:3];
                            if (cid < 2'd3) begin
                                ld_cfg_shrink[cid]  <= ld_rs1[2];
                                ld_cfg_bstride[cid] <= (ld_rs1[28:16] != 13'd0) ? ld_rs1[28:16] : DIM[12:0];
                                ld_cfg_stride[cid]  <= ld_rs2[AXI_ADDR_W-1:0];
                            end
                            ld_done <= 1'b1;
                        end else begin
                            logic [1:0] lid;
                            logic [6:0] cols_in;
                            logic [3:0] rows_in;
                            logic [3:0] bcols;
                            logic       is_acc_in;
                            logic       elem4_in;
                            logic [5:0] nb0, eo0;

                            lid       = (ld_funct == FUNCT_MVIN2) ? 2'd1 :
                                        (ld_funct == FUNCT_MVIN3) ? 2'd2 : 2'd0;
                            cols_in   = ld_rs2[38:32];
                            rows_in   = ld_rs2[51:48];
                            is_acc_in = ld_rs2[31];
                            elem4_in  = is_acc_in && !ld_cfg_shrink[lid];
                            bcols     = (cols_in > DIM[6:0]) ? DIM[3:0] : cols_in[3:0];

                            if (is_garbage(ld_rs2[31:0]) || cols_in == 7'd0 || rows_in == 4'd0) begin
                                ld_done <= 1'b1;
                            end else begin
                                ld_blk_dram_base  <= ld_rs1[AXI_ADDR_W-1:0];
                                ld_row_dram_addr  <= ld_rs1[AXI_ADDR_W-1:0];
                                ld_cur_stride     <= ld_cfg_stride[lid];
                                ld_cur_bstride    <= ld_cfg_bstride[lid];
                                ld_zero_fill      <= (ld_rs1 == 64'd0);
                                ld_is_acc         <= is_acc_in;
                                ld_accum          <= ld_rs2[30];
                                ld_elem4          <= elem4_in;
                                ld_blk_local_base <= ld_rs2[12:0];
                                ld_cur_local_addr <= ld_rs2[12:0];
                                ld_cols_rem       <= cols_in;
                                ld_blk_cols       <= bcols;
                                ld_rows_total     <= rows_in;
                                ld_row_cnt        <= 4'd0;
                                ld_byte_off       <= {2'b00, ld_rs1[3:0]};
                                nb0               = elem4_in ? {bcols, 2'b00} : {2'b00, bcols};
                                ld_nbytes         <= nb0;
                                ld_beats_needed   <= calc_ld_beats(ld_rs1[AXI_ADDR_W-1:0], nb0, ld_cfg_stride[lid], rows_in - 4'd1);
                                ld_beat_cnt       <= 2'd0;
                                ld_buf_valid      <= 1'b0;

                                if (ld_rs1 == 64'd0) begin
                                    ld_state <= (is_acc_in && ld_rs2[30]) ? LD_ACC_READ : LD_WRITE;
                                end else begin
                                    ld_state <= LD_AR;
                                end
                            end
                        end
                    end
                end

                LD_AR: begin
                    if (m_axi_arvalid && m_axi_arready) begin
                        ld_beat_cnt      <= 2'd0;
                        ld_buf_base_beat <= ld_row_dram_addr[AXI_ADDR_W-1:4];
                        ld_buf_beats     <= ld_beats_needed;
                        ld_buf_valid     <= 1'b0;
                        ld_state         <= LD_R;
                    end
                end

                LD_R: begin
                    if (m_axi_rvalid && m_axi_rready) begin
                        case (ld_beat_cnt)
                            2'd0: ld_rbuf[127:0]   <= m_axi_rdata;
                            2'd1: ld_rbuf[255:128] <= m_axi_rdata;
                            default: ld_rbuf[383:256] <= m_axi_rdata;
                        endcase
                        if (m_axi_rlast || ld_beat_cnt == ld_beats_needed - 2'd1) begin
                            ld_buf_valid <= 1'b1;
                            ld_state     <= (ld_is_acc && ld_accum) ? LD_ACC_READ : LD_WRITE;
                        end else begin
                            ld_beat_cnt <= ld_beat_cnt + 2'd1;
                        end
                    end
                end

                LD_ACC_READ: begin
                    // Wait for ACC read port grant (1-cycle sync read latency)
                    if (ld_acc_rd_gnt) begin
                        ld_state <= LD_WRITE;
                    end
                end

                LD_WRITE: begin
                    // Wait for ACC write grant if writing to Accumulator
                    if (!ld_is_acc || acc_wr_gnt) begin
                    // Advance to next row or next column-block
                    if (ld_row_cnt + 4'd1 < ld_rows_total) begin
                        logic [AXI_ADDR_W-1:0] next_dram;
                        logic [AXI_ADDR_W-5:0] beat_diff;
                        logic [5:0]            off_in_buf;
                        logic [6:0]            end_in_buf;
                        logic [6:0]            buf_cap_b;
                        logic                  buf_hit;

                        next_dram  = ld_row_dram_addr + ld_cur_stride;
                        beat_diff  = next_dram[AXI_ADDR_W-1:4] - ld_buf_base_beat;
                        off_in_buf = {beat_diff[1:0], next_dram[3:0]};
                        end_in_buf = {1'b0, off_in_buf} + {1'b0, ld_nbytes};
                        buf_cap_b  = {1'b0, ld_buf_beats, 4'b0000};
                        buf_hit    = ld_buf_valid && (beat_diff[AXI_ADDR_W-5:2] == '0) && (end_in_buf <= buf_cap_b);

                        ld_row_cnt        <= ld_row_cnt + 4'd1;
                        ld_row_dram_addr  <= next_dram;
                        ld_cur_local_addr <= ld_cur_local_addr + 13'd1;

                        if (ld_zero_fill) begin
                            ld_byte_off <= {2'b00, next_dram[3:0]};
                            ld_state    <= (ld_is_acc && ld_accum) ? LD_ACC_READ : LD_WRITE;
                        end else if (buf_hit) begin
                            // Hit in 48B ld_rbuf (covers stride=0 bias & dense contiguous rows!)
                            ld_byte_off <= off_in_buf;
                            ld_state    <= (ld_is_acc && ld_accum) ? LD_ACC_READ : LD_WRITE;
                        end else begin
                            ld_byte_off     <= {2'b00, next_dram[3:0]};
                            ld_beats_needed <= calc_ld_beats(next_dram, ld_nbytes, ld_cur_stride, ld_rows_total - ld_row_cnt - 4'd2);
                            ld_buf_valid    <= 1'b0;
                            ld_state        <= LD_AR;
                        end
                    end else if (ld_cols_rem > DIM[6:0]) begin
                        logic [6:0]            rem_next;
                        logic [3:0]            bcols_next;
                        logic [AXI_ADDR_W-1:0] blk_dram_next;
                        logic [12:0]           blk_loc_next;
                        logic [5:0]            nb_next;

                        rem_next          = ld_cols_rem - DIM[6:0];
                        bcols_next        = (rem_next > DIM[6:0]) ? DIM[3:0] : rem_next[3:0];
                        blk_dram_next     = ld_blk_dram_base + (ld_elem4 ? (DIM * 4) : DIM);
                        blk_loc_next      = ld_blk_local_base + ld_cur_bstride;
                        nb_next           = ld_elem4 ? {bcols_next, 2'b00} : {2'b00, bcols_next};

                        ld_cols_rem       <= rem_next;
                        ld_blk_cols       <= bcols_next;
                        ld_blk_dram_base  <= blk_dram_next;
                        ld_row_dram_addr  <= blk_dram_next;
                        ld_blk_local_base <= blk_loc_next;
                        ld_cur_local_addr <= blk_loc_next;
                        ld_row_cnt        <= 4'd0;
                        ld_byte_off       <= {2'b00, blk_dram_next[3:0]};
                        ld_nbytes         <= nb_next;
                        ld_beats_needed   <= calc_ld_beats(blk_dram_next, nb_next, ld_cur_stride, ld_rows_total - 4'd1);
                        ld_buf_valid      <= 1'b0;
                        if (ld_zero_fill)
                            ld_state <= (ld_is_acc && ld_accum) ? LD_ACC_READ : LD_WRITE;
                        else
                            ld_state <= LD_AR;
                    end else begin
                        ld_done      <= 1'b1;
                        ld_buf_valid <= 1'b0;
                        ld_state     <= LD_IDLE;
                    end
                    end
                end

                default: ld_state <= LD_IDLE;
            endcase
        end
    end

    // =========================================================================
    // PART 2: STORE DMA (v0.2 Decoupled SRAM+Requant Frontend / AXI Backend)
    // =========================================================================
    typedef enum logic [2:0] {
        FE_IDLE      = 3'd0,
        FE_SRAM_RD   = 3'd1,
        FE_SRAM_CAP  = 3'd2,
        FE_REQ_FEED  = 3'd3,
        FE_REQ_WAIT  = 3'd4,
        FE_PUSH      = 3'd5
    } fe_state_t;

    typedef enum logic [1:0] {
        BE_IDLE = 2'd0,
        BE_AW   = 2'd1,
        BE_W    = 2'd2,
        BE_B    = 2'd3
    } be_state_t;

    fe_state_t fe_state;
    be_state_t be_state;
    logic      fe_mvout_done_q;

    // Store & Requant configuration registers
    logic [AXI_ADDR_W-1:0] st_cfg_stride;
    logic [1:0]            st_cfg_act;
    logic [31:0]           st_cfg_acc_scale;

    logic                  req_cfg_en;
    logic [1:0]            req_cfg_act;
    logic [5:0]            req_cfg_rshift;
    logic signed [7:0]     req_cfg_zp;
    logic signed [31:0]    req_cfg_mult;

    // Derive effective compat-mode right shift from cfg_in_shift + power-of-2 IEEE-754 acc_scale
    wire [7:0] st_scale_exp = st_cfg_acc_scale[30:23];
    wire       st_scale_pot = (st_cfg_acc_scale != 32'h3F80_0000) && (st_cfg_acc_scale != 32'd0)
                           && (st_cfg_acc_scale[22:0] == 23'd0) && (st_scale_exp < 8'd127);
    wire [5:0] compat_rshift = st_scale_pot ? (cfg_in_shift[5:0] + (8'd127 - st_scale_exp)) : cfg_in_shift[5:0];

    // 4-lane 5-stage Integer Requantizer instance
    logic               req_in_valid;
    logic [4*ACC_W-1:0] req_acc_in;
    logic               req_out_valid;
    logic [4*8-1:0]     req_out_vec;

    npu_requant #(
        .LANES  (4),
        .ACC_W  (ACC_W),
        .ELEM_W (ELEM_W)
    ) u_requant (
        .clk            (clk),
        .rst_n          (rst_n),
        .int_requant_en (req_cfg_en),
        .activation     (req_cfg_en ? req_cfg_act : st_cfg_act),
        .rshift         (req_cfg_en ? req_cfg_rshift : compat_rshift),
        .out_zp         (req_cfg_zp),
        .mult           (req_cfg_mult),
        .relu6_max      (8'sd127),
        .in_valid       (req_in_valid),
        .acc_vec_in     (req_acc_in),
        .out_valid      (req_out_valid),
        .out_vec        (req_out_vec)
    );

    // Active mvout frontend state
    logic [AXI_ADDR_W-1:0] st_blk_dram_base;
    logic [AXI_ADDR_W-1:0] st_row_dram_addr;
    logic                  st_is_acc;
    logic                  st_full_acc;
    logic [12:0]           st_blk_local_base;
    logic [12:0]           st_cur_local_addr;
    logic [6:0]            st_cols_rem;
    logic [3:0]            st_blk_cols;
    logic [3:0]            st_rows_total;
    logic [3:0]            st_row_cnt;

    logic [DIM*ACC_W-1:0]  st_acc_latched;
    logic [DIM*ELEM_W-1:0] st_i8_latched;
    logic                  st_req_half;
    logic                  st_req_out_half;
    logic [5:0]            st_nbytes;

    // 2-entry Row Staging FIFO between Frontend (SRAM+Requant) and Backend (AXI AW/W/B)
    logic [AXI_ADDR_W-1:0] st_q_addr [0:1];
    logic [255:0]          st_q_pay  [0:1];
    logic [5:0]            st_q_nb   [0:1];
    logic                  st_q_head, st_q_tail;
    logic [1:0]            st_q_cnt;

    // Backend 3-beat (384-bit) write staging buffer & 48-bit strobe mask
    logic [AXI_ADDR_W-1:0] be_awaddr;
    logic [383:0]          st_wbuf;
    logic [47:0]           st_sbuf;
    logic [1:0]            st_beat_cnt;
    logic [1:0]            st_beats_needed;

    wire st_q_push = (fe_state == FE_PUSH) && (st_q_cnt < 2'd2);
    wire st_q_pop  = (be_state == BE_IDLE) && (st_q_cnt != 2'd0);

    assign st_ready       = (fe_state == FE_IDLE) && !fe_mvout_done_q && (st_q_cnt == 2'd0) && (be_state == BE_IDLE);
    assign spad_rd_en     = (fe_state == FE_SRAM_RD) && !st_is_acc;
    assign spad_rd_addr   = st_cur_local_addr[SPAD_ADDR_W-1:0];
    assign st_acc_rd_en   = (fe_state == FE_SRAM_RD) && st_is_acc;
    assign st_acc_rd_addr = st_cur_local_addr[ACC_ADDR_W-1:0];

    // Feed 2 halves of 4 lanes into npu_requant
    assign req_in_valid = (fe_state == FE_REQ_FEED);
    assign req_acc_in   = st_req_half ? st_acc_latched[255:128] : st_acc_latched[127:0];

    // AXI Write Channel assignments
    assign m_axi_awid    = '0;
    assign m_axi_awaddr  = {be_awaddr[AXI_ADDR_W-1:4], 4'b0000};
    assign m_axi_awlen   = {6'd0, (st_beats_needed - 2'd1)};
    assign m_axi_awsize  = 3'd4;  // 16 bytes/beat
    assign m_axi_awburst = 2'b01; // INCR
    assign m_axi_awvalid = (be_state == BE_AW);

    always_comb begin
        case (st_beat_cnt)
            2'd0: begin
                m_axi_wdata = st_wbuf[127:0];
                m_axi_wstrb = st_sbuf[15:0];
            end
            2'd1: begin
                m_axi_wdata = st_wbuf[255:128];
                m_axi_wstrb = st_sbuf[31:16];
            end
            default: begin
                m_axi_wdata = st_wbuf[383:256];
                m_axi_wstrb = st_sbuf[47:32];
            end
        endcase
    end
    assign m_axi_wlast  = (st_beat_cnt == st_beats_needed - 2'd1);
    assign m_axi_wvalid = (be_state == BE_W);
    assign m_axi_bready = (be_state == BE_B);

    // Count exact enabled strobe bytes written on AXI W channel (combinational tree, no self-loop)
    wire [4:0] wstrb_popcount =
        {4'd0, m_axi_wstrb[0]}  + {4'd0, m_axi_wstrb[1]}  + {4'd0, m_axi_wstrb[2]}  + {4'd0, m_axi_wstrb[3]}  +
        {4'd0, m_axi_wstrb[4]}  + {4'd0, m_axi_wstrb[5]}  + {4'd0, m_axi_wstrb[6]}  + {4'd0, m_axi_wstrb[7]}  +
        {4'd0, m_axi_wstrb[8]}  + {4'd0, m_axi_wstrb[9]}  + {4'd0, m_axi_wstrb[10]} + {4'd0, m_axi_wstrb[11]} +
        {4'd0, m_axi_wstrb[12]} + {4'd0, m_axi_wstrb[13]} + {4'd0, m_axi_wstrb[14]} + {4'd0, m_axi_wstrb[15]};
    assign wdma_bytes_inc = (m_axi_wvalid && m_axi_wready) ? wstrb_popcount : 5'd0;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            fe_state          <= FE_IDLE;
            be_state          <= BE_IDLE;
            fe_mvout_done_q   <= 1'b0;
            st_done           <= 1'b0;
            st_cfg_stride     <= '0;
            st_cfg_act        <= 2'd0;
            st_cfg_acc_scale  <= 32'h3F80_0000;
            req_cfg_en        <= 1'b0;
            req_cfg_act       <= 2'd0;
            req_cfg_rshift    <= 6'd0;
            req_cfg_zp        <= 8'sd0;
            req_cfg_mult      <= 32'sd0;
            st_blk_dram_base  <= '0;
            st_row_dram_addr  <= '0;
            st_is_acc         <= 1'b0;
            st_full_acc       <= 1'b0;
            st_blk_local_base <= '0;
            st_cur_local_addr <= '0;
            st_cols_rem       <= 7'd0;
            st_blk_cols       <= 4'd0;
            st_rows_total     <= 4'd0;
            st_row_cnt        <= 4'd0;
            st_acc_latched    <= '0;
            st_i8_latched     <= '0;
            st_req_half       <= 1'b0;
            st_req_out_half   <= 1'b0;
            st_nbytes         <= 6'd0;
            st_q_head         <= 1'b0;
            st_q_tail         <= 1'b0;
            st_q_cnt          <= 2'd0;
            be_awaddr         <= '0;
            st_wbuf           <= '0;
            st_sbuf           <= '0;
            st_beat_cnt       <= 2'd0;
            st_beats_needed   <= 2'd1;
        end else begin
            st_done <= 1'b0;

            if (cfg_ex_acc_scale_we) begin
                st_cfg_acc_scale <= cfg_ex_acc_scale;
            end

            // Capture requant pipeline outputs whenever valid
            if (req_out_valid) begin
                if (!st_req_out_half) begin
                    st_i8_latched[31:0] <= req_out_vec;
                    st_req_out_half     <= 1'b1;
                end else begin
                    st_i8_latched[63:32] <= req_out_vec;
                    st_req_out_half      <= 1'b0;
                end
            end

            // Completion pulse once frontend finished and backend drained
            if (fe_mvout_done_q && (st_q_cnt == 2'd0) && (be_state == BE_IDLE)) begin
                st_done         <= 1'b1;
                fe_mvout_done_q <= 1'b0;
            end

            // ---------------- Frontend FSM (SRAM read + Requant -> st_q) ----------------
            case (fe_state)
                FE_IDLE: begin
                    if (st_valid && st_ready) begin
                        if (st_funct == FUNCT_CONFIG) begin
                            st_cfg_act    <= st_rs1[3:2];
                            st_cfg_stride <= st_rs2[AXI_ADDR_W-1:0];
                            if (st_rs2[63:32] != 32'hFFFF_FFFF) begin
                                st_cfg_acc_scale <= st_rs2[63:32];
                            end
                            st_done <= 1'b1;
                        end else if (st_funct == FUNCT_EXT_REQUANT) begin
                            req_cfg_en     <= st_rs1[0];
                            req_cfg_act    <= st_rs1[2:1];
                            req_cfg_rshift <= st_rs1[13:8];
                            req_cfg_zp     <= st_rs1[23:16];
                            req_cfg_mult   <= st_rs2[31:0];
                            st_done        <= 1'b1;
                        end else if (st_funct == FUNCT_MVOUT) begin
                            logic [6:0] cols_in;
                            logic [3:0] rows_in;
                            logic [3:0] bcols;
                            logic       is_acc_in, full_in;
                            cols_in   = st_rs2[38:32];
                            rows_in   = st_rs2[51:48];
                            is_acc_in = st_rs2[31];
                            full_in   = is_acc_in && st_rs2[29];
                            bcols     = (cols_in > DIM[6:0]) ? DIM[3:0] : cols_in[3:0];

                            if (is_garbage(st_rs2[31:0]) || cols_in == 7'd0 || rows_in == 4'd0) begin
                                st_done <= 1'b1;
                            end else begin
                                st_blk_dram_base  <= st_rs1[AXI_ADDR_W-1:0];
                                st_row_dram_addr  <= st_rs1[AXI_ADDR_W-1:0];
                                st_is_acc         <= is_acc_in;
                                st_full_acc       <= full_in;
                                st_blk_local_base <= st_rs2[12:0];
                                st_cur_local_addr <= st_rs2[12:0];
                                st_cols_rem       <= cols_in;
                                st_blk_cols       <= bcols;
                                st_rows_total     <= rows_in;
                                st_row_cnt        <= 4'd0;
                                st_nbytes         <= full_in ? {bcols, 2'b00} : {2'b00, bcols};
                                fe_state          <= FE_SRAM_RD;
                            end
                        end else begin
                            st_done <= 1'b1;
                        end
                    end
                end

                FE_SRAM_RD: begin
                    if ((!st_is_acc && spad_rd_gnt) || (st_is_acc && st_acc_rd_gnt)) begin
                        fe_state <= FE_SRAM_CAP;
                    end
                end

                FE_SRAM_CAP: begin
                    if (!st_is_acc) begin
                        st_i8_latched <= spad_rd_data;
                        fe_state      <= FE_PUSH;
                    end else if (st_full_acc) begin
                        st_acc_latched <= acc_rd_data;
                        fe_state       <= FE_PUSH;
                    end else begin
                        st_acc_latched  <= acc_rd_data;
                        st_req_half     <= 1'b0;
                        st_req_out_half <= 1'b0;
                        fe_state        <= FE_REQ_FEED;
                    end
                end

                FE_REQ_FEED: begin
                    if (!st_req_half) begin
                        st_req_half <= 1'b1;
                    end else begin
                        fe_state <= FE_REQ_WAIT;
                    end
                end

                FE_REQ_WAIT: begin
                    if (req_out_valid && st_req_out_half) begin
                        fe_state <= FE_PUSH;
                    end
                end

                FE_PUSH: begin
                    if (st_q_push) begin
                        st_q_addr[st_q_tail] <= st_row_dram_addr;
                        st_q_pay[st_q_tail]  <= st_full_acc ? st_acc_latched : {192'd0, st_i8_latched};
                        st_q_nb[st_q_tail]   <= st_nbytes;
                        st_q_tail            <= ~st_q_tail;

                        if (st_row_cnt + 4'd1 < st_rows_total) begin
                            st_row_cnt        <= st_row_cnt + 4'd1;
                            st_row_dram_addr  <= st_row_dram_addr + st_cfg_stride;
                            st_cur_local_addr <= st_cur_local_addr + 13'd1;
                            fe_state          <= FE_SRAM_RD;
                        end else if (st_cols_rem > DIM[6:0]) begin
                            logic [6:0]            rem_next;
                            logic [3:0]            bcols_next;
                            logic [AXI_ADDR_W-1:0] blk_dram_next;
                            logic [12:0]           blk_loc_next;
                            rem_next          = st_cols_rem - DIM[6:0];
                            bcols_next        = (rem_next > DIM[6:0]) ? DIM[3:0] : rem_next[3:0];
                            blk_dram_next     = st_blk_dram_base + (st_full_acc ? (DIM * 4) : DIM);
                            blk_loc_next      = st_blk_local_base + DIM[12:0];

                            st_cols_rem       <= rem_next;
                            st_blk_cols       <= bcols_next;
                            st_blk_dram_base  <= blk_dram_next;
                            st_row_dram_addr  <= blk_dram_next;
                            st_blk_local_base <= blk_loc_next;
                            st_cur_local_addr <= blk_loc_next;
                            st_row_cnt        <= 4'd0;
                            st_nbytes         <= st_full_acc ? {bcols_next, 2'b00} : {2'b00, bcols_next};
                            fe_state          <= FE_SRAM_RD;
                        end else begin
                            fe_mvout_done_q <= 1'b1;
                            fe_state        <= FE_IDLE;
                        end
                    end
                end

                default: fe_state <= FE_IDLE;
            endcase

            // ---------------- Backend FSM (st_q -> Pack -> AW/W/B) ----------------
            case (be_state)
                BE_IDLE: begin
                    if (st_q_pop) begin
                        logic [383:0] raw_payload;
                        logic [47:0]  raw_mask;
                        logic [3:0]   off;
                        logic [5:0]   eo;

                        raw_payload = {128'd0, st_q_pay[st_q_head]};
                        raw_mask    = (48'd1 << st_q_nb[st_q_head]) - 48'd1;
                        off         = st_q_addr[st_q_head][3:0];
                        eo          = {2'b00, off} + st_q_nb[st_q_head] + 6'd15;

                        be_awaddr       <= st_q_addr[st_q_head];
                        st_wbuf         <= raw_payload << ({off, 3'b000});
                        st_sbuf         <= raw_mask << off;
                        st_beats_needed <= eo[5:4];
                        st_beat_cnt     <= 2'd0;
                        st_q_head       <= ~st_q_head;
                        be_state        <= BE_AW;
                    end
                end

                BE_AW: begin
                    if (m_axi_awvalid && m_axi_awready) begin
                        be_state <= BE_W;
                    end
                end

                BE_W: begin
                    if (m_axi_wvalid && m_axi_wready) begin
                        if (m_axi_wlast) begin
                            be_state <= BE_B;
                        end else begin
                            st_beat_cnt <= st_beat_cnt + 2'd1;
                        end
                    end
                end

                BE_B: begin
                    if (m_axi_bvalid && m_axi_bready) begin
                        be_state <= BE_IDLE;
                    end
                end

                default: be_state <= BE_IDLE;
            endcase

            st_q_cnt <= st_q_cnt + {1'b0, st_q_push} - {1'b0, st_q_pop};
        end
    end

endmodule

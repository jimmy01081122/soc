// Execute Controller integrating the WS-only Systolic Array and 8-Lane Depthwise Engine
// (docs/npu_spec.md §4.2, §4.4).
//
// Executes commands issued from npu_rob's Execute Queue:
//   - config_ex           (funct=0x00, rs1[1:0]=0)
//   - preload             (funct=0x06)
//   - compute_preloaded   (funct=0x04)
//   - compute_accumulated (funct=0x05)
//   - ext_config_dw       (funct=0x21)
//   - ext_exec_dw         (funct=0x22)
//
// Uses 1-cycle lookahead pre-reads on Accumulator to perform zero-bubble
// accumulate=1 read-modify-write for both Systolic Array and DW Engine.

module npu_exec_ctrl #(
    parameter int DIM         = 8,
    parameter int ELEM_W      = 8,
    parameter int ACC_W       = 32,
    parameter int SPAD_ADDR_W = 13,
    parameter int ACC_ADDR_W  = 10
) (
    input  logic                        clk,
    input  logic                        rst_n,

    // Issue handshake from ROB
    input  logic                        cmd_valid,
    output logic                        cmd_ready,
    input  logic [6:0]                  cmd_funct,
    input  logic [63:0]                 cmd_rs1,
    input  logic [63:0]                 cmd_rs2,
    output logic                        cmd_done,

    // Exported config_ex state for Store/Requant compat mode
    output logic [31:0]                 cfg_in_shift,
    output logic [31:0]                 cfg_ex_acc_scale,
    output logic                        cfg_ex_acc_scale_we,

    // Performance counter status
    output logic                        sys_active,
    output logic                        dw_active,

    // Scratchpad read port (1-cycle latency)
    output logic                        spad_rd_en,
    output logic [SPAD_ADDR_W-1:0]      spad_rd_addr,
    input  logic [DIM*ELEM_W-1:0]       spad_rd_data,

    // Accumulator read port (1-cycle latency; used for D input or accumulate=1 RMW)
    output logic                        acc_rd_en,
    output logic [ACC_ADDR_W-1:0]       acc_rd_addr,
    input  logic [DIM*ACC_W-1:0]        acc_rd_data,

    // Accumulator write port
    output logic                        acc_wr_en,
    output logic [DIM*(ACC_W/8)-1:0]    acc_wr_be,
    output logic [ACC_ADDR_W-1:0]       acc_wr_addr,
    output logic [DIM*ACC_W-1:0]        acc_wr_data
);

    localparam logic [6:0] FUNCT_CONFIG      = 7'h00;
    localparam logic [6:0] FUNCT_COMP_PRE    = 7'h04;
    localparam logic [6:0] FUNCT_COMP_ACC    = 7'h05;
    localparam logic [6:0] FUNCT_PRELOAD     = 7'h06;
    localparam logic [6:0] FUNCT_EXT_CFG_DW    = 7'h21;
    localparam logic [6:0] FUNCT_EXT_EXEC_DW   = 7'h22;
    localparam logic [6:0] FUNCT_EXT_STREAM_WS = 7'h23;

    typedef enum logic [2:0] {
        ST_IDLE        = 3'd0,
        ST_PRELOAD     = 3'd1,
        ST_SWAP        = 3'd2,
        ST_COMP_FEED   = 3'd3,
        ST_COMP_DRAIN  = 3'd4,
        ST_DW_WAIT     = 3'd5,
        ST_STREAM_PRE  = 3'd6,
        ST_STREAM_FEED = 3'd7
    } state_t;

    state_t state;

    // -------------------------------------------------------------------------
    // Latched config registers
    // -------------------------------------------------------------------------
    logic [31:0] in_shift_q;
    logic [3:0]  dw_kh_q, dw_kw_q, dw_stride_q;
    logic [15:0] dw_in_row_stride_q, dw_out_row_stride_q;

    assign cfg_in_shift = in_shift_q;

    // Latched preload C binding
    logic [ACC_ADDR_W-1:0] c_addr_q;
    logic                  c_is_garb_q;
    logic                  c_accum_q;
    logic [3:0]            c_rows_q;
    logic [3:0]            c_cols_q;

    // Latched B preload / A+D compute params
    logic [SPAD_ADDR_W-1:0] b_addr_q;
    logic [3:0]             b_rows_q, b_cols_q;

    logic [SPAD_ADDR_W-1:0] a_addr_q;
    logic                   a_is_garb_q;
    logic [3:0]             a_rows_q, a_cols_q;

    logic [ACC_ADDR_W-1:0]  d_addr_q;
    logic                   d_is_garb_q;
    logic                   d_is_acc_q;
    logic [3:0]             d_rows_q, d_cols_q;

    logic [3:0]             out_rows_q;
    logic [3:0]             feed_cnt;
    logic [3:0]             wr_cnt;
    logic                   rd_valid_d1;
    logic [3:0]             rd_row_d1;
    logic                   pre_valid_d1;
    logic [3:0]             pre_row_d1;

    // v0.2 Zero-bubble 2D WS streaming registers (0 DSPs)
    logic                   stream_mode_q;
    logic [SPAD_ADDR_W-1:0] st_a_row_base;
    logic [SPAD_ADDR_W-1:0] st_a_stride_q;
    logic [8:0]             st_out_rows_q;
    logic [8:0]             st_out_cols_q;
    logic [9:0]             st_total_pix_q;
    logic [8:0]             st_orow_cnt;
    logic [8:0]             st_ocol_cnt;
    logic [9:0]             st_wr_cnt;

    // -------------------------------------------------------------------------
    // Helper: garbage check on 32-bit LocalAddr
    // -------------------------------------------------------------------------
    function automatic logic is_garbage(input logic [31:0] raw);
        is_garbage = raw[13] || (raw[25:14] == 12'hFFF);
    endfunction

    // -------------------------------------------------------------------------
    // Systolic Array instance
    // -------------------------------------------------------------------------
    logic                   sys_preload_en;
    logic [DIM*ELEM_W-1:0]  sys_w_row_in;
    logic                   sys_swap_en;
    logic                   sys_in_valid;
    logic [DIM*ELEM_W-1:0]  sys_a_vec_in;
    logic [DIM*ACC_W-1:0]   sys_d_vec_in;
    logic                   sys_out_valid_pre1;
    logic                   sys_out_valid;
    logic [DIM*ACC_W-1:0]   sys_c_vec_out;

    npu_systolic_array #(
        .DIM    (DIM),
        .ELEM_W (ELEM_W),
        .ACC_W  (ACC_W)
    ) u_systolic (
        .clk            (clk),
        .rst_n          (rst_n),
        .en             (1'b1),
        .preload_en     (sys_preload_en),
        .w_row_in       (sys_w_row_in),
        .swap_en        (sys_swap_en),
        .in_valid       (sys_in_valid),
        .a_vec_in       (sys_a_vec_in),
        .d_vec_in       (sys_d_vec_in),
        .out_valid_pre1 (sys_out_valid_pre1),
        .out_valid      (sys_out_valid),
        .c_vec_out      (sys_c_vec_out)
    );

    // -------------------------------------------------------------------------
    // 8-Lane Depthwise Conv Engine instance
    // -------------------------------------------------------------------------
    logic                   dw_cmd_valid;
    logic                   dw_cmd_ready;
    logic [SPAD_ADDR_W-1:0] dw_in_base_q, dw_w_base_q;
    logic [ACC_ADDR_W-1:0]  dw_out_base_q;
    logic                   dw_accum_q;
    logic [7:0]             dw_out_rows_q, dw_out_cols_q;
    logic                   dw_busy;

    logic                   dw_spad_rd_en;
    logic [SPAD_ADDR_W-1:0] dw_spad_rd_addr;
    logic                   dw_acc_preread_en;
    logic [ACC_ADDR_W-1:0]  dw_acc_preread_addr;
    logic                   dw_acc_wr_en;
    logic                   dw_acc_wr_accum;
    logic [ACC_ADDR_W-1:0]  dw_acc_wr_addr;
    logic [DIM*ACC_W-1:0]   dw_acc_wr_data;

    npu_dw_engine #(
        .DIM         (DIM),
        .ELEM_W      (ELEM_W),
        .ACC_W       (ACC_W),
        .SPAD_ADDR_W (SPAD_ADDR_W),
        .ACC_ADDR_W  (ACC_ADDR_W)
    ) u_dw (
        .clk                (clk),
        .rst_n              (rst_n),
        .cfg_kh             (dw_kh_q),
        .cfg_kw             (dw_kw_q),
        .cfg_stride         (dw_stride_q),
        .cfg_in_row_stride  (dw_in_row_stride_q),
        .cfg_out_row_stride (dw_out_row_stride_q),
        .cmd_valid          (dw_cmd_valid),
        .cmd_ready          (dw_cmd_ready),
        .cmd_in_base        (dw_in_base_q),
        .cmd_w_base         (dw_w_base_q),
        .cmd_out_base       (dw_out_base_q),
        .cmd_accumulate     (dw_accum_q),
        .cmd_out_rows       (dw_out_rows_q),
        .cmd_out_cols       (dw_out_cols_q),
        .busy               (dw_busy),
        .spad_rd_en         (dw_spad_rd_en),
        .spad_rd_addr       (dw_spad_rd_addr),
        .spad_rd_data       (spad_rd_data),
        .acc_preread_en     (dw_acc_preread_en),
        .acc_preread_addr   (dw_acc_preread_addr),
        .acc_wr_en          (dw_acc_wr_en),
        .acc_wr_accum       (dw_acc_wr_accum),
        .acc_wr_addr        (dw_acc_wr_addr),
        .acc_wr_data        (dw_acc_wr_data)
    );

    // -------------------------------------------------------------------------
    // Masking helpers for partial rows / cols (< DIM)
    // -------------------------------------------------------------------------
    logic [DIM*ELEM_W-1:0] masked_b_row;
    logic [DIM*ELEM_W-1:0] masked_a_row;
    logic [DIM*ACC_W-1:0]  masked_d_row;

    genvar gm;
    generate
        for (gm = 0; gm < DIM; gm++) begin : gen_mask
            assign masked_b_row[gm*ELEM_W +: ELEM_W] =
                (pre_row_d1 < b_rows_q && gm[3:0] < b_cols_q) ? spad_rd_data[gm*ELEM_W +: ELEM_W] : '0;
            assign masked_a_row[gm*ELEM_W +: ELEM_W] =
                (!a_is_garb_q && rd_row_d1 < a_rows_q && gm[3:0] < a_cols_q) ? spad_rd_data[gm*ELEM_W +: ELEM_W] : '0;
            assign masked_d_row[gm*ACC_W +: ACC_W] =
                (!d_is_garb_q && d_is_acc_q && rd_row_d1 < d_rows_q && gm[3:0] < d_cols_q) ? acc_rd_data[gm*ACC_W +: ACC_W] : '0;
        end
    endgenerate

    assign sys_preload_en = pre_valid_d1;
    assign sys_w_row_in   = masked_b_row;
    assign sys_swap_en    = (state == ST_SWAP);
    assign sys_in_valid   = rd_valid_d1;
    assign sys_a_vec_in   = masked_a_row;
    assign sys_d_vec_in   = masked_d_row;

    // -------------------------------------------------------------------------
    // SRAM read/write muxing between Systolic Array and DW Engine
    // -------------------------------------------------------------------------
    logic [3:0] pre_rev_row;
    assign pre_rev_row = DIM[3:0] - 4'd1 - feed_cnt;

    always_comb begin
        spad_rd_en   = 1'b0;
        spad_rd_addr = '0;
        if (state == ST_DW_WAIT) begin
            spad_rd_en   = dw_spad_rd_en;
            spad_rd_addr = dw_spad_rd_addr;
        end else if ((state == ST_PRELOAD || state == ST_STREAM_PRE) && feed_cnt < DIM[3:0]) begin
            spad_rd_en   = (pre_rev_row < b_rows_q);
            spad_rd_addr = b_addr_q + {{(SPAD_ADDR_W-4){1'b0}}, pre_rev_row};
        end else if (state == ST_COMP_FEED && feed_cnt < out_rows_q) begin
            spad_rd_en   = !a_is_garb_q && (feed_cnt < a_rows_q);
            spad_rd_addr = a_addr_q + {{(SPAD_ADDR_W-4){1'b0}}, feed_cnt};
        end else if (state == ST_STREAM_FEED) begin
            spad_rd_en   = 1'b1;
            spad_rd_addr = st_a_row_base + {{(SPAD_ADDR_W-9){1'b0}}, st_ocol_cnt};
        end
    end

    // Accumulator read: D operand during ST_COMP_FEED, or RMW pre-read during drain / stream / DW
    wire [ACC_ADDR_W-1:0] cur_wr_off = stream_mode_q ? st_wr_cnt[ACC_ADDR_W-1:0] : {{(ACC_ADDR_W-4){1'b0}}, wr_cnt};
    wire [ACC_ADDR_W-1:0] nxt_wr_off = cur_wr_off + {{(ACC_ADDR_W-1){1'b0}}, 1'b1};

    always_comb begin
        acc_rd_en   = 1'b0;
        acc_rd_addr = '0;
        if (state == ST_DW_WAIT) begin
            acc_rd_en   = dw_acc_preread_en;
            acc_rd_addr = dw_acc_preread_addr;
        end else if (state == ST_COMP_FEED && feed_cnt < out_rows_q && !d_is_garb_q && d_is_acc_q && feed_cnt < d_rows_q) begin
            acc_rd_en   = 1'b1;
            acc_rd_addr = d_addr_q + {{(ACC_ADDR_W-4){1'b0}}, feed_cnt};
        end else if (sys_out_valid_pre1 && !c_is_garb_q && c_accum_q) begin
            acc_rd_en   = 1'b1;
            acc_rd_addr = c_addr_q + (sys_out_valid ? nxt_wr_off : cur_wr_off);
        end
    end

    // Accumulator write with lane-wise accumulate=1 addition
    logic [DIM*ACC_W-1:0]     sys_sum_vec;
    logic [DIM*ACC_W-1:0]     dw_sum_vec;
    logic [DIM*(ACC_W/8)-1:0] c_col_be;

    genvar gc;
    generate
        for (gc = 0; gc < DIM; gc++) begin : gen_acc_add
            assign sys_sum_vec[gc*ACC_W +: ACC_W] = c_accum_q
                ? ($signed(acc_rd_data[gc*ACC_W +: ACC_W]) + $signed(sys_c_vec_out[gc*ACC_W +: ACC_W]))
                : sys_c_vec_out[gc*ACC_W +: ACC_W];
            assign dw_sum_vec[gc*ACC_W +: ACC_W] = dw_acc_wr_accum
                ? ($signed(acc_rd_data[gc*ACC_W +: ACC_W]) + $signed(dw_acc_wr_data[gc*ACC_W +: ACC_W]))
                : dw_acc_wr_data[gc*ACC_W +: ACC_W];
            assign c_col_be[gc*4 +: 4] = (gc[3:0] < c_cols_q) ? 4'hF : 4'h0;
        end
    endgenerate

    always_comb begin
        acc_wr_en   = 1'b0;
        acc_wr_be   = '0;
        acc_wr_addr = '0;
        acc_wr_data = '0;
        if (state == ST_DW_WAIT) begin
            acc_wr_en   = dw_acc_wr_en;
            acc_wr_be   = {(DIM*(ACC_W/8)){1'b1}};
            acc_wr_addr = dw_acc_wr_addr;
            acc_wr_data = dw_sum_vec;
        end else if (sys_out_valid && !c_is_garb_q) begin
            acc_wr_en   = 1'b1;
            acc_wr_be   = c_col_be;
            acc_wr_addr = c_addr_q + cur_wr_off;
            acc_wr_data = sys_sum_vec;
        end
    end

    assign cmd_ready  = (state == ST_IDLE);
    assign sys_active = (state == ST_PRELOAD || state == ST_STREAM_PRE || state == ST_SWAP
                      || state == ST_COMP_FEED || state == ST_STREAM_FEED || state == ST_COMP_DRAIN);
    assign dw_active  = (state == ST_DW_WAIT);

    // -------------------------------------------------------------------------
    // Main Execute Controller FSM
    // -------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state               <= ST_IDLE;
            cmd_done            <= 1'b0;
            cfg_ex_acc_scale    <= 32'h3F80_0000;
            cfg_ex_acc_scale_we <= 1'b0;
            in_shift_q          <= 32'd0;
            dw_kh_q             <= 4'd3;
            dw_kw_q             <= 4'd3;
            dw_stride_q         <= 4'd1;
            dw_in_row_stride_q  <= 16'd0;
            dw_out_row_stride_q <= 16'd0;
            c_addr_q            <= '0;
            c_is_garb_q         <= 1'b1;
            c_accum_q           <= 1'b0;
            c_rows_q            <= 4'd0;
            c_cols_q            <= 4'd0;
            b_addr_q            <= '0;
            b_rows_q            <= 4'd0;
            b_cols_q            <= 4'd0;
            a_addr_q            <= '0;
            a_is_garb_q         <= 1'b1;
            a_rows_q            <= 4'd0;
            a_cols_q            <= 4'd0;
            d_addr_q            <= '0;
            d_is_garb_q         <= 1'b1;
            d_is_acc_q          <= 1'b0;
            d_rows_q            <= 4'd0;
            d_cols_q            <= 4'd0;
            out_rows_q          <= 4'd0;
            feed_cnt            <= 4'd0;
            wr_cnt              <= 4'd0;
            rd_valid_d1         <= 1'b0;
            rd_row_d1           <= 4'd0;
            pre_valid_d1        <= 1'b0;
            pre_row_d1          <= 4'd0;
            dw_cmd_valid        <= 1'b0;
            dw_in_base_q        <= '0;
            dw_w_base_q         <= '0;
            dw_out_base_q       <= '0;
            dw_accum_q          <= 1'b0;
            dw_out_rows_q       <= 8'd0;
            dw_out_cols_q       <= 8'd0;
            stream_mode_q       <= 1'b0;
            st_a_row_base       <= '0;
            st_a_stride_q       <= '0;
            st_out_rows_q       <= 9'd0;
            st_out_cols_q       <= 9'd0;
            st_total_pix_q      <= 10'd0;
            st_orow_cnt         <= 9'd0;
            st_ocol_cnt         <= 9'd0;
            st_wr_cnt           <= 10'd0;
        end else begin
            cmd_done            <= 1'b0;
            cfg_ex_acc_scale_we <= 1'b0;
            rd_valid_d1         <= 1'b0;
            pre_valid_d1        <= 1'b0;
            dw_cmd_valid        <= 1'b0;

            case (state)
                ST_IDLE: begin
                    if (cmd_valid) begin
                        case (cmd_funct)
                            FUNCT_CONFIG: begin
                                in_shift_q <= cmd_rs2[31:0];
                                if (cmd_rs2[63:32] != 32'd0 && cmd_rs2[63:32] != 32'hFFFF_FFFF) begin
                                    cfg_ex_acc_scale    <= cmd_rs2[63:32];
                                    cfg_ex_acc_scale_we <= 1'b1;
                                end
                                cmd_done <= 1'b1;
                            end

                            FUNCT_PRELOAD: begin
                                c_addr_q    <= cmd_rs2[ACC_ADDR_W-1:0];
                                c_is_garb_q <= is_garbage(cmd_rs2[31:0]);
                                c_accum_q   <= cmd_rs2[30];
                                c_cols_q    <= (cmd_rs2[47:32] > DIM[15:0]) ? DIM[3:0] : cmd_rs2[35:32];
                                c_rows_q    <= (cmd_rs2[63:48] > DIM[15:0]) ? DIM[3:0] : cmd_rs2[51:48];

                                b_addr_q    <= cmd_rs1[SPAD_ADDR_W-1:0];
                                b_cols_q    <= (cmd_rs1[47:32] > DIM[15:0]) ? DIM[3:0] : cmd_rs1[35:32];
                                b_rows_q    <= (cmd_rs1[63:48] > DIM[15:0]) ? DIM[3:0] : cmd_rs1[51:48];

                                if (is_garbage(cmd_rs1[31:0])) begin
                                    cmd_done <= 1'b1;
                                end else begin
                                    feed_cnt <= 4'd0;
                                    state    <= ST_PRELOAD;
                                end
                            end

                            FUNCT_COMP_PRE, FUNCT_COMP_ACC: begin
                                logic [3:0] a_r_clamped;
                                a_r_clamped = (cmd_rs1[63:48] > DIM[15:0]) ? DIM[3:0] : cmd_rs1[51:48];
                                a_addr_q    <= cmd_rs1[SPAD_ADDR_W-1:0];
                                a_is_garb_q <= is_garbage(cmd_rs1[31:0]);
                                a_cols_q    <= (cmd_rs1[47:32] > DIM[15:0]) ? DIM[3:0] : cmd_rs1[35:32];
                                a_rows_q    <= a_r_clamped;

                                d_addr_q    <= cmd_rs2[ACC_ADDR_W-1:0];
                                d_is_garb_q <= is_garbage(cmd_rs2[31:0]);
                                d_is_acc_q  <= cmd_rs2[31];
                                d_cols_q    <= (cmd_rs2[47:32] > DIM[15:0]) ? DIM[3:0] : cmd_rs2[35:32];
                                d_rows_q    <= (cmd_rs2[63:48] > DIM[15:0]) ? DIM[3:0] : cmd_rs2[51:48];

                                out_rows_q    <= (c_rows_q != 4'd0) ? c_rows_q : a_r_clamped;
                                stream_mode_q <= 1'b0;
                                feed_cnt      <= 4'd0;
                                wr_cnt        <= 4'd0;
                                if (cmd_funct == FUNCT_COMP_PRE)
                                    state <= ST_SWAP;
                                else
                                    state <= ST_COMP_FEED;
                            end

                            FUNCT_EXT_STREAM_WS: begin
                                if (cmd_rs2[24:16] == 9'd0 || cmd_rs2[33:25] == 9'd0 || cmd_rs2[43:34] == 10'd0) begin
                                    cmd_done <= 1'b1;
                                end else begin
                                    stream_mode_q  <= 1'b1;
                                    st_a_row_base  <= cmd_rs1[SPAD_ADDR_W-1:0];
                                    st_a_stride_q  <= cmd_rs1[13 +: SPAD_ADDR_W];
                                    a_is_garb_q    <= 1'b0;
                                    a_rows_q       <= DIM[3:0];
                                    a_cols_q       <= (cmd_rs1[29:26] > DIM[3:0]) ? DIM[3:0] : cmd_rs1[29:26];
                                    d_is_garb_q    <= 1'b1;
                                    d_is_acc_q     <= 1'b0;

                                    b_addr_q       <= cmd_rs1[32 +: SPAD_ADDR_W];
                                    b_rows_q       <= (cmd_rs1[48:45] > DIM[3:0]) ? DIM[3:0] : cmd_rs1[48:45];
                                    b_cols_q       <= (cmd_rs1[52:49] > DIM[3:0]) ? DIM[3:0] : cmd_rs1[52:49];

                                    c_addr_q       <= cmd_rs2[ACC_ADDR_W-1:0];
                                    c_is_garb_q    <= 1'b0;
                                    c_accum_q      <= cmd_rs2[10];
                                    c_cols_q       <= (cmd_rs2[15:12] > DIM[3:0]) ? DIM[3:0] : cmd_rs2[15:12];

                                    st_out_rows_q  <= cmd_rs2[24:16];
                                    st_out_cols_q  <= cmd_rs2[33:25];
                                    st_total_pix_q <= cmd_rs2[43:34];
                                    st_orow_cnt    <= 9'd0;
                                    st_ocol_cnt    <= 9'd0;
                                    st_wr_cnt      <= 10'd0;
                                    feed_cnt       <= 4'd0;

                                    if (cmd_rs1[53])
                                        state <= ST_STREAM_FEED;
                                    else
                                        state <= ST_STREAM_PRE;
                                end
                            end

                            FUNCT_EXT_CFG_DW: begin
                                dw_kh_q             <= cmd_rs1[3:0];
                                dw_kw_q             <= cmd_rs1[7:4];
                                dw_stride_q         <= cmd_rs1[11:8];
                                dw_in_row_stride_q  <= (cmd_rs2[15:0] != 16'd0) ? cmd_rs2[15:0] : {8'd0, cmd_rs1[23:16]};
                                dw_out_row_stride_q <= (cmd_rs2[31:16] != 16'd0) ? cmd_rs2[31:16] : {8'd0, cmd_rs1[31:24]};
                                cmd_done            <= 1'b1;
                            end

                            FUNCT_EXT_EXEC_DW: begin
                                if (is_garbage(cmd_rs2[31:0]) || cmd_rs2[39:32] == 8'd0 || cmd_rs2[47:40] == 8'd0) begin
                                    cmd_done <= 1'b1;
                                end else begin
                                    dw_in_base_q  <= cmd_rs1[SPAD_ADDR_W-1:0];
                                    dw_w_base_q   <= cmd_rs1[32 +: SPAD_ADDR_W];
                                    dw_out_base_q <= cmd_rs2[ACC_ADDR_W-1:0];
                                    dw_accum_q    <= cmd_rs2[30];
                                    dw_out_rows_q <= cmd_rs2[39:32];
                                    dw_out_cols_q <= cmd_rs2[47:40];
                                    dw_cmd_valid  <= 1'b1;
                                    state         <= ST_DW_WAIT;
                                end
                            end

                            default: begin
                                cmd_done <= 1'b1;
                            end
                        endcase
                    end
                end

                ST_PRELOAD: begin
                    if (feed_cnt < DIM[3:0]) begin
                        pre_valid_d1 <= 1'b1;
                        pre_row_d1   <= pre_rev_row;
                        feed_cnt     <= feed_cnt + 4'd1;
                    end else if (!pre_valid_d1) begin
                        cmd_done <= 1'b1;
                        state    <= ST_IDLE;
                    end
                end

                ST_STREAM_PRE: begin
                    if (feed_cnt < DIM[3:0]) begin
                        pre_valid_d1 <= 1'b1;
                        pre_row_d1   <= pre_rev_row;
                        feed_cnt     <= feed_cnt + 4'd1;
                    end else if (!pre_valid_d1) begin
                        state <= ST_SWAP;
                    end
                end

                ST_SWAP: begin
                    // 1-cycle swap_en pulse commits w_preload -> w_active
                    state <= stream_mode_q ? ST_STREAM_FEED : ST_COMP_FEED;
                end

                ST_COMP_FEED: begin
                    if (feed_cnt < out_rows_q) begin
                        rd_valid_d1 <= 1'b1;
                        rd_row_d1   <= feed_cnt;
                        feed_cnt    <= feed_cnt + 4'd1;
                    end else begin
                        state <= ST_COMP_DRAIN;
                    end
                    if (sys_out_valid) begin
                        wr_cnt <= wr_cnt + 4'd1;
                    end
                end

                ST_STREAM_FEED: begin
                    rd_valid_d1 <= 1'b1;
                    rd_row_d1   <= 4'd0;
                    if (st_ocol_cnt == st_out_cols_q - 9'd1) begin
                        st_ocol_cnt <= 9'd0;
                        if (st_orow_cnt == st_out_rows_q - 9'd1) begin
                            state <= ST_COMP_DRAIN;
                        end else begin
                            st_orow_cnt   <= st_orow_cnt + 9'd1;
                            st_a_row_base <= st_a_row_base + st_a_stride_q;
                        end
                    end else begin
                        st_ocol_cnt <= st_ocol_cnt + 9'd1;
                    end
                    if (sys_out_valid) begin
                        st_wr_cnt <= st_wr_cnt + 10'd1;
                    end
                end

                ST_COMP_DRAIN: begin
                    if (sys_out_valid) begin
                        if (stream_mode_q) begin
                            if (st_wr_cnt == st_total_pix_q - 10'd1) begin
                                cmd_done      <= 1'b1;
                                stream_mode_q <= 1'b0;
                                state         <= ST_IDLE;
                            end
                            st_wr_cnt <= st_wr_cnt + 10'd1;
                        end else begin
                            if (wr_cnt == out_rows_q - 4'd1) begin
                                cmd_done <= 1'b1;
                                state    <= ST_IDLE;
                            end
                            wr_cnt <= wr_cnt + 4'd1;
                        end
                    end
                end

                ST_DW_WAIT: begin
                    if (!dw_cmd_valid && !dw_busy) begin
                        cmd_done <= 1'b1;
                        state    <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule

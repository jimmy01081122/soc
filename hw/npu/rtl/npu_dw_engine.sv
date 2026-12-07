// 8-Lane (DIM-Lane) Dedicated Depthwise Convolution Engine (docs/npu_spec.md §4.4).
//
// Targets the #1 Stage 1 profiling bottleneck (depthwise conv = 75.5% of MobileNet
// and 69.2% of DS-CNN cycles at 0.8%-2.1% Gemmini PE utilization).
//
// Architecture:
//   - Caches k_h * k_w weight rows (up to MAX_TAPS=25 for 5x5) from Scratchpad once
//     per tile, eliminating Scratchpad bank conflicts during sliding-window compute.
//   - Generates Scratchpad input and Accumulator output addresses using pure
//     counters/adders (0 address-multiplication DSPs).
//   - Executes DIM parallel signed int8 x int8 + int32 MACs per cycle mapped to
//     exactly DIM (8) DSP48E1s. Throughput: 1 kernel tap/cycle across DIM channels
//     (9 cycles per 8-channel 3x3 output pixel).

module npu_dw_engine #(
    parameter int DIM         = 8,
    parameter int ELEM_W      = 8,
    parameter int ACC_W       = 32,
    parameter int SPAD_ADDR_W = 13,
    parameter int ACC_ADDR_W  = 10,
    parameter int MAX_TAPS    = 25
) (
    input  logic                        clk,
    input  logic                        rst_n,

    // Configuration (from ext_config_dw)
    input  logic [3:0]                  cfg_kh,
    input  logic [3:0]                  cfg_kw,
    input  logic [3:0]                  cfg_stride,
    input  logic [15:0]                 cfg_in_row_stride,
    input  logic [15:0]                 cfg_out_row_stride,

    // Command launch (from ext_exec_dw)
    input  logic                        cmd_valid,
    output logic                        cmd_ready,
    input  logic [SPAD_ADDR_W-1:0]      cmd_in_base,
    input  logic [SPAD_ADDR_W-1:0]      cmd_w_base,
    input  logic [ACC_ADDR_W-1:0]       cmd_out_base,
    input  logic                        cmd_accumulate,
    input  logic [7:0]                  cmd_out_rows,
    input  logic [7:0]                  cmd_out_cols,

    output logic                        busy,

    // Scratchpad read port (1-cycle synchronous read latency)
    output logic                        spad_rd_en,
    output logic [SPAD_ADDR_W-1:0]      spad_rd_addr,
    input  logic [DIM*ELEM_W-1:0]       spad_rd_data,

    // Accumulator write port
    output logic                        acc_wr_en,
    output logic                        acc_wr_accum,
    output logic [ACC_ADDR_W-1:0]       acc_wr_addr,
    output logic [DIM*ACC_W-1:0]        acc_wr_data
);

    typedef enum logic [1:0] {
        ST_IDLE    = 2'd0,
        ST_LOAD_W  = 2'd1,
        ST_COMPUTE = 2'd2,
        ST_DRAIN   = 2'd3
    } state_t;

    state_t state;

    // Weight cache: MAX_TAPS rows x (DIM * ELEM_W) bits
    logic [DIM*ELEM_W-1:0] w_buf [0:MAX_TAPS-1];

    // Latched command & precomputed step registers (0 DSPs)
    logic [3:0]             kh_q, kw_q, stride_q;
    logic [SPAD_ADDR_W-1:0] in_row_step_q;        // cfg_in_row_stride
    logic [SPAD_ADDR_W-1:0] in_orow_step_q;       // cfg_stride * cfg_in_row_stride (via shift-add)
    logic [ACC_ADDR_W-1:0]  out_row_step_q;       // cfg_out_row_stride
    logic [7:0]             out_rows_q, out_cols_q;
    logic                   accum_q;

    // Loop counters & running address accumulators
    logic [4:0]             total_taps_q;
    logic [4:0]             tap_cnt;
    logic [3:0]             kr_cnt, kc_cnt;
    logic [7:0]             orow_cnt, ocol_cnt;

    logic [SPAD_ADDR_W-1:0] w_rd_ptr;
    logic [SPAD_ADDR_W-1:0] in_orow_base;
    logic [SPAD_ADDR_W-1:0] in_pix_base;
    logic [SPAD_ADDR_W-1:0] in_kr_base;
    logic [ACC_ADDR_W-1:0]  out_orow_base;
    logic [ACC_ADDR_W-1:0]  out_pix_addr;

    // 1-cycle read pipeline alignment signals
    logic                   load_w_d1;
    logic [4:0]             load_w_idx_d1;

    logic                   mac_v_d1;
    logic                   mac_first_d1;
    logic                   mac_last_d1;
    logic [4:0]             mac_tap_d1;
    logic [ACC_ADDR_W-1:0]  mac_out_addr_d1;

    // Shift-add helper for stride (1..4) * in_row_stride without DSPs
    logic [SPAD_ADDR_W-1:0] stride_mul_row;
    always_comb begin
        unique case (cfg_stride[2:0])
            3'd1:    stride_mul_row = cfg_in_row_stride[SPAD_ADDR_W-1:0];
            3'd2:    stride_mul_row = cfg_in_row_stride[SPAD_ADDR_W-1:0] << 1;
            3'd3:    stride_mul_row = cfg_in_row_stride[SPAD_ADDR_W-1:0] + (cfg_in_row_stride[SPAD_ADDR_W-1:0] << 1);
            3'd4:    stride_mul_row = cfg_in_row_stride[SPAD_ADDR_W-1:0] << 2;
            default: stride_mul_row = cfg_in_row_stride[SPAD_ADDR_W-1:0];
        endcase
    end

    // Small 4x4 lookup / shift-add for kh*kw (kh, kw in 1..5)
    logic [4:0] kh_mul_kw;
    always_comb begin
        kh_mul_kw = 5'd0;
        for (int b = 0; b < 3; b++) begin
            if (cfg_kh[b]) kh_mul_kw = kh_mul_kw + ({1'b0, cfg_kw} << b);
        end
    end

    assign cmd_ready = (state == ST_IDLE);
    assign busy      = (state != ST_IDLE);

    // Scratchpad read control
    always_comb begin
        spad_rd_en   = 1'b0;
        spad_rd_addr = '0;
        if (state == ST_LOAD_W) begin
            spad_rd_en   = 1'b1;
            spad_rd_addr = w_rd_ptr;
        end else if (state == ST_COMPUTE) begin
            spad_rd_en   = 1'b1;
            spad_rd_addr = in_kr_base + {{(SPAD_ADDR_W-4){1'b0}}, kc_cnt};
        end
    end

    // Main FSM & address counters
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state           <= ST_IDLE;
            kh_q            <= 4'd3;
            kw_q            <= 4'd3;
            stride_q        <= 4'd1;
            in_row_step_q   <= '0;
            in_orow_step_q  <= '0;
            out_row_step_q  <= '0;
            out_rows_q      <= 8'd0;
            out_cols_q      <= 8'd0;
            accum_q         <= 1'b0;
            total_taps_q    <= 5'd9;
            tap_cnt         <= 5'd0;
            kr_cnt          <= 4'd0;
            kc_cnt          <= 4'd0;
            orow_cnt        <= 8'd0;
            ocol_cnt        <= 8'd0;
            w_rd_ptr        <= '0;
            in_orow_base    <= '0;
            in_pix_base     <= '0;
            in_kr_base      <= '0;
            out_orow_base   <= '0;
            out_pix_addr    <= '0;
            load_w_d1       <= 1'b0;
            load_w_idx_d1   <= 5'd0;
            mac_v_d1        <= 1'b0;
            mac_first_d1    <= 1'b0;
            mac_last_d1     <= 1'b0;
            mac_tap_d1      <= 5'd0;
            mac_out_addr_d1 <= '0;
        end else begin
            // Default pipeline valid clears
            load_w_d1 <= 1'b0;
            mac_v_d1  <= 1'b0;

            // Capture returned weight row into cache
            if (load_w_d1) begin
                w_buf[load_w_idx_d1] <= spad_rd_data;
            end

            unique case (state)
                ST_IDLE: begin
                    if (cmd_valid && cmd_out_rows != 8'd0 && cmd_out_cols != 8'd0 && kh_mul_kw != 5'd0) begin
                        kh_q           <= cfg_kh;
                        kw_q           <= cfg_kw;
                        stride_q       <= cfg_stride;
                        in_row_step_q  <= cfg_in_row_stride[SPAD_ADDR_W-1:0];
                        in_orow_step_q <= stride_mul_row;
                        out_row_step_q <= cfg_out_row_stride[ACC_ADDR_W-1:0];
                        out_rows_q     <= cmd_out_rows;
                        out_cols_q     <= cmd_out_cols;
                        accum_q        <= cmd_accumulate;
                        total_taps_q   <= kh_mul_kw;

                        tap_cnt        <= 5'd0;
                        w_rd_ptr       <= cmd_w_base;

                        in_orow_base   <= cmd_in_base;
                        in_pix_base    <= cmd_in_base;
                        in_kr_base     <= cmd_in_base;
                        out_orow_base  <= cmd_out_base;
                        out_pix_addr   <= cmd_out_base;
                        orow_cnt       <= 8'd0;
                        ocol_cnt       <= 8'd0;
                        kr_cnt         <= 4'd0;
                        kc_cnt         <= 4'd0;

                        state          <= ST_LOAD_W;
                    end
                end

                ST_LOAD_W: begin
                    load_w_d1     <= 1'b1;
                    load_w_idx_d1 <= tap_cnt;
                    if (tap_cnt == total_taps_q - 5'd1) begin
                        tap_cnt <= 5'd0;
                        state   <= ST_COMPUTE;
                    end else begin
                        tap_cnt  <= tap_cnt + 5'd1;
                        w_rd_ptr <= w_rd_ptr + {{(SPAD_ADDR_W-1){1'b0}}, 1'b1};
                    end
                end

                ST_COMPUTE: begin
                    mac_v_d1        <= 1'b1;
                    mac_first_d1    <= (tap_cnt == 5'd0);
                    mac_last_d1     <= (tap_cnt == total_taps_q - 5'd1);
                    mac_tap_d1      <= tap_cnt;
                    mac_out_addr_d1 <= out_pix_addr;

                    if (kc_cnt == kw_q - 4'd1) begin
                        kc_cnt <= 4'd0;
                        if (kr_cnt == kh_q - 4'd1) begin
                            kr_cnt  <= 4'd0;
                            tap_cnt <= 5'd0;
                            // Advance output pixel
                            if (ocol_cnt == out_cols_q - 8'd1) begin
                                ocol_cnt <= 8'd0;
                                if (orow_cnt == out_rows_q - 8'd1) begin
                                    state <= ST_DRAIN;
                                end else begin
                                    orow_cnt      <= orow_cnt + 8'd1;
                                    in_orow_base  <= in_orow_base + in_orow_step_q;
                                    in_pix_base   <= in_orow_base + in_orow_step_q;
                                    in_kr_base    <= in_orow_base + in_orow_step_q;
                                    out_orow_base <= out_orow_base + out_row_step_q;
                                    out_pix_addr  <= out_orow_base + out_row_step_q;
                                end
                            end else begin
                                ocol_cnt     <= ocol_cnt + 8'd1;
                                in_pix_base  <= in_pix_base + {{(SPAD_ADDR_W-4){1'b0}}, stride_q};
                                in_kr_base   <= in_pix_base + {{(SPAD_ADDR_W-4){1'b0}}, stride_q};
                                out_pix_addr <= out_pix_addr + {{(ACC_ADDR_W-1){1'b0}}, 1'b1};
                            end
                        end else begin
                            kr_cnt     <= kr_cnt + 4'd1;
                            tap_cnt    <= tap_cnt + 5'd1;
                            in_kr_base <= in_kr_base + in_row_step_q;
                        end
                    end else begin
                        kc_cnt  <= kc_cnt + 4'd1;
                        tap_cnt <= tap_cnt + 5'd1;
                    end
                end

                ST_DRAIN: begin
                    // Wait 1 extra cycle for the last MAC result to emit on acc_wr_*
                    if (!mac_v_d1 && !acc_wr_en) begin
                        state <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // DIM parallel MAC lanes (mapped to exactly DIM = 8 DSP48E1s)
    // -------------------------------------------------------------------------
    logic [DIM*ELEM_W-1:0] w_cur;
    assign w_cur = w_buf[mac_tap_d1];

    genvar ch;
    generate
        for (ch = 0; ch < DIM; ch++) begin : gen_dw_lane
            logic signed [ELEM_W-1:0] act_ch;
            logic signed [ELEM_W-1:0] w_ch;
            logic signed [2*ELEM_W-1:0] prod_ch;

            (* use_dsp = "yes" *)
            logic signed [ACC_W-1:0] acc_ch_q;

            assign act_ch  = spad_rd_data[ch*ELEM_W +: ELEM_W];
            assign w_ch    = w_cur[ch*ELEM_W +: ELEM_W];
            assign prod_ch = act_ch * w_ch;

            always_ff @(posedge clk) begin
                if (!rst_n) begin
                    acc_ch_q <= '0;
                end else if (mac_v_d1) begin
                    if (mac_first_d1) begin
                        acc_ch_q <= {{(ACC_W-2*ELEM_W){prod_ch[2*ELEM_W-1]}}, prod_ch};
                    end else begin
                        acc_ch_q <= acc_ch_q + {{(ACC_W-2*ELEM_W){prod_ch[2*ELEM_W-1]}}, prod_ch};
                    end
                end
            end

            assign acc_wr_data[ch*ACC_W +: ACC_W] = acc_ch_q;
        end
    endgenerate

    // Align accumulator write-enable and address with acc_ch_q output
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            acc_wr_en    <= 1'b0;
            acc_wr_accum <= 1'b0;
            acc_wr_addr  <= '0;
        end else begin
            acc_wr_en    <= mac_v_d1 && mac_last_d1;
            acc_wr_accum <= accum_q;
            acc_wr_addr  <= mac_out_addr_d1;
        end
    end

endmodule

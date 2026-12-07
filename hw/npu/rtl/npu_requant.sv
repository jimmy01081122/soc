// 5-Stage Pipelined Integer Requantization & Activation Unit (docs/npu_spec.md §4.3).
//
// Replaces Gemmini's single-cycle combinational FP32 scaling (50.2 ns critical path,
// 5,056 LUTs + 16 DSPs) with a high-frequency pipelined integer unit supporting:
//   - Compat mode (int_requant_en == 0): rounding right shift (in_shift) + ReLU + int8 clamp
//   - TFLite mode (int_requant_en == 1): bit-exact 32x31-bit fixed-point multiply
//     (SaturatingRoundingDoublingHighMul) + RoundingDivideByPOT + out_zp + NONE/ReLU/ReLU6 + clamp
//
// Pipeline stages (5 cycles latency, in_valid -> out_valid):
//   S1:  Partial products (acc * mult_lo, acc * mult_hi) in DSP48E1
//   S2a: 64-bit partial product sum (ab_64)
//   S2b: TFLite nudge + arithmetic >> 31 (SaturatingRoundingDoublingHighMul)
//   S3:  RoundingDivideByPOT (rshift) + out_zp + precompute effective 8-bit [lo, hi] bounds
//   S4:  Single-level parallel saturation clamp to [lo_eff, hi_eff] -> int8

module npu_requant #(
    parameter int LANES  = 4,
    parameter int ACC_W  = 32,
    parameter int ELEM_W = 8
) (
    input  logic                        clk,
    input  logic                        rst_n,

    // Runtime configuration
    input  logic                        int_requant_en,
    input  logic [1:0]                  activation,    // 0: NONE, 1: ReLU, 2: ReLU6
    input  logic [5:0]                  rshift,        // 0..31
    input  logic signed [ELEM_W-1:0]    out_zp,
    input  logic signed [31:0]          mult,          // Q0.31 positive multiplier (bit 31 = 0)
    input  logic signed [ELEM_W-1:0]    relu6_max,     // typically 127

    // Streaming vector interface
    input  logic                        in_valid,
    input  logic [LANES*ACC_W-1:0]      acc_vec_in,
    output logic                        out_valid,
    output logic [LANES*ELEM_W-1:0]     out_vec
);

    localparam logic [1:0] ACT_NONE  = 2'd0;
    localparam logic [1:0] ACT_RELU  = 2'd1;
    localparam logic [1:0] ACT_RELU6 = 2'd2;

    logic [4:0] v_pipe;
    always_ff @(posedge clk) begin
        if (!rst_n) v_pipe <= 5'b0;
        else        v_pipe <= {v_pipe[3:0], in_valid};
    end
    assign out_valid = v_pipe[4];

    // Latch config along pipeline
    logic                     en_s1, en_s2a, en_s2b;
    logic [1:0]               act_s1, act_s2a, act_s2b;
    logic [5:0]               sh_s1, sh_s2a, sh_s2b;
    logic signed [ELEM_W-1:0] zp_s1, zp_s2a, zp_s2b;
    logic signed [ELEM_W-1:0] r6_s1, r6_s2a, r6_s2b;

    // Precomputed effective 8-bit saturation bounds latched at S3
    logic signed [ELEM_W-1:0] lo_eff_s3;
    logic signed [ELEM_W-1:0] hi_eff_s3;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            en_s1   <= 1'b0; en_s2a  <= 1'b0; en_s2b  <= 1'b0;
            act_s1  <= 2'd0; act_s2a <= 2'd0; act_s2b <= 2'd0;
            sh_s1   <= 6'd0; sh_s2a  <= 6'd0; sh_s2b  <= 6'd0;
            zp_s1   <= '0;   zp_s2a  <= '0;   zp_s2b  <= '0;
            r6_s1   <= 8'sd127; r6_s2a <= 8'sd127; r6_s2b <= 8'sd127;
            lo_eff_s3 <= -8'sd128;
            hi_eff_s3 <=  8'sd127;
        end else begin
            en_s1   <= int_requant_en; en_s2a  <= en_s1;  en_s2b  <= en_s2a;
            act_s1  <= activation;     act_s2a <= act_s1; act_s2b <= act_s2a;
            sh_s1   <= rshift;         sh_s2a  <= sh_s1;  sh_s2b  <= sh_s2a;
            zp_s1   <= out_zp;         zp_s2a  <= zp_s1;  zp_s2b  <= zp_s2a;
            r6_s1   <= relu6_max;      r6_s2a  <= r6_s1;  r6_s2b  <= r6_s2a;

            if (act_s2b == ACT_NONE) begin
                lo_eff_s3 <= -8'sd128;
            end else begin
                lo_eff_s3 <= en_s2b ? zp_s2b : 8'sd0;
            end
            hi_eff_s3 <= (act_s2b == ACT_RELU6) ? r6_s2b : 8'sd127;
        end
    end

    genvar i;
    generate
        for (i = 0; i < LANES; i++) begin : gen_lane
            logic signed [31:0] acc_in_i;
            assign acc_in_i = acc_vec_in[i*ACC_W +: ACC_W];

            // --- Stage 1: Partial products in DSP48E1 ---
            (* use_dsp = "yes" *)
            logic signed [48:0] prod_lo_s1;
            (* use_dsp = "yes" *)
            logic signed [48:0] prod_hi_s1;
            logic signed [31:0] acc_s1;
            logic               ovf_s1;

            logic signed [16:0] m_lo_s;
            logic signed [16:0] m_hi_s;
            assign m_lo_s = {1'b0, mult[15:0]};
            assign m_hi_s = {mult[31], mult[31:16]};

            always_ff @(posedge clk) begin
                if (!rst_n) begin
                    prod_lo_s1 <= '0;
                    prod_hi_s1 <= '0;
                    acc_s1     <= '0;
                    ovf_s1     <= 1'b0;
                end else begin
                    prod_lo_s1 <= acc_in_i * m_lo_s;
                    prod_hi_s1 <= acc_in_i * m_hi_s;
                    acc_s1     <= acc_in_i;
                    ovf_s1     <= (acc_in_i == 32'sh8000_0000) && (mult == 32'sh8000_0000);
                end
            end

            // --- Stage 2a: Sum 64-bit partial products ---
            logic signed [63:0] ab_64_s2a;
            logic signed [31:0] acc_s2a;
            logic               ovf_s2a;

            always_ff @(posedge clk) begin
                if (!rst_n) begin
                    ab_64_s2a <= '0;
                    acc_s2a   <= '0;
                    ovf_s2a   <= 1'b0;
                end else begin
                    ab_64_s2a <= {{15{prod_lo_s1[48]}}, prod_lo_s1}
                               + ({{15{prod_hi_s1[48]}}, prod_hi_s1} <<< 16);
                    acc_s2a   <= acc_s1;
                    ovf_s2a   <= ovf_s1;
                end
            end

            // --- Stage 2b: TFLite nudge + >> 31 ---
            logic signed [63:0] nudge;
            logic signed [63:0] total;
            logic signed [63:0] neg_total;
            logic signed [31:0] scaled_comb;
            logic signed [31:0] val_s2b;

            always_comb begin
                nudge     = (ab_64_s2a >= 64'sd0) ? 64'sd1073741824 : -64'sd1073741823;
                total     = ab_64_s2a + nudge;
                neg_total = -total;
                if (ovf_s2a) begin
                    scaled_comb = 32'sh7FFF_FFFF;
                end else if (total >= 64'sd0) begin
                    scaled_comb = total[62:31];
                end else begin
                    scaled_comb = -$signed(neg_total[62:31]);
                end
            end

            always_ff @(posedge clk) begin
                if (!rst_n) val_s2b <= '0;
                else        val_s2b <= en_s2a ? scaled_comb : acc_s2a;
            end

            // --- Stage 3: RoundingDivideByPOT (rshift) + out_zp ---
            logic signed [31:0] shifted_comb;
            logic signed [31:0] val_s3;

            always_comb begin
                logic [4:0]         sh;
                logic [31:0]        mask;
                logic [31:0]        half;
                logic [31:0]        rem;
                logic [31:0]        thresh;
                logic signed [31:0] q;

                sh = sh_s2b[4:0];
                if (sh == 5'd0) begin
                    shifted_comb = val_s2b;
                end else begin
                    mask   = (32'd1 << sh) - 32'd1;
                    half   = 32'd1 << (sh - 5'd1);
                    rem    = val_s2b & mask;
                    thresh = (half - 32'd1) + (val_s2b[31] ? 32'd1 : 32'd0);
                    q      = val_s2b >>> sh;
                    shifted_comb = (rem > thresh) ? (q + 32'sd1) : q;
                end
            end

            always_ff @(posedge clk) begin
                if (!rst_n) val_s3 <= '0;
                else        val_s3 <= en_s2b ? (shifted_comb + {{24{zp_s2b[7]}}, zp_s2b}) : shifted_comb;
            end

            // --- Stage 4: Fast parallel clamp against precomputed [lo_eff_s3, hi_eff_s3] ---
            logic               above_127;
            logic               below_m128;
            logic signed [7:0]  val8_s3;
            logic signed [7:0]  clamped;
            logic signed [7:0]  out_s4;

            assign above_127  = !val_s3[31] && (|val_s3[30:7]);
            assign below_m128 =  val_s3[31] && !(&val_s3[30:7]);
            assign val8_s3    =  val_s3[7:0];

            always_comb begin
                if (below_m128 || (!above_127 && (val8_s3 < lo_eff_s3))) begin
                    clamped = lo_eff_s3;
                end else if (above_127 || (val8_s3 > hi_eff_s3)) begin
                    clamped = hi_eff_s3;
                end else begin
                    clamped = val8_s3;
                end
            end

            always_ff @(posedge clk) begin
                if (!rst_n) out_s4 <= '0;
                else        out_s4 <= clamped;
            end

            assign out_vec[i*ELEM_W +: ELEM_W] = out_s4;
        end
    endgenerate

endmodule

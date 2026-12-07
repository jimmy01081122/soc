// Weight-Stationary Processing Element (WS-PE) targeting Xilinx 7-series DSP48E1.
//
// Each PE holds a double-buffered int8 weight (w_preload_q -> w_active_q) and
// performs one signed int8 x int8 + int32 MAC per cycle:
//   psum_out <= psum_in + (a_in * w_active_q)
//   a_out    <= a_in
//
// Using synchronous reset and registered output (PREG) guarantees Vivado maps
// each PE to exactly 1 DSP48E1 with minimal surrounding LUT overhead.

module npu_pe_ws #(
    parameter int ELEM_W = 8,
    parameter int ACC_W  = 32
) (
    input  logic                       clk,
    input  logic                       rst_n,
    input  logic                       en,

    // Weight preload chain (vertical top -> bottom)
    input  logic                       preload_en,
    input  logic signed [ELEM_W-1:0]   w_in,
    output logic signed [ELEM_W-1:0]   w_out,

    // Commit preloaded weight to active weight register
    input  logic                       swap_en,

    // Activation horizontal stream (left -> right)
    input  logic signed [ELEM_W-1:0]   a_in,
    output logic signed [ELEM_W-1:0]   a_out,

    // Partial sum vertical stream (top -> bottom)
    input  logic signed [ACC_W-1:0]    psum_in,
    output logic signed [ACC_W-1:0]    psum_out
);

    logic signed [ELEM_W-1:0] w_preload_q;
    logic signed [ELEM_W-1:0] w_active_q;
    logic signed [ELEM_W-1:0] a_out_q;

    (* use_dsp = "yes" *)
    logic signed [ACC_W-1:0]  psum_q;

    logic signed [2*ELEM_W-1:0] prod;
    assign prod = a_in * w_active_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            w_preload_q <= '0;
            w_active_q  <= '0;
            a_out_q     <= '0;
            psum_q      <= '0;
        end else begin
            if (preload_en) begin
                w_preload_q <= w_in;
            end
            if (swap_en) begin
                w_active_q <= w_preload_q;
            end
            if (en) begin
                a_out_q <= a_in;
                psum_q  <= psum_in + {{(ACC_W-2*ELEM_W){prod[2*ELEM_W-1]}}, prod};
            end
        end
    end

    assign w_out    = w_preload_q;
    assign a_out    = a_out_q;
    assign psum_out = psum_q;

endmodule

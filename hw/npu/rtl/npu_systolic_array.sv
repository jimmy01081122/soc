// Parameterized DIM x DIM Weight-Stationary Systolic Array with input skew and
// output deskew registers (docs/npu_spec.md §4.2).
//
// Operation:
//   1. Preload weights: assert preload_en for DIM cycles, feeding W[DIM-1][*] down
//      to W[0][*] on w_row_in so row r ends up holding W[r][*].
//   2. Commit weights: pulse swap_en for 1 cycle (copies w_preload -> w_active).
//      Note: swap_en is applied before streaming a new tile (or may be pipelined
//      along the wavefront in a future zero-bubble enhancement).
//   3. Stream compute: assert in_valid with aligned row A[i][0..DIM-1] on a_vec_in
//      and aligned bias/init D[i][0..DIM-1] on d_vec_in.
//   4. Collect aligned output row C[i][0..DIM-1] on c_vec_out when out_valid=1.
//      Exact pipeline latency from in_valid to out_valid is (2*DIM - 1) cycles.

module npu_systolic_array #(
    parameter int DIM    = 8,
    parameter int ELEM_W = 8,
    parameter int ACC_W  = 32
) (
    input  logic                        clk,
    input  logic                        rst_n,
    input  logic                        en,

    // Weight preload (DIM elements wide, pushed top -> bottom)
    input  logic                        preload_en,
    input  logic [DIM*ELEM_W-1:0]       w_row_in,
    input  logic                        swap_en,

    // Aligned input activation vector A[i][0..DIM-1] and partial-sum init D[i][0..DIM-1]
    input  logic                        in_valid,
    input  logic [DIM*ELEM_W-1:0]       a_vec_in,
    input  logic [DIM*ACC_W-1:0]        d_vec_in,

    // Aligned output vector C[i][0..DIM-1]
    output logic                        out_valid_pre1, // 1 cycle ahead of out_valid (for Acc RMW pre-read)
    output logic                        out_valid,
    output logic [DIM*ACC_W-1:0]        c_vec_out
);

    localparam int LATENCY = 2 * DIM - 1;

    // -------------------------------------------------------------------------
    // Input skew: row r of A is delayed by r cycles; col c of D is delayed by c cycles
    // -------------------------------------------------------------------------
    logic signed [ELEM_W-1:0] a_skewed [0:DIM-1];
    logic signed [ACC_W-1:0]  d_skewed [0:DIM-1];

    genvar r, c, s;
    generate
        for (r = 0; r < DIM; r++) begin : gen_a_skew
            logic signed [ELEM_W-1:0] a_in_elem;
            assign a_in_elem = a_vec_in[r*ELEM_W +: ELEM_W];
            if (r == 0) begin : gen_r0
                assign a_skewed[0] = a_in_elem;
            end else begin : gen_rn
                logic signed [ELEM_W-1:0] pipe [0:r-1];
                always_ff @(posedge clk) begin
                    if (!rst_n) begin
                        for (int k = 0; k < r; k++) pipe[k] <= '0;
                    end else if (en) begin
                        pipe[0] <= a_in_elem;
                        for (int k = 1; k < r; k++) pipe[k] <= pipe[k-1];
                    end
                end
                assign a_skewed[r] = pipe[r-1];
            end
        end

        for (c = 0; c < DIM; c++) begin : gen_d_skew
            logic signed [ACC_W-1:0] d_in_elem;
            assign d_in_elem = d_vec_in[c*ACC_W +: ACC_W];
            if (c == 0) begin : gen_c0
                assign d_skewed[0] = d_in_elem;
            end else begin : gen_cn
                logic signed [ACC_W-1:0] pipe [0:c-1];
                always_ff @(posedge clk) begin
                    if (!rst_n) begin
                        for (int k = 0; k < c; k++) pipe[k] <= '0;
                    end else if (en) begin
                        pipe[0] <= d_in_elem;
                        for (int k = 1; k < c; k++) pipe[k] <= pipe[k-1];
                    end
                end
                assign d_skewed[c] = pipe[c-1];
            end
        end
    endgenerate

    // -------------------------------------------------------------------------
    // DIM x DIM WS-PE mesh
    // -------------------------------------------------------------------------
    logic signed [ELEM_W-1:0] a_wire [0:DIM-1][0:DIM];
    logic signed [ELEM_W-1:0] w_wire [0:DIM][0:DIM-1];
    logic signed [ACC_W-1:0]  p_wire [0:DIM][0:DIM-1];

    generate
        for (r = 0; r < DIM; r++) begin : gen_edge_a
            assign a_wire[r][0] = a_skewed[r];
        end
        for (c = 0; c < DIM; c++) begin : gen_edge_wd
            assign w_wire[0][c] = w_row_in[c*ELEM_W +: ELEM_W];
            assign p_wire[0][c] = d_skewed[c];
        end

        for (r = 0; r < DIM; r++) begin : gen_row
            for (c = 0; c < DIM; c++) begin : gen_col
                npu_pe_ws #(
                    .ELEM_W (ELEM_W),
                    .ACC_W  (ACC_W)
                ) u_pe (
                    .clk        (clk),
                    .rst_n      (rst_n),
                    .en         (en),
                    .preload_en (preload_en),
                    .w_in       (w_wire[r][c]),
                    .w_out      (w_wire[r+1][c]),
                    .swap_en    (swap_en),
                    .a_in       (a_wire[r][c]),
                    .a_out      (a_wire[r][c+1]),
                    .psum_in    (p_wire[r][c]),
                    .psum_out   (p_wire[r+1][c])
                );
            end
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Output deskew: col c is delayed by (DIM - 1 - c) cycles so all columns align
    // -------------------------------------------------------------------------
    generate
        for (c = 0; c < DIM; c++) begin : gen_c_deskew
            localparam int DLY = DIM - 1 - c;
            if (DLY == 0) begin : gen_d0
                assign c_vec_out[c*ACC_W +: ACC_W] = p_wire[DIM][c];
            end else begin : gen_dn
                logic signed [ACC_W-1:0] pipe [0:DLY-1];
                always_ff @(posedge clk) begin
                    if (!rst_n) begin
                        for (int k = 0; k < DLY; k++) pipe[k] <= '0;
                    end else if (en) begin
                        pipe[0] <= p_wire[DIM][c];
                        for (int k = 1; k < DLY; k++) pipe[k] <= pipe[k-1];
                    end
                end
                assign c_vec_out[c*ACC_W +: ACC_W] = pipe[DLY-1];
            end
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Valid pipeline (length = 2*DIM - 1)
    // -------------------------------------------------------------------------
    logic [LATENCY-1:0] valid_pipe;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            valid_pipe <= '0;
        end else if (en) begin
            valid_pipe <= {valid_pipe[LATENCY-2:0], in_valid};
        end
    end
    assign out_valid_pre1 = valid_pipe[LATENCY-2];
    assign out_valid      = valid_pipe[LATENCY-1];

endmodule

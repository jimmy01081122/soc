// On-Chip Memory Subsystem: Wide-Bank Scratchpad (64 KB) + Accumulator (32 KB).
//
// Organizes the 96 KB local SRAM into wide Simple Dual-Port BRAM banks:
//   - Scratchpad:  4 banks x (2048 x 64-bit)  = 64 KB -> 16 x RAMB36E1
//   - Accumulator: 2 banks x ( 512 x 256-bit) = 32 KB ->  8 x RAMB36E1
//   - Total: 24 x RAMB36E1 (50% reduction vs Gemmini's 96 RAMB18E1 = 48 BRAM36).

module npu_mem_subsys #(
    parameter int DIM            = 8,
    parameter int ELEM_W         = 8,
    parameter int ACC_W          = 32,
    parameter int SPAD_BANKS     = 4,
    parameter int SPAD_BANK_ROWS = 2048,
    parameter int ACC_BANKS      = 2,
    parameter int ACC_BANK_ROWS  = 512,
    parameter int SPAD_ADDR_W    = $clog2(SPAD_BANKS * SPAD_BANK_ROWS),
    parameter int ACC_ADDR_W     = $clog2(ACC_BANKS * ACC_BANK_ROWS)
) (
    input  logic                        clk,
    input  logic                        rst_n,

    // Scratchpad write port
    input  logic                        spad_wr_en,
    input  logic [DIM-1:0]              spad_wr_be,
    input  logic [SPAD_ADDR_W-1:0]      spad_wr_addr,
    input  logic [DIM*ELEM_W-1:0]       spad_wr_data,

    // Scratchpad read port (1-cycle latency)
    input  logic                        spad_rd_en,
    input  logic [SPAD_ADDR_W-1:0]      spad_rd_addr,
    output logic [DIM*ELEM_W-1:0]       spad_rd_data,

    // Accumulator write port
    input  logic                        acc_wr_en,
    input  logic [DIM*(ACC_W/8)-1:0]    acc_wr_be,
    input  logic [ACC_ADDR_W-1:0]       acc_wr_addr,
    input  logic [DIM*ACC_W-1:0]        acc_wr_data,

    // Accumulator read port (1-cycle latency)
    input  logic                        acc_rd_en,
    input  logic [ACC_ADDR_W-1:0]       acc_rd_addr,
    output logic [DIM*ACC_W-1:0]        acc_rd_data
);

    localparam int SPAD_ROW_W  = $clog2(SPAD_BANK_ROWS);
    localparam int SPAD_BANK_W = $clog2(SPAD_BANKS);
    localparam int ACC_ROW_W   = $clog2(ACC_BANK_ROWS);
    localparam int ACC_BANK_W  = $clog2(ACC_BANKS);

    // -------------------------------------------------------------------------
    // Scratchpad: SPAD_BANKS x (SPAD_BANK_ROWS x DIM*ELEM_W)
    // -------------------------------------------------------------------------
    logic [SPAD_BANK_W-1:0] spad_wr_bank;
    logic [SPAD_ROW_W-1:0]  spad_wr_row;
    logic [SPAD_BANK_W-1:0] spad_rd_bank;
    logic [SPAD_ROW_W-1:0]  spad_rd_row;
    logic [SPAD_BANK_W-1:0] spad_rd_bank_q;

    assign spad_wr_bank = spad_wr_addr[SPAD_ADDR_W-1 -: SPAD_BANK_W];
    assign spad_wr_row  = spad_wr_addr[SPAD_ROW_W-1:0];
    assign spad_rd_bank = spad_rd_addr[SPAD_ADDR_W-1 -: SPAD_BANK_W];
    assign spad_rd_row  = spad_rd_addr[SPAD_ROW_W-1:0];

    always_ff @(posedge clk) begin
        if (!rst_n)        spad_rd_bank_q <= '0;
        else if (spad_rd_en) spad_rd_bank_q <= spad_rd_bank;
    end

    logic [DIM*ELEM_W-1:0] spad_bank_rdata [0:SPAD_BANKS-1];

    genvar sb;
    generate
        for (sb = 0; sb < SPAD_BANKS; sb++) begin : gen_spad_bank
            npu_sram_sdp #(
                .DEPTH  (SPAD_BANK_ROWS),
                .DATA_W (DIM * ELEM_W),
                .BYTE_W (8)
            ) u_spad (
                .clk     (clk),
                .wr_en   (spad_wr_en && (spad_wr_bank == sb[SPAD_BANK_W-1:0])),
                .wr_be   (spad_wr_be),
                .wr_addr (spad_wr_row),
                .wr_data (spad_wr_data),
                .rd_en   (spad_rd_en && (spad_rd_bank == sb[SPAD_BANK_W-1:0])),
                .rd_addr (spad_rd_row),
                .rd_data (spad_bank_rdata[sb])
            );
        end
    endgenerate

    assign spad_rd_data = spad_bank_rdata[spad_rd_bank_q];

    // -------------------------------------------------------------------------
    // Accumulator: ACC_BANKS x (ACC_BANK_ROWS x DIM*ACC_W)
    // -------------------------------------------------------------------------
    logic [ACC_BANK_W-1:0] acc_wr_bank;
    logic [ACC_ROW_W-1:0]  acc_wr_row;
    logic [ACC_BANK_W-1:0] acc_rd_bank;
    logic [ACC_ROW_W-1:0]  acc_rd_row;
    logic [ACC_BANK_W-1:0] acc_rd_bank_q;

    assign acc_wr_bank = acc_wr_addr[ACC_ADDR_W-1 -: ACC_BANK_W];
    assign acc_wr_row  = acc_wr_addr[ACC_ROW_W-1:0];
    assign acc_rd_bank = acc_rd_addr[ACC_ADDR_W-1 -: ACC_BANK_W];
    assign acc_rd_row  = acc_rd_addr[ACC_ROW_W-1:0];

    always_ff @(posedge clk) begin
        if (!rst_n)        acc_rd_bank_q <= '0;
        else if (acc_rd_en) acc_rd_bank_q <= acc_rd_bank;
    end

    logic [DIM*ACC_W-1:0] acc_bank_rdata [0:ACC_BANKS-1];

    genvar ab;
    generate
        for (ab = 0; ab < ACC_BANKS; ab++) begin : gen_acc_bank
            npu_sram_sdp #(
                .DEPTH  (ACC_BANK_ROWS),
                .DATA_W (DIM * ACC_W),
                .BYTE_W (8)
            ) u_acc (
                .clk     (clk),
                .wr_en   (acc_wr_en && (acc_wr_bank == ab[ACC_BANK_W-1:0])),
                .wr_be   (acc_wr_be),
                .wr_addr (acc_wr_row),
                .wr_data (acc_wr_data),
                .rd_en   (acc_rd_en && (acc_rd_bank == ab[ACC_BANK_W-1:0])),
                .rd_addr (acc_rd_row),
                .rd_data (acc_bank_rdata[ab])
            );
        end
    endgenerate

    assign acc_rd_data = acc_bank_rdata[acc_rd_bank_q];

endmodule

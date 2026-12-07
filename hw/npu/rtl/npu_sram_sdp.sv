// Wide-Bank Simple Dual-Port (SDP) Synchronous SRAM with Byte Write Enable.
//
// Written to match Xilinx Vivado's exact BRAM inference template:
//   - Single clock, synchronous write with per-byte write mask
//   - 1-cycle synchronous read
//   - No reset on memory array
//
// Expected XC7Z020 BRAM inference:
//   - Scratchpad bank (DEPTH=2048, DATA_W=64):  4 x RAMB36E1  (4 banks = 16 RAMB36E1)
//   - Accumulator bank (DEPTH=512, DATA_W=256): 4 x RAMB36E1  (2 banks =  8 RAMB36E1)
//   - Total 96 KB on-chip memory = 24 RAMB36E1 (half of Gemmini's 48 BRAM36 / 96 RAMB18).

module npu_sram_sdp #(
    parameter int DEPTH     = 2048,
    parameter int DATA_W    = 64,
    parameter int BYTE_W    = 8,
    parameter int ADDR_W    = $clog2(DEPTH),
    parameter int NUM_BYTES = DATA_W / BYTE_W
) (
    input  logic                 clk,

    // Write port
    input  logic                 wr_en,
    input  logic [NUM_BYTES-1:0] wr_be,
    input  logic [ADDR_W-1:0]    wr_addr,
    input  logic [DATA_W-1:0]    wr_data,

    // Read port (1-cycle latency)
    input  logic                 rd_en,
    input  logic [ADDR_W-1:0]    rd_addr,
    output logic [DATA_W-1:0]    rd_data
);

    (* ram_style = "block" *)
    logic [DATA_W-1:0] mem [0:DEPTH-1];

    always_ff @(posedge clk) begin
        if (wr_en) begin
            for (int b = 0; b < NUM_BYTES; b++) begin
                if (wr_be[b]) begin
                    mem[wr_addr][b*BYTE_W +: BYTE_W] <= wr_data[b*BYTE_W +: BYTE_W];
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rd_en) begin
            rd_data <= mem[rd_addr];
        end
    end

endmodule

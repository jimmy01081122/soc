// Lightweight Bank-Level Reorder Buffer (ROB) & Decoupled Issue Queues (docs/npu_spec.md §4.6).
//
// Decouples Load, Execute, and Store pipelines using 6-bit bank bitmasks:
//   mask[3:0] = Scratchpad banks 0..3 (2048 rows each)
//   mask[5:4] = Accumulator banks 0..1 (512 rows each)
//
// Cross-queue RAW/WAR/WAW hazards are checked against all older queued or active
// entries in the other two queues using wrap-safe 6-bit sequence IDs (0 DSPs).
// Double-buffering across distinct banks overlaps Load, Execute, and Store freely.

module npu_rob #(
    parameter int LD_DEPTH = 8,
    parameter int EX_DEPTH = 8,
    parameter int ST_DEPTH = 8
) (
    input  logic        clk,
    input  logic        rst_n,

    // Decoded command dispatch input
    input  logic        in_valid,
    output logic        in_ready,
    input  logic [6:0]  in_funct,
    input  logic [63:0] in_rs1,
    input  logic [63:0] in_rs2,

    // Load pipeline issue & completion
    output logic        ld_valid,
    input  logic        ld_ready,
    output logic [6:0]  ld_funct,
    output logic [63:0] ld_rs1,
    output logic [63:0] ld_rs2,
    input  logic        ld_done,

    // Execute pipeline issue & completion
    output logic        ex_valid,
    input  logic        ex_ready,
    output logic [6:0]  ex_funct,
    output logic [63:0] ex_rs1,
    output logic [63:0] ex_rs2,
    input  logic        ex_done,

    // Store pipeline issue & completion
    output logic        st_valid,
    input  logic        st_ready,
    output logic [6:0]  st_funct,
    output logic [63:0] st_rs1,
    output logic [63:0] st_rs2,
    input  logic        st_done,

    // Status & performance counter hooks
    output logic        busy,
    output logic        ld_busy,
    output logic        ex_busy,
    output logic        st_busy,
    output logic        rob_stall
);

    // Opcodes
    localparam logic [6:0] FUNCT_CONFIG      = 7'h00;
    localparam logic [6:0] FUNCT_MVIN2       = 7'h01;
    localparam logic [6:0] FUNCT_MVIN        = 7'h02;
    localparam logic [6:0] FUNCT_MVOUT       = 7'h03;
    localparam logic [6:0] FUNCT_COMP_PRE    = 7'h04;
    localparam logic [6:0] FUNCT_COMP_ACC    = 7'h05;
    localparam logic [6:0] FUNCT_PRELOAD     = 7'h06;
    localparam logic [6:0] FUNCT_FLUSH       = 7'h07;
    localparam logic [6:0] FUNCT_MVIN3       = 7'h0E;
    localparam logic [6:0] FUNCT_EXT_REQUANT = 7'h20;
    localparam logic [6:0] FUNCT_EXT_CFG_DW    = 7'h21;
    localparam logic [6:0] FUNCT_EXT_EXEC_DW   = 7'h22;
    localparam logic [6:0] FUNCT_EXT_STREAM_WS = 7'h23;

    localparam int LD_PTR_W = $clog2(LD_DEPTH);
    localparam int EX_PTR_W = $clog2(EX_DEPTH);
    localparam int ST_PTR_W = $clog2(ST_DEPTH);
    // 14-bit wrap-safe sequence ID (signed window = 8,192 ops >> max single-op duration),
    // preventing false age inversion while keeping carry chains short for 100 MHz closure.
    localparam int SEQ_W    = 14;

    // -------------------------------------------------------------------------
    // Helper: 32-bit LocalAddr -> 6-bit bank mask (0 DSPs)
    // -------------------------------------------------------------------------
    function automatic logic [5:0] laddr_to_mask(input logic [31:0] raw, input logic [12:0] span);
        logic        is_acc;
        logic        is_garb;
        logic [12:0] a0;
        logic [12:0] a1;
        logic [5:0]  m;
        begin
            is_acc  = raw[31];
            is_garb = raw[13] || (raw[25:14] == 12'hFFF);
            a0      = raw[12:0];
            a1      = raw[12:0] + span;
            m       = 6'b000000;
            if (!is_garb) begin
                if (is_acc) begin
                    m[{2'b10, a0[9]}] = 1'b1;
                    m[{2'b10, a1[9]}] = 1'b1;
                end else begin
                    m[{1'b0, a0[12:11]}] = 1'b1;
                    m[{1'b0, a1[12:11]}] = 1'b1;
                end
            end
            laddr_to_mask = m;
        end
    endfunction

    // Sequence-ID age check: returns 1 if seq_a is strictly older than seq_b
    function automatic logic is_older(input logic [SEQ_W-1:0] seq_a, input logic [SEQ_W-1:0] seq_b);
        logic [SEQ_W-1:0] diff;
        begin
            diff = seq_a - seq_b;
            is_older = diff[SEQ_W-1];
        end
    endfunction

    // Bank hazard between an older entry (o_rd, o_wr) and younger entry (y_rd, y_wr)
    function automatic logic has_hazard(
        input logic [5:0] o_rd, input logic [5:0] o_wr,
        input logic [5:0] y_rd, input logic [5:0] y_wr
    );
        begin
            has_hazard = |((y_rd & o_wr) | (y_wr & (o_rd | o_wr)));
        end
    endfunction

    // -------------------------------------------------------------------------
    // Queue storage (registers for fast hazard visibility across all entries)
    // -------------------------------------------------------------------------
    logic        ld_q_v     [0:LD_DEPTH-1];
    logic [6:0]  ld_q_funct [0:LD_DEPTH-1];
    logic [63:0] ld_q_rs1   [0:LD_DEPTH-1];
    logic [63:0] ld_q_rs2   [0:LD_DEPTH-1];
    logic [5:0]          ld_q_rd    [0:LD_DEPTH-1];
    logic [5:0]          ld_q_wr    [0:LD_DEPTH-1];
    logic [SEQ_W-1:0]    ld_q_seq   [0:LD_DEPTH-1];
    logic [LD_PTR_W-1:0] ld_head, ld_tail;
    logic [LD_PTR_W:0]   ld_cnt;

    logic        ex_q_v     [0:EX_DEPTH-1];
    logic [6:0]  ex_q_funct [0:EX_DEPTH-1];
    logic [63:0] ex_q_rs1   [0:EX_DEPTH-1];
    logic [63:0] ex_q_rs2   [0:EX_DEPTH-1];
    logic [5:0]          ex_q_rd    [0:EX_DEPTH-1];
    logic [5:0]          ex_q_wr    [0:EX_DEPTH-1];
    logic [SEQ_W-1:0]    ex_q_seq   [0:EX_DEPTH-1];
    logic [EX_PTR_W-1:0] ex_head, ex_tail;
    logic [EX_PTR_W:0]   ex_cnt;

    logic        st_q_v     [0:ST_DEPTH-1];
    logic [6:0]  st_q_funct [0:ST_DEPTH-1];
    logic [63:0] st_q_rs1   [0:ST_DEPTH-1];
    logic [63:0] st_q_rs2   [0:ST_DEPTH-1];
    logic [5:0]          st_q_rd    [0:ST_DEPTH-1];
    logic [5:0]          st_q_wr    [0:ST_DEPTH-1];
    logic [SEQ_W-1:0]    st_q_seq   [0:ST_DEPTH-1];
    logic [ST_PTR_W-1:0] st_head, st_tail;
    logic [ST_PTR_W:0]   st_cnt;

    // Active (currently executing in controller) tracking
    logic             ld_act_v, ex_act_v, st_act_v;
    logic [5:0]       ld_act_rd, ld_act_wr;
    logic [SEQ_W-1:0] ld_act_seq;
    logic [5:0]       ex_act_rd, ex_act_wr;
    logic [SEQ_W-1:0] ex_act_seq;
    logic [5:0]       st_act_rd, st_act_wr;
    logic [SEQ_W-1:0] st_act_seq;

    // Registered 1-entry issue output stages (decouples ROB hazard tree from DMA/Exec timing)
    logic        ld_out_v, ex_out_v, st_out_v;
    logic [6:0]  ld_out_funct, ex_out_funct, st_out_funct;
    logic [63:0] ld_out_rs1, ld_out_rs2;
    logic [63:0] ex_out_rs1, ex_out_rs2;
    logic [63:0] st_out_rs1;
    (* dont_touch = "true" *) logic [63:0] st_out_rs2;

    logic [SEQ_W-1:0] seq_alloc;
    logic [5:0]  last_preload_c_mask_q;

    // -------------------------------------------------------------------------
    // Incoming command classification & bank mask extraction
    // -------------------------------------------------------------------------
    logic       is_ld_cmd, is_ex_cmd, is_st_cmd, is_flush_cmd;
    logic [5:0] in_rd_mask, in_wr_mask;
    logic [12:0] mvin_span, mvout_span;

    assign mvin_span  = {9'd0, in_rs2[51:48]} + {4'd0, in_rs2[38:32], 2'd0};
    assign mvout_span = {9'd0, in_rs2[51:48]} + {4'd0, in_rs2[38:32], 2'd0};

    always_comb begin
        is_ld_cmd    = 1'b0;
        is_ex_cmd    = 1'b0;
        is_st_cmd    = 1'b0;
        is_flush_cmd = 1'b0;
        in_rd_mask   = 6'b000000;
        in_wr_mask   = 6'b000000;

        case (in_funct)
            FUNCT_CONFIG: begin
                if (in_rs1[1:0] == 2'd1) begin
                    is_ld_cmd = 1'b1;
                end else if (in_rs1[1:0] == 2'd2) begin
                    is_st_cmd = 1'b1;
                end else begin
                    // config_ex affects execute & compat scaling on ACC
                    is_ex_cmd  = 1'b1;
                    in_rd_mask = 6'b110000;
                    in_wr_mask = 6'b110000;
                end
            end
            FUNCT_MVIN, FUNCT_MVIN2, FUNCT_MVIN3: begin
                is_ld_cmd  = 1'b1;
                in_wr_mask = laddr_to_mask(in_rs2[31:0], mvin_span);
                // If accumulating into ACC, mvin also reads that ACC bank
                if (in_rs2[31] && in_rs2[30]) begin
                    in_rd_mask = in_wr_mask;
                end
            end
            FUNCT_MVOUT: begin
                is_st_cmd  = 1'b1;
                in_rd_mask = laddr_to_mask(in_rs2[31:0], mvout_span);
            end
            FUNCT_PRELOAD: begin
                is_ex_cmd  = 1'b1;
                in_rd_mask = laddr_to_mask(in_rs1[31:0], 13'd8);
            end
            FUNCT_COMP_PRE, FUNCT_COMP_ACC: begin
                is_ex_cmd  = 1'b1;
                in_rd_mask = laddr_to_mask(in_rs1[31:0], 13'd8)
                           | laddr_to_mask(in_rs2[31:0], 13'd8);
                in_wr_mask = last_preload_c_mask_q;
                // Accumulate may also read C bank
                in_rd_mask = in_rd_mask | last_preload_c_mask_q;
            end
            FUNCT_EXT_REQUANT: begin
                is_st_cmd = 1'b1;
            end
            FUNCT_EXT_CFG_DW: begin
                is_ex_cmd = 1'b1;
            end
            FUNCT_EXT_EXEC_DW: begin
                is_ex_cmd  = 1'b1;
                // Conservative SPAD read mask (input tile may cross bank boundary) + exact ACC write mask
                in_rd_mask = 6'b001111 | laddr_to_mask(in_rs2[31:0], 13'd256);
                in_wr_mask = laddr_to_mask(in_rs2[31:0], 13'd256);
            end
            FUNCT_EXT_STREAM_WS: begin
                // Reads SPAD Banks 0-1 (input strip) + selected weight bank (2 or 3) + target ACC bank
                logic [5:0] acc_m, wt_m;
                is_ex_cmd  = 1'b1;
                acc_m      = in_rs2[9] ? 6'b100000 : 6'b010000;
                wt_m       = in_rs1[53] ? 6'b000000 : (6'b000001 << in_rs1[44:43]);
                in_rd_mask = 6'b000011 | wt_m | (in_rs2[10] ? acc_m : 6'b000000);
                in_wr_mask = acc_m;
            end
            FUNCT_FLUSH: begin
                is_flush_cmd = 1'b1;
            end
            default: begin
                is_flush_cmd = 1'b1;
            end
        endcase
    end

    wire all_empty = (ld_cnt == '0) && (ex_cnt == '0) && (st_cnt == '0)
                   && !ld_act_v && !ex_act_v && !st_act_v
                   && !ld_out_v && !ex_out_v && !st_out_v;

    assign busy    = !all_empty;
    assign ld_busy = ld_act_v;
    assign ex_busy = ex_act_v;
    assign st_busy = st_act_v;

    always_comb begin
        if (is_flush_cmd)      in_ready = all_empty;
        else if (is_ld_cmd)    in_ready = (ld_cnt < LD_DEPTH[LD_PTR_W:0]);
        else if (is_ex_cmd)    in_ready = (ex_cnt < EX_DEPTH[EX_PTR_W:0]);
        else if (is_st_cmd)    in_ready = (st_cnt < ST_DEPTH[ST_PTR_W:0]);
        else                   in_ready = 1'b1;
    end

    // -------------------------------------------------------------------------
    // Cross-queue hazard checks for head of each queue (generate-based, zero-loop)
    // -------------------------------------------------------------------------
    wire [5:0]       ld_h_rd  = ld_q_rd[ld_head];
    wire [5:0]       ld_h_wr  = ld_q_wr[ld_head];
    wire [SEQ_W-1:0] ld_h_seq = ld_q_seq[ld_head];

    wire [5:0]       ex_h_rd  = ex_q_rd[ex_head];
    wire [5:0]       ex_h_wr  = ex_q_wr[ex_head];
    wire [SEQ_W-1:0] ex_h_seq = ex_q_seq[ex_head];

    wire [5:0]       st_h_rd  = st_q_rd[st_head];
    wire [5:0]       st_h_wr  = st_q_wr[st_head];
    wire [SEQ_W-1:0] st_h_seq = st_q_seq[st_head];

    logic [EX_DEPTH-1:0] ld_blk_ex_q;
    logic [ST_DEPTH-1:0] ld_blk_st_q;
    logic [LD_DEPTH-1:0] ex_blk_ld_q;
    logic [ST_DEPTH-1:0] ex_blk_st_q;
    logic [LD_DEPTH-1:0] st_blk_ld_q;
    logic [EX_DEPTH-1:0] st_blk_ex_q;

    genvar gk;
    generate
        for (gk = 0; gk < LD_DEPTH; gk++) begin : gen_ld_haz
            wire [SEQ_W-1:0] d_ex = ld_q_seq[gk] - ex_h_seq;
            wire [SEQ_W-1:0] d_st = ld_q_seq[gk] - st_h_seq;
            assign ex_blk_ld_q[gk] = ld_q_v[gk] && d_ex[SEQ_W-1] && |((ex_h_rd & ld_q_wr[gk]) | (ex_h_wr & (ld_q_rd[gk] | ld_q_wr[gk])));
            assign st_blk_ld_q[gk] = ld_q_v[gk] && d_st[SEQ_W-1] && |((st_h_rd & ld_q_wr[gk]) | (st_h_wr & (ld_q_rd[gk] | ld_q_wr[gk])));
        end
        for (gk = 0; gk < EX_DEPTH; gk++) begin : gen_ex_haz
            wire [SEQ_W-1:0] d_ld = ex_q_seq[gk] - ld_h_seq;
            wire [SEQ_W-1:0] d_st = ex_q_seq[gk] - st_h_seq;
            assign ld_blk_ex_q[gk] = ex_q_v[gk] && d_ld[SEQ_W-1] && |((ld_h_rd & ex_q_wr[gk]) | (ld_h_wr & (ex_q_rd[gk] | ex_q_wr[gk])));
            assign st_blk_ex_q[gk] = ex_q_v[gk] && d_st[SEQ_W-1] && |((st_h_rd & ex_q_wr[gk]) | (st_h_wr & (ex_q_rd[gk] | ex_q_wr[gk])));
        end
        for (gk = 0; gk < ST_DEPTH; gk++) begin : gen_st_haz
            wire [SEQ_W-1:0] d_ld = st_q_seq[gk] - ld_h_seq;
            wire [SEQ_W-1:0] d_ex = st_q_seq[gk] - ex_h_seq;
            assign ld_blk_st_q[gk] = st_q_v[gk] && d_ld[SEQ_W-1] && |((ld_h_rd & st_q_wr[gk]) | (ld_h_wr & (st_q_rd[gk] | st_q_wr[gk])));
            assign ex_blk_st_q[gk] = st_q_v[gk] && d_ex[SEQ_W-1] && |((ex_h_rd & st_q_wr[gk]) | (ex_h_wr & (st_q_rd[gk] | st_q_wr[gk])));
        end
    endgenerate

    wire [SEQ_W-1:0] d_ex_act_ld = ex_act_seq - ld_h_seq;
    wire [SEQ_W-1:0] d_st_act_ld = st_act_seq - ld_h_seq;
    wire [SEQ_W-1:0] d_ld_act_ex = ld_act_seq - ex_h_seq;
    wire [SEQ_W-1:0] d_st_act_ex = st_act_seq - ex_h_seq;
    wire [SEQ_W-1:0] d_ld_act_st = ld_act_seq - st_h_seq;
    wire [SEQ_W-1:0] d_ex_act_st = ex_act_seq - st_h_seq;

    wire ld_blocked = ld_act_v
        || (ex_act_v && d_ex_act_ld[SEQ_W-1] && |((ld_h_rd & ex_act_wr) | (ld_h_wr & (ex_act_rd | ex_act_wr))))
        || (st_act_v && d_st_act_ld[SEQ_W-1] && |((ld_h_rd & st_act_wr) | (ld_h_wr & (st_act_rd | st_act_wr))))
        || (|ld_blk_ex_q) || (|ld_blk_st_q);

    wire ex_blocked = ex_act_v
        || (ld_act_v && d_ld_act_ex[SEQ_W-1] && |((ex_h_rd & ld_act_wr) | (ex_h_wr & (ld_act_rd | ld_act_wr))))
        || (st_act_v && d_st_act_ex[SEQ_W-1] && |((ex_h_rd & st_act_wr) | (ex_h_wr & (st_act_rd | st_act_wr))))
        || (|ex_blk_ld_q) || (|ex_blk_st_q);

    wire st_blocked = st_act_v
        || (ld_act_v && d_ld_act_st[SEQ_W-1] && |((st_h_rd & ld_act_wr) | (st_h_wr & (ld_act_rd | ld_act_wr))))
        || (ex_act_v && d_ex_act_st[SEQ_W-1] && |((st_h_rd & ex_act_wr) | (st_h_wr & (ex_act_rd | ex_act_wr))))
        || (|st_blk_ld_q) || (|st_blk_ex_q);

    // Registered outputs (break ROB-to-DMA/Exec combinational path)
    assign ld_valid = ld_out_v;
    assign ld_funct = ld_out_funct;
    assign ld_rs1   = ld_out_rs1;
    assign ld_rs2   = ld_out_rs2;

    assign ex_valid = ex_out_v;
    assign ex_funct = ex_out_funct;
    assign ex_rs1   = ex_out_rs1;
    assign ex_rs2   = ex_out_rs2;

    assign st_valid = st_out_v;
    assign st_funct = st_out_funct;
    assign st_rs1   = st_out_rs1;
    assign st_rs2   = st_out_rs2;

    assign rob_stall = in_valid && !in_ready;

    wire ld_enq = in_valid && in_ready && is_ld_cmd;
    wire ex_enq = in_valid && in_ready && is_ex_cmd;
    wire st_enq = in_valid && in_ready && is_st_cmd;

    wire ld_deq = (ld_cnt != '0) && !ld_blocked && !ld_out_v;
    wire ex_deq = (ex_cnt != '0) && !ex_blocked && !ex_out_v;
    wire st_deq = (st_cnt != '0) && !st_blocked && !st_out_v;

    // -------------------------------------------------------------------------
    // Sequential updates
    // -------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            ld_head <= '0; ld_tail <= '0; ld_cnt <= '0;
            ex_head <= '0; ex_tail <= '0; ex_cnt <= '0;
            st_head <= '0; st_tail <= '0; st_cnt <= '0;
            ld_act_v <= 1'b0; ex_act_v <= 1'b0; st_act_v <= 1'b0;
            ld_out_v <= 1'b0; ex_out_v <= 1'b0; st_out_v <= 1'b0;
            ld_out_funct <= '0; ex_out_funct <= '0; st_out_funct <= '0;
            ld_out_rs1 <= '0; ld_out_rs2 <= '0;
            ex_out_rs1 <= '0; ex_out_rs2 <= '0;
            st_out_rs1 <= '0; st_out_rs2 <= '0;
            ld_act_rd <= '0; ld_act_wr <= '0; ld_act_seq <= '0;
            ex_act_rd <= '0; ex_act_wr <= '0; ex_act_seq <= '0;
            st_act_rd <= '0; st_act_wr <= '0; st_act_seq <= '0;
            seq_alloc <= '0;
            last_preload_c_mask_q <= 6'b000000;
            for (int k = 0; k < LD_DEPTH; k++) ld_q_v[k] <= 1'b0;
            for (int k = 0; k < EX_DEPTH; k++) ex_q_v[k] <= 1'b0;
            for (int k = 0; k < ST_DEPTH; k++) st_q_v[k] <= 1'b0;
        end else begin
            if (ld_enq || ex_enq || st_enq) begin
                seq_alloc <= seq_alloc + {{(SEQ_W-1){1'b0}}, 1'b1};
            end
            if (ex_enq && in_funct == FUNCT_PRELOAD) begin
                last_preload_c_mask_q <= laddr_to_mask(in_rs2[31:0], 13'd8);
            end

            // Load Queue
            if (ld_enq) begin
                ld_q_v[ld_tail]     <= 1'b1;
                ld_q_funct[ld_tail] <= in_funct;
                ld_q_rs1[ld_tail]   <= in_rs1;
                ld_q_rs2[ld_tail]   <= in_rs2;
                ld_q_rd[ld_tail]    <= in_rd_mask;
                ld_q_wr[ld_tail]    <= in_wr_mask;
                ld_q_seq[ld_tail]   <= seq_alloc;
                ld_tail             <= ld_tail + 1'b1;
            end
            if (ld_deq) begin
                ld_q_v[ld_head] <= 1'b0;
                ld_head         <= ld_head + 1'b1;
                ld_out_v        <= 1'b1;
                ld_out_funct    <= ld_q_funct[ld_head];
                ld_out_rs1      <= ld_q_rs1[ld_head];
                ld_out_rs2      <= ld_q_rs2[ld_head];
                ld_act_v        <= 1'b1;
                ld_act_rd       <= ld_q_rd[ld_head];
                ld_act_wr       <= ld_q_wr[ld_head];
                ld_act_seq      <= ld_q_seq[ld_head];
            end else begin
                if (ld_out_v && ld_ready) begin
                    ld_out_v <= 1'b0;
                end
                if (ld_done) begin
                    ld_act_v <= 1'b0;
                end
            end
            ld_cnt <= ld_cnt + {{LD_PTR_W{1'b0}}, ld_enq} - {{LD_PTR_W{1'b0}}, ld_deq};

            // Execute Queue
            if (ex_enq) begin
                ex_q_v[ex_tail]     <= 1'b1;
                ex_q_funct[ex_tail] <= in_funct;
                ex_q_rs1[ex_tail]   <= in_rs1;
                ex_q_rs2[ex_tail]   <= in_rs2;
                ex_q_rd[ex_tail]    <= in_rd_mask;
                ex_q_wr[ex_tail]    <= in_wr_mask;
                ex_q_seq[ex_tail]   <= seq_alloc;
                ex_tail             <= ex_tail + 1'b1;
            end
            if (ex_deq) begin
                ex_q_v[ex_head] <= 1'b0;
                ex_head         <= ex_head + 1'b1;
                ex_out_v        <= 1'b1;
                ex_out_funct    <= ex_q_funct[ex_head];
                ex_out_rs1      <= ex_q_rs1[ex_head];
                ex_out_rs2      <= ex_q_rs2[ex_head];
                ex_act_v        <= 1'b1;
                ex_act_rd       <= ex_q_rd[ex_head];
                ex_act_wr       <= ex_q_wr[ex_head];
                ex_act_seq      <= ex_q_seq[ex_head];
            end else begin
                if (ex_out_v && ex_ready) begin
                    ex_out_v <= 1'b0;
                end
                if (ex_done) begin
                    ex_act_v <= 1'b0;
                end
            end
            ex_cnt <= ex_cnt + {{EX_PTR_W{1'b0}}, ex_enq} - {{EX_PTR_W{1'b0}}, ex_deq};

            // Store Queue
            if (st_enq) begin
                st_q_v[st_tail]     <= 1'b1;
                st_q_funct[st_tail] <= in_funct;
                st_q_rs1[st_tail]   <= in_rs1;
                st_q_rs2[st_tail]   <= in_rs2;
                st_q_rd[st_tail]    <= in_rd_mask;
                st_q_wr[st_tail]    <= in_wr_mask;
                st_q_seq[st_tail]   <= seq_alloc;
                st_tail             <= st_tail + 1'b1;
            end
            if (st_deq) begin
                st_q_v[st_head] <= 1'b0;
                st_head         <= st_head + 1'b1;
                st_out_v        <= 1'b1;
                st_out_funct    <= st_q_funct[st_head];
                st_out_rs1      <= st_q_rs1[st_head];
                st_out_rs2      <= st_q_rs2[st_head];
                st_act_v        <= 1'b1;
                st_act_rd       <= st_q_rd[st_head];
                st_act_wr       <= st_q_wr[st_head];
                st_act_seq      <= st_q_seq[st_head];
            end else begin
                if (st_out_v && st_ready) begin
                    st_out_v <= 1'b0;
                end
                if (st_done) begin
                    st_act_v <= 1'b0;
                end
            end
            st_cnt <= st_cnt + {{ST_PTR_W{1'b0}}, st_enq} - {{ST_PTR_W{1'b0}}, st_deq};
        end
    end

endmodule

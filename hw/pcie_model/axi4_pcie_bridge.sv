// Synthesizable Parameterized PCIe Timing & Bandwidth Bridge (Stage 6, docs/plan.md §9.2).
//
// Models a PCIe Gen3/Gen4 link inserted between an accelerator endpoint (Device side)
// and the host system (Host side) across both Data Path (128-bit AXI4) and Control Path
// (32-bit AXI4-Lite MMIO + MSI-like interrupt):
//   - Non-posted Reads (DMA AR/R and MMIO AR/R): 2*L latency + TLP serialization
//   - Posted Writes (DMA AW/W/B and MMIO AW/W/B): immediate device-side posted ack,
//     1*L link propagation to host, strict PCIe Producer-Consumer ordering (reads wait
//     for older posted writes to reach host memory).
//   - Token-bucket bandwidth throttling with MPS segmentation and per-TLP header overhead.
//   - BYPASS=1 compiles to zero-cycle transparent pass-through (Config B).

module axi4_pcie_bridge #(
    parameter int BYPASS               = 0,
    parameter int AXI_ADDR_W           = 32,
    parameter int AXI_DATA_W           = 128,
    parameter int AXI_ID_W             = 4,
    parameter int ONEWAY_LAT_CYC       = 40,     // L in clock cycles (e.g., 400 ns @ 100 MHz)
    parameter int BW_BYTES_PER_CYC_Q8  = 4096,   // Q8.8 bytes/cycle (4096 = 16.0 B/cyc)
    parameter int MPS_BYTES            = 256,    // 128 or 256 bytes Max Payload Size
    parameter int TLP_HDR_BYTES        = 24,     // TLP header + LCRC + framing overhead
    parameter int AR_Q_DEPTH           = 8,
    parameter int R_Q_DEPTH            = 32,
    parameter int W_Q_DEPTH            = 32
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // -------------------------------------------------------------------------
    // Device-side AXI4 Slave (from NPU Endpoint Master)
    // -------------------------------------------------------------------------
    input  logic [AXI_ID_W-1:0]     s_axi_arid,
    input  logic [AXI_ADDR_W-1:0]   s_axi_araddr,
    input  logic [7:0]              s_axi_arlen,
    input  logic [2:0]              s_axi_arsize,
    input  logic [1:0]              s_axi_arburst,
    input  logic                    s_axi_arvalid,
    output wire                     s_axi_arready,

    output wire  [AXI_ID_W-1:0]     s_axi_rid,
    output wire  [AXI_DATA_W-1:0]   s_axi_rdata,
    output wire  [1:0]              s_axi_rresp,
    output wire                     s_axi_rlast,
    output wire                     s_axi_rvalid,
    input  logic                    s_axi_rready,

    input  logic [AXI_ID_W-1:0]     s_axi_awid,
    input  logic [AXI_ADDR_W-1:0]   s_axi_awaddr,
    input  logic [7:0]              s_axi_awlen,
    input  logic [2:0]              s_axi_awsize,
    input  logic [1:0]              s_axi_awburst,
    input  logic                    s_axi_awvalid,
    output wire                     s_axi_awready,

    input  logic [AXI_DATA_W-1:0]   s_axi_wdata,
    input  logic [AXI_DATA_W/8-1:0] s_axi_wstrb,
    input  logic                    s_axi_wlast,
    input  logic                    s_axi_wvalid,
    output wire                     s_axi_wready,

    output wire  [AXI_ID_W-1:0]     s_axi_bid,
    output wire  [1:0]              s_axi_bresp,
    output wire                     s_axi_bvalid,
    input  logic                    s_axi_bready,

    // -------------------------------------------------------------------------
    // Host-side AXI4 Master (to Host DRAM / System Bus)
    // -------------------------------------------------------------------------
    output wire  [AXI_ID_W-1:0]     m_axi_arid,
    output wire  [AXI_ADDR_W-1:0]   m_axi_araddr,
    output wire  [7:0]              m_axi_arlen,
    output wire  [2:0]              m_axi_arsize,
    output wire  [1:0]              m_axi_arburst,
    output wire                     m_axi_arvalid,
    input  logic                    m_axi_arready,

    input  logic [AXI_ID_W-1:0]     m_axi_rid,
    input  logic [AXI_DATA_W-1:0]   m_axi_rdata,
    input  logic [1:0]              m_axi_rresp,
    input  logic                    m_axi_rlast,
    input  logic                    m_axi_rvalid,
    output wire                     m_axi_rready,

    output wire  [AXI_ID_W-1:0]     m_axi_awid,
    output wire  [AXI_ADDR_W-1:0]   m_axi_awaddr,
    output wire  [7:0]              m_axi_awlen,
    output wire  [2:0]              m_axi_awsize,
    output wire  [1:0]              m_axi_awburst,
    output wire                     m_axi_awvalid,
    input  logic                    m_axi_awready,

    output wire  [AXI_DATA_W-1:0]   m_axi_wdata,
    output wire  [AXI_DATA_W/8-1:0] m_axi_wstrb,
    output wire                     m_axi_wlast,
    output wire                     m_axi_wvalid,
    input  logic                    m_axi_wready,

    input  logic [AXI_ID_W-1:0]     m_axi_bid,
    input  logic [1:0]              m_axi_bresp,
    input  logic                    m_axi_bvalid,
    output wire                     m_axi_bready,

    // -------------------------------------------------------------------------
    // Host-side AXI4-Lite Slave (CPU MMIO access)
    // -------------------------------------------------------------------------
    input  logic [7:0]              host_mmio_awaddr,
    input  logic                    host_mmio_awvalid,
    output wire                     host_mmio_awready,
    input  logic [31:0]             host_mmio_wdata,
    input  logic [3:0]              host_mmio_wstrb,
    input  logic                    host_mmio_wvalid,
    output wire                     host_mmio_wready,
    output wire  [1:0]              host_mmio_bresp,
    output wire                     host_mmio_bvalid,
    input  logic                    host_mmio_bready,

    input  logic [7:0]              host_mmio_araddr,
    input  logic                    host_mmio_arvalid,
    output wire                     host_mmio_arready,
    output wire  [31:0]             host_mmio_rdata,
    output wire  [1:0]              host_mmio_rresp,
    output wire                     host_mmio_rvalid,
    input  logic                    host_mmio_rready,

    // -------------------------------------------------------------------------
    // Device-side AXI4-Lite Master (to NPU Endpoint MMIO)
    // -------------------------------------------------------------------------
    output wire  [7:0]              dev_mmio_awaddr,
    output wire                     dev_mmio_awvalid,
    input  logic                    dev_mmio_awready,
    output wire  [31:0]             dev_mmio_wdata,
    output wire  [3:0]              dev_mmio_wstrb,
    output wire                     dev_mmio_wvalid,
    input  logic                    dev_mmio_wready,
    input  logic [1:0]              dev_mmio_bresp,
    input  logic                    dev_mmio_bvalid,
    output wire                     dev_mmio_bready,

    output wire  [7:0]              dev_mmio_araddr,
    output wire                     dev_mmio_arvalid,
    input  logic                    dev_mmio_arready,
    input  logic [31:0]             dev_mmio_rdata,
    input  logic [1:0]              dev_mmio_rresp,
    input  logic                    dev_mmio_rvalid,
    output wire                     dev_mmio_rready,

    // Interrupt path (Device MSI -> Host IRQ with 1*L delay)
    input  logic                    dev_irq,
    output wire                     host_irq,

    // Hardware telemetry counters (docs/plan.md §9.4)
    input  logic                    cnt_reset,
    output wire                     link_busy,
    output logic [31:0]             cnt_link_busy,
    output logic [31:0]             cnt_rd_wire_bytes,
    output logic [31:0]             cnt_wr_wire_bytes,
    output logic [31:0]             cnt_rd_payload_bytes,
    output logic [31:0]             cnt_wr_payload_bytes,
    output logic [31:0]             cnt_rd_tlps,
    output logic [31:0]             cnt_wr_tlps,
    output logic [31:0]             cnt_mmio_rd,
    output logic [31:0]             cnt_mmio_wr
);

    localparam int BEAT_BYTES = AXI_DATA_W / 8; // 16 bytes
    localparam int MPS_BEATS  = (MPS_BYTES >= BEAT_BYTES) ? (MPS_BYTES / BEAT_BYTES) : 1;

    generate
        if (BYPASS != 0) begin : gen_bypass
            // Zero-cycle transparent pass-through (Config B)
            assign m_axi_arid    = s_axi_arid;
            assign m_axi_araddr  = s_axi_araddr;
            assign m_axi_arlen   = s_axi_arlen;
            assign m_axi_arsize  = s_axi_arsize;
            assign m_axi_arburst = s_axi_arburst;
            assign m_axi_arvalid = s_axi_arvalid;
            assign s_axi_arready = m_axi_arready;

            assign s_axi_rid     = m_axi_rid;
            assign s_axi_rdata   = m_axi_rdata;
            assign s_axi_rresp   = m_axi_rresp;
            assign s_axi_rlast   = m_axi_rlast;
            assign s_axi_rvalid  = m_axi_rvalid;
            assign m_axi_rready  = s_axi_rready;

            assign m_axi_awid    = s_axi_awid;
            assign m_axi_awaddr  = s_axi_awaddr;
            assign m_axi_awlen   = s_axi_awlen;
            assign m_axi_awsize  = s_axi_awsize;
            assign m_axi_awburst = s_axi_awburst;
            assign m_axi_awvalid = s_axi_awvalid;
            assign s_axi_awready = m_axi_awready;

            assign m_axi_wdata   = s_axi_wdata;
            assign m_axi_wstrb   = s_axi_wstrb;
            assign m_axi_wlast   = s_axi_wlast;
            assign m_axi_wvalid  = s_axi_wvalid;
            assign s_axi_wready  = m_axi_wready;

            assign s_axi_bid     = m_axi_bid;
            assign s_axi_bresp   = m_axi_bresp;
            assign s_axi_bvalid  = m_axi_bvalid;
            assign m_axi_bready  = s_axi_bready;

            assign dev_mmio_awaddr   = host_mmio_awaddr;
            assign dev_mmio_awvalid  = host_mmio_awvalid;
            assign host_mmio_awready = dev_mmio_awready;
            assign dev_mmio_wdata    = host_mmio_wdata;
            assign dev_mmio_wstrb    = host_mmio_wstrb;
            assign dev_mmio_wvalid   = host_mmio_wvalid;
            assign host_mmio_wready  = dev_mmio_wready;
            assign host_mmio_bresp   = dev_mmio_bresp;
            assign host_mmio_bvalid  = dev_mmio_bvalid;
            assign dev_mmio_bready   = host_mmio_bready;

            assign dev_mmio_araddr   = host_mmio_araddr;
            assign dev_mmio_arvalid  = host_mmio_arvalid;
            assign host_mmio_arready = dev_mmio_arready;
            assign host_mmio_rdata   = dev_mmio_rdata;
            assign host_mmio_rresp   = dev_mmio_rresp;
            assign host_mmio_rvalid  = dev_mmio_rvalid;
            assign dev_mmio_rready   = host_mmio_rready;

            assign host_irq = dev_irq;

            wire beat_rd = s_axi_rvalid && s_axi_rready;
            wire beat_wr = s_axi_wvalid && s_axi_wready;
            wire mm_rd   = host_mmio_arvalid && host_mmio_arready;
            wire mm_wr   = host_mmio_awvalid && host_mmio_awready;

            assign link_busy = s_axi_arvalid || s_axi_rvalid || s_axi_awvalid || s_axi_wvalid
                            || host_mmio_arvalid || host_mmio_awvalid;

            always_ff @(posedge clk) begin
                if (!rst_n || cnt_reset) begin
                    cnt_link_busy        <= 32'd0;
                    cnt_rd_wire_bytes    <= 32'd0;
                    cnt_wr_wire_bytes    <= 32'd0;
                    cnt_rd_payload_bytes <= 32'd0;
                    cnt_wr_payload_bytes <= 32'd0;
                    cnt_rd_tlps          <= 32'd0;
                    cnt_wr_tlps          <= 32'd0;
                    cnt_mmio_rd          <= 32'd0;
                    cnt_mmio_wr          <= 32'd0;
                end else begin
                    if (link_busy) cnt_link_busy <= cnt_link_busy + 32'd1;
                    if (beat_rd) begin
                        cnt_rd_wire_bytes    <= cnt_rd_wire_bytes + BEAT_BYTES[31:0];
                        cnt_rd_payload_bytes <= cnt_rd_payload_bytes + BEAT_BYTES[31:0];
                    end
                    if (beat_wr) begin
                        cnt_wr_wire_bytes    <= cnt_wr_wire_bytes + BEAT_BYTES[31:0];
                        cnt_wr_payload_bytes <= cnt_wr_payload_bytes + BEAT_BYTES[31:0];
                    end
                    if (s_axi_arvalid && s_axi_arready) cnt_rd_tlps <= cnt_rd_tlps + 32'd1;
                    if (s_axi_awvalid && s_axi_awready) cnt_wr_tlps <= cnt_wr_tlps + 32'd1;
                    if (mm_rd) cnt_mmio_rd <= cnt_mmio_rd + 32'd1;
                    if (mm_wr) cnt_mmio_wr <= cnt_mmio_wr + 32'd1;
                end
            end
        end else begin : gen_pcie
            // =================================================================
            // Parameterized PCIe Timing & Token-Bucket Bridge
            // =================================================================
            localparam int AR_PTR_W = $clog2(AR_Q_DEPTH);
            localparam int R_PTR_W  = $clog2(R_Q_DEPTH);
            localparam int W_PTR_W  = $clog2(W_Q_DEPTH);
            localparam int MAX_TOK_Q8 = (MPS_BYTES + TLP_HDR_BYTES) * 256;

            logic [31:0] cyc_cnt;
            logic [23:0] rx_tok_q8; // host -> device (Read Completions + MMIO)
            logic [23:0] tx_tok_q8; // device -> host (Posted Writes + Read Requests)

            // -----------------------------------------------------------------
            // 1. AR Delay Queue (Device -> Host, latency L)
            // -----------------------------------------------------------------
            logic [AXI_ID_W-1:0]   arq_id    [0:AR_Q_DEPTH-1];
            logic [AXI_ADDR_W-1:0] arq_addr  [0:AR_Q_DEPTH-1];
            logic [7:0]            arq_len   [0:AR_Q_DEPTH-1];
            logic [2:0]            arq_size  [0:AR_Q_DEPTH-1];
            logic [1:0]            arq_burst [0:AR_Q_DEPTH-1];
            logic [31:0]           arq_rdy   [0:AR_Q_DEPTH-1];
            logic [AR_PTR_W-1:0]   arq_head, arq_tail;
            logic [AR_PTR_W:0]     arq_cnt;
            logic [4:0]            host_rd_inflight;

            // -----------------------------------------------------------------
            // 2. R Delay Queue (Host -> Device, latency L + RX token bucket)
            // -----------------------------------------------------------------
            logic [AXI_ID_W-1:0]   rq_id    [0:R_Q_DEPTH-1];
            logic [AXI_DATA_W-1:0] rq_data  [0:R_Q_DEPTH-1];
            logic [1:0]            rq_resp  [0:R_Q_DEPTH-1];
            logic                  rq_last  [0:R_Q_DEPTH-1];
            logic [31:0]           rq_rdy   [0:R_Q_DEPTH-1];
            logic [7:0]            rq_wbytes[0:R_Q_DEPTH-1]; // wire bytes for this beat
            logic [R_PTR_W-1:0]    rq_head, rq_tail;
            logic [R_PTR_W:0]      rq_cnt;
            logic [7:0]            r_tlp_beat_idx;

            // -----------------------------------------------------------------
            // 3. Posted Write Path (AW + W -> W_Q -> Host AW/W/B)
            // -----------------------------------------------------------------
            logic                  win_aw_v;
            logic [AXI_ID_W-1:0]   win_aw_id;
            logic [AXI_ADDR_W-1:0] win_aw_addr;
            logic [7:0]            win_aw_len;
            logic [2:0]            win_aw_size;
            logic [1:0]            win_aw_burst;
            logic                  win_burst_first;
            logic [7:0]            win_tlp_beat_idx;

            logic                  sb_valid_q;
            logic [AXI_ID_W-1:0]   sb_id_q;

            // W_Q holds one entry per beat; first beat of a burst carries AW metadata
            logic                  wq_is_first[0:W_Q_DEPTH-1];
            logic [AXI_ID_W-1:0]   wq_id      [0:W_Q_DEPTH-1];
            logic [AXI_ADDR_W-1:0] wq_addr    [0:W_Q_DEPTH-1];
            logic [7:0]            wq_len     [0:W_Q_DEPTH-1];
            logic [2:0]            wq_size    [0:W_Q_DEPTH-1];
            logic [1:0]            wq_burst   [0:W_Q_DEPTH-1];
            logic [AXI_DATA_W-1:0] wq_data    [0:W_Q_DEPTH-1];
            logic [BEAT_BYTES-1:0] wq_strb    [0:W_Q_DEPTH-1];
            logic                  wq_last    [0:W_Q_DEPTH-1];
            logic [31:0]           wq_rdy     [0:W_Q_DEPTH-1];
            logic [W_PTR_W-1:0]    wq_head, wq_tail;
            logic [W_PTR_W:0]      wq_cnt;

            logic                  host_w_aw_sent;
            logic [5:0]            host_b_pending;

            // -----------------------------------------------------------------
            // 4. MMIO Control Path (Posted Write L, Non-Posted Read 2L)
            // -----------------------------------------------------------------
            logic        hm_aw_seen, hm_w_seen;
            logic [7:0]  hm_aw_addr_q;
            logic [31:0] hm_w_data_q;
            logic [3:0]  hm_w_strb_q;
            logic        hm_b_valid_q;

            // MMIO Write delay queue (depth 4)
            logic [7:0]  mwq_addr [0:3];
            logic [31:0] mwq_data [0:3];
            logic [3:0]  mwq_strb [0:3];
            logic [31:0] mwq_rdy  [0:3];
            logic [1:0]  mwq_head, mwq_tail;
            logic [2:0]  mwq_cnt;
            logic        dm_aw_done, dm_w_done, dm_b_wait;

            // MMIO Read FSM (1 outstanding)
            localparam logic [2:0] MR_IDLE     = 3'd0;
            localparam logic [2:0] MR_WAIT_REQ = 3'd1;
            localparam logic [2:0] MR_DEV_AR   = 3'd2;
            localparam logic [2:0] MR_DEV_R    = 3'd3;
            localparam logic [2:0] MR_WAIT_CPL = 3'd4;
            localparam logic [2:0] MR_HOST_R   = 3'd5;
            logic [2:0]  mr_state;
            logic [7:0]  mr_addr_q;
            logic [31:0] mr_data_q;
            logic [1:0]  mr_resp_q;
            logic [31:0] mr_rdy_q;

            // Scratch locals for always_ff (avoid block-local decls inside generate for iverilog 11)
            logic [23:0] rx_next_v, tx_next_v, rx_debit_v, tx_debit_v;
            logic        is_cpl_start_v;
            logic        mwq_deq_v, aw_now_v, w_now_v;

            // MSI IRQ Delay (1*L on rising edge)
            logic        irq_pending_dly;
            logic [31:0] irq_rdy_q;
            logic        host_irq_q;

            // Wrap-safe timestamp maturity helpers
            wire [31:0] arq_diff = cyc_cnt - arq_rdy[arq_head];
            wire        arq_mature = !arq_diff[31];

            wire [31:0] rq_diff = cyc_cnt - rq_rdy[rq_head];
            wire        rq_mature = !rq_diff[31];

            wire [31:0] wq_diff = cyc_cnt - wq_rdy[wq_head];
            wire        wq_mature = !wq_diff[31];

            wire [31:0] mwq_diff = cyc_cnt - mwq_rdy[mwq_head];
            wire        mwq_mature = !mwq_diff[31];

            wire [31:0] mr_diff = cyc_cnt - mr_rdy_q;
            wire        mr_mature = !mr_diff[31];

            wire [31:0] irq_diff = cyc_cnt - irq_rdy_q;
            wire        irq_mature = !irq_diff[31];

            // Current beat wire bytes for TX (write) & RX (read)
            wire       win_is_tlp_start = (win_tlp_beat_idx == 8'd0);
            wire [7:0] win_beat_wbytes  = win_is_tlp_start
                                        ? (BEAT_BYTES[7:0] + TLP_HDR_BYTES[7:0])
                                        : BEAT_BYTES[7:0];
            wire       tx_has_tok_w     = (tx_tok_q8 >= {8'd0, win_beat_wbytes, 8'd0});
            wire       tx_has_tok_ar    = (tx_tok_q8 >= {8'd0, TLP_HDR_BYTES[7:0], 8'd0});

            wire [7:0] rq_head_wbytes   = rq_wbytes[rq_head];
            wire       rx_has_tok_r     = (rx_tok_q8 >= {8'd0, rq_head_wbytes, 8'd0});

            // Handshake assignments: Device AR -> AR_Q
            assign s_axi_arready = (arq_cnt < AR_Q_DEPTH[AR_PTR_W:0]) && tx_has_tok_ar;

            // Handshake assignments: AR_Q -> Host AR (strict PCIe ordering: wait for posted writes)
            wire all_writes_drained = (wq_cnt == '0) && (host_b_pending == 6'd0) && !win_aw_v;
            assign m_axi_arid    = arq_id[arq_head];
            assign m_axi_araddr  = arq_addr[arq_head];
            assign m_axi_arlen   = arq_len[arq_head];
            assign m_axi_arsize  = arq_size[arq_head];
            assign m_axi_arburst = arq_burst[arq_head];
            assign m_axi_arvalid = (arq_cnt != '0) && arq_mature && all_writes_drained;

            // Handshake assignments: Host R -> R_Q -> Device R
            assign m_axi_rready = (rq_cnt < R_Q_DEPTH[R_PTR_W:0]);

            assign s_axi_rid    = rq_id[rq_head];
            assign s_axi_rdata  = rq_data[rq_head];
            assign s_axi_rresp  = rq_resp[rq_head];
            assign s_axi_rlast  = rq_last[rq_head];
            assign s_axi_rvalid = (rq_cnt != '0) && rq_mature && rx_has_tok_r;

            // Handshake assignments: Device AW/W -> W_Q -> Posted B
            assign s_axi_awready = !win_aw_v && !sb_valid_q;
            assign s_axi_wready  = win_aw_v && (wq_cnt < W_Q_DEPTH[W_PTR_W:0]) && tx_has_tok_w;
            assign s_axi_bvalid  = sb_valid_q;
            assign s_axi_bid     = sb_id_q;
            assign s_axi_bresp   = 2'b00;

            // Handshake assignments: W_Q -> Host AW / W / B
            wire wq_can_issue = (wq_cnt != '0) && wq_mature;
            assign m_axi_awid    = wq_id[wq_head];
            assign m_axi_awaddr  = wq_addr[wq_head];
            assign m_axi_awlen   = wq_len[wq_head];
            assign m_axi_awsize  = wq_size[wq_head];
            assign m_axi_awburst = wq_burst[wq_head];
            assign m_axi_awvalid = wq_can_issue && wq_is_first[wq_head] && !host_w_aw_sent;

            assign m_axi_wdata   = wq_data[wq_head];
            assign m_axi_wstrb   = wq_strb[wq_head];
            assign m_axi_wlast   = wq_last[wq_head];
            assign m_axi_wvalid  = wq_can_issue && (!wq_is_first[wq_head] || host_w_aw_sent);
            assign m_axi_bready  = 1'b1;

            // MMIO Host Slave Write
            assign host_mmio_awready = !hm_aw_seen && !hm_b_valid_q && (mwq_cnt < 3'd4);
            assign host_mmio_wready  = !hm_w_seen  && !hm_b_valid_q && (mwq_cnt < 3'd4);
            assign host_mmio_bvalid  = hm_b_valid_q;
            assign host_mmio_bresp   = 2'b00;

            wire hm_wr_fire = (hm_aw_seen || host_mmio_awvalid)
                           && (hm_w_seen  || host_mmio_wvalid)
                           && !hm_b_valid_q && (mwq_cnt < 3'd4);

            // MMIO Device Master Write
            wire dm_wr_active = (mwq_cnt != 3'd0) && mwq_mature && !dm_b_wait;
            assign dev_mmio_awaddr  = mwq_addr[mwq_head];
            assign dev_mmio_awvalid = dm_wr_active && !dm_aw_done;
            assign dev_mmio_wdata   = mwq_data[mwq_head];
            assign dev_mmio_wstrb   = mwq_strb[mwq_head];
            assign dev_mmio_wvalid  = dm_wr_active && !dm_w_done;
            assign dev_mmio_bready  = dm_b_wait;

            // MMIO Read Path
            assign host_mmio_arready = (mr_state == MR_IDLE);
            assign dev_mmio_araddr   = mr_addr_q;
            assign dev_mmio_arvalid  = (mr_state == MR_DEV_AR);
            assign dev_mmio_rready   = (mr_state == MR_DEV_R);
            assign host_mmio_rdata   = mr_data_q;
            assign host_mmio_rresp   = mr_resp_q;
            assign host_mmio_rvalid  = (mr_state == MR_HOST_R);

            assign host_irq = host_irq_q;

            // Link busy indicator
            assign link_busy = (arq_cnt != '0) || (host_rd_inflight != 5'd0) || (rq_cnt != '0)
                            || win_aw_v || (wq_cnt != '0) || (host_b_pending != 6'd0)
                            || (mwq_cnt != 3'd0) || (mr_state != MR_IDLE);

            // Events
            wire ar_enq = s_axi_arvalid && s_axi_arready;
            wire ar_deq = m_axi_arvalid && m_axi_arready;
            wire r_enq  = m_axi_rvalid  && m_axi_rready;
            wire r_deq  = s_axi_rvalid  && s_axi_rready;
            wire w_enq  = s_axi_wvalid  && s_axi_wready;
            wire w_deq  = m_axi_wvalid  && m_axi_wready;
            wire host_b_fire = m_axi_bvalid && m_axi_bready;

            always_ff @(posedge clk) begin
                if (!rst_n) begin
                    cyc_cnt          <= 32'd0;
                    rx_tok_q8        <= MAX_TOK_Q8[23:0];
                    tx_tok_q8        <= MAX_TOK_Q8[23:0];

                    arq_head         <= '0;
                    arq_tail         <= '0;
                    arq_cnt          <= '0;
                    host_rd_inflight <= 5'd0;

                    rq_head          <= '0;
                    rq_tail          <= '0;
                    rq_cnt           <= '0;
                    r_tlp_beat_idx   <= 8'd0;

                    win_aw_v         <= 1'b0;
                    win_aw_id        <= '0;
                    win_aw_addr      <= '0;
                    win_aw_len       <= 8'd0;
                    win_aw_size      <= 3'd0;
                    win_aw_burst     <= 2'd0;
                    win_burst_first  <= 1'b0;
                    win_tlp_beat_idx <= 8'd0;
                    sb_valid_q       <= 1'b0;
                    sb_id_q          <= '0;

                    wq_head          <= '0;
                    wq_tail          <= '0;
                    wq_cnt           <= '0;
                    host_w_aw_sent   <= 1'b0;
                    host_b_pending   <= 6'd0;

                    hm_aw_seen       <= 1'b0;
                    hm_w_seen        <= 1'b0;
                    hm_aw_addr_q     <= 8'd0;
                    hm_w_data_q      <= 32'd0;
                    hm_w_strb_q      <= 4'd0;
                    hm_b_valid_q     <= 1'b0;

                    mwq_head         <= 2'd0;
                    mwq_tail         <= 2'd0;
                    mwq_cnt          <= 3'd0;
                    dm_aw_done       <= 1'b0;
                    dm_w_done        <= 1'b0;
                    dm_b_wait        <= 1'b0;

                    mr_state         <= MR_IDLE;
                    mr_addr_q        <= 8'd0;
                    mr_data_q        <= 32'd0;
                    mr_resp_q        <= 2'b00;
                    mr_rdy_q         <= 32'd0;

                    irq_pending_dly  <= 1'b0;
                    irq_rdy_q        <= 32'd0;
                    host_irq_q       <= 1'b0;

                    cnt_link_busy        <= 32'd0;
                    cnt_rd_wire_bytes    <= 32'd0;
                    cnt_wr_wire_bytes    <= 32'd0;
                    cnt_rd_payload_bytes <= 32'd0;
                    cnt_wr_payload_bytes <= 32'd0;
                    cnt_rd_tlps          <= 32'd0;
                    cnt_wr_tlps          <= 32'd0;
                    cnt_mmio_rd          <= 32'd0;
                    cnt_mmio_wr          <= 32'd0;
                end else begin
                    cyc_cnt <= cyc_cnt + 32'd1;

                    // Token bucket refill & debit (RX and TX independently — PCIe is full-duplex!)
                    rx_debit_v = r_deq ? {8'd0, rq_head_wbytes, 8'd0} : 24'd0;
                    tx_debit_v = (w_enq ? {8'd0, win_beat_wbytes, 8'd0} : 24'd0)
                               + (ar_enq ? {8'd0, TLP_HDR_BYTES[7:0], 8'd0} : 24'd0);

                    rx_next_v = (rx_tok_q8 > rx_debit_v) ? (rx_tok_q8 - rx_debit_v) : 24'd0;
                    rx_next_v = rx_next_v + BW_BYTES_PER_CYC_Q8[23:0];
                    if (rx_next_v > MAX_TOK_Q8[23:0]) rx_next_v = MAX_TOK_Q8[23:0];
                    rx_tok_q8 <= rx_next_v;

                    tx_next_v = (tx_tok_q8 > tx_debit_v) ? (tx_tok_q8 - tx_debit_v) : 24'd0;
                    tx_next_v = tx_next_v + BW_BYTES_PER_CYC_Q8[23:0];
                    if (tx_next_v > MAX_TOK_Q8[23:0]) tx_next_v = MAX_TOK_Q8[23:0];
                    tx_tok_q8 <= tx_next_v;

                    // 1. AR_Q updates
                    if (ar_enq) begin
                        arq_id[arq_tail]    <= s_axi_arid;
                        arq_addr[arq_tail]  <= s_axi_araddr;
                        arq_len[arq_tail]   <= s_axi_arlen;
                        arq_size[arq_tail]  <= s_axi_arsize;
                        arq_burst[arq_tail] <= s_axi_arburst;
                        arq_rdy[arq_tail]   <= cyc_cnt + ONEWAY_LAT_CYC[31:0];
                        arq_tail            <= arq_tail + 1'b1;
                    end
                    if (ar_deq) begin
                        arq_head <= arq_head + 1'b1;
                    end
                    arq_cnt <= arq_cnt + {{AR_PTR_W{1'b0}}, ar_enq} - {{AR_PTR_W{1'b0}}, ar_deq};

                    host_rd_inflight <= host_rd_inflight
                                      + {4'd0, ar_deq}
                                      - {4'd0, (r_enq && m_axi_rlast)};

                    // 2. R_Q updates
                    if (r_enq) begin
                        is_cpl_start_v = (r_tlp_beat_idx == 8'd0);
                        rq_id[rq_tail]     <= m_axi_rid;
                        rq_data[rq_tail]   <= m_axi_rdata;
                        rq_resp[rq_tail]   <= m_axi_rresp;
                        rq_last[rq_tail]   <= m_axi_rlast;
                        rq_rdy[rq_tail]    <= cyc_cnt + ONEWAY_LAT_CYC[31:0];
                        rq_wbytes[rq_tail] <= is_cpl_start_v
                                            ? (BEAT_BYTES[7:0] + TLP_HDR_BYTES[7:0])
                                            : BEAT_BYTES[7:0];
                        rq_tail            <= rq_tail + 1'b1;

                        if (m_axi_rlast || (r_tlp_beat_idx + 8'd1 >= MPS_BEATS[7:0]))
                            r_tlp_beat_idx <= 8'd0;
                        else
                            r_tlp_beat_idx <= r_tlp_beat_idx + 8'd1;
                    end
                    if (r_deq) begin
                        rq_head <= rq_head + 1'b1;
                    end
                    rq_cnt <= rq_cnt + {{R_PTR_W{1'b0}}, r_enq} - {{R_PTR_W{1'b0}}, r_deq};

                    // 3. Posted Write Path
                    if (sb_valid_q && s_axi_bready) begin
                        sb_valid_q <= 1'b0;
                    end
                    if (s_axi_awvalid && s_axi_awready) begin
                        win_aw_v         <= 1'b1;
                        win_aw_id        <= s_axi_awid;
                        win_aw_addr      <= s_axi_awaddr;
                        win_aw_len       <= s_axi_awlen;
                        win_aw_size      <= s_axi_awsize;
                        win_aw_burst     <= s_axi_awburst;
                        win_burst_first  <= 1'b1;
                        win_tlp_beat_idx <= 8'd0;
                    end
                    if (w_enq) begin
                        wq_is_first[wq_tail] <= win_burst_first;
                        win_burst_first      <= 1'b0;
                        wq_id[wq_tail]       <= win_aw_id;
                        wq_addr[wq_tail]     <= win_aw_addr;
                        wq_len[wq_tail]      <= win_aw_len;
                        wq_size[wq_tail]     <= win_aw_size;
                        wq_burst[wq_tail]    <= win_aw_burst;
                        wq_data[wq_tail]     <= s_axi_wdata;
                        wq_strb[wq_tail]     <= s_axi_wstrb;
                        wq_last[wq_tail]     <= s_axi_wlast;
                        wq_rdy[wq_tail]      <= cyc_cnt + ONEWAY_LAT_CYC[31:0];
                        wq_tail              <= wq_tail + 1'b1;

                        if (s_axi_wlast) begin
                            win_aw_v         <= 1'b0;
                            win_tlp_beat_idx <= 8'd0;
                            // Posted write: immediately ack device B channel
                            sb_valid_q       <= 1'b1;
                            sb_id_q          <= win_aw_id;
                        end else if (win_tlp_beat_idx + 8'd1 >= MPS_BEATS[7:0]) begin
                            win_tlp_beat_idx <= 8'd0;
                        end else begin
                            win_tlp_beat_idx <= win_tlp_beat_idx + 8'd1;
                        end
                    end

                    // Wait: distinguish burst first beat vs subsequent MPS TLP boundary!
                    // Note: wq_is_first must ONLY be 1 on beat 0 of the AXI burst (not beat MPS_BEATS).
                    // Because our NPU DMA issues <= 3 beats and bulk DMA issues <= 16 beats (<= MPS 256B),
                    // track a dedicated burst-first flag cleanly:
                    if (m_axi_awvalid && m_axi_awready) begin
                        host_w_aw_sent <= 1'b1;
                    end
                    if (w_deq) begin
                        wq_head <= wq_head + 1'b1;
                        if (m_axi_wlast) begin
                            host_w_aw_sent <= 1'b0;
                        end
                    end
                    wq_cnt <= wq_cnt + {{W_PTR_W{1'b0}}, w_enq} - {{W_PTR_W{1'b0}}, w_deq};

                    host_b_pending <= host_b_pending
                                    + {5'd0, (m_axi_awvalid && m_axi_awready)}
                                    - {5'd0, host_b_fire};

                    // 4. MMIO Write Path (Posted)
                    if (hm_b_valid_q && host_mmio_bready) begin
                        hm_b_valid_q <= 1'b0;
                    end
                    if (hm_wr_fire) begin
                        hm_aw_seen        <= 1'b0;
                        hm_w_seen         <= 1'b0;
                        hm_b_valid_q      <= 1'b1;
                        mwq_addr[mwq_tail]<= hm_aw_seen ? hm_aw_addr_q : host_mmio_awaddr;
                        mwq_data[mwq_tail]<= hm_w_seen  ? hm_w_data_q  : host_mmio_wdata;
                        mwq_strb[mwq_tail]<= hm_w_seen  ? hm_w_strb_q  : host_mmio_wstrb;
                        mwq_rdy[mwq_tail] <= cyc_cnt + ONEWAY_LAT_CYC[31:0];
                        mwq_tail          <= mwq_tail + 2'd1;
                    end else begin
                        if (host_mmio_awvalid && host_mmio_awready) begin
                            hm_aw_seen   <= 1'b1;
                            hm_aw_addr_q <= host_mmio_awaddr;
                        end
                        if (host_mmio_wvalid && host_mmio_wready) begin
                            hm_w_seen   <= 1'b1;
                            hm_w_data_q <= host_mmio_wdata;
                            hm_w_strb_q <= host_mmio_wstrb;
                        end
                    end

                    mwq_deq_v = 1'b0;
                    if (dm_wr_active) begin
                        aw_now_v = dm_aw_done || (dev_mmio_awvalid && dev_mmio_awready);
                        w_now_v  = dm_w_done  || (dev_mmio_wvalid  && dev_mmio_wready);
                        dm_aw_done <= aw_now_v;
                        dm_w_done  <= w_now_v;
                        if (aw_now_v && w_now_v) begin
                            dm_b_wait  <= 1'b1;
                            dm_aw_done <= 1'b0;
                            dm_w_done  <= 1'b0;
                        end
                    end else if (dm_b_wait && dev_mmio_bvalid) begin
                        dm_b_wait <= 1'b0;
                        mwq_head  <= mwq_head + 2'd1;
                        mwq_deq_v  = 1'b1;
                    end
                    mwq_cnt <= mwq_cnt + {2'd0, hm_wr_fire} - {2'd0, mwq_deq_v};

                    // 5. MMIO Read Path (Non-Posted: 2*L)
                    case (mr_state)
                        MR_IDLE: begin
                            if (host_mmio_arvalid && host_mmio_arready) begin
                                mr_addr_q <= host_mmio_araddr;
                                mr_rdy_q  <= cyc_cnt + ONEWAY_LAT_CYC[31:0];
                                mr_state  <= MR_WAIT_REQ;
                            end
                        end
                        MR_WAIT_REQ: begin
                            // Wait for 1*L AND older posted MMIO writes to flush
                            if (mr_mature && (mwq_cnt == 3'd0) && !dm_b_wait) begin
                                mr_state <= MR_DEV_AR;
                            end
                        end
                        MR_DEV_AR: begin
                            if (dev_mmio_arvalid && dev_mmio_arready) begin
                                mr_state <= MR_DEV_R;
                            end
                        end
                        MR_DEV_R: begin
                            if (dev_mmio_rvalid && dev_mmio_rready) begin
                                mr_data_q <= dev_mmio_rdata;
                                mr_resp_q <= dev_mmio_rresp;
                                mr_rdy_q  <= cyc_cnt + ONEWAY_LAT_CYC[31:0];
                                mr_state  <= MR_WAIT_CPL;
                            end
                        end
                        MR_WAIT_CPL: begin
                            if (mr_mature) begin
                                mr_state <= MR_HOST_R;
                            end
                        end
                        MR_HOST_R: begin
                            if (host_mmio_rvalid && host_mmio_rready) begin
                                mr_state <= MR_IDLE;
                            end
                        end
                        default: mr_state <= MR_IDLE;
                    endcase

                    // 6. MSI IRQ delay (1*L propagation)
                    if (!dev_irq) begin
                        irq_pending_dly <= 1'b0;
                        host_irq_q      <= 1'b0;
                    end else if (!host_irq_q && !irq_pending_dly) begin
                        irq_pending_dly <= 1'b1;
                        irq_rdy_q       <= cyc_cnt + ONEWAY_LAT_CYC[31:0];
                    end else if (irq_pending_dly && irq_mature) begin
                        irq_pending_dly <= 1'b0;
                        host_irq_q      <= 1'b1;
                    end

                    // 7. Hardware Telemetry Counters
                    if (cnt_reset) begin
                        cnt_link_busy        <= 32'd0;
                        cnt_rd_wire_bytes    <= 32'd0;
                        cnt_wr_wire_bytes    <= 32'd0;
                        cnt_rd_payload_bytes <= 32'd0;
                        cnt_wr_payload_bytes <= 32'd0;
                        cnt_rd_tlps          <= 32'd0;
                        cnt_wr_tlps          <= 32'd0;
                        cnt_mmio_rd          <= 32'd0;
                        cnt_mmio_wr          <= 32'd0;
                    end else begin
                        if (link_busy) cnt_link_busy <= cnt_link_busy + 32'd1;
                        if (r_deq) begin
                            cnt_rd_wire_bytes    <= cnt_rd_wire_bytes + {24'd0, rq_head_wbytes};
                            cnt_rd_payload_bytes <= cnt_rd_payload_bytes + BEAT_BYTES[31:0];
                            if (rq_head_wbytes > BEAT_BYTES[7:0])
                                cnt_rd_tlps <= cnt_rd_tlps + 32'd1;
                        end
                        if (w_enq || ar_enq) begin
                            cnt_wr_wire_bytes <= cnt_wr_wire_bytes
                                               + (w_enq  ? {24'd0, win_beat_wbytes} : 32'd0)
                                               + (ar_enq ? TLP_HDR_BYTES[31:0]      : 32'd0);
                        end
                        if (w_enq) begin
                            cnt_wr_payload_bytes <= cnt_wr_payload_bytes + BEAT_BYTES[31:0];
                            if (win_is_tlp_start)
                                cnt_wr_tlps <= cnt_wr_tlps + 32'd1;
                        end
                        if (host_mmio_arvalid && host_mmio_arready)
                            cnt_mmio_rd <= cnt_mmio_rd + 32'd1;
                        if (hm_wr_fire)
                            cnt_mmio_wr <= cnt_mmio_wr + 32'd1;
                    end
                end
            end
        end
    endgenerate

endmodule

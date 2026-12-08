#!/usr/bin/env python3
"""End-to-end instruction-stream verification of npu_top.sv vs model/npu_golden.py.

Drives identical (funct7, rs1, rs2) command streams into BOTH:
  1. model/npu_golden.py (NpuGoldenModel)
  2. hw/npu/rtl/npu_top.sv connected to a 128-bit AXI4 Slave DRAM model in Icarus Verilog

Tests:
  1. Tiled 16x16 WS matmul + K-accumulation + bias + double-buffered bank overlap +
     both raw int32 (read_full_acc_row) and compat ReLU int8 mvout
  2. TFLite 32x31-bit integer requantization (ext_config_requant) + unaligned DRAM mvout
  3. Full DRAM-to-DRAM 8-lane Depthwise Conv (3x3 stride 1 & stride 2) + bias accumulate +
     integer requant + performance counter readback (funct7 = 0x7E)
"""

from __future__ import annotations

import pathlib
import random
import subprocess
import sys
import tempfile
from typing import List, Tuple

REPO = pathlib.Path(__file__).resolve().parents[3]
RTL = REPO / "hw" / "npu" / "rtl"
sys.path.insert(0, str(REPO / "model"))

from npu_golden import (  # noqa: E402
    ACT_NONE,
    ACT_RELU,
    ACT_RELU6,
    DATAFLOW_WS,
    FP32_ONE,
    FUNCT_COUNTER,
    FUNCT_FLUSH,
    GARBAGE_ADDR,
    LocalAddr,
    NpuGoldenModel,
    encode_compute,
    encode_config_ex,
    encode_config_ld,
    encode_config_st,
    encode_ext_config_dw,
    encode_ext_config_requant,
    encode_ext_exec_dw,
    encode_mvin,
    encode_mvout,
    encode_preload,
)

ALL_RTL = [
    RTL / "npu_pe_ws.sv",
    RTL / "npu_systolic_array.sv",
    RTL / "npu_requant.sv",
    RTL / "npu_dw_engine.sv",
    RTL / "npu_sram_sdp.sv",
    RTL / "npu_mem_subsys.sv",
    RTL / "npu_rob.sv",
    RTL / "npu_exec_ctrl.sv",
    RTL / "npu_dma_axi.sv",
    RTL / "npu_top.sv",
]

DRAM_BASE = 0x80000000
DRAM_SIZE = 64 * 1024  # 64 KB test DRAM


def run_top_sim(
    name: str,
    init_dram: bytearray,
    program: List[Tuple[int, int, int]],
    check_regions: List[Tuple[int, int, bytes]],
    read_counters: bool = False,
) -> str:
    with tempfile.TemporaryDirectory(prefix=f"npu_top_{name}_") as td:
        tdp = pathlib.Path(td)
        dram_hex = tdp / "dram_init.hex"
        # Dump 64KB byte-addressed hex for $readmemh
        dram_hex.write_text("\n".join(f"{b:02x}" for b in init_dram) + "\n")

        cmd_lines: List[str] = []
        for idx, (f, r1, r2) in enumerate(program):
            cmd_lines.append(f"        issue_cmd(7'h{f:02x}, 64'h{r1:016x}, 64'h{r2:016x}, 5'd0, 1'b0);")

        counter_code = ""
        if read_counters:
            counter_code = f"""
        // Snapshot & read all 8 performance counters via funct7=0x7E
        issue_cmd(7'h7E, 64'h0000_0000_0000_0002, 64'd0, 5'd0, 1'b0);
        for (int ci = 0; ci < 8; ci++) begin
            issue_cmd(7'h7E, {{57'd0, ci[2:0], 4'd0}}, 64'd0, ci[4:0], 1'b1);
            wait_resp(cnt_vals[ci]);
        end
        $display("COUNTERS[{name}]: busy=%0d sys=%0d dw=%0d ld=%0d st=%0d ovl=%0d rdB=%0d wrB=%0d",
                 cnt_vals[0], cnt_vals[1], cnt_vals[2], cnt_vals[3],
                 cnt_vals[4], cnt_vals[5], cnt_vals[6], cnt_vals[7]);
        if (cnt_vals[0] == 0 || cnt_vals[6] == 0 || cnt_vals[7] == 0) begin
            $display("FAIL counters zero!");
            errs++;
        end
"""

        check_lines: List[str] = []
        for r_idx, (addr, length, expected) in enumerate(check_regions):
            off = addr - DRAM_BASE
            exp_hex = tdp / f"exp_{r_idx}.hex"
            exp_hex.write_text("\n".join(f"{b:02x}" for b in expected) + "\n")
            check_lines.append(f"""        begin
            logic [7:0] exp_mem_{r_idx} [0:{length-1}];
            $readmemh("{exp_hex}", exp_mem_{r_idx});
            for (int k = 0; k < {length}; k++) begin
                if (dram[{off} + k] !== exp_mem_{r_idx}[k]) begin
                    if (errs < 16)
                        $display("FAIL {name} region {r_idx} off=%0d (addr=0x%08x): got=0x%02x exp=0x%02x",
                                 k, 32'h{addr:08x} + k, dram[{off} + k], exp_mem_{r_idx}[k]);
                    errs++;
                end
            end
        end""")

        tb = f"""
`timescale 1ns/1ps
module tb_npu_top;
    localparam int DRAM_BYTES = {DRAM_SIZE};
    localparam logic [31:0] DRAM_BASE = 32'h{DRAM_BASE:08x};

    logic clk = 0;
    always #5 clk = ~clk;

    logic        rst_n = 0;
    logic        cmd_valid = 0;
    logic        cmd_ready;
    logic [6:0]  cmd_funct = '0;
    logic [63:0] cmd_rs1 = '0;
    logic [63:0] cmd_rs2 = '0;
    logic [4:0]  cmd_rd = '0;
    logic        cmd_xd = 0;

    logic        resp_valid;
    logic        resp_ready = 1;
    logic [4:0]  resp_rd;
    logic [63:0] resp_data;
    logic        busy;
    logic        interrupt;

    // AXI4 Master signals
    logic [3:0]   m_axi_arid, m_axi_rid, m_axi_awid, m_axi_bid;
    logic [31:0]  m_axi_araddr, m_axi_awaddr;
    logic [7:0]   m_axi_arlen, m_axi_awlen;
    logic [2:0]   m_axi_arsize, m_axi_awsize;
    logic [1:0]   m_axi_arburst, m_axi_awburst;
    logic         m_axi_arvalid, m_axi_arready;
    logic [127:0] m_axi_rdata, m_axi_wdata;
    logic [15:0]  m_axi_wstrb;
    logic [1:0]   m_axi_rresp, m_axi_bresp;
    logic         m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic         m_axi_awvalid, m_axi_awready;
    logic         m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic         m_axi_bvalid, m_axi_bready;

    npu_top dut (.*);

    // -------------------------------------------------------------------------
    // 128-bit AXI4 Slave DRAM Model (byte-addressed, supports INCR bursts + WSTRB)
    // -------------------------------------------------------------------------
    logic [7:0] dram [0:DRAM_BYTES-1];

    // Read channel FSM (registered rdata avoids Icarus always_comb sensitivity over 64KB dram[])
    logic        r_active = 0;
    logic [31:0] r_addr = 0;
    logic [7:0]  r_rem = 0;
    logic [3:0]  r_id = 0;
    logic [127:0] r_data_q = 0;
    assign m_axi_arready = !r_active;
    assign m_axi_rvalid  = r_active;
    assign m_axi_rid     = r_id;
    assign m_axi_rdata   = r_data_q;
    assign m_axi_rresp   = 2'b00;
    assign m_axi_rlast   = r_active && (r_rem == 8'd0);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            r_active <= 0;
            r_addr   <= 0;
            r_rem    <= 0;
            r_id     <= 0;
            r_data_q <= 0;
        end else begin
            if (!r_active && m_axi_arvalid) begin
                logic [31:0] off0;
                off0     = m_axi_araddr - DRAM_BASE;
                r_active <= 1;
                r_addr   <= m_axi_araddr;
                r_rem    <= m_axi_arlen;
                r_id     <= m_axi_arid;
                for (int b = 0; b < 16; b++) begin
                    r_data_q[b*8 +: 8] <= (off0 + b < DRAM_BYTES) ? dram[off0 + b] : 8'h00;
                end
            end else if (r_active && m_axi_rready) begin
                if (r_rem == 8'd0) begin
                    r_active <= 0;
                end else begin
                    logic [31:0] offn;
                    offn   = (r_addr + 32'd16) - DRAM_BASE;
                    r_rem  <= r_rem - 8'd1;
                    r_addr <= r_addr + 32'd16;
                    for (int b = 0; b < 16; b++) begin
                        r_data_q[b*8 +: 8] <= (offn + b < DRAM_BYTES) ? dram[offn + b] : 8'h00;
                    end
                end
            end
        end
    end

    // Write channel FSM
    logic        w_active = 0;
    logic        b_pend = 0;
    logic [31:0] w_addr = 0;
    logic [3:0]  w_id = 0;
    assign m_axi_awready = !w_active && !b_pend;
    assign m_axi_wready  = w_active;
    assign m_axi_bvalid  = b_pend;
    assign m_axi_bid     = w_id;
    assign m_axi_bresp   = 2'b00;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            w_active <= 0;
            b_pend   <= 0;
            w_addr   <= 0;
            w_id     <= 0;
        end else begin
            if (!w_active && !b_pend && m_axi_awvalid) begin
                w_active <= 1;
                w_addr   <= m_axi_awaddr;
                w_id     <= m_axi_awid;
            end else if (w_active && m_axi_wvalid) begin
                logic [31:0] off;
                off = w_addr - DRAM_BASE;
                for (int b = 0; b < 16; b++) begin
                    if (m_axi_wstrb[b] && (off + b < DRAM_BYTES)) begin
                        dram[off + b] <= m_axi_wdata[b*8 +: 8];
                    end
                end
                if (m_axi_wlast) begin
                    w_active <= 0;
                    b_pend   <= 1;
                end else begin
                    w_addr <= w_addr + 32'd16;
                end
            end else if (b_pend && m_axi_bready) begin
                b_pend <= 0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Command driver helpers
    // -------------------------------------------------------------------------
    task automatic issue_cmd(
        input logic [6:0]  f,
        input logic [63:0] r1,
        input logic [63:0] r2,
        input logic [4:0]  rd,
        input logic        xd
    );
        int t;
        begin
            t = 0;
            @(negedge clk);
            cmd_valid = 1;
            cmd_funct = f;
            cmd_rs1   = r1;
            cmd_rs2   = r2;
            cmd_rd    = rd;
            cmd_xd    = xd;
            @(posedge clk);
            while (!cmd_ready && t < 3000) begin
                @(posedge clk);
                t++;
            end
            if (!cmd_ready) begin
                $display("FAIL {name}: TIMEOUT in issue_cmd f=0x%02x busy=%b ld_st=%0d st_st=%0d ex_st=%0d ld_cnt=%0d ex_cnt=%0d st_cnt=%0d act=%b%b%b blk=%b%b%b",
                         f, busy, dut.u_dma.ld_state, dut.u_dma.fe_state, dut.u_exec.state,
                         dut.u_rob.ld_cnt, dut.u_rob.ex_cnt, dut.u_rob.st_cnt,
                         dut.u_rob.ld_act_v, dut.u_rob.ex_act_v, dut.u_rob.st_act_v,
                         dut.u_rob.ld_blocked, dut.u_rob.ex_blocked, dut.u_rob.st_blocked);
                $finish;
            end
            @(negedge clk);
            cmd_valid = 0;
        end
    endtask

    task automatic wait_resp(output logic [31:0] val);
        int t;
        begin
            t = 0;
            while (!resp_valid && t < 1000) begin
                @(negedge clk);
                t++;
            end
            if (!resp_valid) begin
                $display("FAIL {name}: TIMEOUT in wait_resp");
                $finish;
            end
            val = resp_data[31:0];
            @(posedge clk);
        end
    endtask

    int errs = 0;
    int wait_cyc = 0;
    logic [31:0] cnt_vals [0:7];

    initial begin
        $readmemh("{dram_hex}", dram);
        repeat (5) @(negedge clk);
        rst_n = 1;
{chr(10).join(cmd_lines)}
        // Wait for NPU to become completely idle
        @(posedge clk);
        while (busy && wait_cyc < 5000) begin
            @(posedge clk);
            wait_cyc++;
        end
        if (busy) begin
            $display("FAIL {name}: TIMEOUT while busy! ld_st=%0d st_st=%0d ex_st=%0d ld_cnt=%0d ex_cnt=%0d st_cnt=%0d act=%b%b%b blk=%b%b%b",
                     dut.u_dma.ld_state, dut.u_dma.fe_state, dut.u_exec.state,
                     dut.u_rob.ld_cnt, dut.u_rob.ex_cnt, dut.u_rob.st_cnt,
                     dut.u_rob.ld_act_v, dut.u_rob.ex_act_v, dut.u_rob.st_act_v,
                     dut.u_rob.ld_blocked, dut.u_rob.ex_blocked, dut.u_rob.st_blocked);
            $finish;
        end
{counter_code}
{chr(10).join(check_lines)}
        if (errs != 0) begin
            $display("FAIL {name}: total errs=%0d", errs);
            $finish;
        end
        $display("PASS {name}: bit-exact match with NpuGoldenModel (drain=%0d cyc)", wait_cyc);
        $finish;
    end
endmodule
"""
        tb_path = tdp / f"tb_{name}.sv"
        vvp_path = tdp / f"tb_{name}.vvp"
        tb_path.write_text(tb)
        cmd = ["iverilog", "-g2012", "-o", str(vvp_path), *[str(f) for f in ALL_RTL], str(tb_path)]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"[{name}] iverilog failed:\n{res.stdout}\n{res.stderr}")
        sim = subprocess.run(["vvp", str(vvp_path)], capture_output=True, text=True, timeout=20)
        if sim.returncode != 0 or "FAIL" in sim.stdout or "PASS" not in sim.stdout:
            raise RuntimeError(f"[{name}] sim failed:\n{sim.stdout}\n{sim.stderr}")
        return sim.stdout.strip()


def test_tiled_matmul_16x16_and_overlap() -> None:
    rng = random.Random(101)
    dim = 8
    m_sz, k_sz, n_sz = 16, 16, 16

    a = [[rng.randint(-15, 15) for _ in range(k_sz)] for _ in range(m_sz)]
    b = [[rng.randint(-15, 15) for _ in range(n_sz)] for _ in range(k_sz)]
    bias = [[rng.randint(-40, 40) for _ in range(n_sz)] for _ in range(m_sz)]

    gm = NpuGoldenModel(dim=dim, dram_size=DRAM_SIZE, dram_base=DRAM_BASE)
    addr_a = DRAM_BASE + 0x0000
    addr_b = DRAM_BASE + 0x0400
    addr_bias = DRAM_BASE + 0x0800
    addr_out_i32 = DRAM_BASE + 0x1000
    addr_out_i8 = DRAM_BASE + 0x2000

    gm.write_dram_i8(addr_a, [v for row in a for v in row])
    gm.write_dram_i8(addr_b, [v for row in b for v in row])
    gm.write_dram_i32(addr_bias, [v for row in bias for v in row])
    init_dram = bytearray(gm.dram)

    # Program: 2x2x2 tiled matmul with double-buffering across SPAD banks 0/1/2/3 & ACC banks 0/1
    prog: List[Tuple[int, int, int]] = [
        encode_config_ex(dataflow=DATAFLOW_WS, activation=ACT_NONE, in_shift=0, acc_scale_bits=FP32_ONE),
        encode_config_ld(dram_stride=k_sz, ld_id=0),         # A stride = 16 B
        encode_config_ld(dram_stride=n_sz, ld_id=1),         # B stride = 16 B
        encode_config_ld(dram_stride=n_sz * 4, ld_id=2),     # Bias stride = 64 B
    ]

    for ti in range(2):
        for tj in range(2):
            acc_bank_base = (ti * 2 + tj) % 2 * 512 + (ti * 2 + tj) * 16
            acc_ovw = LocalAddr(addr=acc_bank_base, is_acc_addr=True, accumulate=False).encode()
            acc_acc = LocalAddr(addr=acc_bank_base, is_acc_addr=True, accumulate=True).encode()
            acc_full = LocalAddr(addr=acc_bank_base, is_acc_addr=True, read_full_acc_row=True).encode()

            # Load bias tile into ACC
            bias_tile_addr = addr_bias + (ti * dim * n_sz + tj * dim) * 4
            prog.append(encode_mvin(bias_tile_addr, acc_ovw, dim, dim, ld_id=2))

            for tk in range(2):
                # Alternate SPAD banks (0/1 for A, 2/3 for B) to exercise ROB bank-level overlap
                sp_a = LocalAddr(addr=(tk % 2) * 2048 + ti * 16).encode()
                sp_b = LocalAddr(addr=(2 + (tk % 2)) * 2048 + tj * 16).encode()
                a_tile_addr = addr_a + ti * dim * k_sz + tk * dim
                b_tile_addr = addr_b + tk * dim * n_sz + tj * dim

                prog.append(encode_mvin(a_tile_addr, sp_a, dim, dim, ld_id=0))
                prog.append(encode_mvin(b_tile_addr, sp_b, dim, dim, ld_id=1))
                prog.append(encode_preload(sp_b, acc_acc, dim, dim, dim, dim))
                prog.append(encode_compute(sp_a, GARBAGE_ADDR, dim, dim, dim, dim, preloaded=True))

            # Store full int32 and compat ReLU int8
            out32_tile = addr_out_i32 + (ti * dim * n_sz + tj * dim) * 4
            out8_tile = addr_out_i8 + ti * dim * n_sz + tj * dim
            prog.append(encode_config_st(dram_stride=n_sz * 4, activation=ACT_NONE, acc_scale_bits=FP32_ONE))
            prog.append(encode_mvout(out32_tile, acc_full, dim, dim))
            prog.append(encode_config_st(dram_stride=n_sz, activation=ACT_RELU, acc_scale_bits=FP32_ONE))
            prog.append(encode_mvout(out8_tile, acc_ovw, dim, dim))

    prog.append((FUNCT_FLUSH, 0, 0))
    gm.run(prog)

    regions = [
        (addr_out_i32, m_sz * n_sz * 4, bytes(gm.dram[addr_out_i32 - DRAM_BASE : addr_out_i32 - DRAM_BASE + m_sz * n_sz * 4])),
        (addr_out_i8, m_sz * n_sz, bytes(gm.dram[addr_out_i8 - DRAM_BASE : addr_out_i8 - DRAM_BASE + m_sz * n_sz])),
    ]
    print(run_top_sim("tiled_matmul_16x16", init_dram, prog, regions, read_counters=True))


def test_tflite_requant_unaligned() -> None:
    rng = random.Random(202)
    dim = 8
    a = [[rng.randint(-100, 100) for _ in range(dim)] for _ in range(dim)]
    b = [[rng.randint(-80, 80) for _ in range(dim)] for _ in range(dim)]

    gm = NpuGoldenModel(dim=dim, dram_size=DRAM_SIZE, dram_base=DRAM_BASE)
    addr_a = DRAM_BASE + 0x0003   # intentionally unaligned (+3)
    addr_b = DRAM_BASE + 0x0107   # intentionally unaligned (+7)
    addr_out = DRAM_BASE + 0x2005 # intentionally unaligned (+5)

    gm.write_dram_i8(addr_a, [v for row in a for v in row])
    gm.write_dram_i8(addr_b, [v for row in b for v in row])
    init_dram = bytearray(gm.dram)

    sp_a = LocalAddr(addr=0).encode()
    sp_b = LocalAddr(addr=2048).encode()
    acc_c = LocalAddr(addr=0, is_acc_addr=True, accumulate=False).encode()

    prog = [
        encode_config_ex(dataflow=DATAFLOW_WS),
        encode_config_ld(dram_stride=dim, ld_id=0),
        encode_mvin(addr_a, sp_a, dim, dim, ld_id=0),
        encode_mvin(addr_b, sp_b, dim, dim, ld_id=0),
        encode_preload(sp_b, acc_c, dim, dim, dim, dim),
        encode_compute(sp_a, GARBAGE_ADDR, dim, dim, dim, dim, preloaded=True),
        encode_ext_config_requant(enable=True, mult=0x5A827999, rshift=7, out_zp=-12, activation=ACT_RELU6),
        encode_config_st(dram_stride=dim),
        encode_mvout(addr_out, acc_c, dim, dim),
        (FUNCT_FLUSH, 0, 0),
    ]
    gm.run(prog)

    exp = bytes(gm.dram[addr_out - DRAM_BASE : addr_out - DRAM_BASE + dim * dim])
    print(run_top_sim("tflite_requant_unaligned", init_dram, prog, [(addr_out, dim * dim, exp)]))


def test_dwconv_end_to_end() -> None:
    rng = random.Random(303)
    dim = 8
    for stride in (1, 2):
        in_h, in_w, kh, kw = 7, 7, 3, 3
        out_h = (in_h - kh) // stride + 1
        out_w = (in_w - kw) // stride + 1
        out_pix = out_h * out_w

        inp = [rng.randint(-40, 40) for _ in range(in_h * in_w * dim)]
        wt = [rng.randint(-30, 30) for _ in range(kh * kw * dim)]
        bias = [rng.randint(-200, 200) for _ in range(dim)]

        gm = NpuGoldenModel(dim=dim, dram_size=DRAM_SIZE, dram_base=DRAM_BASE)
        addr_in = DRAM_BASE + 0x0000
        addr_wt = DRAM_BASE + 0x0800
        addr_bias = DRAM_BASE + 0x0C00
        addr_out = DRAM_BASE + 0x3000

        gm.write_dram_i8(addr_in, inp)
        gm.write_dram_i8(addr_wt, wt)
        # Replicate 8-ch bias across out_pix rows in DRAM for clean mvin into ACC
        gm.write_dram_i32(addr_bias, bias * out_pix)
        init_dram = bytearray(gm.dram)

        sp_in_base = 0
        sp_wt_base = 2048  # separate bank
        acc_out_base = 0

        prog: List[Tuple[int, int, int]] = [
            encode_config_ld(dram_stride=dim, ld_id=0),
            encode_config_ld(dram_stride=dim * 4, ld_id=1),
        ]
        # mvin NHWC input pixels in chunks of 8 rows (max 15 rows per mvin)
        in_pix = in_h * in_w
        for off in range(0, in_pix, 8):
            chunk = min(8, in_pix - off)
            prog.append(encode_mvin(addr_in + off * dim, LocalAddr(addr=sp_in_base + off).encode(), dim, chunk, ld_id=0))
        # mvin 9 weight rows
        prog.append(encode_mvin(addr_wt, LocalAddr(addr=sp_wt_base).encode(), dim, kh * kw, ld_id=0))
        # mvin bias rows into ACC
        for off in range(0, out_pix, 8):
            chunk = min(8, out_pix - off)
            prog.append(encode_mvin(
                addr_bias + off * dim * 4,
                LocalAddr(addr=acc_out_base + off, is_acc_addr=True, accumulate=False).encode(),
                dim, chunk, ld_id=1,
            ))

        # Run 8-lane DW conv with accumulate=1 (adds onto bias!)
        prog.append(encode_ext_config_dw(kh, kw, stride, in_w, out_w, in_w, out_w))
        prog.append(encode_ext_exec_dw(
            LocalAddr(addr=sp_in_base).encode(),
            LocalAddr(addr=sp_wt_base).encode(),
            LocalAddr(addr=acc_out_base, is_acc_addr=True, accumulate=True).encode(),
            out_h,
            out_w,
        ))
        # TFLite integer requant + ReLU -> mvout to DRAM
        prog.append(encode_ext_config_requant(enable=True, mult=0x66666666, rshift=6, out_zp=-5, activation=ACT_RELU))
        prog.append(encode_config_st(dram_stride=dim))
        for off in range(0, out_pix, 8):
            chunk = min(8, out_pix - off)
            prog.append(encode_mvout(
                addr_out + off * dim,
                LocalAddr(addr=acc_out_base + off, is_acc_addr=True).encode(),
                dim, chunk,
            ))
        prog.append((FUNCT_FLUSH, 0, 0))
        gm.run(prog)

        exp = bytes(gm.dram[addr_out - DRAM_BASE : addr_out - DRAM_BASE + out_pix * dim])
        print(run_top_sim(f"dwconv_3x3_s{stride}_e2e", init_dram, prog, [(addr_out, out_pix * dim, exp)], read_counters=True))


def test_ext_stream_ws_v02() -> None:
    """v0.2 zero-bubble 2D WS streaming + stride=0 bias reuse + 48B line-cache + pipelined store."""
    rng = random.Random(2026)
    dim = 8
    out_r, out_c, in_ch, out_ch = 6, 8, 8, 16
    in_r, in_c = out_r + 2, out_c + 2  # pre-padded 8x10x8 input
    inp = [rng.randint(-12, 12) for _ in range(in_r * in_c * in_ch)]
    wt = [rng.randint(-8, 8) for _ in range(3 * 3 * in_ch * out_ch)]
    bias = [rng.randint(-80, 80) for _ in range(out_ch)]

    addr_in = DRAM_BASE + 0x0100
    addr_wt = DRAM_BASE + 0x2000
    addr_b = DRAM_BASE + 0x3000
    addr_out = DRAM_BASE + 0x4000

    gm = NpuGoldenModel(dim=dim, dram_base=DRAM_BASE, dram_size=65536)
    gm.write_dram_i8(addr_in, inp)
    gm.write_dram_i8(addr_wt, wt)
    gm.write_dram_i32(addr_b, bias)
    init_dram = bytes(gm.dram)

    prog: List[Tuple[int, int, int]] = []
    prog.append(encode_config_ex(DATAFLOW_WS, ACT_RELU, 0, FP32_ONE))
    prog.append(encode_config_ld(in_ch, ld_id=0))
    prog.append(encode_config_ld(out_ch, ld_id=1))
    prog.append(encode_config_ld(0, ld_id=2))  # stride=0 bias broadcast
    prog.append(encode_config_st(out_ch, activation=ACT_RELU, acc_scale_bits=FP32_ONE))

    # Load entire 8x10 input strip into SPAD Bank 0 in chunks of 15 rows
    tot_in = in_r * in_c
    for off in range(0, tot_in, 15):
        n = min(15, tot_in - off)
        prog.append(encode_mvin(addr_in + off * in_ch, LocalAddr(addr=off).encode(), in_ch, n, ld_id=0))

    out_pix = out_r * out_c
    acc_tog = 0
    w_tog = 0
    for och0 in range(0, out_ch, dim):
        acc_base = acc_tog * 512
        acc_tog ^= 1
        for off in range(0, out_pix, 15):
            n = min(15, out_pix - off)
            prog.append(encode_mvin(addr_b + och0 * 4, LocalAddr(addr=acc_base + off, is_acc_addr=True).encode(), dim, n, ld_id=2))
        for kr in range(3):
            for kc in range(3):
                sp_w = (2 + w_tog) * 2048
                w_tog ^= 1
                w_off = (kr * 3 + kc) * in_ch * out_ch + och0
                prog.append(encode_mvin(addr_wt + w_off, LocalAddr(addr=sp_w).encode(), dim, dim, ld_id=1))
                sp_a0 = kr * in_c + kc
                rs1 = (
                    (sp_a0 & 0x1FFF)
                    | ((in_c & 0x1FFF) << 13)
                    | ((dim & 0xF) << 26)
                    | ((sp_w & 0x1FFF) << 32)
                    | ((dim & 0xF) << 45)
                    | ((dim & 0xF) << 49)
                )
                rs2 = (
                    (acc_base & 0x3FF)
                    | (1 << 10)
                    | ((dim & 0xF) << 12)
                    | ((out_r & 0x1FF) << 16)
                    | ((out_c & 0x1FF) << 25)
                    | ((out_pix & 0x3FF) << 34)
                )
                prog.append((0x23, rs1, rs2))
        for off in range(0, out_pix, 15):
            n = min(15, out_pix - off)
            prog.append(encode_mvout(addr_out + off * out_ch + och0, LocalAddr(addr=acc_base + off, is_acc_addr=True).encode(), dim, n))
    prog.append((FUNCT_FLUSH, 0, 0))
    gm.run(prog)

    exp = bytes(gm.dram[addr_out - DRAM_BASE : addr_out - DRAM_BASE + out_pix * out_ch])
    print(run_top_sim("ext_stream_ws_v02", init_dram, prog, [(addr_out, out_pix * out_ch, exp)], read_counters=True))


def main() -> None:
    test_tiled_matmul_16x16_and_overlap()
    test_tflite_requant_unaligned()
    test_dwconv_end_to_end()
    test_ext_stream_ws_v02()
    print("ALL END-TO-END NPU_TOP TESTS PASSED")


if __name__ == "__main__":
    main()

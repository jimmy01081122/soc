#!/usr/bin/env python3
"""Bit-exact RTL verification runner for core NPU modules against model/npu_golden.py.

Uses Icarus Verilog (iverilog -g2012 + vvp) and pure Python stdlib (zero extra packages).
Tests:
  1. npu_systolic_array (8x8 WS matrix multiply with bias D and weight swap)
  2. npu_requant (4-lane TFLite 32x31-bit integer requant + compat mode)
  3. npu_dw_engine + npu_mem_subsys (8-lane 3x3 s1, 3x3 s2, 5x5 s1 depthwise conv)
"""

from __future__ import annotations

import pathlib
import random
import subprocess
import sys
import tempfile
from typing import List

REPO = pathlib.Path(__file__).resolve().parents[3]
RTL = REPO / "hw" / "npu" / "rtl"
sys.path.insert(0, str(REPO / "model"))

from npu_golden import (  # noqa: E402
    ACT_NONE,
    ACT_RELU,
    ACT_RELU6,
    FP32_ONE,
    LocalAddr,
    NpuGoldenModel,
    compat_scale_acc,
    encode_ext_config_dw,
    encode_ext_exec_dw,
    s8,
    s32,
    tflite_requantize,
)


def run_iverilog(tb_code: str, rtl_files: List[pathlib.Path], name: str) -> str:
    with tempfile.TemporaryDirectory(prefix=f"npu_tb_{name}_") as td:
        tb_path = pathlib.Path(td) / f"tb_{name}.sv"
        vvp_path = pathlib.Path(td) / f"tb_{name}.vvp"
        tb_path.write_text(tb_code)
        cmd = ["iverilog", "-g2012", "-o", str(vvp_path), *[str(f) for f in rtl_files], str(tb_path)]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"[{name}] iverilog failed:\n{res.stdout}\n{res.stderr}")
        sim = subprocess.run(["vvp", str(vvp_path)], capture_output=True, text=True)
        if sim.returncode != 0 or "FAIL" in sim.stdout:
            raise RuntimeError(f"[{name}] simulation failed:\n{sim.stdout}\n{sim.stderr}")
        return sim.stdout


def pack_i8_vec(vals: List[int]) -> str:
    acc = 0
    for idx, v in enumerate(vals):
        acc |= (v & 0xFF) << (8 * idx)
    return f"{8 * len(vals)}'h{acc:0{2 * len(vals)}x}"


def pack_i32_vec(vals: List[int]) -> str:
    acc = 0
    for idx, v in enumerate(vals):
        acc |= (v & 0xFFFFFFFF) << (32 * idx)
    return f"{32 * len(vals)}'h{acc:0{8 * len(vals)}x}"


def test_systolic_array() -> None:
    rng = random.Random(2026)
    dim = 8
    stim_lines: List[str] = []
    check_lines: List[str] = []

    for trial in range(3):
        if trial == 0:
            # Extreme int8 corners
            a = [[(-128 if (r + c) % 2 == 0 else 127) for c in range(dim)] for r in range(dim)]
            w = [[(127 if (r * 3 + c) % 2 == 0 else -128) for c in range(dim)] for r in range(dim)]
            d = [[(r * 100 - c * 50) for c in range(dim)] for r in range(dim)]
        else:
            a = [[rng.randint(-128, 127) for _ in range(dim)] for _ in range(dim)]
            w = [[rng.randint(-128, 127) for _ in range(dim)] for _ in range(dim)]
            d = [[rng.randint(-10000, 10000) for _ in range(dim)] for _ in range(dim)]

        # Reference C[i][j] = D[i][j] + sum_k A[i][k] * W[k][j]
        c_ref = [
            [s32(d[i][j] + sum(a[i][k] * w[k][j] for k in range(dim))) for j in range(dim)]
            for i in range(dim)
        ]

        stim_lines.append(f"        // --- Trial {trial}: preload W[DIM-1..0] ---")
        for row in range(dim - 1, -1, -1):
            stim_lines.append(f"        @(negedge clk); preload_en = 1; w_row_in = {pack_i8_vec(w[row])};")
        stim_lines.append("        @(negedge clk); preload_en = 0; swap_en = 1;")
        stim_lines.append("        @(negedge clk); swap_en = 0;")

        for i in range(dim):
            stim_lines.append(
                f"        @(negedge clk); in_valid = 1; a_vec_in = {pack_i8_vec(a[i])}; d_vec_in = {pack_i32_vec(d[i])};"
            )
            check_lines.append(f"        exp_c[{trial * dim + i}] = {pack_i32_vec(c_ref[i])};")
        stim_lines.append("        @(negedge clk); in_valid = 0; a_vec_in = '0; d_vec_in = '0;")
        # Drain before next weight swap
        stim_lines.append("        repeat (20) @(negedge clk);")

    total_rows = 3 * dim
    tb = f"""
`timescale 1ns/1ps
module tb_systolic;
    localparam int DIM = 8;
    logic clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;
    logic en = 1;
    logic preload_en = 0;
    logic [DIM*8-1:0] w_row_in = '0;
    logic swap_en = 0;
    logic in_valid = 0;
    logic [DIM*8-1:0] a_vec_in = '0;
    logic [DIM*32-1:0] d_vec_in = '0;
    logic out_valid_pre1;
    logic out_valid;
    logic [DIM*32-1:0] c_vec_out;

    npu_systolic_array #(.DIM(DIM)) dut (.*);

    logic [DIM*32-1:0] exp_c [0:{total_rows-1}];
    int out_cnt = 0;
    int errs = 0;

    initial begin
{chr(10).join(check_lines)}
        repeat (4) @(negedge clk);
        rst_n = 1;
{chr(10).join(stim_lines)}
        repeat (10) @(negedge clk);
        if (out_cnt != {total_rows} || errs != 0) begin
            $display("FAIL systolic: out_cnt=%0d expected=%0d errs=%0d", out_cnt, {total_rows}, errs);
            $finish;
        end
        $display("PASS systolic: %0d aligned 8x8 output rows bit-exact", out_cnt);
        $finish;
    end

    always @(posedge clk) begin
        if (rst_n && out_valid) begin
            if (c_vec_out !== exp_c[out_cnt]) begin
                $display("FAIL row %0d: got=%h exp=%h", out_cnt, c_vec_out, exp_c[out_cnt]);
                errs++;
            end
            out_cnt++;
        end
    end
endmodule
"""
    out = run_iverilog(tb, [RTL / "npu_pe_ws.sv", RTL / "npu_systolic_array.sv"], "systolic")
    print(out.strip())


def test_requant() -> None:
    rng = random.Random(777)
    lanes = 4

    # Diverse test configs covering TFLite mode (ReLU/ReLU6/NONE, neg/pos zp) & compat mode
    configs = [
        (1, ACT_NONE,  8,   0, 0x60000000, 127),
        (1, ACT_RELU,  6, -15, 0x7FFFFFFF, 127),
        (1, ACT_RELU6, 10, 10, 0x456789AB,  90),
        (1, ACT_NONE,  0,  -5, 0x50000000, 127),
        (0, ACT_NONE,  0,   0, FP32_ONE,   127),
        (0, ACT_RELU,  4,   0, FP32_ONE,   127),
    ]

    stim_lines: List[str] = []
    check_lines: List[str] = []
    idx = 0

    for (en, act, sh, zp, mult, r6) in configs:
        # 20 vectors per config including edge values
        edge_vals = [
            [-2147483648, -1000000, -129, -1],
            [0, 1, 127, 2147483647],
            [-64, -32, 32, 64],
            [-50000, -512, 512, 50000],
        ]
        vecs = edge_vals + [[rng.randint(-500000, 500000) for _ in range(lanes)] for _ in range(16)]

        for v in vecs:
            if en:
                exp = [tflite_requantize(x, mult, sh, zp, act, r6) for x in v]
            else:
                exp = [compat_scale_acc(x, FP32_ONE, sh, act) for x in v]
            stim_lines.append(
                f"        @(negedge clk); in_valid = 1; int_requant_en = 1'b{en}; activation = 2'd{act}; "
                f"rshift = 6'd{sh}; out_zp = 8'h{zp & 0xFF:02x}; mult = 32'h{mult & 0xFFFFFFFF:08x}; relu6_max = 8'h{r6 & 0xFF:02x}; "
                f"acc_vec_in = {pack_i32_vec(v)};"
            )
            check_lines.append(f"        exp_out[{idx}] = {pack_i8_vec(exp)};")
            idx += 1

    tb = f"""
`timescale 1ns/1ps
module tb_requant;
    localparam int LANES = 4;
    logic clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;
    logic int_requant_en = 0;
    logic [1:0] activation = 0;
    logic [5:0] rshift = 0;
    logic signed [7:0] out_zp = 0;
    logic signed [31:0] mult = 0;
    logic signed [7:0] relu6_max = 127;
    logic in_valid = 0;
    logic [LANES*32-1:0] acc_vec_in = '0;
    logic out_valid;
    logic [LANES*8-1:0] out_vec;

    npu_requant #(.LANES(LANES)) dut (.*);

    logic [LANES*8-1:0] exp_out [0:{idx-1}];
    int out_cnt = 0;
    int errs = 0;

    initial begin
{chr(10).join(check_lines)}
        repeat (4) @(negedge clk);
        rst_n = 1;
{chr(10).join(stim_lines)}
        @(negedge clk); in_valid = 0;
        repeat (10) @(negedge clk);
        if (out_cnt != {idx} || errs != 0) begin
            $display("FAIL requant: out_cnt=%0d expected=%0d errs=%0d", out_cnt, {idx}, errs);
            $finish;
        end
        $display("PASS requant: %0d 4-lane vectors (%0d elements) bit-exact with TFLite/Golden", out_cnt, out_cnt * 4);
        $finish;
    end

    always @(posedge clk) begin
        if (rst_n && out_valid) begin
            if (out_vec !== exp_out[out_cnt]) begin
                $display("FAIL vec %0d: got=%h exp=%h", out_cnt, out_vec, exp_out[out_cnt]);
                errs++;
            end
            out_cnt++;
        end
    end
endmodule
"""
    out = run_iverilog(tb, [RTL / "npu_requant.sv"], "requant")
    print(out.strip())


def test_dw_engine_with_mem() -> None:
    rng = random.Random(999)
    dim = 8

    cases = [
        ("dw3x3_s1", 6, 6, 3, 3, 1),
        ("dw3x3_s2", 7, 7, 3, 3, 2),
        ("dw5x5_s1", 7, 7, 5, 5, 1),
    ]

    for (cname, in_h, in_w, kh, kw, stride) in cases:
        out_h = (in_h - kh) // stride + 1
        out_w = (in_w - kw) // stride + 1
        inp = [[[rng.randint(-60, 60) for _ in range(dim)] for _ in range(in_w)] for _ in range(in_h)]
        wt = [[[rng.randint(-30, 30) for _ in range(dim)] for _ in range(kw)] for _ in range(kh)]

        # Run Golden Model
        gm = NpuGoldenModel(dim=dim)
        in_base = 16
        w_base = 200
        out_base = 32
        for r in range(in_h):
            for c in range(in_w):
                gm.spad[in_base + r * in_w + c] = inp[r][c][:]
        for kr in range(kh):
            for kc in range(kw):
                gm.spad[w_base + kr * kw + kc] = wt[kr][kc][:]

        gm.run([
            encode_ext_config_dw(kh, kw, stride, in_w, out_w, in_w, out_w),
            encode_ext_exec_dw(
                LocalAddr(addr=in_base).encode(),
                LocalAddr(addr=w_base).encode(),
                LocalAddr(addr=out_base, is_acc_addr=True, accumulate=False).encode(),
                out_h,
                out_w,
            ),
        ])

        load_lines: List[str] = []
        for r in range(in_h):
            for c in range(in_w):
                addr = in_base + r * in_w + c
                load_lines.append(
                    f"        @(negedge clk); spad_wr_en = 1; spad_wr_be = 8'hFF; "
                    f"spad_wr_addr = 13'd{addr}; spad_wr_data = {pack_i8_vec(inp[r][c])};"
                )
        for kr in range(kh):
            for kc in range(kw):
                addr = w_base + kr * kw + kc
                load_lines.append(
                    f"        @(negedge clk); spad_wr_en = 1; spad_wr_be = 8'hFF; "
                    f"spad_wr_addr = 13'd{addr}; spad_wr_data = {pack_i8_vec(wt[kr][kc])};"
                )
        load_lines.append("        @(negedge clk); spad_wr_en = 0;")

        check_lines: List[str] = []
        for orow in range(out_h):
            for ocol in range(out_w):
                a_addr = out_base + orow * out_w + ocol
                exp_vec = pack_i32_vec(gm.acc[a_addr])
                check_lines.append(
                    f"        @(negedge clk); acc_rd_en = 1; acc_rd_addr = 10'd{a_addr};\n"
                    f"        @(posedge clk); #1;\n"
                    f"        if (acc_rd_data !== {exp_vec}) begin\n"
                    f"            $display(\"FAIL {cname} ({orow},{ocol}): got=%h exp=%h\", acc_rd_data, {exp_vec});\n"
                    f"            errs++;\n"
                    f"        end"
                )

        tb = f"""
`timescale 1ns/1ps
module tb_dw;
    localparam int DIM = 8;
    logic clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;
    logic spad_wr_en = 0;
    logic [DIM-1:0] spad_wr_be = '0;
    logic [12:0] spad_wr_addr = '0;
    logic [DIM*8-1:0] spad_wr_data = '0;
    logic spad_rd_en;
    logic [12:0] spad_rd_addr;
    logic [DIM*8-1:0] spad_rd_data;

    logic acc_wr_en, acc_wr_accum;
    logic [9:0] acc_wr_addr;
    logic [DIM*32-1:0] acc_wr_data;
    logic acc_rd_en = 0;
    logic [9:0] acc_rd_addr = '0;
    logic [DIM*32-1:0] acc_rd_data;

    logic cmd_valid = 0;
    logic cmd_ready;
    logic busy;

    npu_mem_subsys #(.DIM(DIM)) u_mem (
        .clk          (clk),
        .rst_n        (rst_n),
        .spad_wr_en   (spad_wr_en),
        .spad_wr_be   (spad_wr_be),
        .spad_wr_addr (spad_wr_addr),
        .spad_wr_data (spad_wr_data),
        .spad_rd_en   (spad_rd_en),
        .spad_rd_addr (spad_rd_addr),
        .spad_rd_data (spad_rd_data),
        .acc_wr_en    (acc_wr_en),
        .acc_wr_be    ({{32{{1'b1}}}}),
        .acc_wr_addr  (acc_wr_addr),
        .acc_wr_data  (acc_wr_data),
        .acc_rd_en    (acc_rd_en),
        .acc_rd_addr  (acc_rd_addr),
        .acc_rd_data  (acc_rd_data)
    );

    npu_dw_engine #(.DIM(DIM)) u_dw (
        .clk                (clk),
        .rst_n              (rst_n),
        .cfg_kh             (4'd{kh}),
        .cfg_kw             (4'd{kw}),
        .cfg_stride         (4'd{stride}),
        .cfg_in_row_stride  (16'd{in_w}),
        .cfg_out_row_stride (16'd{out_w}),
        .cmd_valid          (cmd_valid),
        .cmd_ready          (cmd_ready),
        .cmd_in_base        (13'd{in_base}),
        .cmd_w_base         (13'd{w_base}),
        .cmd_out_base       (10'd{out_base}),
        .cmd_accumulate     (1'b0),
        .cmd_out_rows       (8'd{out_h}),
        .cmd_out_cols       (8'd{out_w}),
        .busy               (busy),
        .spad_rd_en         (spad_rd_en),
        .spad_rd_addr       (spad_rd_addr),
        .spad_rd_data       (spad_rd_data),
        .acc_wr_en          (acc_wr_en),
        .acc_wr_accum       (acc_wr_accum),
        .acc_wr_addr        (acc_wr_addr),
        .acc_wr_data        (acc_wr_data)
    );

    int errs = 0;
    int cyc = 0;

    initial begin
        repeat (4) @(negedge clk);
        rst_n = 1;
{chr(10).join(load_lines)}
        @(negedge clk); cmd_valid = 1;
        @(negedge clk); cmd_valid = 0;
        while (busy) begin
            @(posedge clk);
            cyc++;
        end
        repeat (2) @(negedge clk);
{chr(10).join(check_lines)}
        if (errs != 0) begin
            $display("FAIL {cname}: errs=%0d", errs);
            $finish;
        end
        $display("PASS {cname}: %0dx%0d x 8ch bit-exact in %0d cycles (ideal=%0d taps)", {out_h}, {out_w}, cyc, {out_h * out_w * kh * kw});
        $finish;
    end
endmodule
"""
        out = run_iverilog(
            tb,
            [RTL / "npu_sram_sdp.sv", RTL / "npu_mem_subsys.sv", RTL / "npu_dw_engine.sv"],
            cname,
        )
        print(out.strip())


def main() -> None:
    test_systolic_array()
    test_requant()
    test_dw_engine_with_mem()
    print("ALL CORE RTL TESTS PASSED")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Unit tests for model/npu_golden.py and model/npu_perf.py (pure stdlib unittest)."""

import pathlib
import random
import unittest

from npu_golden import (
    ACT_NONE,
    ACT_RELU,
    ACT_RELU6,
    DATAFLOW_WS,
    FP32_ONE,
    GARBAGE_ADDR,
    LocalAddr,
    NpuGoldenModel,
    clamp_i8,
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
    s8,
    tflite_requantize,
)
import npu_perf


class TestNpuGoldenModel(unittest.TestCase):
    def test_local_addr_roundtrip(self) -> None:
        la = LocalAddr(addr=0x1234, is_acc_addr=True, accumulate=True, read_full_acc_row=True)
        dec = LocalAddr.decode(la.encode())
        self.assertEqual(dec, la)
        self.assertFalse(dec.is_garbage())
        self.assertTrue(LocalAddr.decode(GARBAGE_ADDR).is_garbage())

    def test_ws_matmul_8x8_and_k_accumulation(self) -> None:
        rng = random.Random(42)
        dim = 8
        # C(8x8) = A1(8x8)*B1(8x8) + A2(8x8)*B2(8x8) + bias(8x8)
        a1 = [[rng.randint(-12, 12) for _ in range(dim)] for _ in range(dim)]
        b1 = [[rng.randint(-12, 12) for _ in range(dim)] for _ in range(dim)]
        a2 = [[rng.randint(-12, 12) for _ in range(dim)] for _ in range(dim)]
        b2 = [[rng.randint(-12, 12) for _ in range(dim)] for _ in range(dim)]
        bias = [[rng.randint(-50, 50) for _ in range(dim)] for _ in range(dim)]

        m = NpuGoldenModel(dim=dim)
        base = m.dram_base
        addr_a1, addr_b1 = base + 0x0000, base + 0x0100
        addr_a2, addr_b2 = base + 0x0200, base + 0x0300
        addr_bias = base + 0x0400
        addr_out_i32 = base + 0x1000
        addr_out_i8 = base + 0x2000

        m.write_dram_i8(addr_a1, [v for row in a1 for v in row])
        m.write_dram_i8(addr_b1, [v for row in b1 for v in row])
        m.write_dram_i8(addr_a2, [v for row in a2 for v in row])
        m.write_dram_i8(addr_b2, [v for row in b2 for v in row])
        m.write_dram_i32(addr_bias, [v for row in bias for v in row])

        sp_a1 = LocalAddr(addr=0).encode()
        sp_b1 = LocalAddr(addr=8).encode()
        sp_a2 = LocalAddr(addr=16).encode()
        sp_b2 = LocalAddr(addr=24).encode()
        acc_c_ovw = LocalAddr(addr=0, is_acc_addr=True, accumulate=False).encode()
        acc_c_acc = LocalAddr(addr=0, is_acc_addr=True, accumulate=True).encode()
        acc_c_full = LocalAddr(addr=0, is_acc_addr=True, read_full_acc_row=True).encode()

        prog = [
            encode_config_ex(dataflow=DATAFLOW_WS, activation=ACT_NONE, in_shift=0, acc_scale_bits=FP32_ONE),
            encode_config_ld(dram_stride=dim, ld_id=0),
            encode_config_ld(dram_stride=dim * 4, ld_id=1),
            encode_config_st(dram_stride=dim * 4, activation=ACT_NONE, acc_scale_bits=FP32_ONE),
            encode_mvin(addr_a1, sp_a1, dim, dim, ld_id=0),
            encode_mvin(addr_b1, sp_b1, dim, dim, ld_id=0),
            encode_mvin(addr_a2, sp_a2, dim, dim, ld_id=0),
            encode_mvin(addr_b2, sp_b2, dim, dim, ld_id=0),
            encode_mvin(addr_bias, acc_c_ovw, dim, dim, ld_id=1),
            # Tile 1: accumulate into bias
            encode_preload(sp_b1, acc_c_acc, dim, dim, dim, dim),
            encode_compute(sp_a1, GARBAGE_ADDR, dim, dim, dim, dim, preloaded=True),
            # Tile 2: accumulate on top
            encode_preload(sp_b2, acc_c_acc, dim, dim, dim, dim),
            encode_compute(sp_a2, GARBAGE_ADDR, dim, dim, dim, dim, preloaded=True),
            # Read full int32 accumulator
            encode_mvout(addr_out_i32, acc_c_full, dim, dim),
            # Read ReLU-clamped int8 output
            encode_config_st(dram_stride=dim, activation=ACT_RELU, acc_scale_bits=FP32_ONE),
            encode_mvout(addr_out_i8, acc_c_ovw, dim, dim),
        ]
        m.run(prog)

        got_i32 = m.read_dram_i32(addr_out_i32, dim * dim)
        got_i8 = m.read_dram_i8(addr_out_i8, dim * dim)

        for i in range(dim):
            for j in range(dim):
                ref = bias[i][j]
                for k in range(dim):
                    ref += a1[i][k] * b1[k][j] + a2[i][k] * b2[k][j]
                self.assertEqual(got_i32[i * dim + j], ref)
                ref_i8 = clamp_i8(max(0, ref))
                self.assertEqual(got_i8[i * dim + j], ref_i8)

    def test_tflite_integer_requant_extension(self) -> None:
        m = NpuGoldenModel(dim=8)
        base = m.dram_base
        acc_vals = [-50000, -1000, -1, 0, 1, 1000, 15000, 999999]
        m.write_dram_i32(base, acc_vals)

        mult = 0x60000000  # 0.75 in Q0.31
        rshift = 8
        out_zp = -10

        acc_row = LocalAddr(addr=4, is_acc_addr=True).encode()
        prog = [
            encode_config_ld(dram_stride=32, ld_id=0),
            encode_mvin(base, acc_row, 8, 1, ld_id=0),
            encode_ext_config_requant(enable=True, mult=mult, rshift=rshift, out_zp=out_zp, activation=ACT_RELU6),
            encode_config_st(dram_stride=8),
            encode_mvout(base + 0x100, acc_row, 8, 1),
        ]
        m.run(prog)
        got = m.read_dram_i8(base + 0x100, 8)
        expected = [
            tflite_requantize(v, mult=mult, rshift=rshift, out_zp=out_zp, activation=ACT_RELU6)
            for v in acc_vals
        ]
        self.assertEqual(got, expected)

    def test_depthwise_conv_8lane_stride1_and_stride2(self) -> None:
        rng = random.Random(123)
        dim = 8
        for stride in (1, 2):
            in_h, in_w, kh, kw = 6, 6, 3, 3
            out_h = (in_h - kh) // stride + 1
            out_w = (in_w - kw) // stride + 1

            # NHWC tensor [in_h][in_w][dim] and weights [kh][kw][dim], bias [dim]
            inp = [[[rng.randint(-20, 20) for _ in range(dim)] for _ in range(in_w)] for _ in range(in_h)]
            wt = [[[rng.randint(-10, 10) for _ in range(dim)] for _ in range(kw)] for _ in range(kh)]
            bias = [rng.randint(-30, 30) for _ in range(dim)]

            m = NpuGoldenModel(dim=dim)
            # Place input directly in scratchpad rows 0..(in_h*in_w-1), weights in rows 100..108
            for r in range(in_h):
                for c in range(in_w):
                    m.spad[r * in_w + c] = inp[r][c][:]
            for kr in range(kh):
                for kc in range(kw):
                    m.spad[100 + kr * kw + kc] = wt[kr][kc][:]
            # Pre-fill accumulator output rows with bias to test accumulate=True
            for orow in range(out_h):
                for ocol in range(out_w):
                    m.acc[orow * out_w + ocol] = bias[:]

            in_addr = LocalAddr(addr=0).encode()
            w_addr = LocalAddr(addr=100).encode()
            out_addr = LocalAddr(addr=0, is_acc_addr=True, accumulate=True).encode()

            m.run([
                encode_ext_config_dw(kh, kw, stride, in_w, out_w, in_w, out_w),
                encode_ext_exec_dw(in_addr, w_addr, out_addr, out_h, out_w),
            ])

            for orow in range(out_h):
                for ocol in range(out_w):
                    for ch in range(dim):
                        ref = bias[ch]
                        for kr in range(kh):
                            for kc in range(kw):
                                ref += inp[orow * stride + kr][ocol * stride + kc][ch] * wt[kr][kc][ch]
                        self.assertEqual(m.acc[orow * out_w + ocol][ch], ref)


class TestNpuPerfModel(unittest.TestCase):
    def test_calibration_and_dw_speedup(self) -> None:
        repo = pathlib.Path(__file__).resolve().parents[1]
        raw_path = repo / "results" / "raw" / "layer_profile_Gemmini8x8RocketConfig.txt"
        dim, layers = npu_perf.load_measured_layers(raw_path)
        self.assertEqual(dim, 8)
        self.assertEqual(len(layers), 19)

        params = npu_perf.calibrate_params(layers, dim=dim)
        errs = sorted(
            abs(npu_perf.predict_gemmini_cycles(l, params) - l.measured_warm_cycles) / l.measured_warm_cycles
            for l in layers
        )
        median_err = errs[len(errs) // 2]
        self.assertLess(median_err, 0.25)

        # Depthwise conv layers must show substantial cycle reduction with 8-lane DW engine
        for l in layers:
            if l.kind == "dwconv":
                pred_v1 = npu_perf.predict_npu_cycles(l, params, hw_loop=False)
                self.assertGreater(l.measured_warm_cycles / pred_v1, 3.0)


if __name__ == "__main__":
    unittest.main()

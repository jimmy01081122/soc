#!/usr/bin/env python3
"""Host verification of baremetal C tiling kernels (sw/npu/npu_ext.h & npu_smoke_test.c).

Compiles sw/npu/npu_smoke_test.c + an extra 2D conv check as a shared library with
-DNPU_HOST_MOCK, intercepts every emitted RoCC (funct7, rs1, rs2) command via ctypes,
and executes it on model/npu_golden.py backed directly by the C process memory!
"""

from __future__ import annotations

import ctypes
import pathlib
import subprocess
import sys
import tempfile

REPO = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "model"))

from npu_golden import NpuGoldenModel  # noqa: E402

HARNESS_C = r"""
#include <stdint.h>
#include <stdio.h>
#include "npu_ext.h"

typedef uint64_t (*cmd_cb_t)(uint8_t funct, uint64_t rs1, uint64_t rs2, int has_rd);
static cmd_cb_t g_cb = 0;
static uint64_t g_cyc = 0;

uint64_t npu_mock_cmd(uint8_t funct, uint64_t rs1, uint64_t rs2, int has_rd) {
    g_cyc++;
    return g_cb ? g_cb(funct, rs1, rs2, has_rd) : 0;
}
uint64_t npu_mock_rdcycle(void) { return g_cyc; }

// Include npu_smoke_test.c with main renamed so we can call it from Python
#define main npu_smoke_main
#include "npu_smoke_test.c"
#undef main

// Additional 2D Conv checks covering every MLPerf Tiny pattern:
//  1) 3x3 s=2 p=1 (strided, non-multiple-of-8 dims)
//  2) 3x3 s=1 p=1 (ResNet-8 standard conv)
//  3) 1x1 s=1 p=0 (MobileNet / DS-CNN pointwise conv -> matmul fast path)
//  4) 1x1 s=2 p=0 (ResNet-8 skip connection -> compact_k1 path)
static int8_t  conv_in[12 * 12 * 16];
static int8_t  conv_wt[3 * 3 * 16 * 16];
static int32_t conv_bias[16];
static int8_t  conv_out[12 * 12 * 16];

static int check_conv_case(const char *tag, int in_r, int in_c, int in_ch, int out_ch,
                           int k, int stride, int pad) {
    int out_r = (in_r + 2 * pad - k) / stride + 1;
    int out_c = (in_c + 2 * pad - k) / stride + 1;
    for (int i = 0; i < in_r * in_c * in_ch; i++)       conv_in[i] = (int8_t)((i * 5 - 13) % 7);
    for (int i = 0; i < k * k * in_ch * out_ch; i++)    conv_wt[i] = (int8_t)((i * 3 + 7) % 5 - 2);
    for (int c = 0; c < out_ch; c++)                    conv_bias[c] = (c - 4) * 3;
    for (int i = 0; i < out_r * out_c * out_ch; i++)    conv_out[i] = -99;

    npu_tiled_conv_ws(in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c,
                      conv_in, conv_wt, conv_bias, conv_out, NPU_ACT_RELU);
    npu_fence();

    int errs = 0;
    for (int r = 0; r < out_r; r++) {
        for (int c = 0; c < out_c; c++) {
            for (int co = 0; co < out_ch; co++) {
                int32_t ref = conv_bias[co];
                for (int kr = 0; kr < k; kr++) {
                    for (int kc = 0; kc < k; kc++) {
                        int ir = r * stride + kr - pad;
                        int ic = c * stride + kc - pad;
                        if (ir < 0 || ir >= in_r || ic < 0 || ic >= in_c) continue;
                        for (int ci = 0; ci < in_ch; ci++) {
                            ref += (int32_t)conv_in[(ir * in_c + ic) * in_ch + ci]
                                 * (int32_t)conv_wt[((kr * k + kc) * in_ch + ci) * out_ch + co];
                        }
                    }
                }
                int8_t exp = clamp_relu_i8(ref);
                int8_t got = conv_out[(r * out_c + c) * out_ch + co];
                if (got != exp) {
                    if (errs < 8) printf("FAIL %s (%d,%d,%d): got=%d exp=%d\n", tag, r, c, co, got, exp);
                    errs++;
                }
            }
        }
    }
    printf("%s: errs=%d\n", tag, errs);
    return errs;
}

int run_all_tests(cmd_cb_t cb) {
    g_cb = cb;
    g_cyc = 0;
    int errs = 0;
    errs += npu_smoke_main();
    errs += check_conv_case("conv_6x6x10_to_12_s2_p1", 6, 6, 10, 12, 3, 2, 1);
    errs += check_conv_case("conv_10x10x10_to_12_s1_p1", 10, 10, 10, 12, 3, 1, 1);
    errs += check_conv_case("pw1x1_9x7x12_to_10", 9, 7, 12, 10, 1, 1, 0);
    errs += check_conv_case("skip1x1_10x10x12_to_10_s2", 10, 10, 12, 10, 1, 2, 0);
    return errs;
}
"""


class HostMemGoldenModel(NpuGoldenModel):
    """NpuGoldenModel reading/writing real host C memory pointers via ctypes."""

    def read_dram_i8(self, addr: int, count: int):
        buf = (ctypes.c_int8 * count).from_address(addr)
        return [int(buf[i]) for i in range(count)]

    def write_dram_i8(self, addr: int, values):
        buf = (ctypes.c_int8 * len(values)).from_address(addr)
        for i, v in enumerate(values):
            buf[i] = v

    def read_dram_i32(self, addr: int, count: int):
        buf = (ctypes.c_int32 * count).from_address(addr)
        return [int(buf[i]) for i in range(count)]

    def write_dram_i32(self, addr: int, values):
        buf = (ctypes.c_int32 * len(values)).from_address(addr)
        for i, v in enumerate(values):
            buf[i] = v


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="npu_sw_test_") as td:
        tdp = pathlib.Path(td)
        src = tdp / "harness.c"
        so = tdp / "libharness.so"
        src.write_text(HARNESS_C)
        subprocess.run(
            ["gcc", "-shared", "-fPIC", "-O2", "-Wall", "-Werror", "-DNPU_HOST_MOCK",
             f"-I{REPO / 'sw' / 'npu'}", str(src), "-o", str(so)],
            check=True,
        )

        lib = ctypes.CDLL(str(so))
        CB = ctypes.CFUNCTYPE(ctypes.c_uint64, ctypes.c_uint8, ctypes.c_uint64, ctypes.c_uint64, ctypes.c_int)
        gm = HostMemGoldenModel(dim=8)

        def on_cmd(funct: int, rs1: int, rs2: int, has_rd: int) -> int:
            res = gm.step(funct, rs1, rs2)
            return int(res) if res is not None else 0

        cb = CB(on_cmd)
        lib.run_all_tests.argtypes = [CB]
        lib.run_all_tests.restype = ctypes.c_int
        rc = lib.run_all_tests(cb)
        if rc != 0:
            sys.exit(f"C tiling verification FAILED (rc={rc})")
        print(f"PASS C baremetal tiling tests: cmds={gm.stats['cmds']} "
              f"sys_macs={gm.stats['systolic_macs']} dw_macs={gm.stats['dw_macs']}")


if __name__ == "__main__":
    main()

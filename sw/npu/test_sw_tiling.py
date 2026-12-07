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

// Additional 2D Conv (6x6x10 -> 3x3 s=2 p=1 -> 3x3x12) check
static int8_t  conv_in[6 * 6 * 10];
static int8_t  conv_wt[3 * 3 * 10 * 12];
static int32_t conv_bias[12];
static int8_t  conv_out[3 * 3 * 12];

int run_conv_test(void) {
    for (int i = 0; i < 6 * 6 * 10; i++)      conv_in[i] = (int8_t)((i * 5 - 13) % 7);
    for (int i = 0; i < 3 * 3 * 10 * 12; i++) conv_wt[i] = (int8_t)((i * 3 + 7) % 5 - 2);
    for (int c = 0; c < 12; c++)              conv_bias[c] = (c - 4) * 3;

    npu_tiled_conv_ws(6, 6, 10, 12, 3, 2, 1, 3, 3, conv_in, conv_wt, conv_bias, conv_out, NPU_ACT_RELU);
    npu_fence();

    int errs = 0;
    for (int r = 0; r < 3; r++) {
        for (int c = 0; c < 3; c++) {
            for (int co = 0; co < 12; co++) {
                int32_t ref = conv_bias[co];
                for (int kr = 0; kr < 3; kr++) {
                    for (int kc = 0; kc < 3; kc++) {
                        int ir = r * 2 + kr - 1;
                        int ic = c * 2 + kc - 1;
                        if (ir < 0 || ir >= 6 || ic < 0 || ic >= 6) continue;
                        for (int ci = 0; ci < 10; ci++) {
                            ref += (int32_t)conv_in[(ir * 6 + ic) * 10 + ci]
                                 * (int32_t)conv_wt[((kr * 3 + kc) * 10 + ci) * 12 + co];
                        }
                    }
                }
                int8_t exp = clamp_relu_i8(ref);
                int8_t got = conv_out[(r * 3 + c) * 12 + co];
                if (got != exp) {
                    if (errs < 8) printf("FAIL conv (%d,%d,%d): got=%d exp=%d\n", r, c, co, got, exp);
                    errs++;
                }
            }
        }
    }
    printf("conv_6x6x10_to_12_s2_p1: errs=%d\n", errs);
    return errs;
}

int run_all_tests(cmd_cb_t cb) {
    g_cb = cb;
    g_cyc = 0;
    int r1 = npu_smoke_main();
    int r2 = run_conv_test();
    return r1 + r2;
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

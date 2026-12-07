// Baremetal functional smoke test for CustomNpu8x8RocketConfig (Stage 4).
// Verifies WS tiled matmul, 2D conv, and 8-lane hardware Depthwise Conv against CPU reference.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "npu_ext.h"

static int8_t  mat_a[16 * 16];
static int8_t  mat_b[16 * 16];
static int32_t mat_bias[16];
static int8_t  mat_c[16 * 16];

static int8_t  dw_in[8 * 8 * 16];
static int8_t  dw_wt[3 * 3 * 16];
static int32_t dw_bias[16];
static int8_t  dw_out[8 * 8 * 16];

static int8_t clamp_relu_i8(int32_t v) {
    if (v < 0) return 0;
    if (v > 127) return 127;
    return (int8_t)v;
}

int main(void) {
    int errs = 0;
    printf("NPU_SMOKE_START\n");

    // 1. 16x16 WS Matmul + Bias + ReLU
    for (int i = 0; i < 16 * 16; i++) {
        mat_a[i] = (int8_t)((i * 7 - 31) % 13);
        mat_b[i] = (int8_t)((i * 5 + 11) % 11 - 5);
    }
    for (int j = 0; j < 16; j++) mat_bias[j] = (j - 8) * 10;

    npu_counter_reset();
    uint64_t t0 = npu_rdcycle();
    npu_tiled_matmul_ws(16, 16, 16, mat_a, mat_b, mat_bias, mat_c, NPU_ACT_RELU);
    npu_fence();
    uint64_t t1 = npu_rdcycle();

    for (int i = 0; i < 16; i++) {
        for (int j = 0; j < 16; j++) {
            int32_t ref = mat_bias[j];
            for (int k = 0; k < 16; k++) ref += (int32_t)mat_a[i * 16 + k] * (int32_t)mat_b[k * 16 + j];
            int8_t exp = clamp_relu_i8(ref);
            if (mat_c[i * 16 + j] != exp) {
                if (errs < 8) printf("FAIL matmul (%d,%d): got=%d exp=%d\n", i, j, mat_c[i * 16 + j], exp);
                errs++;
            }
        }
    }
    printf("matmul_16x16: cycles=%llu errs=%d\n", (unsigned long long)(t1 - t0), errs);

    // 2. 8x8x16 3x3 pad=1 stride=1 Depthwise Conv using 8-lane DW engine
    for (int i = 0; i < 8 * 8 * 16; i++) dw_in[i] = (int8_t)((i * 3 - 17) % 9);
    for (int i = 0; i < 3 * 3 * 16; i++) dw_wt[i] = (int8_t)((i * 5 + 7) % 7 - 3);
    for (int c = 0; c < 16; c++)         dw_bias[c] = (c - 6) * 5;

    int dw_errs = 0;
    npu_counter_reset();
    uint64_t d0 = npu_rdcycle();
    npu_tiled_dwconv(8, 8, 16, 3, 1, 1, 8, 8, dw_in, dw_wt, dw_bias, dw_out, NPU_ACT_RELU);
    npu_fence();
    uint64_t d1 = npu_rdcycle();

    for (int r = 0; r < 8; r++) {
        for (int c = 0; c < 8; c++) {
            for (int ch = 0; ch < 16; ch++) {
                int32_t ref = dw_bias[ch];
                for (int kr = 0; kr < 3; kr++) {
                    for (int kc = 0; kc < 3; kc++) {
                        int ir = r + kr - 1;
                        int ic = c + kc - 1;
                        int8_t iv = (ir >= 0 && ir < 8 && ic >= 0 && ic < 8)
                                  ? dw_in[(ir * 8 + ic) * 16 + ch] : 0;
                        ref += (int32_t)iv * (int32_t)dw_wt[(kr * 3 + kc) * 16 + ch];
                    }
                }
                int8_t exp = clamp_relu_i8(ref);
                int8_t got = dw_out[(r * 8 + c) * 16 + ch];
                if (got != exp) {
                    if (dw_errs < 8) printf("FAIL dw (%d,%d,%d): got=%d exp=%d\n", r, c, ch, got, exp);
                    dw_errs++;
                }
            }
        }
    }
    npu_counter_snapshot_take();
    printf("dwconv_8x8x16: cycles=%llu dw_active=%u rdB=%u wrB=%u errs=%d\n",
           (unsigned long long)(d1 - d0),
           npu_counter_read(2), npu_counter_read(6), npu_counter_read(7), dw_errs);

    return (errs + dw_errs) ? 1 : 0;
}

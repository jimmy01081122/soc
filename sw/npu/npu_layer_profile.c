// Per-layer MLPerf Tiny profiler for CustomNpu8x8RocketConfig (Stage 4).
// Mirrors sw/profile/layer_profile.c (same 19 layers, same BUF_BASE outside .bss,
// same CSV schema) for apple-to-apple comparison against Gemmini8x8RocketConfig.

#include <stdint.h>
#include <stdio.h>
#include "npu_ext.h"

#define KIND_CONV   0
#define KIND_DW     1
#define KIND_MATMUL 2

typedef struct {
    const char *model, *name;
    int kind, in_r, in_c, in_ch, out_ch, k, stride, pad;
} layer_t;

#define CONV(m, n, r, c, ci, co, k, s, p) {m, n, KIND_CONV, r, c, ci, co, k, s, p}
#define DW(m, n, r, c, ch, k, s, p)       {m, n, KIND_DW, r, c, ch, ch, k, s, p}
#define MATMUL(m, n, I, K, J)             {m, n, KIND_MATMUL, I, 1, K, J, 1, 1, 0}

static const layer_t layers[] = {
    CONV("resnet8", "conv1_3to16",        32, 32,  3, 16, 3, 1, 1),
    CONV("resnet8", "conv_16to16",        32, 32, 16, 16, 3, 1, 1),
    CONV("resnet8", "conv_16to32_s2",     32, 32, 16, 32, 3, 2, 1),
    CONV("resnet8", "conv_32to32",        16, 16, 32, 32, 3, 1, 1),
    CONV("resnet8", "skip_16to32_s2",     32, 32, 16, 32, 1, 2, 0),
    CONV("resnet8", "conv_32to64_s2",     16, 16, 32, 64, 3, 2, 1),
    CONV("resnet8", "conv_64to64",         8,  8, 64, 64, 3, 1, 1),
    CONV("resnet8", "skip_32to64_s2",     16, 16, 32, 64, 1, 2, 0),
    MATMUL("resnet8", "fc_64to10",         1, 64, 10),
    DW("dscnn", "dw3x3_64",               25,  5, 64, 3, 1, 1),
    CONV("dscnn", "pw1x1_64to64",         25,  5, 64, 64, 1, 1, 0),
    MATMUL("dscnn", "fc_64to12",           1, 64, 12),
    CONV("mobilenet", "conv1_3to8_s2",    96, 96,  3,  8, 3, 2, 1),
    DW("mobilenet", "dw3x3_8",            48, 48,  8, 3, 1, 1),
    CONV("mobilenet", "pw1x1_8to16",      48, 48,  8, 16, 1, 1, 0),
    DW("mobilenet", "dw3x3_16_s2",        48, 48, 16, 3, 2, 1),
    CONV("mobilenet", "pw1x1_16to32",     24, 24, 16, 32, 1, 1, 0),
    MATMUL("autoencoder", "fc_640to128",   1, 640, 128),
    MATMUL("autoencoder", "fc_128to128",   1, 128, 128),
};

#define NUM_LAYERS ((int)(sizeof(layers) / sizeof(layers[0])))
#define REGION   (128 * 1024)
#define BUF_BASE 0x88000000UL

static int out_dim(int in, const layer_t *l) { return (in + 2 * l->pad - l->k) / l->stride + 1; }

static void run_layer(const layer_t *l, int out_r, int out_c) {
    const int8_t  *input   = (const int8_t  *)(BUF_BASE);
    const int8_t  *weights = (const int8_t  *)(BUF_BASE + REGION);
    int8_t        *output  = (int8_t        *)(BUF_BASE + 2 * REGION);
    const int32_t *bias    = (const int32_t *)(BUF_BASE + 3 * REGION);

    if (l->kind == KIND_CONV) {
        npu_tiled_conv_ws(l->in_r, l->in_c, l->in_ch, l->out_ch, l->k, l->stride, l->pad,
                          out_r, out_c, input, weights, bias, output, NPU_ACT_RELU);
    } else if (l->kind == KIND_DW) {
        npu_tiled_dwconv(l->in_r, l->in_c, l->in_ch, l->k, l->stride, l->pad,
                         out_r, out_c, input, weights, bias, output, NPU_ACT_RELU);
    } else {
        npu_tiled_matmul_ws(l->in_r, l->out_ch, l->in_ch,
                            input, weights, bias, output, NPU_ACT_RELU);
    }
    npu_fence();
}

int main(void) {
    npu_fence();
    printf("# DIM=%d BANK_NUM=4 BANK_ROWS=%u ACC_ROWS=%u layers=%d start_cycle=%llu\n",
           NPU_DIM, NPU_SPAD_BANK_ROWS, 2U * NPU_ACC_BANK_ROWS,
           NUM_LAYERS, (unsigned long long)npu_rdcycle());
    printf("# cols: P,model,layer,kind,in_r,in_c,in_ch,out_ch,k,stride,pad,out_r,out_c,pass,cycles,c0..c7\n");
    printf("# counters: busy,sys_active,dw_active,ld_busy,st_busy,ld_ex_overlap,rdma_bytes,wdma_bytes\n");

    for (int i = 0; i < NUM_LAYERS; i++) {
        const layer_t *l = &layers[i];
        const int out_r = l->kind == KIND_MATMUL ? 0 : out_dim(l->in_r, l);
        const int out_c = l->kind == KIND_MATMUL ? 0 : out_dim(l->in_c, l);

        for (int pass = 0; pass < 3; pass++) {
            npu_counter_reset();
            npu_fence();
            uint64_t t0 = npu_rdcycle();
            run_layer(l, out_r, out_c);
            uint64_t t1 = npu_rdcycle();

            npu_counter_snapshot_take();
            uint32_t val[8];
            for (int c = 0; c < 8; c++) val[c] = npu_counter_read(c);
            npu_counter_snapshot_clear();

            printf("P,%s,%s,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%llu",
                   l->model, l->name, l->kind,
                   l->in_r, l->in_c, l->in_ch, l->out_ch, l->k, l->stride, l->pad,
                   out_r, out_c, pass, (unsigned long long)(t1 - t0));
            for (int c = 0; c < 8; c++) printf(",%u", val[c]);
            printf("\n");
        }
    }
    printf("# done end_cycle=%llu\n", (unsigned long long)npu_rdcycle());
    return 0;
}

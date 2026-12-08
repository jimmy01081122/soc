// Baremetal RISC-V custom-3 (RoCC) driver and software tiling kernels for the
// custom SV NPU (docs/npu_spec.md v0.1, Stage 4).
//
// - On RISC-V (__riscv): emits real custom-3 (opcode 0x7b) RoCC instructions.
// - On host x86 (-DNPU_HOST_MOCK): forwards (funct7, rs1, rs2) to user-supplied
//   npu_mock_cmd() so C tiling algorithms can be unit-tested against model/npu_golden.py.

#ifndef NPU_EXT_H
#define NPU_EXT_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifndef NPU_DIM
#define NPU_DIM 8
#endif

#define NPU_SPAD_BANK_ROWS 2048U
#define NPU_ACC_BANK_ROWS   512U

// Opcodes (RISC-V custom-3 funct7)
#define NPU_FUNCT_CONFIG      0x00
#define NPU_FUNCT_MVIN2       0x01
#define NPU_FUNCT_MVIN        0x02
#define NPU_FUNCT_MVOUT       0x03
#define NPU_FUNCT_COMP_PRE    0x04
#define NPU_FUNCT_COMP_ACC    0x05
#define NPU_FUNCT_PRELOAD     0x06
#define NPU_FUNCT_FLUSH       0x07
#define NPU_FUNCT_MVIN3       0x0E
#define NPU_FUNCT_EXT_REQUANT   0x20
#define NPU_FUNCT_EXT_CFG_DW    0x21
#define NPU_FUNCT_EXT_EXEC_DW   0x22
#define NPU_FUNCT_EXT_STREAM_WS 0x23
#define NPU_FUNCT_COUNTER       0x7E
#define NPU_MAX_ROWS            15U

#define NPU_ACT_NONE   0U
#define NPU_ACT_RELU   1U
#define NPU_ACT_RELU6  2U
#define NPU_FP32_ONE   0x3F800000U
#define NPU_GARBAGE    0xFFFFFFFFU

// ---------------------------------------------------------------------------
// Low-level RoCC instruction emitters
// ---------------------------------------------------------------------------
#ifdef NPU_HOST_MOCK
extern uint64_t npu_mock_cmd(uint8_t funct, uint64_t rs1, uint64_t rs2, int has_rd);
extern uint64_t npu_mock_rdcycle(void);

#define NPU_ROCC_SS(funct, rs1, rs2) \
    do { (void)npu_mock_cmd((uint8_t)(funct), (uint64_t)(rs1), (uint64_t)(rs2), 0); } while (0)

#define NPU_ROCC_DSS(rd, funct, rs1, rs2) \
    do { (rd) = npu_mock_cmd((uint8_t)(funct), (uint64_t)(rs1), (uint64_t)(rs2), 1); } while (0)

static inline uint64_t npu_rdcycle(void) { return npu_mock_rdcycle(); }
static inline void npu_fence(void) { NPU_ROCC_SS(NPU_FUNCT_FLUSH, 0, 0); }
#else
#define NPU_ROCC_SS(funct, rs1, rs2) \
    asm volatile (".insn r 0x7b, 3, %0, x0, %1, %2" \
                  : : "i"(funct), "r"((uint64_t)(rs1)), "r"((uint64_t)(rs2)) : "memory")

#define NPU_ROCC_DSS(rd, funct, rs1, rs2) \
    asm volatile (".insn r 0x7b, 7, %1, %0, %2, %3" \
                  : "=r"(rd) : "i"(funct), "r"((uint64_t)(rs1)), "r"((uint64_t)(rs2)) : "memory")

static inline uint64_t npu_rdcycle(void) {
    uint64_t c;
    asm volatile ("rdcycle %0" : "=r"(c));
    return c;
}

static inline void npu_fence(void) {
    NPU_ROCC_SS(NPU_FUNCT_FLUSH, 0, 0);
    asm volatile ("fence" ::: "memory");
}
#endif

// ---------------------------------------------------------------------------
// LocalAddr encoder
// ---------------------------------------------------------------------------
static inline uint32_t npu_spad_addr(uint32_t row) {
    return row & 0x1FFFU;
}

static inline uint32_t npu_acc_addr(uint32_t row, bool accumulate, bool read_full) {
    return (1U << 31)
         | ((accumulate ? 1U : 0U) << 30)
         | ((read_full  ? 1U : 0U) << 29)
         | (row & 0x1FFFU);
}

// ---------------------------------------------------------------------------
// Instruction wrappers (docs/npu_spec.md §3.2 & §3.3)
// ---------------------------------------------------------------------------
static inline void npu_config_ex(uint32_t act, uint32_t in_shift, uint32_t acc_scale) {
    uint64_t rs1 = 0ULL | (1ULL << 2) | (((uint64_t)(act & 3U)) << 3); // WS=1
    uint64_t rs2 = ((uint64_t)in_shift) | (((uint64_t)acc_scale) << 32);
    NPU_ROCC_SS(NPU_FUNCT_CONFIG, rs1, rs2);
}

static inline void npu_config_ld(uint64_t dram_stride, uint32_t ld_id, bool shrink, uint32_t block_stride) {
    uint64_t rs1 = 1ULL
                 | ((shrink ? 1ULL : 0ULL) << 2)
                 | (((uint64_t)(ld_id & 3U)) << 3)
                 | (1ULL << 8)
                 | (((uint64_t)(block_stride & 0x1FFFU)) << 16)
                 | (((uint64_t)NPU_FP32_ONE) << 32);
    uint64_t rs2 = dram_stride & 0xFFFFFFFFFFULL;
    NPU_ROCC_SS(NPU_FUNCT_CONFIG, rs1, rs2);
}

static inline void npu_config_st(uint32_t dram_stride, uint32_t act, uint32_t acc_scale) {
    uint64_t rs1 = 2ULL | (((uint64_t)(act & 3U)) << 2);
    uint64_t rs2 = ((uint64_t)dram_stride) | (((uint64_t)acc_scale) << 32);
    NPU_ROCC_SS(NPU_FUNCT_CONFIG, rs1, rs2);
}

static inline void npu_mvin_id(uint64_t dram_addr, uint32_t laddr, uint32_t cols, uint32_t rows, uint32_t ld_id) {
    uint64_t rs2 = ((uint64_t)laddr)
                 | (((uint64_t)(cols & 0x7FU)) << 32)
                 | (((uint64_t)(rows & 0xFU)) << 48);
    if (ld_id == 1U)      NPU_ROCC_SS(NPU_FUNCT_MVIN2, dram_addr, rs2);
    else if (ld_id == 2U) NPU_ROCC_SS(NPU_FUNCT_MVIN3, dram_addr, rs2);
    else                  NPU_ROCC_SS(NPU_FUNCT_MVIN,  dram_addr, rs2);
}

static inline void npu_mvout(uint64_t dram_addr, uint32_t laddr, uint32_t cols, uint32_t rows) {
    uint64_t rs2 = ((uint64_t)laddr)
                 | (((uint64_t)(cols & 0x7FU)) << 32)
                 | (((uint64_t)(rows & 0xFU)) << 48);
    NPU_ROCC_SS(NPU_FUNCT_MVOUT, dram_addr, rs2);
}

static inline void npu_preload(uint32_t b_addr, uint32_t c_addr,
                               uint32_t b_cols, uint32_t b_rows,
                               uint32_t c_cols, uint32_t c_rows) {
    uint64_t rs1 = ((uint64_t)b_addr) | (((uint64_t)b_cols) << 32) | (((uint64_t)b_rows) << 48);
    uint64_t rs2 = ((uint64_t)c_addr) | (((uint64_t)c_cols) << 32) | (((uint64_t)c_rows) << 48);
    NPU_ROCC_SS(NPU_FUNCT_PRELOAD, rs1, rs2);
}

static inline void npu_compute_preloaded(uint32_t a_addr, uint32_t d_addr,
                                         uint32_t a_cols, uint32_t a_rows,
                                         uint32_t d_cols, uint32_t d_rows) {
    uint64_t rs1 = ((uint64_t)a_addr) | (((uint64_t)a_cols) << 32) | (((uint64_t)a_rows) << 48);
    uint64_t rs2 = ((uint64_t)d_addr) | (((uint64_t)d_cols) << 32) | (((uint64_t)d_rows) << 48);
    NPU_ROCC_SS(NPU_FUNCT_COMP_PRE, rs1, rs2);
}

static inline void npu_compute_accumulated(uint32_t a_addr, uint32_t d_addr,
                                           uint32_t a_cols, uint32_t a_rows,
                                           uint32_t d_cols, uint32_t d_rows) {
    uint64_t rs1 = ((uint64_t)a_addr) | (((uint64_t)a_cols) << 32) | (((uint64_t)a_rows) << 48);
    uint64_t rs2 = ((uint64_t)d_addr) | (((uint64_t)d_cols) << 32) | (((uint64_t)d_rows) << 48);
    NPU_ROCC_SS(NPU_FUNCT_COMP_ACC, rs1, rs2);
}

// Custom v0.1 extensions
static inline void npu_ext_config_requant(bool enable, int32_t mult, uint32_t rshift,
                                          int8_t out_zp, uint32_t act) {
    uint64_t rs1 = (enable ? 1ULL : 0ULL)
                 | (((uint64_t)(act & 3U)) << 1)
                 | (((uint64_t)(rshift & 0x3FU)) << 8)
                 | (((uint64_t)((uint8_t)out_zp)) << 16);
    uint64_t rs2 = (uint64_t)(uint32_t)mult;
    NPU_ROCC_SS(NPU_FUNCT_EXT_REQUANT, rs1, rs2);
}

static inline void npu_ext_config_dw(uint32_t kh, uint32_t kw, uint32_t stride,
                                     uint32_t in_w, uint32_t out_w,
                                     uint32_t in_row_stride, uint32_t out_row_stride) {
    uint64_t rs1 = (kh & 0xFULL)
                 | ((kw & 0xFULL) << 4)
                 | ((stride & 0xFULL) << 8)
                 | ((in_w & 0xFFULL) << 16)
                 | ((out_w & 0xFFULL) << 24);
    uint64_t rs2 = (in_row_stride & 0xFFFFULL) | ((out_row_stride & 0xFFFFULL) << 16);
    NPU_ROCC_SS(NPU_FUNCT_EXT_CFG_DW, rs1, rs2);
}

static inline void npu_ext_exec_dw(uint32_t in_addr, uint32_t w_addr, uint32_t out_addr,
                                   uint32_t out_rows, uint32_t out_cols) {
    uint64_t rs1 = ((uint64_t)in_addr) | (((uint64_t)w_addr) << 32);
    uint64_t rs2 = ((uint64_t)out_addr)
                 | (((uint64_t)(out_rows & 0xFFU)) << 32)
                 | (((uint64_t)(out_cols & 0xFFU)) << 40);
    NPU_ROCC_SS(NPU_FUNCT_EXT_EXEC_DW, rs1, rs2);
}

// v0.2 Zero-bubble 2D WS streaming instruction (preload B once + stream out_rows x out_cols pixels)
static inline void npu_ext_stream_ws(
    uint32_t a_base, uint32_t a_row_stride, uint32_t a_cols,
    uint32_t b_addr, uint32_t b_rows, uint32_t b_cols, bool b_skip,
    uint32_t c_base, bool c_accum, uint32_t c_cols,
    uint32_t out_rows, uint32_t out_cols, uint32_t total_pix
) {
    uint64_t rs1 = ((uint64_t)(a_base & 0x1FFFU))
                 | (((uint64_t)(a_row_stride & 0x1FFFU)) << 13)
                 | (((uint64_t)(a_cols & 0xFU)) << 26)
                 | (((uint64_t)(b_addr & 0x1FFFU)) << 32)
                 | (((uint64_t)(b_rows & 0xFU)) << 45)
                 | (((uint64_t)(b_cols & 0xFU)) << 49)
                 | ((b_skip ? 1ULL : 0ULL) << 53);
    uint64_t rs2 = ((uint64_t)(c_base & 0x3FFU))
                 | ((c_accum ? 1ULL : 0ULL) << 10)
                 | (((uint64_t)(c_cols & 0xFU)) << 12)
                 | (((uint64_t)(out_rows & 0x1FFU)) << 16)
                 | (((uint64_t)(out_cols & 0x1FFU)) << 25)
                 | (((uint64_t)(total_pix & 0x3FFU)) << 34);
    NPU_ROCC_SS(NPU_FUNCT_EXT_STREAM_WS, rs1, rs2);
}

// Built-in performance counters (funct7 = 0x7E)
static inline void npu_counter_reset(void)         { NPU_ROCC_SS(NPU_FUNCT_COUNTER, 1ULL, 0ULL); }
static inline void npu_counter_snapshot_take(void) { NPU_ROCC_SS(NPU_FUNCT_COUNTER, 2ULL, 0ULL); }
static inline void npu_counter_snapshot_clear(void){ NPU_ROCC_SS(NPU_FUNCT_COUNTER, 4ULL, 0ULL); }
static inline uint32_t npu_counter_read(uint32_t idx) {
    uint64_t v = 0;
    NPU_ROCC_DSS(v, NPU_FUNCT_COUNTER, ((uint64_t)(idx & 7U)) << 4, 0ULL);
    return (uint32_t)v;
}

// ---------------------------------------------------------------------------
// High-level software tiling kernels (v0.1: software loops + 8-lane DW engine)
// ---------------------------------------------------------------------------
static inline uint32_t npu_min_u32(uint32_t a, uint32_t b) { return a < b ? a : b; }

// C[I][J] = act(D[I][J] + A[I][K] * B[K][J]) using Weight-Stationary systolic array.
// Exploits 64 KB SPAD (Banks 0-1 for A, Banks 2-3 double-buffered for B) and
// 32 KB ACC (Banks 0-1 double-buffered for C):
//   - Loads each strip of A once into SPAD and reuses across all J output blocks.
//   - Preloads each 8x8 weight tile B once and streams all strip rows via 1-cycle
//     preload(GARBAGE, acc_addr) + compute_accumulated.
// If bias_row is non-NULL, bias_row[0..J-1] (int32) is broadcast to every output row.
static inline void npu_tiled_matmul_ws(
    uint32_t I, uint32_t J, uint32_t K,
    const int8_t *A, const int8_t *B, const int32_t *bias_row, int8_t *C,
    uint32_t act
) {
    npu_config_ex(act, 0, NPU_FP32_ONE);
    npu_config_ld(K, 0, false, NPU_DIM);
    npu_config_ld(J, 1, false, NPU_DIM);
    npu_config_ld(0, 2, false, NPU_DIM); // stride=0 broadcasts 1D bias row across tile rows
    npu_config_st(J, act, NPU_FP32_ONE);

    uint32_t k_blocks = (K + NPU_DIM - 1U) / NPU_DIM;
    uint32_t spad_a_cap = 2U * NPU_SPAD_BANK_ROWS; // Banks 0 & 1 = 4096 rows
    uint32_t strip_i = npu_min_u32(I, NPU_ACC_BANK_ROWS);
    bool cache_a_all = false;
    if (k_blocks > 0 && k_blocks <= spad_a_cap) {
        uint32_t max_si_cached = spad_a_cap / k_blocks;
        if (max_si_cached >= NPU_DIM || max_si_cached >= I) {
            strip_i = npu_min_u32(strip_i, max_si_cached);
            if (strip_i == 0) strip_i = 1;
            cache_a_all = true;
        }
    }

    uint32_t acc_toggle = 0;
    uint32_t b_toggle   = 0;
    uint32_t a_toggle   = 0;

    for (uint32_t i0 = 0; i0 < I; i0 += strip_i) {
        uint32_t si = npu_min_u32(strip_i, I - i0);

        if (cache_a_all) {
            for (uint32_t kb = 0, k0 = 0; k0 < K; kb++, k0 += NPU_DIM) {
                uint32_t tk = npu_min_u32(NPU_DIM, K - k0);
                uint32_t sp_a_base = kb * si;
                for (uint32_t ii = 0; ii < si; ii += NPU_MAX_ROWS) {
                    uint32_t ti = npu_min_u32(NPU_MAX_ROWS, si - ii);
                    npu_mvin_id((uint64_t)(uintptr_t)(A + (i0 + ii) * K + k0),
                                npu_spad_addr(sp_a_base + ii), tk, ti, 0);
                }
            }
        }

        for (uint32_t j0 = 0; j0 < J; j0 += NPU_DIM) {
            uint32_t tj = npu_min_u32(NPU_DIM, J - j0);
            uint32_t acc_base = acc_toggle * NPU_ACC_BANK_ROWS;
            acc_toggle ^= 1U;

            uint64_t bias_ptr = bias_row ? (uint64_t)(uintptr_t)(bias_row + j0) : 0ULL;
            for (uint32_t ii = 0; ii < si; ii += NPU_MAX_ROWS) {
                uint32_t ti = npu_min_u32(NPU_MAX_ROWS, si - ii);
                npu_mvin_id(bias_ptr, npu_acc_addr(acc_base + ii, false, false), tj, ti, 2);
            }

            for (uint32_t kb = 0, k0 = 0; k0 < K; kb++, k0 += NPU_DIM) {
                uint32_t tk = npu_min_u32(NPU_DIM, K - k0);
                uint32_t sp_b = (2U + b_toggle) * NPU_SPAD_BANK_ROWS;
                b_toggle ^= 1U;

                uint32_t sp_a_base;
                if (cache_a_all) {
                    sp_a_base = kb * si;
                } else {
                    sp_a_base = a_toggle * NPU_SPAD_BANK_ROWS;
                    a_toggle ^= 1U;
                    for (uint32_t ii = 0; ii < si; ii += NPU_MAX_ROWS) {
                        uint32_t ti = npu_min_u32(NPU_MAX_ROWS, si - ii);
                        npu_mvin_id((uint64_t)(uintptr_t)(A + (i0 + ii) * K + k0),
                                    npu_spad_addr(sp_a_base + ii), tk, ti, 0);
                    }
                }

                npu_mvin_id((uint64_t)(uintptr_t)(B + k0 * J + j0), npu_spad_addr(sp_b), tj, tk, 1);

                // v0.2 zero-bubble streaming WS execution (chunks of <= 256 rows)
                for (uint32_t off = 0; off < si; off += 256U) {
                    uint32_t n = npu_min_u32(256U, si - off);
                    npu_ext_stream_ws(sp_a_base + off, 0U, tk,
                                      sp_b, tk, tj, (off > 0U),
                                      acc_base + off, true, tj,
                                      1U, n, n);
                }
            }

            for (uint32_t ii = 0; ii < si; ii += NPU_MAX_ROWS) {
                uint32_t ti = npu_min_u32(NPU_MAX_ROWS, si - ii);
                npu_mvout((uint64_t)(uintptr_t)(C + (i0 + ii) * J + j0),
                          npu_acc_addr(acc_base + ii, false, false), tj, ti);
            }
        }
    }
}

// Helper: load one input channel block [in_strip_h x pw] per stride-phase into SPAD.
static inline void npu_conv_load_input_strip(
    uint32_t sp_ich_base, uint32_t in_r, uint32_t in_c, uint32_t in_ch,
    uint32_t stride, uint32_t pad, uint32_t or0, uint32_t in_strip_h,
    uint32_t num_phases, bool compact_k1, int32_t q_min, uint32_t pw,
    uint32_t ich0, uint32_t t_ich, const int8_t *inp
) {
    for (uint32_t ph = 0; ph < num_phases; ph++) {
        uint32_t ph_base = sp_ich_base + ph * in_strip_h * pw;
        // Precompute valid q range [q_lo, q_hi) where 0 <= q*stride + ph < in_c
        int32_t q_end = q_min + (int32_t)pw;
        int32_t q_lo = q_min;
        while (q_lo < q_end && (q_lo * (int32_t)stride + (int32_t)ph) < 0) q_lo++;
        int32_t q_hi = q_end;
        while (q_hi > q_lo && ((q_hi - 1) * (int32_t)stride + (int32_t)ph) >= (int32_t)in_c) q_hi--;

        uint32_t pre_zeros  = (uint32_t)(q_lo - q_min);
        uint32_t valid_cnt  = (uint32_t)(q_hi - q_lo);
        uint32_t post_zeros = (uint32_t)(q_end - q_hi);
        uint32_t ic_lo      = (uint32_t)(q_lo * (int32_t)stride + (int32_t)ph);

        for (uint32_t rl = 0; rl < in_strip_h; rl++) {
            int32_t ir = compact_k1
                       ? (int32_t)((or0 + rl) * stride)
                       : ((int32_t)(or0 * stride + rl) - (int32_t)pad);
            uint32_t row_sp = ph_base + rl * pw;
            if (ir < 0 || ir >= (int32_t)in_r || valid_cnt == 0) {
                for (uint32_t c = 0; c < pw; c += NPU_MAX_ROWS) {
                    uint32_t n = npu_min_u32(NPU_MAX_ROWS, pw - c);
                    npu_mvin_id(0ULL, npu_spad_addr(row_sp + c), t_ich, n, 0);
                }
            } else {
                for (uint32_t c = 0; c < pre_zeros; c += NPU_MAX_ROWS) {
                    uint32_t n = npu_min_u32(NPU_MAX_ROWS, pre_zeros - c);
                    npu_mvin_id(0ULL, npu_spad_addr(row_sp + c), t_ich, n, 0);
                }
                const int8_t *row_ptr = inp + ((uint32_t)ir * in_c + ic_lo) * in_ch + ich0;
                for (uint32_t c = 0; c < valid_cnt; c += NPU_MAX_ROWS) {
                    uint32_t n = npu_min_u32(NPU_MAX_ROWS, valid_cnt - c);
                    npu_mvin_id((uint64_t)(uintptr_t)(row_ptr + c * stride * in_ch),
                                npu_spad_addr(row_sp + pre_zeros + c), t_ich, n, 0);
                }
                for (uint32_t c = 0; c < post_zeros; c += NPU_MAX_ROWS) {
                    uint32_t n = npu_min_u32(NPU_MAX_ROWS, post_zeros - c);
                    npu_mvin_id(0ULL, npu_spad_addr(row_sp + pre_zeros + valid_cnt + c), t_ich, n, 0);
                }
            }
        }
    }
}

// Weight-Stationary + SPAD-Resident 2D Conv (NHWC input [in_r][in_c][in_ch],
// weights [k][k][in_ch][out_ch], output [out_r][out_c][out_ch]).
// Decomposes strided input strips into contiguous stride-phases in SPAD Banks 0-1
// so every (kr, kc) tap reuses resident input pixels with 0 DRAM reloads, and
// preloads each 8x8 weight tile once per strip using compute_accumulated.
static inline void npu_tiled_conv_ws(
    uint32_t in_r, uint32_t in_c, uint32_t in_ch, uint32_t out_ch,
    uint32_t k, uint32_t stride, uint32_t pad,
    uint32_t out_r, uint32_t out_c,
    const int8_t *inp, const int8_t *wt, const int32_t *bias, int8_t *out,
    uint32_t act
) {
    // 1x1 stride-1 pad-0 pointwise conv is a pure 2D matmul [out_r*out_c, in_ch] x [in_ch, out_ch]
    if (k == 1U && stride == 1U && pad == 0U) {
        npu_tiled_matmul_ws(out_r * out_c, out_ch, in_ch, inp, wt, bias, out, act);
        return;
    }

    bool compact_k1 = (k == 1U && pad == 0U);
    uint32_t num_phases = compact_k1 ? 1U : stride;

    int32_t q_min = -(int32_t)((pad + stride - 1U) / stride);
    int32_t ic_max = (int32_t)((out_c - 1U) * stride + (k - 1U)) - (int32_t)pad;
    int32_t q_max = (ic_max >= 0)
                  ? (ic_max / (int32_t)stride)
                  : -((-ic_max + (int32_t)stride - 1) / (int32_t)stride);
    uint32_t pw = (uint32_t)(q_max - q_min + 1);

    uint32_t spad_in_cap = 2U * NPU_SPAD_BANK_ROWS; // Banks 0 & 1 = 4096 rows
    uint32_t ich_blocks  = (in_ch + NPU_DIM - 1U) / NPU_DIM;
    uint32_t max_by_acc  = NPU_ACC_BANK_ROWS / (out_c > 0 ? out_c : 1U);
    if (max_by_acc == 0) max_by_acc = 1;

    // Choose largest strip_h fitting in ACC bank & SPAD Banks 0-1 (prefer caching all ich blocks)
    uint32_t max_in_rows_1 = spad_in_cap / (pw * num_phases);
    uint32_t max_sh_1 = compact_k1
                      ? max_in_rows_1
                      : ((max_in_rows_1 >= k) ? ((max_in_rows_1 - k) / stride + 1U) : 1U);
    uint32_t strip_h = npu_min_u32(out_r, npu_min_u32(max_by_acc, max_sh_1));
    if (strip_h == 0) strip_h = 1;

    uint32_t max_in_rows_all = spad_in_cap / (ich_blocks * pw * num_phases);
    uint32_t max_sh_all = compact_k1
                        ? max_in_rows_all
                        : ((max_in_rows_all >= k) ? ((max_in_rows_all - k) / stride + 1U) : 0U);
    bool cache_all_ich = false;
    if (max_sh_all >= 1U) {
        uint32_t sh_cand = npu_min_u32(out_r, npu_min_u32(max_by_acc, max_sh_all));
        if (sh_cand >= 1U) {
            strip_h = sh_cand;
            cache_all_ich = true;
        }
    }

    npu_config_ex(act, 0, NPU_FP32_ONE);
    npu_config_ld(in_ch * stride, 0, false, NPU_DIM);
    npu_config_ld(out_ch, 1, false, NPU_DIM);
    npu_config_ld(0, 2, false, NPU_DIM);
    npu_config_st(out_ch, act, NPU_FP32_ONE);

    uint32_t acc_toggle = 0;
    uint32_t w_toggle   = 0;

    for (uint32_t or0 = 0; or0 < out_r; or0 += strip_h) {
        uint32_t sh = npu_min_u32(strip_h, out_r - or0);
        uint32_t in_strip_h = compact_k1 ? sh : ((sh - 1U) * stride + k);
        uint32_t per_ich_rows = num_phases * in_strip_h * pw;

        if (cache_all_ich) {
            for (uint32_t ib = 0, ich0 = 0; ich0 < in_ch; ib++, ich0 += NPU_DIM) {
                uint32_t t_ich = npu_min_u32(NPU_DIM, in_ch - ich0);
                npu_conv_load_input_strip(ib * per_ich_rows, in_r, in_c, in_ch,
                                          stride, pad, or0, in_strip_h,
                                          num_phases, compact_k1, q_min, pw,
                                          ich0, t_ich, inp);
            }
        }

        uint32_t out_pix = sh * out_c;

        for (uint32_t och0 = 0; och0 < out_ch; och0 += NPU_DIM) {
            uint32_t t_och = npu_min_u32(NPU_DIM, out_ch - och0);
            uint32_t acc_base = acc_toggle * NPU_ACC_BANK_ROWS;
            acc_toggle ^= 1U;

            uint64_t bptr = bias ? (uint64_t)(uintptr_t)(bias + och0) : 0ULL;
            for (uint32_t p = 0; p < out_pix; p += NPU_MAX_ROWS) {
                uint32_t n = npu_min_u32(NPU_MAX_ROWS, out_pix - p);
                npu_mvin_id(bptr, npu_acc_addr(acc_base + p, false, false), t_och, n, 2);
            }

            for (uint32_t ib = 0, ich0 = 0; ich0 < in_ch; ib++, ich0 += NPU_DIM) {
                uint32_t t_ich = npu_min_u32(NPU_DIM, in_ch - ich0);
                uint32_t sp_ich_base = cache_all_ich ? (ib * per_ich_rows) : 0U;
                if (!cache_all_ich) {
                    npu_conv_load_input_strip(0U, in_r, in_c, in_ch,
                                              stride, pad, or0, in_strip_h,
                                              num_phases, compact_k1, q_min, pw,
                                              ich0, t_ich, inp);
                }

                for (uint32_t kr = 0; kr < k; kr++) {
                    for (uint32_t kc = 0; kc < k; kc++) {
                        int32_t shift = (int32_t)kc - (int32_t)pad;
                        int32_t dq = (shift >= 0)
                                   ? (shift / (int32_t)stride)
                                   : -((-shift + (int32_t)stride - 1) / (int32_t)stride);
                        uint32_t ph = compact_k1 ? 0U : (uint32_t)(shift - dq * (int32_t)stride);

                        uint32_t sp_w = (2U + w_toggle) * NPU_SPAD_BANK_ROWS;
                        w_toggle ^= 1U;
                        uint32_t w_off = ((kr * k + kc) * in_ch + ich0) * out_ch + och0;
                        npu_mvin_id((uint64_t)(uintptr_t)(wt + w_off),
                                    npu_spad_addr(sp_w), t_och, t_ich, 1);

                        // v0.2 single zero-bubble 2D streaming WS instruction for entire [sh x out_c] strip!
                        uint32_t r0 = compact_k1 ? 0U : kr;
                        uint32_t sp_a0 = sp_ich_base + (ph * in_strip_h + r0) * pw
                                       + (uint32_t)(dq - q_min);
                        uint32_t a_row_step = compact_k1 ? pw : (stride * pw);
                        npu_ext_stream_ws(sp_a0, a_row_step, t_ich,
                                          sp_w, t_ich, t_och, false,
                                          acc_base, true, t_och,
                                          sh, out_c, out_pix);
                    }
                }
            }

            // Store contiguous output strip [sh x out_c] back to NHWC DRAM
            for (uint32_t p = 0; p < out_pix; p += NPU_MAX_ROWS) {
                uint32_t n = npu_min_u32(NPU_MAX_ROWS, out_pix - p);
                npu_mvout((uint64_t)(uintptr_t)(out + (or0 * out_c + p) * out_ch + och0),
                          npu_acc_addr(acc_base + p, false, false), t_och, n);
            }
        }
    }
}

// Hardware-accelerated Depthwise Conv (NHWC input [in_r][in_c][ch], weights [k][k][ch],
// bias [ch], output [out_r][out_c][ch]) using the dedicated 8-lane DW engine (ext_exec_dw).
static inline void npu_tiled_dwconv(
    uint32_t in_r, uint32_t in_c, uint32_t ch,
    uint32_t k, uint32_t stride, uint32_t pad,
    uint32_t out_r, uint32_t out_c,
    const int8_t *inp, const int8_t *wt, const int32_t *bias, int8_t *out,
    uint32_t act
) {
    uint32_t pad_w = in_c + 2U * pad;
    uint32_t taps  = k * k;

    // Choose output-row strip height fitting in SPAD Bank 0 (2048 rows) & ACC Bank 0 (512 rows)
    uint32_t max_by_acc = NPU_ACC_BANK_ROWS / (out_c > 0 ? out_c : 1U);
    uint32_t max_in_rows = NPU_SPAD_BANK_ROWS / (pad_w > 0 ? pad_w : 1U);
    uint32_t max_by_spad = (max_in_rows >= k) ? ((max_in_rows - k) / stride + 1U) : 1U;
    uint32_t strip_h = npu_min_u32(out_r, npu_min_u32(max_by_acc, max_by_spad));
    if (strip_h == 0) strip_h = 1;

    npu_config_ex(act, 0, NPU_FP32_ONE);
    npu_config_ld(ch, 0, false, NPU_DIM); // step 1 pixel along NHWC input/weights
    npu_config_ld(0,  1, false, NPU_DIM); // broadcast 1D bias
    npu_config_st(ch, act, NPU_FP32_ONE);
    npu_ext_config_dw(k, k, stride, pad_w, out_c, pad_w, out_c);

    uint32_t sp_w_base  = 2U * NPU_SPAD_BANK_ROWS; // Bank 2 for weights
    uint32_t sp_in_base = 0U;                      // Bank 0 for padded input strip
    uint32_t acc_base   = 0U;                      // Bank 0 for output strip

    for (uint32_t ch0 = 0; ch0 < ch; ch0 += NPU_DIM) {
        uint32_t t_ch = npu_min_u32(NPU_DIM, ch - ch0);

        // Load k*k weight rows (each row = t_ch channels) in chunks <= 15 rows
        for (uint32_t t = 0; t < taps; t += NPU_MAX_ROWS) {
            uint32_t n = npu_min_u32(NPU_MAX_ROWS, taps - t);
            npu_mvin_id((uint64_t)(uintptr_t)(wt + t * ch + ch0),
                        npu_spad_addr(sp_w_base + t), t_ch, n, 0);
        }

        for (uint32_t or0 = 0; or0 < out_r; or0 += strip_h) {
            uint32_t sh = npu_min_u32(strip_h, out_r - or0);
            uint32_t in_strip_h = (sh - 1U) * stride + k;

            // Load padded input strip [in_strip_h x pad_w] into SPAD Bank 0
            for (uint32_t sr = 0; sr < in_strip_h; sr++) {
                int32_t ir = (int32_t)(or0 * stride + sr) - (int32_t)pad;
                uint32_t sp_row = sp_in_base + sr * pad_w;
                if (ir < 0 || ir >= (int32_t)in_r) {
                    for (uint32_t c = 0; c < pad_w; c += NPU_MAX_ROWS) {
                        uint32_t n = npu_min_u32(NPU_MAX_ROWS, pad_w - c);
                        npu_mvin_id(0ULL, npu_spad_addr(sp_row + c), t_ch, n, 0);
                    }
                } else {
                    if (pad > 0)
                        npu_mvin_id(0ULL, npu_spad_addr(sp_row), t_ch, pad, 0);
                    for (uint32_t c = 0; c < in_c; c += NPU_MAX_ROWS) {
                        uint32_t n = npu_min_u32(NPU_MAX_ROWS, in_c - c);
                        npu_mvin_id((uint64_t)(uintptr_t)(inp + ((uint32_t)ir * in_c + c) * ch + ch0),
                                    npu_spad_addr(sp_row + pad + c), t_ch, n, 0);
                    }
                    if (pad > 0)
                        npu_mvin_id(0ULL, npu_spad_addr(sp_row + pad + in_c), t_ch, pad, 0);
                }
            }

            // Initialize ACC strip with bias (or zeros)
            uint32_t out_pix = sh * out_c;
            uint64_t bptr = bias ? (uint64_t)(uintptr_t)(bias + ch0) : 0ULL;
            for (uint32_t p = 0; p < out_pix; p += NPU_MAX_ROWS) {
                uint32_t n = npu_min_u32(NPU_MAX_ROWS, out_pix - p);
                npu_mvin_id(bptr, npu_acc_addr(acc_base + p, false, false), t_ch, n, 1);
            }

            // Single hardware command runs the entire sh x out_c x 8ch sliding window!
            npu_ext_exec_dw(npu_spad_addr(sp_in_base),
                            npu_spad_addr(sp_w_base),
                            npu_acc_addr(acc_base, true, false),
                            sh, out_c);

            // Store quantized output strip back to DRAM
            for (uint32_t p = 0; p < out_pix; p += NPU_MAX_ROWS) {
                uint32_t n = npu_min_u32(NPU_MAX_ROWS, out_pix - p);
                uint32_t orow_p = or0 + (p / out_c);
                uint32_t ocol_p = p % out_c;
                npu_mvout((uint64_t)(uintptr_t)(out + (orow_p * out_c + ocol_p) * ch + ch0),
                          npu_acc_addr(acc_base + p, false, false), t_ch, n);
            }
        }
    }
}

#endif // NPU_EXT_H

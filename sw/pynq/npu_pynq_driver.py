#!/usr/bin/env python3
"""PYNQ-Z2 On-Board Driver & v0.2 Tiling Compiler for Custom SV NPU (Stage 5).

Targets the Vivado Block Design built by vivado/build_pynq_z2_npu.tcl:
  - Zynq-7020 PS (ARM Cortex-A9 running PYNQ Ubuntu Linux)
  - npu_v02_0 (npu_mmio_ring + npu_top v0.2) at 0x4000_0000 (M_AXI_GP0)
  - m_axi_dma -> S_AXI_HP0 (64b @ 100 MHz), m_axi_desc -> S_AXI_HP1 (64b @ 100 MHz)
"""

from __future__ import annotations

import time
from typing import Dict, List, Optional, Tuple

import numpy as np

# NPU Constants (matching sw/npu/npu_ext.h & hw/npu/rtl/npu_top.sv)
NPU_DIM = 8
NPU_SPAD_BANK_ROWS = 2048
NPU_ACC_BANK_ROWS = 512
NPU_MAX_ROWS = 15

FUNCT_CONFIG = 0x00
FUNCT_MVIN2 = 0x01
FUNCT_MVIN = 0x02
FUNCT_MVOUT = 0x03
FUNCT_COMP_PRE = 0x04
FUNCT_COMP_ACC = 0x05
FUNCT_PRELOAD = 0x06
FUNCT_FLUSH = 0x07
FUNCT_MVIN3 = 0x0E
FUNCT_EXT_REQUANT = 0x20
FUNCT_EXT_CFG_DW = 0x21
FUNCT_EXT_EXEC_DW = 0x22
FUNCT_EXT_STREAM_WS = 0x23
FUNCT_COUNTER = 0x7E

ACT_NONE = 0
ACT_RELU = 1
ACT_RELU6 = 2
FP32_ONE = 0x3F800000

# MMIO Register Offsets (hw/pcie_model/npu_mmio_ring.sv)
REG_RING_BASE_LO = 0x00
REG_RING_BASE_HI = 0x04
REG_RING_MASK = 0x08
REG_RING_HEAD = 0x0C
REG_RING_TAIL = 0x10
REG_STATUS = 0x14
REG_CTRL = 0x18
REG_IRQ_ACK = 0x1C
REG_PERF_BASE = 0x20  # 0x20..0x3C (8 x 32-bit)
REG_RESP_LO = 0x40
REG_RESP_HI = 0x44

# Pre-allocated Descriptor Ring size (power of 2; 65536 * 32B = 2 MB CMA)
DEFAULT_RING_ENTRIES = 65536


def spad_addr(row: int) -> int:
    return row & 0x1FFF


def acc_addr(row: int, accumulate: bool = False, read_full: bool = False) -> int:
    return (
        (1 << 31)
        | ((1 if accumulate else 0) << 30)
        | ((1 if read_full else 0) << 29)
        | (row & 0x1FFF)
    )


class CommandBuilder:
    """Builds 32-byte descriptor lists for npu_mmio_ring using exact v0.2 tiling."""

    def __init__(self) -> None:
        self.cmds: List[Tuple[int, int, int, int, int]] = []  # (funct, rs1, rs2, rd, xd)

    def emit(self, funct: int, rs1: int, rs2: int, rd: int = 0, xd: int = 0) -> None:
        self.cmds.append((funct & 0x7F, rs1 & 0xFFFFFFFFFFFFFFFF, rs2 & 0xFFFFFFFFFFFFFFFF, rd & 0x1F, xd & 1))

    def config_ex(self, act: int = ACT_NONE, in_shift: int = 0, acc_scale: int = FP32_ONE) -> None:
        rs1 = 0 | (1 << 2) | ((act & 3) << 3)
        rs2 = (in_shift & 0xFFFFFFFF) | ((acc_scale & 0xFFFFFFFF) << 32)
        self.emit(FUNCT_CONFIG, rs1, rs2)

    def config_ld(self, dram_stride: int, ld_id: int = 0, shrink: bool = False, block_stride: int = NPU_DIM) -> None:
        rs1 = (
            1
            | ((1 if shrink else 0) << 2)
            | ((ld_id & 3) << 3)
            | (1 << 8)
            | ((block_stride & 0x1FFF) << 16)
            | (FP32_ONE << 32)
        )
        rs2 = dram_stride & 0xFFFFFFFFFF
        self.emit(FUNCT_CONFIG, rs1, rs2)

    def config_st(self, dram_stride: int, act: int = ACT_NONE, acc_scale: int = FP32_ONE) -> None:
        rs1 = 2 | ((act & 3) << 2)
        rs2 = (dram_stride & 0xFFFFFFFF) | ((acc_scale & 0xFFFFFFFF) << 32)
        self.emit(FUNCT_CONFIG, rs1, rs2)

    def mvin(self, dram_addr: int, laddr: int, cols: int, rows: int, ld_id: int = 0) -> None:
        rs2 = (laddr & 0xFFFFFFFF) | ((cols & 0x7F) << 32) | ((rows & 0xF) << 48)
        funct = FUNCT_MVIN2 if ld_id == 1 else (FUNCT_MVIN3 if ld_id == 2 else FUNCT_MVIN)
        self.emit(funct, dram_addr, rs2)

    def mvout(self, dram_addr: int, laddr: int, cols: int, rows: int) -> None:
        rs2 = (laddr & 0xFFFFFFFF) | ((cols & 0x7F) << 32) | ((rows & 0xF) << 48)
        self.emit(FUNCT_MVOUT, dram_addr, rs2)

    def ext_config_requant(self, enable: bool, mult: int, rshift: int, out_zp: int, act: int) -> None:
        rs1 = (
            (1 if enable else 0)
            | ((act & 3) << 1)
            | ((rshift & 0x3F) << 8)
            | ((out_zp & 0xFF) << 16)
        )
        rs2 = mult & 0xFFFFFFFF
        self.emit(FUNCT_EXT_REQUANT, rs1, rs2)

    def ext_config_dw(
        self, kh: int, kw: int, stride: int, in_w: int, out_w: int, in_row_stride: int, out_row_stride: int
    ) -> None:
        rs1 = (
            (kh & 0xF)
            | ((kw & 0xF) << 4)
            | ((stride & 0xF) << 8)
            | ((in_w & 0xFF) << 16)
            | ((out_w & 0xFF) << 24)
        )
        rs2 = (in_row_stride & 0xFFFF) | ((out_row_stride & 0xFFFF) << 16)
        self.emit(FUNCT_EXT_CFG_DW, rs1, rs2)

    def ext_exec_dw(self, in_addr: int, w_addr: int, out_addr: int, out_rows: int, out_cols: int) -> None:
        rs1 = (in_addr & 0xFFFFFFFF) | ((w_addr & 0xFFFFFFFF) << 32)
        rs2 = (out_addr & 0xFFFFFFFF) | ((out_rows & 0xFF) << 32) | ((out_cols & 0xFF) << 40)
        self.emit(FUNCT_EXT_EXEC_DW, rs1, rs2)

    def ext_stream_ws(
        self,
        a_base: int, a_row_stride: int, a_cols: int,
        b_addr: int, b_rows: int, b_cols: int, b_skip: bool,
        c_base: int, c_accum: bool, c_cols: int,
        out_rows: int, out_cols: int, total_pix: int,
    ) -> None:
        rs1 = (
            (a_base & 0x1FFF)
            | ((a_row_stride & 0x1FFF) << 13)
            | ((a_cols & 0xF) << 26)
            | ((b_addr & 0x1FFF) << 32)
            | ((b_rows & 0xF) << 45)
            | ((b_cols & 0xF) << 49)
            | ((1 if b_skip else 0) << 53)
        )
        rs2 = (
            (c_base & 0x3FF)
            | ((1 if c_accum else 0) << 10)
            | ((c_cols & 0xF) << 12)
            | ((out_rows & 0x1FF) << 16)
            | ((out_cols & 0x1FF) << 25)
            | ((total_pix & 0x3FF) << 34)
        )
        self.emit(FUNCT_EXT_STREAM_WS, rs1, rs2)

    def flush(self) -> None:
        self.emit(FUNCT_FLUSH, 0, 0)

    def counter_reset(self) -> None:
        self.emit(FUNCT_COUNTER, 1, 0)

    def counter_read(self, idx: int) -> None:
        self.emit(FUNCT_COUNTER, (idx & 7) << 4, 0, rd=1, xd=1)

    def pack_u32(self) -> np.ndarray:
        """Pack commands into [N, 8] uint32 descriptor array (32B little-endian each)."""
        n = len(self.cmds)
        arr = np.zeros((n, 8), dtype=np.uint32)
        for i, (funct, rs1, rs2, rd, xd) in enumerate(self.cmds):
            arr[i, 0] = (funct & 0x7F) | ((rd & 0x1F) << 7) | ((xd & 1) << 12)
            arr[i, 1] = 0
            arr[i, 2] = rs1 & 0xFFFFFFFF
            arr[i, 3] = (rs1 >> 32) & 0xFFFFFFFF
            arr[i, 4] = rs2 & 0xFFFFFFFF
            arr[i, 5] = (rs2 >> 32) & 0xFFFFFFFF
        return arr

    # -------------------------------------------------------------------------
    # Exact v0.2 Tiling Kernels (mirroring sw/npu/npu_ext.h)
    # -------------------------------------------------------------------------
    def tiled_matmul_ws(
        self, I: int, J: int, K: int,
        a_phys: int, b_phys: int, bias_phys: int, c_phys: int,
        act: int = ACT_NONE,
    ) -> None:
        self.config_ex(act, 0, FP32_ONE)
        self.config_ld(K, 0, False, NPU_DIM)
        self.config_ld(J, 1, False, NPU_DIM)
        self.config_ld(0, 2, False, NPU_DIM)
        self.config_st(J, act, FP32_ONE)

        k_blocks = (K + NPU_DIM - 1) // NPU_DIM
        spad_a_cap = 2 * NPU_SPAD_BANK_ROWS
        strip_i = min(I, NPU_ACC_BANK_ROWS)
        cache_a_all = False
        if 0 < k_blocks <= spad_a_cap:
            max_si_cached = spad_a_cap // k_blocks
            if max_si_cached >= NPU_DIM or max_si_cached >= I:
                strip_i = max(1, min(strip_i, max_si_cached))
                cache_a_all = True

        acc_toggle = 0
        b_toggle = 0
        a_toggle = 0

        for i0 in range(0, I, strip_i):
            si = min(strip_i, I - i0)
            if cache_a_all:
                for kb, k0 in enumerate(range(0, K, NPU_DIM)):
                    tk = min(NPU_DIM, K - k0)
                    sp_a_base = kb * si
                    for ii in range(0, si, NPU_MAX_ROWS):
                        ti = min(NPU_MAX_ROWS, si - ii)
                        self.mvin(a_phys + (i0 + ii) * K + k0, spad_addr(sp_a_base + ii), tk, ti, 0)

            for j0 in range(0, J, NPU_DIM):
                tj = min(NPU_DIM, J - j0)
                acc_base = acc_toggle * NPU_ACC_BANK_ROWS
                acc_toggle ^= 1

                bptr = (bias_phys + j0 * 4) if bias_phys else 0
                for ii in range(0, si, NPU_MAX_ROWS):
                    ti = min(NPU_MAX_ROWS, si - ii)
                    self.mvin(bptr, acc_addr(acc_base + ii, False, False), tj, ti, 2)

                for kb, k0 in enumerate(range(0, K, NPU_DIM)):
                    tk = min(NPU_DIM, K - k0)
                    sp_b = (2 + b_toggle) * NPU_SPAD_BANK_ROWS
                    b_toggle ^= 1

                    if cache_a_all:
                        sp_a_base = kb * si
                    else:
                        sp_a_base = a_toggle * NPU_SPAD_BANK_ROWS
                        a_toggle ^= 1
                        for ii in range(0, si, NPU_MAX_ROWS):
                            ti = min(NPU_MAX_ROWS, si - ii)
                            self.mvin(a_phys + (i0 + ii) * K + k0, spad_addr(sp_a_base + ii), tk, ti, 0)

                    self.mvin(b_phys + k0 * J + j0, spad_addr(sp_b), tj, tk, 1)
                    for off in range(0, si, 256):
                        n = min(256, si - off)
                        self.ext_stream_ws(
                            sp_a_base + off, 0, tk,
                            sp_b, tk, tj, (off > 0),
                            acc_base + off, True, tj,
                            1, n, n,
                        )

                for ii in range(0, si, NPU_MAX_ROWS):
                    ti = min(NPU_MAX_ROWS, si - ii)
                    self.mvout(c_phys + (i0 + ii) * J + j0, acc_addr(acc_base + ii, False, False), tj, ti)

    def _conv_load_input_strip(
        self, sp_ich_base: int, in_r: int, in_c: int, in_ch: int,
        stride: int, pad: int, or0: int, in_strip_h: int,
        num_phases: int, compact_k1: bool, q_min: int, pw: int,
        ich0: int, t_ich: int, inp_phys: int,
    ) -> None:
        for ph in range(num_phases):
            ph_base = sp_ich_base + ph * in_strip_h * pw
            q_end = q_min + pw
            q_lo = q_min
            while q_lo < q_end and (q_lo * stride + ph) < 0:
                q_lo += 1
            q_hi = q_end
            while q_hi > q_lo and ((q_hi - 1) * stride + ph) >= in_c:
                q_hi -= 1

            pre_zeros = q_lo - q_min
            valid_cnt = q_hi - q_lo
            post_zeros = q_end - q_hi
            ic_lo = q_lo * stride + ph

            for rl in range(in_strip_h):
                ir = (or0 + rl) * stride if compact_k1 else (or0 * stride + rl - pad)
                row_sp = ph_base + rl * pw
                if ir < 0 or ir >= in_r or valid_cnt == 0:
                    for c in range(0, pw, NPU_MAX_ROWS):
                        n = min(NPU_MAX_ROWS, pw - c)
                        self.mvin(0, spad_addr(row_sp + c), t_ich, n, 0)
                else:
                    for c in range(0, pre_zeros, NPU_MAX_ROWS):
                        n = min(NPU_MAX_ROWS, pre_zeros - c)
                        self.mvin(0, spad_addr(row_sp + c), t_ich, n, 0)
                    row_ptr = inp_phys + (ir * in_c + ic_lo) * in_ch + ich0
                    for c in range(0, valid_cnt, NPU_MAX_ROWS):
                        n = min(NPU_MAX_ROWS, valid_cnt - c)
                        self.mvin(row_ptr + c * stride * in_ch, spad_addr(row_sp + pre_zeros + c), t_ich, n, 0)
                    for c in range(0, post_zeros, NPU_MAX_ROWS):
                        n = min(NPU_MAX_ROWS, post_zeros - c)
                        self.mvin(0, spad_addr(row_sp + pre_zeros + valid_cnt + c), t_ich, n, 0)

    def tiled_conv_ws(
        self, in_r: int, in_c: int, in_ch: int, out_ch: int,
        k: int, stride: int, pad: int, out_r: int, out_c: int,
        inp_phys: int, wt_phys: int, bias_phys: int, out_phys: int,
        act: int = ACT_NONE,
    ) -> None:
        if k == 1 and stride == 1 and pad == 0:
            self.tiled_matmul_ws(out_r * out_c, out_ch, in_ch, inp_phys, wt_phys, bias_phys, out_phys, act)
            return

        compact_k1 = (k == 1 and pad == 0)
        num_phases = 1 if compact_k1 else stride

        q_min = -((pad + stride - 1) // stride)
        ic_max = (out_c - 1) * stride + (k - 1) - pad
        q_max = (ic_max // stride) if ic_max >= 0 else -((-ic_max + stride - 1) // stride)
        pw = q_max - q_min + 1

        spad_in_cap = 2 * NPU_SPAD_BANK_ROWS
        ich_blocks = (in_ch + NPU_DIM - 1) // NPU_DIM
        max_by_acc = max(1, NPU_ACC_BANK_ROWS // max(1, out_c))

        max_in_rows_1 = spad_in_cap // (pw * num_phases)
        max_sh_1 = max_in_rows_1 if compact_k1 else (((max_in_rows_1 - k) // stride + 1) if max_in_rows_1 >= k else 1)
        strip_h = max(1, min(out_r, max_by_acc, max_sh_1))

        max_in_rows_all = spad_in_cap // (ich_blocks * pw * num_phases)
        max_sh_all = max_in_rows_all if compact_k1 else (((max_in_rows_all - k) // stride + 1) if max_in_rows_all >= k else 0)
        cache_all_ich = False
        if max_sh_all >= 1:
            sh_cand = min(out_r, max_by_acc, max_sh_all)
            if sh_cand >= 1:
                strip_h = sh_cand
                cache_all_ich = True

        self.config_ex(act, 0, FP32_ONE)
        self.config_ld(in_ch * stride, 0, False, NPU_DIM)
        self.config_ld(out_ch, 1, False, NPU_DIM)
        self.config_ld(0, 2, False, NPU_DIM)
        self.config_st(out_ch, act, FP32_ONE)

        acc_toggle = 0
        w_toggle = 0

        for or0 in range(0, out_r, strip_h):
            sh = min(strip_h, out_r - or0)
            in_strip_h = sh if compact_k1 else ((sh - 1) * stride + k)
            per_ich_rows = num_phases * in_strip_h * pw

            if cache_all_ich:
                for ib, ich0 in enumerate(range(0, in_ch, NPU_DIM)):
                    t_ich = min(NPU_DIM, in_ch - ich0)
                    self._conv_load_input_strip(
                        ib * per_ich_rows, in_r, in_c, in_ch,
                        stride, pad, or0, in_strip_h, num_phases, compact_k1, q_min, pw,
                        ich0, t_ich, inp_phys,
                    )

            out_pix = sh * out_c
            for och0 in range(0, out_ch, NPU_DIM):
                t_och = min(NPU_DIM, out_ch - och0)
                acc_base = acc_toggle * NPU_ACC_BANK_ROWS
                acc_toggle ^= 1

                bptr = (bias_phys + och0 * 4) if bias_phys else 0
                for p in range(0, out_pix, NPU_MAX_ROWS):
                    n = min(NPU_MAX_ROWS, out_pix - p)
                    self.mvin(bptr, acc_addr(acc_base + p, False, False), t_och, n, 2)

                for ib, ich0 in enumerate(range(0, in_ch, NPU_DIM)):
                    t_ich = min(NPU_DIM, in_ch - ich0)
                    sp_ich_base = (ib * per_ich_rows) if cache_all_ich else 0
                    if not cache_all_ich:
                        self._conv_load_input_strip(
                            0, in_r, in_c, in_ch,
                            stride, pad, or0, in_strip_h, num_phases, compact_k1, q_min, pw,
                            ich0, t_ich, inp_phys,
                        )

                    for kr in range(k):
                        for kc in range(k):
                            shift = kc - pad
                            dq = (shift // stride) if shift >= 0 else -((-shift + stride - 1) // stride)
                            ph = 0 if compact_k1 else (shift - dq * stride)

                            sp_w = (2 + w_toggle) * NPU_SPAD_BANK_ROWS
                            w_toggle ^= 1
                            w_off = ((kr * k + kc) * in_ch + ich0) * out_ch + och0
                            self.mvin(wt_phys + w_off, spad_addr(sp_w), t_och, t_ich, 1)

                            r0 = 0 if compact_k1 else kr
                            sp_a0 = sp_ich_base + (ph * in_strip_h + r0) * pw + (dq - q_min)
                            a_row_step = pw if compact_k1 else (stride * pw)
                            self.ext_stream_ws(
                                sp_a0, a_row_step, t_ich,
                                sp_w, t_ich, t_och, False,
                                acc_base, True, t_och,
                                sh, out_c, out_pix,
                            )

                for p in range(0, out_pix, NPU_MAX_ROWS):
                    n = min(NPU_MAX_ROWS, out_pix - p)
                    self.mvout(out_phys + (or0 * out_c + p) * out_ch + och0, acc_addr(acc_base + p, False, False), t_och, n)

    def tiled_dwconv(
        self, in_r: int, in_c: int, ch: int,
        k: int, stride: int, pad: int, out_r: int, out_c: int,
        inp_phys: int, wt_phys: int, bias_phys: int, out_phys: int,
        act: int = ACT_NONE,
    ) -> None:
        pad_w = in_c + 2 * pad
        taps = k * k
        max_by_acc = max(1, NPU_ACC_BANK_ROWS // max(1, out_c))
        max_in_rows = NPU_SPAD_BANK_ROWS // max(1, pad_w)
        max_by_spad = ((max_in_rows - k) // stride + 1) if max_in_rows >= k else 1
        strip_h = max(1, min(out_r, max_by_acc, max_by_spad))

        self.config_ex(act, 0, FP32_ONE)
        self.config_ld(ch, 0, False, NPU_DIM)
        self.config_ld(0, 1, False, NPU_DIM)
        self.config_st(ch, act, FP32_ONE)
        self.ext_config_dw(k, k, stride, pad_w, out_c, pad_w, out_c)

        sp_w_base = 2 * NPU_SPAD_BANK_ROWS
        sp_in_base = 0
        acc_base = 0

        for ch0 in range(0, ch, NPU_DIM):
            t_ch = min(NPU_DIM, ch - ch0)
            for t in range(0, taps, NPU_MAX_ROWS):
                n = min(NPU_MAX_ROWS, taps - t)
                self.mvin(wt_phys + t * ch + ch0, spad_addr(sp_w_base + t), t_ch, n, 0)

            for or0 in range(0, out_r, strip_h):
                sh = min(strip_h, out_r - or0)
                in_strip_h = (sh - 1) * stride + k

                for sr in range(in_strip_h):
                    ir = or0 * stride + sr - pad
                    sp_row = sp_in_base + sr * pad_w
                    if ir < 0 or ir >= in_r:
                        for c in range(0, pad_w, NPU_MAX_ROWS):
                            n = min(NPU_MAX_ROWS, pad_w - c)
                            self.mvin(0, spad_addr(sp_row + c), t_ch, n, 0)
                    else:
                        if pad > 0:
                            self.mvin(0, spad_addr(sp_row), t_ch, pad, 0)
                        for c in range(0, in_c, NPU_MAX_ROWS):
                            n = min(NPU_MAX_ROWS, in_c - c)
                            self.mvin(inp_phys + (ir * in_c + c) * ch + ch0, spad_addr(sp_row + pad + c), t_ch, n, 0)
                        if pad > 0:
                            self.mvin(0, spad_addr(sp_row + pad + in_c), t_ch, pad, 0)

                out_pix = sh * out_c
                bptr = (bias_phys + ch0 * 4) if bias_phys else 0
                for p in range(0, out_pix, NPU_MAX_ROWS):
                    n = min(NPU_MAX_ROWS, out_pix - p)
                    self.mvin(bptr, acc_addr(acc_base + p, False, False), t_ch, n, 1)

                self.ext_exec_dw(spad_addr(sp_in_base), spad_addr(sp_w_base), acc_addr(acc_base, True, False), sh, out_c)

                for p in range(0, out_pix, NPU_MAX_ROWS):
                    n = min(NPU_MAX_ROWS, out_pix - p)
                    orow_p = or0 + (p // out_c)
                    ocol_p = p % out_c
                    self.mvout(out_phys + (orow_p * out_c + ocol_p) * ch + ch0, acc_addr(acc_base + p, False, False), t_ch, n)


class PynqNpuDriver:
    """Hardware driver wrapping PYNQ Overlay + CMA Descriptor Ring for npu_v02_0."""

    def __init__(self, bit_path: str, ring_entries: int = DEFAULT_RING_ENTRIES) -> None:
        from pynq import Overlay, allocate

        self.overlay = Overlay(bit_path)
        self.allocate = allocate
        # Locate MMIO IP handle from HWH
        ip_keys = list(self.overlay.ip_dict.keys())
        npu_key = None
        for k in ip_keys:
            if "npu" in k.lower():
                npu_key = k
                break
        if npu_key is None:
            raise RuntimeError(f"NPU IP not found in overlay ip_dict: {ip_keys}")

        self.ip_name = npu_key
        self.mmio = getattr(self.overlay, npu_key).mmio
        self.ring_entries = ring_entries
        self.ring_mask = ring_entries - 1
        self.ring_buf = allocate(shape=(ring_entries, 8), dtype=np.uint32)
        self.ring_phys = int(self.ring_buf.physical_address)
        self.tail = 0
        self.reset_ring()

    def reset_ring(self) -> None:
        # Disable + soft-reset pointers/FIFO + clear ring perf counters
        self.mmio.write(REG_CTRL, 0x0C)
        self.mmio.write(REG_RING_BASE_LO, self.ring_phys & 0xFFFFFFFF)
        self.mmio.write(REG_RING_BASE_HI, (self.ring_phys >> 32) & 0xFFFFFFFF)
        self.mmio.write(REG_RING_MASK, self.ring_mask)
        self.mmio.write(REG_IRQ_ACK, 1)
        self.tail = 0
        # Enable ring (poll mode by default, irq_en=1 so LD2 lights up on completion)
        self.mmio.write(REG_CTRL, 0x03)

    def clear_ring_counters(self) -> None:
        # Keep enable=1, irq_en=1, pulse clear_perf_cnt bit[3]
        self.mmio.write(REG_CTRL, 0x0B)

    def submit_and_wait(self, packed_u32: np.ndarray, timeout_s: float = 10.0) -> Dict[str, float]:
        """Copy descriptors into CMA ring, flush, ring doorbell, and wait for idle."""
        n = int(packed_u32.shape[0])
        if n == 0:
            return {"t_copy_us": 0.0, "t_flush_us": 0.0, "t_hw_us": 0.0}
        if n >= self.ring_entries:
            raise ValueError(f"Command batch ({n}) exceeds ring capacity ({self.ring_entries})")

        t0 = time.perf_counter_ns()
        start = self.tail & self.ring_mask
        end = start + n
        if end <= self.ring_entries:
            self.ring_buf[start:end, :] = packed_u32
        else:
            first = self.ring_entries - start
            self.ring_buf[start:, :] = packed_u32[:first]
            self.ring_buf[: n - first, :] = packed_u32[first:]
        t1 = time.perf_counter_ns()

        self.ring_buf.flush()
        t2 = time.perf_counter_ns()

        self.mmio.write(REG_IRQ_ACK, 1)
        self.tail = (self.tail + n) & 0xFFFFFFFF
        self.mmio.write(REG_RING_TAIL, self.tail)

        deadline = time.perf_counter() + timeout_s
        while True:
            st = self.mmio.read(REG_STATUS)
            if (st & 0x1) == 0 and (st & 0x2) != 0:
                break
            if time.perf_counter() > deadline:
                head = self.mmio.read(REG_RING_HEAD)
                raise TimeoutError(
                    f"NPU timeout: status=0x{st:08x}, head={head}, tail={self.tail}"
                )
        t3 = time.perf_counter_ns()
        self.mmio.write(REG_IRQ_ACK, 1)

        return {
            "t_copy_us": (t1 - t0) / 1000.0,
            "t_flush_us": (t2 - t1) / 1000.0,
            "t_hw_us": (t3 - t2) / 1000.0,
        }

    def read_ring_counters(self) -> Dict[str, int]:
        names = [
            "ep_busy", "desc_fetch", "npu_busy", "desc_npu_ovl",
            "cmds_dispatched", "doorbells", "status_polls", "desc_bytes",
        ]
        return {name: int(self.mmio.read(REG_PERF_BASE + 4 * i)) for i, name in enumerate(names)}

    def reset_npu_counters(self) -> None:
        cb = CommandBuilder()
        cb.counter_reset()
        cb.flush()
        self.submit_and_wait(cb.pack_u32())

    def read_npu_counters(self) -> Dict[str, int]:
        names = [
            "busy", "sys_active", "dw_active", "ld_busy",
            "st_busy", "ld_ex_overlap", "rdma_bytes", "wdma_bytes",
        ]
        out: Dict[str, int] = {}
        for i, name in enumerate(names):
            cb = CommandBuilder()
            cb.counter_read(i)
            self.submit_and_wait(cb.pack_u32())
            out[name] = int(self.mmio.read(REG_RESP_LO))
        return out

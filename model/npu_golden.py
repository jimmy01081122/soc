#!/usr/bin/env python3
"""Bit-accurate instruction-level Golden Model for the custom SV NPU (docs/npu_spec.md).

Pure Python standard library (zero external dependencies).
Executes the unified (funct7, rs1, rs2) command stream shared by:
  - Stage 4 Configuration A (RISC-V custom-3 RoCC adapter)
  - Stage 6 Configurations B/C/D (MMIO + descriptor ring adapter)

Implements:
  - Gemmini-compatible v0.1 subset (WS-only):
      config_ex, config_ld, config_st, mvin/mvin2/mvin3, mvout,
      preload, compute_preloaded, compute_accumulated, flush, counter_op
  - Custom v0.1 extensions (funct7 0x20-0x22):
      ext_config_requant (TFLite 32x31-bit integer requantization)
      ext_config_dw / ext_exec_dw (8-lane / DIM-lane depthwise convolution)
"""

from __future__ import annotations

from dataclasses import dataclass, field
import struct
from typing import Dict, List, Optional, Tuple

# ---------------------------------------------------------------------------
# Opcodes (RISC-V custom-3 funct7, verified against Gemmini commit 8c3f9923)
# ---------------------------------------------------------------------------
FUNCT_CONFIG = 0x00
FUNCT_MVIN2 = 0x01
FUNCT_MVIN = 0x02
FUNCT_MVOUT = 0x03
FUNCT_COMPUTE_PRELOADED = 0x04
FUNCT_COMPUTE_ACCUMULATED = 0x05
FUNCT_PRELOAD = 0x06
FUNCT_FLUSH = 0x07
FUNCT_MVIN3 = 0x0E
FUNCT_COUNTER = 0x7E

# Custom NPU extensions (zero overlap with upstream Gemmini 0x00-0x18, 0x7E)
FUNCT_EXT_CONFIG_REQUANT = 0x20
FUNCT_EXT_CONFIG_DW = 0x21
FUNCT_EXT_EXEC_DW = 0x22
FUNCT_EXT_STREAM_WS = 0x23

CONFIG_EX = 0
CONFIG_LD = 1
CONFIG_ST = 2

ACT_NONE = 0
ACT_RELU = 1
ACT_RELU6 = 2

DATAFLOW_OS = 0
DATAFLOW_WS = 1

FP32_ONE = 0x3F800000
ACC_SCALE_KEEP = 0xFFFFFFFF
GARBAGE_ADDR = 0xFFFFFFFF


# ---------------------------------------------------------------------------
# Bit-exact signed arithmetic helpers
# ---------------------------------------------------------------------------
def s8(x: int) -> int:
    x &= 0xFF
    return x - 256 if x >= 128 else x


def s32(x: int) -> int:
    x &= 0xFFFFFFFF
    return x - 0x100000000 if x >= 0x80000000 else x


def clamp_i8(x: int) -> int:
    if x > 127:
        return 127
    if x < -128:
        return -128
    return x


def rounding_right_shift_signed(x: int, shift: int) -> int:
    """Arithmetic right shift with round-to-nearest-even (Gemmini / TFLite POT)."""
    if shift <= 0:
        return x
    half = 1 << (shift - 1)
    mask = (1 << shift) - 1
    rem = x & mask
    q = x >> shift
    # Round-to-nearest, ties away from zero for positive / symmetric TFLite style:
    # Matches TFLite RoundingDivideByPOT (gemmlowp): threshold = (half - 1) + (x < 0 ? 1 : 0)
    threshold = (half - 1) + (1 if x < 0 else 0)
    if rem > threshold:
        q += 1
    return q


def tflite_requantize(
    acc: int,
    mult: int,
    rshift: int,
    out_zp: int = 0,
    activation: int = ACT_NONE,
    relu6_max: int = 127,
) -> int:
    """Bit-exact TFLite integer requantization (32x31-bit fixed-point + RoundingDivideByPOT).

    Matches gemmlowp::SaturatingRoundingDoublingHighMul(acc, mult) followed by
    gemmlowp::RoundingDivideByPOT(x, rshift), zero-point offset, activation, and int8 clamp.
    """
    acc = s32(acc)
    mult = s32(mult)
    if acc == -0x80000000 and mult == -0x80000000:
        scaled = 0x7FFFFFFF
    else:
        ab_64 = acc * mult
        nudge = (1 << 30) if ab_64 >= 0 else (1 - (1 << 30))
        # Arithmetic division by 2^31 truncated toward zero (C++ signed right shift behavior
        # on positive/negative matches (ab_64 + nudge) / (1 << 31) toward zero in gemmlowp).
        total = ab_64 + nudge
        if total >= 0:
            scaled = total >> 31
        else:
            scaled = -((-total) >> 31)
    shifted = rounding_right_shift_signed(scaled, rshift)
    val = shifted + s8(out_zp)
    if activation == ACT_RELU:
        if val < s8(out_zp):
            val = s8(out_zp)
    elif activation == ACT_RELU6:
        lo = s8(out_zp)
        if val < lo:
            val = lo
        if val > relu6_max:
            val = relu6_max
    return clamp_i8(val)


def compat_scale_acc(acc: int, acc_scale_bits: int, in_shift: int, activation: int) -> int:
    """Gemmini-compatible scaling for v0.1 (identity or power-of-2 shift, no FP32 hardware)."""
    val = s32(acc)
    if in_shift > 0:
        val = rounding_right_shift_signed(val, in_shift)
    if acc_scale_bits != FP32_ONE and acc_scale_bits != 0:
        # Support exact power-of-2 IEEE-754 floats (mantissa == 0) via pure shift
        sign = (acc_scale_bits >> 31) & 1
        exp = ((acc_scale_bits >> 23) & 0xFF) - 127
        mant = acc_scale_bits & 0x7FFFFF
        if mant == 0:
            if exp < 0:
                val = rounding_right_shift_signed(val, -exp)
            elif exp > 0:
                val = val << exp
            if sign:
                val = -val
        else:
            # Fallback for golden test comparison against FP32 libgemmini when non-POT scale is used
            scale_f = struct.unpack("<f", struct.pack("<I", acc_scale_bits & 0xFFFFFFFF))[0]
            val = int(round(val * scale_f))
    if activation == ACT_RELU and val < 0:
        val = 0
    return clamp_i8(val)


# ---------------------------------------------------------------------------
# LocalAddr (32-bit Gemmini local memory address)
# ---------------------------------------------------------------------------
@dataclass(frozen=True)
class LocalAddr:
    addr: int = 0
    is_acc_addr: bool = False
    accumulate: bool = False
    read_full_acc_row: bool = False
    garbage: int = 0
    garbage_bit: bool = False

    def is_garbage(self) -> bool:
        return self.garbage_bit or self.garbage == 0xFFF

    def encode(self) -> int:
        v = self.addr & 0x1FFF
        if self.garbage_bit:
            v |= 1 << 13
        v |= (self.garbage & 0xFFF) << 14
        if self.read_full_acc_row:
            v |= 1 << 29
        if self.accumulate:
            v |= 1 << 30
        if self.is_acc_addr:
            v |= 1 << 31
        return v

    @classmethod
    def decode(cls, raw: int) -> "LocalAddr":
        raw &= 0xFFFFFFFF
        return cls(
            addr=raw & 0x1FFF,
            garbage_bit=bool((raw >> 13) & 1),
            garbage=(raw >> 14) & 0xFFF,
            read_full_acc_row=bool((raw >> 29) & 1),
            accumulate=bool((raw >> 30) & 1),
            is_acc_addr=bool((raw >> 31) & 1),
        )


# ---------------------------------------------------------------------------
# Command encoders (produce exact (funct7, rs1, rs2) tuples)
# ---------------------------------------------------------------------------
def encode_config_ex(
    dataflow: int = DATAFLOW_WS,
    activation: int = ACT_NONE,
    in_shift: int = 0,
    acc_scale_bits: int = FP32_ONE,
    a_transpose: bool = False,
    b_transpose: bool = False,
) -> Tuple[int, int, int]:
    rs1 = (
        CONFIG_EX
        | ((dataflow & 1) << 2)
        | ((activation & 0x3) << 3)
        | ((1 if a_transpose else 0) << 8)
        | ((1 if b_transpose else 0) << 9)
    )
    rs2 = (in_shift & 0xFFFFFFFF) | ((acc_scale_bits & 0xFFFFFFFF) << 32)
    return (FUNCT_CONFIG, rs1, rs2)


def encode_config_ld(
    dram_stride: int,
    ld_id: int = 0,
    shrink: bool = False,
    block_stride: int = 8,
    pixel_repeats: int = 1,
    scale_bits: int = FP32_ONE,
) -> Tuple[int, int, int]:
    rs1 = (
        CONFIG_LD
        | ((1 if shrink else 0) << 2)
        | ((ld_id & 0x3) << 3)
        | ((pixel_repeats & 0xF) << 8)
        | ((block_stride & 0x1FFF) << 16)
        | ((scale_bits & 0xFFFFFFFF) << 32)
    )
    rs2 = dram_stride & 0xFFFFFFFFFF
    return (FUNCT_CONFIG, rs1, rs2)


def encode_config_st(
    dram_stride: int,
    activation: int = ACT_NONE,
    acc_scale_bits: int = ACC_SCALE_KEEP,
) -> Tuple[int, int, int]:
    rs1 = CONFIG_ST | ((activation & 0x3) << 2)
    rs2 = (dram_stride & 0xFFFFFFFF) | ((acc_scale_bits & 0xFFFFFFFF) << 32)
    return (FUNCT_CONFIG, rs1, rs2)


def encode_mvin(
    dram_addr: int, local_addr: int, cols: int, rows: int, ld_id: int = 0
) -> Tuple[int, int, int]:
    funct = {0: FUNCT_MVIN, 1: FUNCT_MVIN2, 2: FUNCT_MVIN3}[ld_id]
    rs2 = (local_addr & 0xFFFFFFFF) | ((cols & 0x7F) << 32) | ((rows & 0xF) << 48)
    return (funct, dram_addr & 0xFFFFFFFFFFFFFFFF, rs2)


def encode_mvout(dram_addr: int, local_addr: int, cols: int, rows: int) -> Tuple[int, int, int]:
    rs2 = (local_addr & 0xFFFFFFFF) | ((cols & 0x7F) << 32) | ((rows & 0xF) << 48)
    return (FUNCT_MVOUT, dram_addr & 0xFFFFFFFFFFFFFFFF, rs2)


def encode_preload(
    b_addr: int, c_addr: int, b_cols: int, b_rows: int, c_cols: int, c_rows: int
) -> Tuple[int, int, int]:
    rs1 = (b_addr & 0xFFFFFFFF) | ((b_cols & 0xFFFF) << 32) | ((b_rows & 0xFFFF) << 48)
    rs2 = (c_addr & 0xFFFFFFFF) | ((c_cols & 0xFFFF) << 32) | ((c_rows & 0xFFFF) << 48)
    return (FUNCT_PRELOAD, rs1, rs2)


def encode_compute(
    a_addr: int,
    d_addr: int,
    a_cols: int,
    a_rows: int,
    d_cols: int,
    d_rows: int,
    preloaded: bool = True,
) -> Tuple[int, int, int]:
    funct = FUNCT_COMPUTE_PRELOADED if preloaded else FUNCT_COMPUTE_ACCUMULATED
    rs1 = (a_addr & 0xFFFFFFFF) | ((a_cols & 0xFFFF) << 32) | ((a_rows & 0xFFFF) << 48)
    rs2 = (d_addr & 0xFFFFFFFF) | ((d_cols & 0xFFFF) << 32) | ((d_rows & 0xFFFF) << 48)
    return (funct, rs1, rs2)


def encode_ext_config_requant(
    enable: bool,
    mult: int,
    rshift: int,
    out_zp: int = 0,
    activation: int = ACT_NONE,
) -> Tuple[int, int, int]:
    rs1 = (
        (1 if enable else 0)
        | ((activation & 0x3) << 1)
        | ((rshift & 0x3F) << 8)
        | ((out_zp & 0xFF) << 16)
    )
    rs2 = mult & 0xFFFFFFFF
    return (FUNCT_EXT_CONFIG_REQUANT, rs1, rs2)


def encode_ext_config_dw(
    k_h: int,
    k_w: int,
    stride: int,
    in_w: int,
    out_w: int,
    in_row_stride: int,
    out_row_stride: int,
) -> Tuple[int, int, int]:
    rs1 = (
        (k_h & 0xF)
        | ((k_w & 0xF) << 4)
        | ((stride & 0xF) << 8)
        | ((in_w & 0xFF) << 16)
        | ((out_w & 0xFF) << 24)
    )
    rs2 = (in_row_stride & 0xFFFF) | ((out_row_stride & 0xFFFF) << 16)
    return (FUNCT_EXT_CONFIG_DW, rs1, rs2)


def encode_ext_exec_dw(
    in_addr: int, w_addr: int, out_addr: int, out_rows: int, out_cols: int
) -> Tuple[int, int, int]:
    rs1 = (in_addr & 0xFFFFFFFF) | ((w_addr & 0xFFFFFFFF) << 32)
    rs2 = (out_addr & 0xFFFFFFFF) | ((out_rows & 0xFF) << 32) | ((out_cols & 0xFF) << 40)
    return (FUNCT_EXT_EXEC_DW, rs1, rs2)


# ---------------------------------------------------------------------------
# Architectural Configuration States
# ---------------------------------------------------------------------------
@dataclass
class LoadConfig:
    dram_stride: int = 0
    block_stride: int = 8
    shrink: bool = False
    pixel_repeats: int = 1
    scale_bits: int = FP32_ONE


@dataclass
class StoreConfig:
    dram_stride: int = 0
    activation: int = ACT_NONE
    acc_scale_bits: int = FP32_ONE


@dataclass
class ExecConfig:
    dataflow: int = DATAFLOW_WS
    activation: int = ACT_NONE
    in_shift: int = 0
    a_transpose: bool = False
    b_transpose: bool = False


@dataclass
class RequantConfig:
    enable: bool = False
    activation: int = ACT_NONE
    rshift: int = 0
    out_zp: int = 0
    mult: int = 0


@dataclass
class DwConfig:
    k_h: int = 3
    k_w: int = 3
    stride: int = 1
    in_w: int = 0
    out_w: int = 0
    in_row_stride: int = 0
    out_row_stride: int = 0


# ---------------------------------------------------------------------------
# Instruction-Level NPU Golden Model
# ---------------------------------------------------------------------------
class NpuGoldenModel:
    """Bit-accurate behavioral model of npu_top.sv."""

    def __init__(
        self,
        dim: int = 8,
        spad_banks: int = 4,
        spad_bank_rows: int = 2048,
        acc_banks: int = 2,
        acc_bank_rows: int = 512,
        dram_size: int = 1024 * 1024,
        dram_base: int = 0x80000000,
    ) -> None:
        self.dim = dim
        self.spad_banks = spad_banks
        self.spad_bank_rows = spad_bank_rows
        self.spad_rows = spad_banks * spad_bank_rows
        self.acc_banks = acc_banks
        self.acc_bank_rows = acc_bank_rows
        self.acc_rows = acc_banks * acc_bank_rows

        self.dram_base = dram_base
        self.dram = bytearray(dram_size)

        # On-chip memories: spad[row][col] -> int8, acc[row][col] -> int32
        self.spad: List[List[int]] = [[0] * dim for _ in range(self.spad_rows)]
        self.acc: List[List[int]] = [[0] * dim for _ in range(self.acc_rows)]

        # WS double-buffered weights
        self.w_preload: List[List[int]] = [[0] * dim for _ in range(dim)]
        self.w_active: List[List[int]] = [[0] * dim for _ in range(dim)]
        self.preload_c_addr = LocalAddr.decode(GARBAGE_ADDR)
        self.preload_c_rows = 0
        self.preload_c_cols = 0

        # Control states
        self.ld_cfg: List[LoadConfig] = [LoadConfig(block_stride=dim) for _ in range(3)]
        self.st_cfg = StoreConfig()
        self.ex_cfg = ExecConfig()
        self.req_cfg = RequantConfig()
        self.dw_cfg = DwConfig()

        # Architectural statistics / counters
        self.stats: Dict[str, int] = {
            "cmds": 0,
            "mvin_bytes": 0,
            "mvout_bytes": 0,
            "systolic_macs": 0,
            "dw_macs": 0,
        }

    # --- DRAM helpers ---
    def _dram_offset(self, addr: int) -> int:
        off = addr - self.dram_base
        if off < 0 or off >= len(self.dram):
            raise IndexError(f"DRAM address 0x{addr:08x} out of range [0x{self.dram_base:08x}, +0x{len(self.dram):x})")
        return off

    def write_dram_i8(self, addr: int, values: List[int]) -> None:
        off = self._dram_offset(addr)
        for i, v in enumerate(values):
            self.dram[off + i] = v & 0xFF

    def read_dram_i8(self, addr: int, count: int) -> List[int]:
        off = self._dram_offset(addr)
        return [s8(self.dram[off + i]) for i in range(count)]

    def write_dram_i32(self, addr: int, values: List[int]) -> None:
        off = self._dram_offset(addr)
        for i, v in enumerate(values):
            struct.pack_into("<i", self.dram, off + 4 * i, s32(v))

    def read_dram_i32(self, addr: int, count: int) -> List[int]:
        off = self._dram_offset(addr)
        return [struct.unpack_from("<i", self.dram, off + 4 * i)[0] for i in range(count)]

    # --- SRAM read/write helpers ---
    def _read_spad_matrix(self, laddr: LocalAddr, rows: int, cols: int) -> List[List[int]]:
        mat = [[0] * self.dim for _ in range(self.dim)]
        if laddr.is_garbage():
            return mat
        for r in range(min(rows, self.dim)):
            row_idx = (laddr.addr + r) % self.spad_rows
            for c in range(min(cols, self.dim)):
                mat[r][c] = self.spad[row_idx][c]
        return mat

    def _read_acc_or_spad_d(self, laddr: LocalAddr, rows: int, cols: int) -> List[List[int]]:
        mat = [[0] * self.dim for _ in range(self.dim)]
        if laddr.is_garbage():
            return mat
        for r in range(min(rows, self.dim)):
            if laddr.is_acc_addr:
                row_idx = (laddr.addr + r) % self.acc_rows
                for c in range(min(cols, self.dim)):
                    mat[r][c] = self.acc[row_idx][c]
            else:
                row_idx = (laddr.addr + r) % self.spad_rows
                for c in range(min(cols, self.dim)):
                    mat[r][c] = self.spad[row_idx][c]
        return mat

    def _write_acc_row(self, laddr: LocalAddr, row_offset: int, row_vals: List[int], cols: int) -> None:
        if laddr.is_garbage():
            return
        row_idx = (laddr.addr + row_offset) % self.acc_rows
        for c in range(min(cols, self.dim)):
            if laddr.accumulate:
                self.acc[row_idx][c] = s32(self.acc[row_idx][c] + row_vals[c])
            else:
                self.acc[row_idx][c] = s32(row_vals[c])

    def _requant_acc_elem(self, val: int) -> int:
        if self.req_cfg.enable:
            return tflite_requantize(
                val,
                mult=self.req_cfg.mult,
                rshift=self.req_cfg.rshift,
                out_zp=self.req_cfg.out_zp,
                activation=self.req_cfg.activation,
            )
        return compat_scale_acc(
            val,
            acc_scale_bits=self.st_cfg.acc_scale_bits,
            in_shift=self.ex_cfg.in_shift,
            activation=self.st_cfg.activation,
        )

    # --- Instruction execution ---
    def step(self, funct: int, rs1: int, rs2: int) -> Optional[int]:
        self.stats["cmds"] += 1
        funct &= 0x7F
        rs1 &= 0xFFFFFFFFFFFFFFFF
        rs2 &= 0xFFFFFFFFFFFFFFFF

        if funct == FUNCT_CONFIG:
            self._exec_config(rs1, rs2)
        elif funct in (FUNCT_MVIN, FUNCT_MVIN2, FUNCT_MVIN3):
            ld_id = {FUNCT_MVIN: 0, FUNCT_MVIN2: 1, FUNCT_MVIN3: 2}[funct]
            self._exec_mvin(ld_id, rs1, rs2)
        elif funct == FUNCT_MVOUT:
            self._exec_mvout(rs1, rs2)
        elif funct == FUNCT_PRELOAD:
            self._exec_preload(rs1, rs2)
        elif funct == FUNCT_COMPUTE_PRELOADED:
            self._exec_compute(rs1, rs2, preloaded=True)
        elif funct == FUNCT_COMPUTE_ACCUMULATED:
            self._exec_compute(rs1, rs2, preloaded=False)
        elif funct == FUNCT_FLUSH:
            return None
        elif funct == FUNCT_COUNTER:
            return self._exec_counter(rs1)
        elif funct == FUNCT_EXT_CONFIG_REQUANT:
            self._exec_ext_config_requant(rs1, rs2)
        elif funct == FUNCT_EXT_CONFIG_DW:
            self._exec_ext_config_dw(rs1, rs2)
        elif funct == FUNCT_EXT_EXEC_DW:
            self._exec_ext_dw(rs1, rs2)
        elif funct == FUNCT_EXT_STREAM_WS:
            self._exec_ext_stream_ws(rs1, rs2)
        else:
            raise ValueError(f"Unsupported funct7: 0x{funct:02x}")
        return None

    def run(self, program: List[Tuple[int, int, int]]) -> List[Optional[int]]:
        return [self.step(f, r1, r2) for (f, r1, r2) in program]

    def _exec_config(self, rs1: int, rs2: int) -> None:
        cfg_type = rs1 & 0x3
        if cfg_type == CONFIG_EX:
            df = (rs1 >> 2) & 1
            if df != DATAFLOW_WS:
                raise NotImplementedError("v0.1 NPU only supports Weight-Stationary (WS) dataflow")
            self.ex_cfg.dataflow = df
            self.ex_cfg.activation = (rs1 >> 3) & 0x3
            self.ex_cfg.a_transpose = bool((rs1 >> 8) & 1)
            self.ex_cfg.b_transpose = bool((rs1 >> 9) & 1)
            self.ex_cfg.in_shift = rs2 & 0xFFFFFFFF
            acc_scale = (rs2 >> 32) & 0xFFFFFFFF
            if acc_scale != 0 and acc_scale != ACC_SCALE_KEEP:
                self.st_cfg.acc_scale_bits = acc_scale
        elif cfg_type == CONFIG_LD:
            ld_id = (rs1 >> 3) & 0x3
            if ld_id > 2:
                raise ValueError(f"Invalid load config id: {ld_id}")
            cfg = self.ld_cfg[ld_id]
            cfg.shrink = bool((rs1 >> 2) & 1)
            pr = (rs1 >> 8) & 0xF
            cfg.pixel_repeats = 1 if pr == 0 else pr
            bs = (rs1 >> 16) & 0x1FFF
            cfg.block_stride = self.dim if bs == 0 else bs
            cfg.scale_bits = (rs1 >> 32) & 0xFFFFFFFF
            cfg.dram_stride = rs2 & 0xFFFFFFFFFF
        elif cfg_type == CONFIG_ST:
            self.st_cfg.activation = (rs1 >> 2) & 0x3
            pool_stride = (rs1 >> 4) & 0x3
            if pool_stride != 0:
                raise NotImplementedError("v0.1 NPU does not implement hardware max-pooling")
            self.st_cfg.dram_stride = rs2 & 0xFFFFFFFF
            acc_scale = (rs2 >> 32) & 0xFFFFFFFF
            if acc_scale != ACC_SCALE_KEEP:
                self.st_cfg.acc_scale_bits = acc_scale
        else:
            raise NotImplementedError(f"Unsupported config subtype: {cfg_type}")

    def _exec_mvin(self, ld_id: int, rs1: int, rs2: int) -> None:
        cfg = self.ld_cfg[ld_id]
        dram_addr = rs1
        laddr = LocalAddr.decode(rs2 & 0xFFFFFFFF)
        cols = (rs2 >> 32) & 0x7F
        rows = (rs2 >> 48) & 0xF
        if laddr.is_garbage() or rows == 0 or cols == 0:
            return

        blocks = (cols + self.dim - 1) // self.dim
        elem_bytes = 4 if (laddr.is_acc_addr and not cfg.shrink) else 1

        for blk in range(blocks):
            blk_cols = min(self.dim, cols - blk * self.dim)
            for r in range(rows):
                local_row = laddr.addr + blk * cfg.block_stride + r
                row_dram = dram_addr + r * cfg.dram_stride + blk * self.dim * elem_bytes

                if dram_addr == 0:
                    vals = [0] * self.dim
                elif elem_bytes == 4:
                    vals = self.read_dram_i32(row_dram, blk_cols) + [0] * (self.dim - blk_cols)
                    self.stats["mvin_bytes"] += blk_cols * 4
                else:
                    vals = self.read_dram_i8(row_dram, blk_cols) + [0] * (self.dim - blk_cols)
                    self.stats["mvin_bytes"] += blk_cols

                if laddr.is_acc_addr:
                    idx = local_row % self.acc_rows
                    for c in range(self.dim):
                        if laddr.accumulate:
                            self.acc[idx][c] = s32(self.acc[idx][c] + vals[c])
                        else:
                            self.acc[idx][c] = s32(vals[c])
                else:
                    idx = local_row % self.spad_rows
                    for c in range(self.dim):
                        self.spad[idx][c] = clamp_i8(vals[c])

    def _exec_mvout(self, rs1: int, rs2: int) -> None:
        dram_addr = rs1
        laddr = LocalAddr.decode(rs2 & 0xFFFFFFFF)
        cols = (rs2 >> 32) & 0x7F
        rows = (rs2 >> 48) & 0xF
        if laddr.is_garbage() or rows == 0 or cols == 0:
            return

        blocks = (cols + self.dim - 1) // self.dim
        full_acc = laddr.is_acc_addr and laddr.read_full_acc_row
        elem_bytes = 4 if full_acc else 1

        for blk in range(blocks):
            blk_cols = min(self.dim, cols - blk * self.dim)
            for r in range(rows):
                local_row = laddr.addr + blk * self.dim + r
                row_dram = dram_addr + r * self.st_cfg.dram_stride + blk * self.dim * elem_bytes
                if full_acc:
                    idx = local_row % self.acc_rows
                    vals = [self.acc[idx][c] for c in range(blk_cols)]
                    self.write_dram_i32(row_dram, vals)
                    self.stats["mvout_bytes"] += blk_cols * 4
                elif laddr.is_acc_addr:
                    idx = local_row % self.acc_rows
                    vals = [self._requant_acc_elem(self.acc[idx][c]) for c in range(blk_cols)]
                    self.write_dram_i8(row_dram, vals)
                    self.stats["mvout_bytes"] += blk_cols
                else:
                    idx = local_row % self.spad_rows
                    vals = [self.spad[idx][c] for c in range(blk_cols)]
                    self.write_dram_i8(row_dram, vals)
                    self.stats["mvout_bytes"] += blk_cols

    def _exec_preload(self, rs1: int, rs2: int) -> None:
        b_addr = LocalAddr.decode(rs1 & 0xFFFFFFFF)
        b_cols = (rs1 >> 32) & 0xFFFF
        b_rows = (rs1 >> 48) & 0xFFFF
        c_addr = LocalAddr.decode(rs2 & 0xFFFFFFFF)
        c_cols = (rs2 >> 32) & 0xFFFF
        c_rows = (rs2 >> 48) & 0xFFFF

        # In WS mode, preload loads weight matrix B into w_preload (unless garbage)
        # and binds destination Accumulator address C.
        if not b_addr.is_garbage():
            b_mat = self._read_spad_matrix(b_addr, b_rows, b_cols)
            if self.ex_cfg.b_transpose:
                b_mat = [[b_mat[c][r] for c in range(self.dim)] for r in range(self.dim)]
            self.w_preload = b_mat

        self.preload_c_addr = c_addr
        self.preload_c_cols = c_cols
        self.preload_c_rows = c_rows

    def _exec_compute(self, rs1: int, rs2: int, preloaded: bool) -> None:
        a_addr = LocalAddr.decode(rs1 & 0xFFFFFFFF)
        a_cols = (rs1 >> 32) & 0xFFFF
        a_rows = (rs1 >> 48) & 0xFFFF
        d_addr = LocalAddr.decode(rs2 & 0xFFFFFFFF)
        d_cols = (rs2 >> 32) & 0xFFFF
        d_rows = (rs2 >> 48) & 0xFFFF

        if preloaded:
            self.w_active = [row[:] for row in self.w_preload]

        a_mat = self._read_spad_matrix(a_addr, a_rows, a_cols)
        if self.ex_cfg.a_transpose:
            a_mat = [[a_mat[c][r] for c in range(self.dim)] for r in range(self.dim)]
        d_mat = self._read_acc_or_spad_d(d_addr, d_rows, d_cols)

        out_rows = min(self.preload_c_rows or a_rows, self.dim)
        out_cols = min(self.preload_c_cols or self.dim, self.dim)

        # WS matrix multiply: C[i][j] = D[i][j] + sum_k A[i][k] * W_active[k][j]
        for i in range(out_rows):
            row_res = [0] * self.dim
            for j in range(out_cols):
                acc_val = d_mat[i][j]
                for k in range(self.dim):
                    acc_val += a_mat[i][k] * self.w_active[k][j]
                row_res[j] = s32(acc_val)
            self._write_acc_row(self.preload_c_addr, i, row_res, out_cols)

        self.stats["systolic_macs"] += out_rows * out_cols * self.dim

    def _exec_counter(self, rs1: int) -> int:
        if rs1 & 1:
            for k in self.stats:
                self.stats[k] = 0
            return 0
        idx = (rs1 >> 4) & 0x7
        keys = ["cmds", "mvin_bytes", "mvout_bytes", "systolic_macs", "dw_macs"]
        return self.stats[keys[idx]] if idx < len(keys) else 0

    # --- Custom v0.1 extensions ---
    def _exec_ext_config_requant(self, rs1: int, rs2: int) -> None:
        self.req_cfg.enable = bool(rs1 & 1)
        self.req_cfg.activation = (rs1 >> 1) & 0x3
        self.req_cfg.rshift = (rs1 >> 8) & 0x3F
        self.req_cfg.out_zp = s8((rs1 >> 16) & 0xFF)
        self.req_cfg.mult = s32(rs2 & 0xFFFFFFFF)

    def _exec_ext_config_dw(self, rs1: int, rs2: int) -> None:
        self.dw_cfg.k_h = rs1 & 0xF
        self.dw_cfg.k_w = (rs1 >> 4) & 0xF
        self.dw_cfg.stride = (rs1 >> 8) & 0xF
        self.dw_cfg.in_w = (rs1 >> 16) & 0xFF
        self.dw_cfg.out_w = (rs1 >> 24) & 0xFF
        self.dw_cfg.in_row_stride = rs2 & 0xFFFF
        self.dw_cfg.out_row_stride = (rs2 >> 16) & 0xFFFF

    def _exec_ext_dw(self, rs1: int, rs2: int) -> None:
        in_addr = LocalAddr.decode(rs1 & 0xFFFFFFFF)
        w_addr = LocalAddr.decode((rs1 >> 32) & 0xFFFFFFFF)
        out_addr = LocalAddr.decode(rs2 & 0xFFFFFFFF)
        out_rows = (rs2 >> 32) & 0xFF
        out_cols = (rs2 >> 40) & 0xFF
        if out_addr.is_garbage() or out_rows == 0 or out_cols == 0:
            return

        cfg = self.dw_cfg
        in_row_stride = cfg.in_row_stride or cfg.in_w
        out_row_stride = cfg.out_row_stride or cfg.out_w or out_cols

        # Load k_h * k_w weight rows (each row = DIM channels) from Scratchpad
        w_taps: List[List[int]] = []
        for kr in range(cfg.k_h):
            for kc in range(cfg.k_w):
                w_row = (w_addr.addr + kr * cfg.k_w + kc) % self.spad_rows
                w_taps.append(self.spad[w_row][:])

        # Execute 1D channel-parallel sliding window over (out_rows, out_cols)
        for orow in range(out_rows):
            for ocol in range(out_cols):
                acc_vec = [0] * self.dim
                tap_idx = 0
                for kr in range(cfg.k_h):
                    ir = orow * cfg.stride + kr
                    for kc in range(cfg.k_w):
                        ic = ocol * cfg.stride + kc
                        sp_row = (in_addr.addr + ir * in_row_stride + ic) % self.spad_rows
                        act_vec = self.spad[sp_row]
                        w_vec = w_taps[tap_idx]
                        for ch in range(self.dim):
                            acc_vec[ch] += act_vec[ch] * w_vec[ch]
                        tap_idx += 1
                out_offset = orow * out_row_stride + ocol
                self._write_acc_row(out_addr, out_offset, acc_vec, self.dim)

        self.stats["dw_macs"] += out_rows * out_cols * cfg.k_h * cfg.k_w * self.dim

    def _exec_ext_stream_ws(self, rs1: int, rs2: int) -> None:
        a_base = rs1 & 0x1FFF
        a_stride = (rs1 >> 13) & 0x1FFF
        a_cols = min(self.dim, (rs1 >> 26) & 0xF)
        b_addr = (rs1 >> 32) & 0x1FFF
        b_rows = min(self.dim, (rs1 >> 45) & 0xF)
        b_cols = min(self.dim, (rs1 >> 49) & 0xF)
        b_skip = bool((rs1 >> 53) & 1)

        c_base = rs2 & 0x3FF
        c_accum = bool((rs2 >> 10) & 1)
        c_cols = min(self.dim, (rs2 >> 12) & 0xF)
        out_rows = (rs2 >> 16) & 0x1FF
        out_cols = (rs2 >> 25) & 0x1FF
        total_pix = (rs2 >> 34) & 0x3FF
        if out_rows == 0 or out_cols == 0 or total_pix == 0:
            return

        if not b_skip:
            b_mat = self._read_spad_matrix(LocalAddr(addr=b_addr), b_rows, b_cols)
            self.w_preload = b_mat
            self.w_active = [row[:] for row in b_mat]

        c_laddr = LocalAddr(addr=c_base, is_acc_addr=True, accumulate=c_accum)
        pix = 0
        for sr in range(out_rows):
            row_sp = a_base + sr * a_stride
            for sc in range(out_cols):
                sp_idx = (row_sp + sc) % self.spad_rows
                a_vec = [self.spad[sp_idx][k] if k < a_cols else 0 for k in range(self.dim)]
                row_res = [0] * self.dim
                for j in range(c_cols):
                    acc_val = 0
                    for k in range(self.dim):
                        acc_val += a_vec[k] * self.w_active[k][j]
                    row_res[j] = s32(acc_val)
                self._write_acc_row(c_laddr, pix, row_res, c_cols)
                pix += 1
        self.stats["systolic_macs"] += total_pix * self.dim * self.dim

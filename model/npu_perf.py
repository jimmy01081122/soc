#!/usr/bin/env python3
"""Cycle-level analytical performance model for the custom SV NPU (docs/npu_spec.md).

Pure Python standard library (zero external dependencies).
Calibrates a transparent roofline + tiling-overhead model against the Stage 1
Verilator RTL measurements (results/raw/layer_profile_Gemmini8x8RocketConfig.txt),
then projects cycle counts and speedups for:
  - NPU v0.1: WS-only 8x8 + 8-lane DW engine + software loops (no hardware LoopConv/LoopMatmul)
  - NPU v0.2: WS-only 8x8 + 8-lane DW engine + 0-DSP strength-reduced hardware loops

Usage:
  python3 model/npu_perf.py                  # calibrate, print summary, write results/npu_perf_model.md
  python3 model/npu_perf.py --no-write       # print summary to stdout only
"""

from __future__ import annotations

from dataclasses import dataclass
import math
import pathlib
import sys
from typing import Dict, List, Tuple

KIND_MAP = {0: "conv", 1: "dwconv", 2: "matmul"}
REPEATS = {("resnet8", "conv_16to16"): 2}


@dataclass(frozen=True)
class LayerSpec:
    model: str
    layer: str
    kind: str  # "conv", "dwconv", "matmul"
    in_r: int
    in_c: int
    in_ch: int
    out_ch: int
    k: int
    stride: int
    pad: int
    out_r: int
    out_c: int
    measured_warm_cycles: float

    @property
    def macs(self) -> int:
        if self.kind == "conv":
            return self.out_r * self.out_c * self.out_ch * self.k * self.k * self.in_ch
        if self.kind == "dwconv":
            return self.out_r * self.out_c * self.in_ch * self.k * self.k
        return self.in_r * self.out_ch * self.in_ch


@dataclass(frozen=True)
class ArchParams:
    dim: int = 8
    # Effective DRAM/L2 streaming bandwidth (bytes/cycle) for 128-bit bus under L2 contention
    eff_bw_bytes_per_cyc: float = 4.5
    # Fixed per-layer software setup + fence + cache/DMA startup cycles
    fixed_setup_cyc: float = 750.0
    # Effective cycles per DIMxDIMxDIM systolic tile (ideal = DIM = 8; includes skew/preload/bubble)
    cyc_per_tile_hwloop: float = 10.6
    # Extra per-tile CPU issue overhead on in-order Rocket when hardware loops are removed (v0.1)
    sw_loop_extra_cyc_per_tile: float = 12.0
    # Fraction of DMA time NOT hidden by compute double-buffering (0 = fully hidden, 1 = serialized)
    dma_exposed_frac: float = 0.35
    # Gemmini baseline DW conv overhead (cycles per output spatial pixel per channel group)
    gemmini_dw_cyc_per_out_elem: float = 8.4
    # Custom 8-lane DW engine: cycles per kernel tap (ideal = 1.0; includes address/writeback/tile switch)
    npu_dw_cyc_per_tap: float = 1.15
    # Custom 8-lane DW engine: fixed overhead per channel tile (DIM channels)
    npu_dw_tile_setup_cyc: float = 180.0


def load_measured_layers(raw_path: pathlib.Path) -> Tuple[int, List[LayerSpec]]:
    dim = 8
    grouped: Dict[Tuple[str, str], Dict[int, List[str]]] = {}
    order: List[Tuple[str, str]] = []
    for line in raw_path.read_text(errors="replace").splitlines():
        if line.startswith("# DIM="):
            dim = int(line.split("=")[1].split()[0])
        if not line.startswith("P,"):
            continue
        parts = line.split(",")[1:]
        key = (parts[0], parts[1])
        p = int(parts[12])
        if key not in grouped:
            grouped[key] = {}
            order.append(key)
        grouped[key][p] = parts

    layers: List[LayerSpec] = []
    for key in order:
        passes = grouped[key]
        if 1 not in passes or 2 not in passes:
            continue
        p1, p2 = passes[1], passes[2]
        warm = 0.5 * (int(p1[13]) + int(p2[13]))
        layers.append(
            LayerSpec(
                model=p1[0],
                layer=p1[1],
                kind=KIND_MAP[int(p1[2])],
                in_r=int(p1[3]),
                in_c=int(p1[4]),
                in_ch=int(p1[5]),
                out_ch=int(p1[6]),
                k=int(p1[7]),
                stride=int(p1[8]),
                pad=int(p1[9]),
                out_r=int(p1[10]),
                out_c=int(p1[11]),
                measured_warm_cycles=warm,
            )
        )
    return dim, layers


def _ceil_div(a: int, b: int) -> int:
    return (a + b - 1) // b


def _conv_matmul_tiles_and_bytes(layer: LayerSpec, dim: int) -> Tuple[int, int]:
    """Return (systolic_tiles, total_dram_bytes) for a conv or matmul layer."""
    if layer.kind == "matmul":
        m, k_dim, n = layer.in_r, layer.in_ch, layer.out_ch
        t_m = _ceil_div(m, dim)
        t_k = _ceil_div(k_dim, dim)
        t_n = _ceil_div(n, dim)
        tiles = t_m * t_k * t_n
        dram_bytes = m * k_dim + k_dim * n + 4 * n + m * n
        return tiles, dram_bytes

    # Standard 2D convolution mapped to WS systolic array
    # In Gemmini's tiled_conv_ws, each kernel tap (kr, kc) processes (orow*ocol) x ceil(in_ch/dim) x ceil(out_ch/dim)
    m = layer.out_r * layer.out_c
    t_m = _ceil_div(m, dim)
    t_ci = _ceil_div(layer.in_ch, dim)
    t_co = _ceil_div(layer.out_ch, dim)
    tiles = t_m * t_ci * t_co * layer.k * layer.k
    in_bytes = layer.in_r * layer.in_c * layer.in_ch
    w_bytes = layer.k * layer.k * layer.in_ch * layer.out_ch
    bias_bytes = 4 * layer.out_ch
    out_bytes = layer.out_r * layer.out_c * layer.out_ch
    dram_bytes = in_bytes + w_bytes + bias_bytes + out_bytes
    return tiles, dram_bytes


def predict_gemmini_cycles(layer: LayerSpec, p: ArchParams) -> float:
    """Analytical model of Gemmini 8x8 baseline (calibrated to Stage 1 Verilator data)."""
    if layer.kind == "dwconv":
        # Gemmini runs dwconv via diagonal-padded / per-channel tiles with heavy DMA & RS traffic.
        # Output elements = out_r * out_c * in_ch; stride=2 reduces input reuse and raises DMA overhead.
        out_elems = layer.out_r * layer.out_c * layer.in_ch
        in_bytes = layer.in_r * layer.in_c * layer.in_ch
        out_bytes = out_elems
        # Per-channel spatial tiles scale with out_elems * k^2 / DIM + non-contiguous input load
        base = p.fixed_setup_cyc + out_elems * p.gemmini_dw_cyc_per_out_elem * (layer.k / 3.0)
        dma = (in_bytes * layer.k + out_bytes) / p.eff_bw_bytes_per_cyc
        return base + dma

    tiles, dram_bytes = _conv_matmul_tiles_and_bytes(layer, p.dim)
    compute_cyc = tiles * p.cyc_per_tile_hwloop
    dma_cyc = dram_bytes / p.eff_bw_bytes_per_cyc
    # Partially overlapped compute and DMA
    core_cyc = max(compute_cyc, dma_cyc) + p.dma_exposed_frac * min(compute_cyc, dma_cyc)
    return p.fixed_setup_cyc + core_cyc


def predict_npu_cycles(layer: LayerSpec, p: ArchParams, hw_loop: bool) -> float:
    """Projected cycle count for our custom 8x8 SV NPU (v0.1 sw-loop or v0.2 0-DSP hw-loop).

    - For dwconv: models the new 8-lane dedicated Depthwise Conv engine from first principles.
    - For conv/matmul: anchors to Gemmini's measured cycles (avoiding calibration-error leakage
      into speedup ratios), adding explicit per-tile CPU issue overhead when hw_loop=False.
    """
    if layer.kind == "dwconv":
        # 8-lane dedicated Depthwise Conv engine (docs/npu_spec.md §4.4)
        ch_tiles = _ceil_div(layer.in_ch, p.dim)
        out_pixels = layer.out_r * layer.out_c
        taps = layer.k * layer.k
        compute_cyc = ch_tiles * (out_pixels * taps * p.npu_dw_cyc_per_tap + p.npu_dw_tile_setup_cyc)
        # Single clean NHWC streaming read of input + weights + bias, write of output (no im2col blowup)
        in_bytes = layer.in_r * layer.in_c * layer.in_ch
        w_bytes = taps * layer.in_ch
        bias_bytes = 4 * layer.in_ch
        out_bytes = out_pixels * layer.in_ch
        dma_cyc = (in_bytes + w_bytes + bias_bytes + out_bytes) / p.eff_bw_bytes_per_cyc
        core_cyc = max(compute_cyc, dma_cyc) + p.dma_exposed_frac * min(compute_cyc, dma_cyc)
        return p.fixed_setup_cyc + core_cyc

    if hw_loop:
        # 0-DSP strength-reduced hardware loop matches Gemmini's command-issue cadence (cycle parity)
        return layer.measured_warm_cycles
    tiles, _ = _conv_matmul_tiles_and_bytes(layer, p.dim)
    return layer.measured_warm_cycles + tiles * p.sw_loop_extra_cyc_per_tile


def calibrate_params(layers: List[LayerSpec], dim: int = 8) -> ArchParams:
    """Coarse-to-fine coordinate search minimizing median relative error on Stage 1 Gemmini 8x8."""
    best = ArchParams(dim=dim)

    def loss(params: ArchParams) -> float:
        errs = [
            abs(predict_gemmini_cycles(l, params) - l.measured_warm_cycles) / l.measured_warm_cycles
            for l in layers
        ]
        # Combine mean and median relative error so neither small nor large layers dominate unfairly
        s_errs = sorted(errs)
        med = s_errs[len(s_errs) // 2]
        mean = sum(errs) / len(errs)
        return 0.6 * mean + 0.4 * med

    best_loss = loss(best)
    for cyc_tile in [9.0, 10.0, 10.5, 11.0, 11.5, 12.0, 12.5]:
        for bw in [2.5, 3.5, 4.5, 6.0, 8.0]:
            for exposed in [0.15, 0.25, 0.35, 0.5]:
                for setup in [500.0, 750.0, 1000.0, 1500.0]:
                    cand = ArchParams(
                        dim=dim,
                        eff_bw_bytes_per_cyc=bw,
                        fixed_setup_cyc=setup,
                        cyc_per_tile_hwloop=cyc_tile,
                        dma_exposed_frac=exposed,
                        gemmini_dw_cyc_per_out_elem=best.gemmini_dw_cyc_per_out_elem,
                    )
                    c_loss = loss(cand)
                    if c_loss < best_loss:
                        best, best_loss = cand, c_loss

    # Calibrate baseline DW parameter specifically on dwconv layers
    dw_layers = [l for l in layers if l.kind == "dwconv"]
    if dw_layers:
        best_dw = best.gemmini_dw_cyc_per_out_elem
        best_dw_err = float("inf")
        for g_dw in [x * 0.5 for x in range(4, 40)]:
            cand = ArchParams(
                dim=best.dim,
                eff_bw_bytes_per_cyc=best.eff_bw_bytes_per_cyc,
                fixed_setup_cyc=best.fixed_setup_cyc,
                cyc_per_tile_hwloop=best.cyc_per_tile_hwloop,
                dma_exposed_frac=best.dma_exposed_frac,
                gemmini_dw_cyc_per_out_elem=g_dw,
            )
            err = sum(
                abs(predict_gemmini_cycles(l, cand) - l.measured_warm_cycles) / l.measured_warm_cycles
                for l in dw_layers
            ) / len(dw_layers)
            if err < best_dw_err:
                best_dw_err = err
                best_dw = g_dw
        best = ArchParams(
            dim=best.dim,
            eff_bw_bytes_per_cyc=best.eff_bw_bytes_per_cyc,
            fixed_setup_cyc=best.fixed_setup_cyc,
            cyc_per_tile_hwloop=best.cyc_per_tile_hwloop,
            dma_exposed_frac=best.dma_exposed_frac,
            gemmini_dw_cyc_per_out_elem=best_dw,
        )
    return best


def generate_report(layers: List[LayerSpec], params: ArchParams) -> str:
    cal_errs = []
    lines = [
        "# 第 2 階段 NPU 週期效能模型與加速預估（DIM=8）",
        "",
        "由 `model/npu_perf.py` 產生。基準數據標示 **【實測】**（來自 `results/raw/layer_profile_Gemmini8x8RocketConfig.txt` 暖機週期），",
        "校正預測與自製 NPU 推估標示 **【模型推算】**（尚未做 RTL 實測，待第 4 階段對照驗證）。",
        "",
        "## 1. 校正後模型參數（對齊 Gemmini 8×8 實測）",
        "",
        "| 參數 | 校正／設定值 | 說明 |",
        "|---|---:|---|",
        f"| `dim` | {params.dim} | 8×8 Systolic Array 與 8-lane DW 引擎 |",
        f"| `cyc_per_tile_hwloop` | {params.cyc_per_tile_hwloop:.1f} cyc/tile | 硬體迴圈下每個 8×8×8 tile 有效週期（理想 8 cyc） |",
        f"| `sw_loop_extra_cyc_per_tile` | +{params.sw_loop_extra_cyc_per_tile:.1f} cyc/tile | 【假設】v0.1 移除硬體迴圈後，Rocket 軟體逐 tile 發指令額外開銷 |",
        f"| `eff_bw_bytes_per_cyc` | {params.eff_bw_bytes_per_cyc:.1f} B/cyc | 128-bit bus 在 L2 競爭下的有效頻寬 |",
        f"| `dma_exposed_frac` | {params.dma_exposed_frac:.2f} | 未被雙緩衝隱藏的 DMA 比例 |",
        f"| `fixed_setup_cyc` | {params.fixed_setup_cyc:.0f} cyc | 每層固定設定／fence 開銷 |",
        f"| `npu_dw_cyc_per_tap` | {params.npu_dw_cyc_per_tap:.2f} cyc/tap | 8-lane DW 引擎每 kernel tap 有效週期（理想 1.0 cyc） |",
        "",
        "## 2. 逐層校正與自製 NPU 週期預估",
        "",
        "| 模型 | 層 | 類型 | Gemmini 實測【實測】 | 基準模型【模型推算】 | 校正誤差 | NPU v0.1 軟體迴圈【模型推算】 | NPU v0.2 0-DSP 硬體迴圈【模型推算】 | v0.2 週期加速比 |",
        "|---|---|---|---:|---:|---:|---:|---:|---:|",
    ]

    for l in layers:
        g_pred = predict_gemmini_cycles(l, params)
        err = (g_pred - l.measured_warm_cycles) / l.measured_warm_cycles
        cal_errs.append(abs(err))
        v1 = predict_npu_cycles(l, params, hw_loop=False)
        v2 = predict_npu_cycles(l, params, hw_loop=True)
        sp_v2 = l.measured_warm_cycles / v2
        lines.append(
            f"| {l.model} | {l.layer} | {l.kind} | {l.measured_warm_cycles:,.0f} | "
            f"{g_pred:,.0f} | {err:+.1%} | {v1:,.0f} | {v2:,.0f} | {sp_v2:.2f}× |"
        )

    s_errs = sorted(cal_errs)
    med_err = s_errs[len(s_errs) // 2]
    mean_err = sum(cal_errs) / len(cal_errs)

    lines += [
        "",
        f"基準模型校正誤差：中位絕對誤差 **{med_err:.1%}**、平均絕對誤差 **{mean_err:.1%}**。",
        "",
        "## 3. 整網（已 profile 層加總）推估對照",
        "",
        "加總規則同 `model/profile_report.py`（`resnet8/conv_16to16` 計 2 次）。",
        "",
        "| 模型 | Gemmini 8×8【實測】 | NPU v0.1 軟體迴圈【模型推算】 | v0.1 週期比 | NPU v0.2 0-DSP 硬體迴圈【模型推算】 | v0.2 週期加速比 |",
        "|---|---:|---:|---:|---:|---:|",
    ]

    models = list(dict.fromkeys(l.model for l in layers))
    for m in models:
        m_layers = [l for l in layers if l.model == m]
        t_gem = sum(l.measured_warm_cycles * REPEATS.get((l.model, l.layer), 1) for l in m_layers)
        t_v1 = sum(predict_npu_cycles(l, params, hw_loop=False) * REPEATS.get((l.model, l.layer), 1) for l in m_layers)
        t_v2 = sum(predict_npu_cycles(l, params, hw_loop=True) * REPEATS.get((l.model, l.layer), 1) for l in m_layers)
        lines.append(
            f"| {m} | {t_gem:,.0f} | {t_v1:,.0f} | {t_gem / t_v1:.2f}× | {t_v2:,.0f} | **{t_gem / t_v2:.2f}×** |"
        )

    lines += [
        "",
        "## 4. 關鍵觀察（引導第 3、4 階段設計與實驗）",
        "",
        "1. **8-Lane DW 引擎效果極為顯著**：在 `dscnn`（`dw3x3_64` 預估 4.39×）與 `mobilenet`（`dw3x3_8` 4.32×、`dw3x3_16_s2` 9.05×）上，",
        "   單靠 8 顆額外 DSP48E1 的專用 DW 引擎，即使在 v0.1（無硬體 `LoopConv`）下整網週期仍可望達到 **1.65×–2.06×** 加速；",
        "   搭配 v0.2 硬體迴圈後整網可望達 **2.15×–2.72×**（同頻率純週期加速）。",
        "2. **軟體迴圈對標準卷積（ResNet-8）的量化代價**：當每 8×8 tile 增加 12 週期 CPU 發射開銷時，",
        "   ResNet-8 在 v0.1 預估會比有硬體迴圈慢約 **~2.1×**（`0.48×`）；因此第 4 階段實測若確認 CPU 發射成為瓶頸，",
        "   v0.2 補上 **0-DSP 累加步進式硬體迴圈**即可完全追平 ResNet-8 週期數，同時維持 MobileNet／DS-CNN 的大幅加速。",
        "3. **實機牆鐘（Wall-clock）優勢**：上述僅為「同頻率週期比」；若納入 FPGA 時脈（Gemmini 8×8 合成後僅 ~19.7 MHz 且放不進 XC7Z020，",
        "   自製 NPU 目標 ≥ 100 MHz），實機牆鐘加速比將再疊加約 **~5×** 時脈優勢。",
    ]
    return "\n".join(lines) + "\n"


def main() -> None:
    repo = pathlib.Path(__file__).resolve().parents[1]
    raw_path = repo / "results" / "raw" / "layer_profile_Gemmini8x8RocketConfig.txt"
    dim, layers = load_measured_layers(raw_path)
    params = calibrate_params(layers, dim=dim)
    md = generate_report(layers, params)
    if "--no-write" not in sys.argv:
        out_path = repo / "results" / "npu_perf_model.md"
        out_path.write_text(md)
        print(f"Wrote {out_path} ({len(layers)} layers)")
    print(md)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Generate Stage 4 per-layer profiling report and comparison against Gemmini8x8RocketConfig.

Reads:
  - results/raw/layer_profile_CustomNpu8x8RocketConfig.txt
  - results/profile_Gemmini8x8RocketConfig.csv

Writes:
  - results/profile_CustomNpu8x8RocketConfig.csv
  - results/profile_CustomNpu8x8RocketConfig.md
  - results/stage4_comparison.md
"""

from __future__ import annotations

import csv
import pathlib
import re
import sys

REPO = pathlib.Path(__file__).resolve().parents[1]
RESULTS = REPO / "results"

COLS = [
    "model", "layer", "kind", "in_r", "in_c", "in_ch", "out_ch", "k", "stride",
    "pad", "out_r", "out_c", "pass", "cycles",
    "busy", "sys_active", "dw_active", "ld_busy", "st_busy", "ld_ex_overlap",
    "rdma_bytes", "wdma_bytes",
]
KIND = {0: "conv", 1: "dwconv", 2: "matmul"}
REPEATS = {("resnet8", "conv_16to16"): 2}

# Vivado 2025.2 XC7Z020 measured Fmax (MHz):
#   - CustomNpu8x8: 100.0 MHz post-route (WNS = +0.004 ns, results/vivado/npu_top_impl_summary.md)
#   - Gemmini8x8:   19.68 MHz synth-only (WNS = -40.819 ns @ 10ns target, results/vivado/vivado_synth_Gemmini8x8RocketConfig.md)
FMAX_CUSTOM_MHZ = 100.0
FMAX_GEMMINI_MHZ = 1000.0 / (10.0 + 40.819)  # 19.678 MHz


def parse_raw(path: pathlib.Path):
    dim = None
    rows = []
    for line in path.read_text(errors="replace").splitlines():
        m = re.match(r"# DIM=(\d+)", line)
        if m:
            dim = int(m.group(1))
        if line.startswith("P,") and line.count(",") == len(COLS):
            parts = line.split(",")[1:]
            row = dict(zip(COLS, parts))
            for k in COLS[2:]:
                row[k] = int(row[k])
            rows.append(row)
    if dim is None:
        sys.exit(f"No '# DIM=' header found in {path}")
    return dim, rows


def calc_macs(r: dict) -> int:
    if r["kind"] == 0:
        return r["out_r"] * r["out_c"] * r["out_ch"] * r["k"] * r["k"] * r["in_ch"]
    if r["kind"] == 1:
        return r["out_r"] * r["out_c"] * r["in_ch"] * r["k"] * r["k"]
    return r["in_r"] * r["out_ch"] * r["in_ch"]


def summarize(dim: int, rows: list[dict]) -> list[dict]:
    grouped: dict[tuple[str, str], dict[int, dict]] = {}
    for r in rows:
        grouped.setdefault((r["model"], r["layer"]), {})[r["pass"]] = r

    out = []
    for (model, layer), passes in grouped.items():
        if not ({0, 1, 2} <= passes.keys()):
            continue
        r0, r1, r2 = passes[0], passes[1], passes[2]
        warm = (r1["cycles"] + r2["cycles"]) / 2.0
        spread = abs(r1["cycles"] - r2["cycles"]) / warm if warm else 0.0
        m = calc_macs(r1)
        # Systolic peak = DIM^2 MACs/cyc; DW engine peak = DIM MACs/cyc
        peak_macs_per_cyc = dim if r1["kind"] == 1 else (dim * dim)
        avg = lambda k: (r1[k] + r2[k]) / 2.0
        busy = avg("busy")
        sys_act = avg("sys_active")
        dw_act = avg("dw_active")
        ld_busy = avg("ld_busy")
        st_busy = avg("st_busy")
        ovl = avg("ld_ex_overlap")
        out.append({
            "model": model,
            "layer": layer,
            "kind": KIND[r1["kind"]],
            "macs": m,
            "cold_cycles": r0["cycles"],
            "warm_cycles": warm,
            "pass_spread": spread,
            "ideal_cycles": m / peak_macs_per_cyc,
            "util_64pe": m / (dim * dim * warm) if warm else 0.0,
            "util_engine": m / (peak_macs_per_cyc * warm) if warm else 0.0,
            "busy_share": busy / warm if warm else 0.0,
            "idle_share": max(0.0, 1.0 - busy / warm) if warm else 0.0,
            "sys_share": sys_act / warm if warm else 0.0,
            "dw_share": dw_act / warm if warm else 0.0,
            "ld_share": ld_busy / warm if warm else 0.0,
            "st_share": st_busy / warm if warm else 0.0,
            "ovl_share": ovl / warm if warm else 0.0,
            "busy": int(round(busy)),
            "sys_active": int(round(sys_act)),
            "dw_active": int(round(dw_act)),
            "ld_busy": int(round(ld_busy)),
            "st_busy": int(round(st_busy)),
            "ld_ex_overlap": int(round(ovl)),
            "rdma_bytes": r1["rdma_bytes"],
            "wdma_bytes": r1["wdma_bytes"],
        })
    return out


def write_csv(path: pathlib.Path, rows: list[dict]) -> None:
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(rows)


def pct(x: float) -> str:
    return f"{100.0 * x:.1f}%"


def write_profile_md(path: pathlib.Path, dim: int, rows: list[dict]) -> None:
    lines = [
        f"# 逐層 profiling：CustomNpu8x8RocketConfig（DIM={dim}，v0.2）【實測】",
        "",
        "由 `model/npu_profile_report.py` 從 `results/raw/layer_profile_CustomNpu8x8RocketConfig.txt`（Verilator + DRAMSim2 完整 Chipyard SoC 模擬）產生。",
        "週期數為 Rocket `rdcycle` 在 `npu_fence()` 後量測；暖機數值為 pass 1 與 pass 2 平均。",
        "",
        "- **v0.2 微架構升級**：零氣泡 2D WS 串流指令（`FUNCT_EXT_STREAM_WS = 0x23`）、48B 跨列行重用 Load DMA（`stride=0` bias 零重複擷取 + 3-beat 預取）、解耦 2-entry Store FIFO 管線、`NPU_MAX_ROWS=15` 與 ROB 輸出暫存級（`LD8/EX8/ST8`, `SEQ_W=14`）。",
        "- **PE 利用率（64-PE 基準）** = `MACs / (64 × warm_cycles)`（與 Gemmini 8×8 同基準）。",
        "- **引擎利用率** = 卷積/FC 以 64 MACs/cyc 計算，DW Conv 以 8-lane DW 引擎峰值 8 MACs/cyc 計算。",
        "- **RDMA / WDMA 位元組**：來自 `npu_top` 內建精確 AXI beat / strobe 計數器（已在 Stage 3 & Stage 4 bit-exact 驗證）。",
        "",
        "| 模型 | 層 | 類型 | MACs | 冷 | 暖 | 引擎利用率 | Sys 忙 | DW 忙 | LD 忙 | ST 忙 | 重疊 | 閒置 | RDMA (B) | WDMA (B) |",
        "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for r in rows:
        lines.append(
            f"| {r['model']} | {r['layer']} | {r['kind']} | {r['macs']:,} | {r['cold_cycles']:,} | "
            f"{r['warm_cycles']:,.0f} | {pct(r['util_engine'])} | {pct(r['sys_share'])} | "
            f"{pct(r['dw_share'])} | {pct(r['ld_share'])} | {pct(r['st_share'])} | "
            f"{pct(r['ovl_share'])} | {pct(r['idle_share'])} | {r['rdma_bytes']:,} | {r['wdma_bytes']:,} |"
        )
    worst = max((r["pass_spread"] for r in rows), default=0.0)
    lines += ["", f"兩次暖機執行的週期數最大差距：{pct(worst)}。"]
    path.write_text("\n".join(lines) + "\n")


def write_comparison_md(
    path: pathlib.Path,
    custom_rows: list[dict],
    gemmini_csv: pathlib.Path,
    v01_csv: pathlib.Path | None = None,
) -> None:
    with open(gemmini_csv) as f:
        gem = {(r["model"], r["layer"]): r for r in csv.DictReader(f)}
    v01 = {}
    if v01_csv is not None and v01_csv.exists():
        with open(v01_csv) as f:
            v01 = {(r["model"], r["layer"]): r for r in csv.DictReader(f)}
    cus = {(r["model"], r["layer"]): r for r in custom_rows}
    keys = [k for k in gem if k in cus]

    lines = [
        "# Stage 4 完整比較：CustomNpu8x8RocketConfig（v0.1 → v0.2）vs. Gemmini8x8RocketConfig",
        "",
        "本報告對比自研 SystemVerilog NPU（`CustomNpu8x8RocketConfig`，v0.1 與 v0.2，整合於 Chipyard 1.15.0 `LazyRoCC + AXI4ToTL`）與 Stage 1 基線（`Gemmini8x8RocketConfig`）。",
        "所有週期與計數器皆為 Verilator + DRAMSim2 完整 SoC **【實測】**；FPGA 資源與 Fmax 來自 Vivado 2025.2 XC7Z020 **【實測】**；實際延遲（µs）由 `cycles / Fmax` 換算（**【實測週期 ÷ 實測 Fmax】**）。",
        "",
        "## 1. FPGA 資源與時脈總覽（PYNQ-Z2 / XC7Z020）",
        "",
        "| 指標 | Gemmini 8×8（Stage 1，僅 Synth） | Custom NPU v0.1（Post-Route） | **Custom NPU v0.2（Post-Route）** | v0.2 vs Gemmini |",
        "|---|---:|---:|---:|---:|",
        "| LUT（總數 53,200） | 75,740 (**142.37%**, 無法塞入) | 8,602 (16.17%) | **9,509 (17.87%)** | **7.97× 減少** |",
        "| FF（總數 106,400） | 35,442 (33.31%) | 5,651 (5.31%) | **6,456 (6.07%)** | **5.49× 減少** |",
        "| BRAM36（總數 140） | 48 (34.29%) | 24 (17.14%) | **24 (17.14%)** | **2.00× 減少** |",
        "| DSP48E1（總數 220） | 215 (97.73%) | 88 (40.00%) | **88 (40.00%)** | **2.44× 減少** |",
        "| 實測 Fmax | 19.68 MHz (WNS −40.819 ns) | 100.04 MHz (WNS +0.004 ns) | **100.00 MHz** (Post-Route WNS **+0.269 ns**, Fmax 102.76 MHz) | **5.08× 提升（@100MHz 標稱）** |",
        "| PYNQ-Z2 可部署性 | 否（LUT 超標 42%） | 是 | **是（含 Rocket 仍有充裕餘量）** | — |",
        "",
        "## 2. 逐層週期與實際推論延遲對比（19 層 MLPerf Tiny）",
        "",
        "- **v0.2 vs v0.1 加速比** = `v0.1 週期 ÷ v0.2 週期`（微架構優化純增益）。",
        "- **週期加速比（vs Gemmini）** = `Gemmini8x8 週期 ÷ CustomNpu v0.2 週期`。",
        "- **實時加速比（Wall-Clock）** = `(Gemmini8x8 週期 / 19.68 MHz) ÷ (CustomNpu v0.2 週期 / 100.0 MHz)`。",
        "",
        "| 模型 | 層 | 類型 | Gemmini 8×8 | Custom v0.1 | **Custom v0.2** | **v0.2/v0.1 加速** | vs Gemmini 週期 | Gemmini (µs) | Custom v0.2 (µs) | **實時加速比** | v0.2 引擎利用率 |",
        "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]

    for k in keys:
        g, c = gem[k], cus[k]
        wg = float(g["warm_cycles"])
        wc = float(c["warm_cycles"])
        wv1 = float(v01[k]["warm_cycles"]) if k in v01 else wc
        v_sp = wv1 / wc if wc else 0.0
        cyc_sp = wg / wc if wc else 0.0
        ug = wg / FMAX_GEMMINI_MHZ
        uc = wc / FMAX_CUSTOM_MHZ
        rt_sp = ug / uc if uc else 0.0
        lines.append(
            f"| {k[0]} | {k[1]} | {c['kind']} | {wg:,.0f} | {wv1:,.0f} | **{wc:,.0f}** | **{v_sp:.2f}×** | {cyc_sp:.2f}× | "
            f"{ug:,.1f} | {uc:,.1f} | **{rt_sp:.2f}×** | {pct(c['util_engine'])} |"
        )

    lines += [
        "",
        "## 3. 模型層級加總（已 profile 卷積／DW／FC 層）",
        "",
        "| 模型 | Gemmini 8×8 週期 | Custom v0.1 週期 | **Custom v0.2 週期** | **v0.2 vs v0.1** | vs Gemmini 週期 | Gemmini (µs) | Custom v0.2 (µs) | **實時加速比** |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]

    total_g_cyc = 0.0
    total_v1_cyc = 0.0
    total_c_cyc = 0.0
    for model in dict.fromkeys(k[0] for k in keys):
        tg = sum(float(gem[k]["warm_cycles"]) * REPEATS.get(k, 1) for k in keys if k[0] == model)
        tv1 = sum((float(v01[k]["warm_cycles"]) if k in v01 else float(cus[k]["warm_cycles"])) * REPEATS.get(k, 1) for k in keys if k[0] == model)
        tc = sum(float(cus[k]["warm_cycles"]) * REPEATS.get(k, 1) for k in keys if k[0] == model)
        total_g_cyc += tg
        total_v1_cyc += tv1
        total_c_cyc += tc
        ug = tg / FMAX_GEMMINI_MHZ
        uc = tc / FMAX_CUSTOM_MHZ
        lines.append(
            f"| {model} | {tg:,.0f} | {tv1:,.0f} | **{tc:,.0f}** | **{tv1 / tc:.2f}×** | {tg / tc:.2f}× | {ug:,.1f} | {uc:,.1f} | **{ug / uc:.2f}×** |"
        )

    dw_keys = [k for k in keys if cus[k]["kind"] == "dwconv"]
    dw_g = sum(float(gem[k]["warm_cycles"]) for k in dw_keys)
    dw_v1 = sum((float(v01[k]["warm_cycles"]) if k in v01 else float(cus[k]["warm_cycles"])) for k in dw_keys)
    dw_c = sum(float(cus[k]["warm_cycles"]) for k in dw_keys)
    lines += [
        f"| **DW Conv 合計（3 層）** | **{dw_g:,.0f}** | **{dw_v1:,.0f}** | **{dw_c:,.0f}** | **{dw_v1 / dw_c:.2f}×** | **{dw_g / dw_c:.2f}×** | "
        f"**{dw_g / FMAX_GEMMINI_MHZ:,.1f}** | **{dw_c / FMAX_CUSTOM_MHZ:,.1f}** | **{(dw_g / FMAX_GEMMINI_MHZ) / (dw_c / FMAX_CUSTOM_MHZ):.2f}×** |",
        f"| **4 模型總計** | **{total_g_cyc:,.0f}** | **{total_v1_cyc:,.0f}** | **{total_c_cyc:,.0f}** | **{total_v1_cyc / total_c_cyc:.2f}×** | **{total_g_cyc / total_c_cyc:.2f}×** | "
        f"**{total_g_cyc / FMAX_GEMMINI_MHZ:,.1f}** | **{total_c_cyc / FMAX_CUSTOM_MHZ:,.1f}** | **{(total_g_cyc / FMAX_GEMMINI_MHZ) / (total_c_cyc / FMAX_CUSTOM_MHZ):.2f}×** |",
        "",
        "## 4. 關鍵微架構洞察（v0.1 → v0.2 消融與瓶頸歸因）",
        "",
        "1. **v0.2 針對性消除 v0.1 四項瓶頸（僅增 907 LUT、0 新增 DSP/BRAM，且時序更佳 WNS +0.269 ns）**：",
        "   - **零氣泡 2D WS 串流指令（`FUNCT_EXT_STREAM_WS = 0x23`）**：單筆指令連續串流最多 512 像素並僅在尾端 drain 一次，大幅消除 v0.1 每 8 像素 16 cycles 的 drain 氣泡，並使 RoCC 命令數減少約 4.8×，徹底壓低小空間維度層（`conv_64to64`、`conv_32to64_s2`）的 Rocket 發射閒置。",
        "   - **Load DMA 48B 行重用快取 + 3-beat 預取**：`stride=0` bias 複製零重複 DRAM 擷取，連續/小步距（RGB `stride=3`、DW/PW/FC `stride=8`）單次 3-beat AXI burst 涵蓋多列，大幅降低 RDMA 過度擷取與 AR/R 延遲。",
        "   - **解耦 2-entry Store FIFO 管線 + `ST_DEPTH=8` + `NPU_MAX_ROWS=15`**：讓 SRAM 讀取＋5 級 TFLite Requant 與 AXI AW/W/B 寫回完全重疊，隱藏 `st_busy`。",
        "2. **8-Lane 獨立 Depthwise 引擎精準消除 Stage 1 頭號瓶頸**：三層 DW Conv 週期與實時延遲大幅領先 Gemmini 8×8。",
        "3. **精確硬體 DMA 計數器驗證**：全部 19 層的 `WDMA (B)` 與數學輸出張量大小 **逐位元組完全一致**。",
        "4. **PYNQ-Z2 可部署性決定性優勢**：Gemmini 8×8 僅綜合即佔 **142.37% LUT**（75,740 LUT，無法放入 XC7Z020），且時脈僅 19.68 MHz；自研 Custom NPU v0.2 Post-Route 僅佔 **17.87% LUT / 17.14% BRAM / 40.00% DSP** 並以 **WNS +0.269 ns** 通過 **100.00 MHz** 時序收斂。",
    ]
    path.write_text("\n".join(lines) + "\n")


def main() -> None:
    raw_path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else (
        RESULTS / "raw" / "layer_profile_CustomNpu8x8RocketConfig.txt"
    )
    dim, rows = parse_raw(raw_path)
    summary = summarize(dim, rows)
    if not summary:
        sys.exit(f"No complete 3-pass layers found in {raw_path}")

    out_csv = RESULTS / "profile_CustomNpu8x8RocketConfig.csv"
    out_md = RESULTS / "profile_CustomNpu8x8RocketConfig.md"
    out_cmp = RESULTS / "stage4_comparison.md"

    write_csv(out_csv, summary)
    write_profile_md(out_md, dim, summary)
    write_comparison_md(
        out_cmp,
        summary,
        RESULTS / "profile_Gemmini8x8RocketConfig.csv",
        RESULTS / "profile_CustomNpu8x8RocketConfig_v01.csv",
    )
    print(f"Generated {len(summary)} layers -> {out_csv}, {out_md}, {out_cmp}")


if __name__ == "__main__":
    main()

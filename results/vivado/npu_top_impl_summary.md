# Vivado OOC 實作結果（Post-Route）：自製 `npu_top` 8×8 整顆 NPU（XC7Z020）

使用本機 **Vivado v2025.2 (win64, Build 6299465)** 以 [vivado/synth_npu_top.tcl](../../vivado/synth_npu_top.tcl) 對完整的第 3 階段自製 NPU（[hw/npu/rtl/npu_top.sv](../../hw/npu/rtl/npu_top.sv)，共 10 個 SystemVerilog 檔）在目標晶片 **`xc7z020clg400-1`（PYNQ-Z2）** 上執行完整 **Out-of-Context 合成＋佈局繞線（`synth_design` → `opt_design` → `place_design` → `route_design`）**，時脈目標 `10.0 ns`（100 MHz，2026-12-07，0 errors、0 critical warnings）。

原始報告位於 [results/vivado/npu_top/](npu_top/)：
- [npu_top_8x8_10ns_route_utilization.rpt](npu_top/npu_top_8x8_10ns_route_utilization.rpt)
- [npu_top_8x8_10ns_route_utilization_hier.rpt](npu_top/npu_top_8x8_10ns_route_utilization_hier.rpt)
- [npu_top_8x8_10ns_route_timing.rpt](npu_top/npu_top_8x8_10ns_route_timing.rpt)
- [npu_top_8x8_10ns_synth_ram.rpt](npu_top/npu_top_8x8_10ns_synth_ram.rpt)

## 1. 整顆 NPU Post-Route 實測 vs 第 1 階段 Gemmini 8×8 實測對照

| 指標 | Gemmini 8×8（僅合成，放不下） | **自製 `npu_top` 8×8（Post-Route 實測）** | XC7Z020 上限 | 改善幅度 |
|---|---:|---:|---:|---|
| **Slice LUTs** | 75,740（**142.37%**，超標） | **8,602（16.17%）** | 53,200 | **縮小 8.8×**（剩餘 83.8% LUT） |
| ├ LUT as Logic | 73,002（137.22%） | **8,110（15.24%）** | 53,200 | 縮小 9.0× |
| ├ LUT as Distributed RAM | 2,506（14.40%） | **286（1.64%）** | 17,400 | 縮小 8.8× |
| └ LUT as Shift Register | 232 | **206** | — | — |
| **Slice Registers (FF)** | 33,476（31.46%） | **5,651（5.31%）** | 106,400 | **縮小 5.9×** |
| **Block RAM Tile (36Kb)** | 48（96× RAMB18，34.29%） | **24（24× RAMB36E1，17.14%）** | 140 | **減半（省 50%）** |
| **DSP48E1** | 215（97.73%） | **88（40.00%）** | 220 | **減少 59.1%** |
| **時序收斂（@ 100 MHz）** | WNS `-40.819 ns`（僅合成，~19.7 MHz） | **WNS `+0.004 ns`／WHS `+0.096 ns`（0 violations）** | ≥ 0 ns | **Post-Route 100.04 MHz（提升 5.1×）** |

> **結論**：第 3 階段完成條件（[docs/plan.md §7](../../docs/plan.md)）全部達標——整顆 8×8 自製 NPU（含 96 KB SRAM、8-lane DW 引擎、5 級 TFLite Requant、解耦 ROB、128-bit AXI4 DMA 與 8 組效能計數器）僅耗 **16.2% LUT、5.3% FF、17.1% BRAM、40.0% DSP**，在 PYNQ-Z2 上完成佈局繞線且通過 **100 MHz** 時序收斂，替第 4／5 階段的 Rocket SoC 留出極充裕的 FPGA 空間。

## 2. 階層資源分布（Post-Route Hierarchical Utilization）

| 子模組（Instance / Module） | Total LUTs | LUTRAM | SRL | FFs | RAMB36 | DSP48E1 | 職責 |
|---|---:|---:|---:|---:|---:|---:|---|
| `u_dma` (`npu_dma_axi`) | 4,737 | 0 | 1 | 2,709 | 0 | 16 | 128-bit 全雙工 AXI4 DMA（2,677 LUT / 0 DSP）＋ 5 級 TFLite Requant（2,061 LUT / 16 DSP） |
| `u_rob` (`npu_rob`) | 1,422 | 242 | 0 | 476 | 0 | **0** | Bank 級相依追蹤與 LD(8)/EX(8)/ST(4) 解耦佇列 |
| `u_mem` (`npu_mem_subsys`) | 1,185 | 0 | 0 | 14 | **24** | 0 | 寬 Bank 64 KB Scratchpad（16 RAMB36）＋ 32 KB Accumulator（8 RAMB36） |
| `u_exec` (`npu_exec_ctrl`) | 1,121 | 44 | 205 | 1,908 | 0 | **72** | 8×8 WS 脈動陣列（515 LUT / 64 DSP）＋ 8-lane DW 引擎（553 LUT / 8 DSP）＋ 控制（54 LUT） |
| `(npu_top)` | 139 | 0 | 0 | 544 | 0 | 0 | 指令分派與 8× 32-bit 效能計數器 |
| **合計（`npu_top`）** | **8,602** | **286** | **206** | **5,651** | **24** | **88** | — |

## 3. 驗證摘要
- **單元回歸**（[hw/npu/tb/run_core_tests.py](../../hw/npu/tb/run_core_tests.py)）：`npu_systolic_array`、`npu_requant`（480 筆元素）、`npu_dw_engine + npu_mem_subsys`（3×3 s1/s2、5×5 s1）全數通過逐位元比對。
- **端對端回歸**（[hw/npu/tb/run_top_tests.py](../../hw/npu/tb/run_top_tests.py)）：以相同 `(funct7, rs1, rs2)` 指令流對照 [model/npu_golden.py](../../model/npu_golden.py)，`tiled_matmul_16x16`（含 181 週期 Load/Execute 雙緩衝重疊與效能計數器）、`tflite_requant_unaligned`（非對齊 DRAM 位址）、`dwconv_3x3_s1_e2e`、`dwconv_3x3_s2_e2e` 全數通過逐位元比對。
- **Post-Route 關鍵路徑備註（v0.1）**：最長路徑落在 `u_dma/st_req_half_reg -> u_dma/u_requant/gen_lane[2].prod_hi_s1_reg`（9.845 ns，WNS +0.004 ns）。

## 4. NPU v0.2 Post-Route 實作結果（2026-12-08）

為消除 Stage 4 v0.1 剖析發現的四項微架構瓶頸，v0.2 新增零氣泡 2D WS 串流指令（`FUNCT_EXT_STREAM_WS = 0x23`）、Load DMA 48B 跨列行重用快取與 3-beat 預取、解耦 2-entry Store FIFO 管線，以及 ROB 輸出暫存級（`LD8/EX8/ST8`, `SEQ_W=14`）。以完全相同的 `vivado/synth_npu_top.tcl`（10.0 ns @ `xc7z020clg400-1`）重新完成 Out-of-Context 合成＋佈局繞線：

原始報告：
- [npu_top_v02_8x8_10ns_route_utilization.rpt](npu_top_v02_8x8_10ns_route_utilization.rpt)
- [npu_top_v02_8x8_10ns_route_utilization_hier.rpt](npu_top_v02_8x8_10ns_route_utilization_hier.rpt)
- [npu_top_v02_8x8_10ns_route_timing.rpt](npu_top_v02_8x8_10ns_route_timing.rpt)

| 指標 | Gemmini 8×8（僅合成） | 自製 NPU v0.1（Post-Route） | **自製 NPU v0.2（Post-Route）** | v0.2 vs Gemmini |
|---|---:|---:|---:|---|
| **Slice LUTs** | 75,740 (142.37%) | 8,602 (16.17%) | **9,509 (17.87%)** | **縮小 7.97×**（+907 LUT vs v0.1） |
| **Slice Registers (FF)** | 33,476 (31.46%) | 5,651 (5.31%) | **6,456 (6.07%)** | **縮小 5.19×** |
| **Block RAM Tile (36Kb)** | 48 (34.29%) | 24 (17.14%) | **24 (17.14%)** | **減半（0 新增 BRAM）** |
| **DSP48E1** | 215 (97.73%) | 88 (40.00%) | **88 (40.00%)** | **減少 59.1%（0 新增 DSP）** |
| **Post-Route 時序 (@100 MHz)** | WNS `-40.819 ns` (19.68 MHz) | WNS `+0.004 ns` (100.04 MHz) | **WNS `+0.269 ns`／WHS `+0.088 ns`（102.76 MHz）** | **0 violations，提升 5.22×** |

### v0.2 階層資源分布（Post-Route）

| 子模組 | Total LUTs | LUTRAM | SRL | FFs | RAMB36 | DSP48E1 | 備註 |
|---|---:|---:|---:|---:|---:|---:|---|
| `u_dma` (`npu_dma_axi`) | 4,970 | 198 | 1 | 2,770 | 0 | 16 | 含 48B Line-Cache + 2-entry Store FIFO + Requant |
| `u_rob` (`npu_rob`) | 1,987 | 244 | 0 | 1,134 | 0 | **0** | LD8/EX8/ST8 + 14b Seq + 1-entry 輸出暫存級 |
| `u_exec` (`npu_exec_ctrl`) | 1,230 | 44 | 205 | 1,993 | 0 | **72** | 含 `ext_stream_ws` 2D 串流引擎（0 新增 DSP） |
| `u_mem` (`npu_mem_subsys`) | 1,187 | 0 | 0 | 15 | **24** | 0 | 64 KB SPAD (16 RAMB36) + 32 KB ACC (8 RAMB36) |
| `(npu_top)` | 139 | 0 | 0 | 544 | 0 | 0 | 指令分派與 8× 32-bit 效能計數器 |
| **合計（`npu_top` v0.2）** | **9,509** | **486** | **206** | **6,456** | **24** | **88** | **WNS = +0.269 ns @ 100 MHz** |

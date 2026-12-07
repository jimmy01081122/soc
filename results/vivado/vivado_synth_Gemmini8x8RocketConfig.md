# Vivado OOC 合成結果：Gemmini8x8RocketConfig／Gemmini（XC7Z020）

使用本機 **Vivado v2025.2 (win64, Build 6299465)** 以 [vivado/synth_ooc.tcl](../../vivado/synth_ooc.tcl) 對 `vivado/Gemmini8x8RocketConfig/Gemmini`（135 個 SystemVerilog 檔）在目標晶片 **`xc7z020clg400-1`（PYNQ-Z2）** 執行 out-of-context 合成（時脈目標 `10.0 ns`／100 MHz，2026-12-07，耗時約 4 分 53 秒，0 errors、0 critical warnings）。

原始報告檔：
- [Gemmini8x8RocketConfig_Gemmini_10ns_synth_utilization.rpt](Gemmini8x8RocketConfig_Gemmini_10ns_synth_utilization.rpt)
- [Gemmini8x8RocketConfig_Gemmini_10ns_synth_utilization_hier.rpt](Gemmini8x8RocketConfig_Gemmini_10ns_synth_utilization_hier.rpt)
- [Gemmini8x8RocketConfig_Gemmini_10ns_synth_timing.rpt](Gemmini8x8RocketConfig_Gemmini_10ns_synth_timing.rpt)
- [Gemmini8x8RocketConfig_Gemmini_10ns_synth_ram.rpt](Gemmini8x8RocketConfig_Gemmini_10ns_synth_ram.rpt)

## 1. 總資源用量（與 Yosys 估計對照）

| 資源 | Vivado 2025.2 實測 | XC7Z020 上限 | 占比 | 先前 Yosys 估計 |
|---|---:|---:|---:|---:|
| **Slice LUTs** | **75,740** | 53,200 | **142.37%** | 69,048（130%） |
| ├ LUT as Logic | 73,002 | 53,200 | 137.22% | — |
| ├ LUT as Distributed RAM | 2,506 | 17,400 | 14.40% | 688 RAM32M |
| └ LUT as Shift Register | 232 | — | — | 216 SRL16E |
| **Slice Registers (FF)** | **33,476** | 106,400 | **31.46%** | 35,214（33%） |
| **Block RAM Tile (36Kb 等效)** | **48**（96 個 RAMB18E1） | 140（280 個 RAMB18） | **34.29%** | 48（96 RAMB18E1） |
| **DSP48E1** | **215** | 220 | **97.73%** | 306（139%） |
| CARRY4 | 7,174 | — | — | 4,666 |

> **結論**：單獨一顆預設功能集的 8×8 Gemmini（不含 Rocket 核心與 L2）其 **LUT 已達 XC7Z020 上限的 142.37%**、**DSP 達 97.73%**，無法直接做 `place_design` 放入 PYNQ-Z2（因此未執行 `impl`）。

## 2. 子模組資源分布（Hierarchical Utilization）

| 子模組（Instance / Module） | Total LUTs | 占總 LUT | FFs | RAMB18 | DSP48E1 | 說明 |
|---|---:|---:|---:|---:|---:|---|
| `ex_controller` (`ExecuteController`) | 31,781 | 42.0% | 8,881 | 0 | 0 | 內含 `Mesh`（64 顆 PE 合計 28,288 LUT，單顆 PE 約 440 LUT，未推成 DSP） |
| `spad` (`Scratchpad`) | 23,220 | 30.7% | 11,017 | 96 | 24 | 含 `acc_scale_unit`（5,056 LUT、16 DSP）、`reader`（3,989 LUT）、`vsm`（3,276 LUT、8 DSP）、`norm_unit_passthru_q`（3,068 LUT）、`writer`（2,173 LUT） |
| `mod` (`LoopConv`) | 5,949 | 7.9% | 3,732 | 0 | **163** | 卷積硬體迴圈展開佔了全設計 75.8% 的 DSP |
| `unrolled_cmd_q` (`Queue2_GemminiCmd_0`) | 4,592 | 6.1% | 3 | 0 | 0 | 指令佇列 |
| `reservation_station` (`ReservationStation`) | 4,417 | 5.8% | 5,808 | 0 | 2 | 相依追蹤 ROB |
| `mod_1` (`LoopMatmul`) | 3,149 | 4.2% | 1,612 | 0 | **21** | 矩陣乘硬體迴圈展開 |
| `store_controller` (`StoreController`) | 1,014 | 1.3% | 218 | 0 | 5 | Store DMA 控制 |
| `tlb` (`FrontendTLB`) | 919 | 1.2% | 660 | 0 | 0 | 虛擬位址轉換 |
| `counters` (`CounterController`) | 770 | 1.0% | 1,151 | 0 | 0 | 效能計數器 |
| `load_controller` (`LoadController`) | 540 | 0.7% | 329 | 0 | 0 | Load DMA 控制 |

## 3. 重點檢核項目

1. **BRAM 推論成功（100% Inferred，未溢出至 LUTRAM）**：
   - 總計 96 個 `RAMB18E1`（= 48 個 BRAM36 Tile，34.29%）：
     - Scratchpad：4 個 bank × 8 個 byte lane（`2048×8`）= **32 個 RAMB18E1**
     - Accumulator：2 個 bank × 32 個 byte lane（`512×8`）= **64 個 RAMB18E1**（每個 `512×8` byte lane 獨立占一個 RAMB18E1，未合併）
   - 2,506 個 LUTRAM 全數來自小型 Chisel `Queue` FIFO（如 `ram_2x274`、`ram_2x294`、`ram_2x192`）。
2. **DSP 分布與預期大不相同**：
   - 8×8 systolic array 的 64 顆 int8 `MacUnit` **使用 0 顆 DSP**，全數以 LUT 實作（是 `ex_controller` 吃掉 31,781 LUT 的主因）。
   - 215 顆 DSP 中有 **184 顆（85.6%）花在 `LoopConv`（163）與 `LoopMatmul`（21）的位址計算乘法**，其餘主要在 FP32 縮放單元：`acc_scale_unit`（16 顆）與 `vsm`（8 顆）。
3. **時序瓶頸（合成後估計，目標 10.0 ns / 100 MHz）**：
   - **WNS = -40.819 ns**（TNS = -114,437.016 ns，16,533 / 87,115 endpoints 未達標；WHS = +0.189 ns，0 hold violation）。
   - 最長資料路徑延遲 **50.211 ns**（57 層邏輯：21× CARRY4、2× DSP48E1、33× LUT、1× RAMD32），合成後推估 Fmax 僅約 **19.7 MHz**。
   - 關鍵路徑位於 `spad/norm_unit_passthru_q` → **`spad/acc_scale_unit`（單週期組合邏輯 FP32 `MulAddRecFN_e8_s24` 轉碼、乘加與捨入）** → `pipe_out_p`。
   - 此結果直接印證 [docs/plan.md §5.2](../../docs/plan.md) 的優化方向：將 FP32 縮放改為整數 requant、簡化為只留 WS dataflow、並將 int8 MAC 對應至 DSP48E1，將同時大幅降低 LUT 用量與關鍵路徑延遲。

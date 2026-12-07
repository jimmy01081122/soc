# Vivado OOC 實作驗證（Post-Route）：自製 NPU 第 3 階段核心子系統（XC7Z020）

使用本機 **Vivado v2025.2 (win64, Build 6299465)** 以 [vivado/verify_npu_core.tcl](../../vivado/verify_npu_core.tcl) 對第 3 階段核心資料路徑與記憶體子系統在目標晶片 **`xc7z020clg400-1`（PYNQ-Z2）** 上執行完整 **OOC 合成＋實作（`synth_design` → `opt_design` → `place_design` → `route_design`）**，時脈目標 `10.0 ns`（100 MHz，2026-12-07）。

原始報告位於 [results/vivado/npu_core/](npu_core/)。

## 1. 各核心子系統 Post-Route 實測結果（10.0 ns / 100 MHz）

| 子系統 | Slice LUTs | Slice FF | BRAM36 | DSP48E1 | Post-Route WNS | Post-Route WHS | 推算 Post-Route Fmax | 狀態 |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `npu_systolic_array`（8×8 WS） | 363（0.68%） | 1,448（1.36%） | 0 | **64** | **+1.576 ns** | +0.087 ns | **118.7 MHz** | PASS |
| `npu_requant`（4-lane 5-stage TFLite） | 1,957（3.68%） | 1,040（0.98%） | 0 | **16** | **+0.729 ns** | +0.097 ns | **107.9 MHz** | PASS |
| `npu_dw_engine`（8-lane DW） | 292（0.55%） | 209（0.20%） | 0 | **8** | **+2.140 ns** | +0.168 ns | **127.2 MHz** | PASS |
| `npu_mem_subsys`（64KB SPAD + 32KB ACC） | 209（0.39%） | 3（<0.01%） | **24** | 0 | **+8.354 ns** | +0.257 ns | —（SRAM 路徑） | PASS |
| **四項核心子系統合計** | **2,821（5.30%）** | **2,700（2.54%）** | **24（17.14%）** | **88（40.00%）** | **全部 > 0 ns** | **0 violations** | **≥ 107.9 MHz** | **ALL PASS** |

## 2. 與第 1 階段 Gemmini 8×8 對應子模組實測對照

| 對照項目 | Gemmini 8×8（僅合成，未繞線） | 自製 NPU 8×8（已佈局繞線 Post-Route） | 改善幅度 |
|---|---|---|---|
| **8×8 脈動陣列（`Mesh` vs `npu_systolic_array`）** | 28,288 LUT / 0 DSP | **363 LUT / 64 DSP48E1** | LUT **縮減 78×**，成功對應 1 DSP/PE |
| **縮放單元（`acc_scale + vsm` vs `npu_requant`）** | 8,332 LUT / 24 DSP / **50.2 ns（~19.7 MHz）** | **1,957 LUT / 16 DSP / 9.27 ns（107.9 MHz）** | LUT **縮減 4.3×**、時脈 **提升 5.5×** |
| **96 KB 片上 SRAM（SPAD + ACC）** | 48 BRAM36 等效（96 個 RAMB18E1） | **24 RAMB36E1**（0 LUTRAM） | BRAM **省 50%** |
| **Depthwise 加速能力** | 無專用引擎（利用率 0.8%–2.1%） | **8-lane DW 引擎：292 LUT / 8 DSP / 127.2 MHz** | 0 位址乘法 DSP，預期 4×–9× 單層加速 |

## 3. 後續（第 3 階段下半部）
核心計算與記憶體子系統已全部達成 **100 MHz+ Post-Route 收斂**，且僅佔 XC7Z020 的 **5.3% LUT、17.1% BRAM、40.0% DSP**，遠優於 [docs/npu_spec.md §5](../../docs/npu_spec.md) 原訂預算。接下來將完成控制與匯流排層並組裝整顆 `npu_top.sv`：
- `npu_rob.sv`（Bank 級相依追蹤與 LD/EX/ST 佇列）
- `npu_dma_axi.sv`（128-bit AXI4 Master Load/Store DMA）
- `npu_exec_ctrl.sv` ＋ `npu_top.sv`（指令解碼、效能計數器與頂層整合）
- 整顆 `npu_top.sv` 回歸測試（對 `model/npu_golden.py`）與全晶片 OOC `impl` 驗證。

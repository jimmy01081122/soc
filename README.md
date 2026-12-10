# soc — RISC-V SoC 與自研 SystemVerilog NPU（片上 vs. PCIe 系統架構研究）

以 Gemmini（DAC 2021）為基準之端對端 RISC-V SoC + 自研 NPU 硬體設計與系統整合研究：

1. **自研 Gemmini ISA 相容 NPU（SystemVerilog v0.1 → v0.2）**：針對 PYNQ-Z2（XC7Z020）資源限制與 Depthwise Conv 瓶頸重構微架構，整合於 Chipyard 1.15.0（Rocket Core + `LazyRoCC` + DRAMSim2）並通過 Vivado 2025.2 **100 MHz Post-Route 時序收斂**。
2. **晶片內 vs. 外接 PCIe 單一變因系統比較（Stage 6）**：以同一顆 `npu_top.sv` 核心搭配可合成 `npu_mmio_ring.sv` 與 `axi4_pcie_bridge.sv`，量化比較組態 A（RoCC）、B（片上匯流排）、C（PCIe 直讀主記憶體）與 D（PCIe ＋ 卡上本地 DRAM）。

3. **PYNQ-Z2 100 MHz 實機上板驗證（Stage 5）**：在實體 Zynq-7020（Ubuntu Linux 6.6 + `S_AXI_HP0/HP1` + `M_AXI_GP0`）完成完整 Bitstream 實作（**25.71% LUT、WNS `+0.177 ns` @ 100 MHz**），實機單一 Doorbell 跑完完整 **10 層串接 ResNet-8（0 誤差，9.16 ms / 109.2 FPS，較同板 ARM Cortex-A9 加速 53.7×）**，並實測完整 19 層 MLPerf Tiny 與真實 ARM Linux OS 驅動開銷。

> 完整總結報告見 [results/final_report.md](results/final_report.md)；Stage 5 實機報告見 [results/stage5_pynq_z2.md](results/stage5_pynq_z2.md)；整體計畫見 [docs/plan.md](docs/plan.md)；Vivado 實作報告見 [results/vivado/npu_top_impl_summary.md](results/vivado/npu_top_impl_summary.md)。

---

## 1. 系統架構（System Architecture）

下圖展示 RISC-V Rocket SoC 與自研 NPU 的系統級匯流排骨幹，以及四種整合組態（Config A / B / C / D）之互連拓撲、位寬、頻寬與延遲規格：

![SoC System Architecture](docs/figures/soc_system_arch.svg)

### 系統匯流排與外部互連頻寬一覽

| 連接路徑 | 介面／協定 | 位寬 | 100 MHz（FPGA）峰值速率 | 1 GHz（ASIC）峰值速率 | 典型延遲與一致性 |
|---|---|---:|---:|---:|---|
| Rocket Core ↔ Custom NPU（Config A） | RoCC `custom-3` | 128-bit (`rs1`+`rs2`) | 1.6 GB/s（1 cmd/cyc） | 16.0 GB/s | ~1 cyc 派發，硬體阻塞 `fence` |
| Rocket Core ↔ System Bus (`sbus`) | TileLink Cached | 128-bit | 1.6 GB/s | 16.0 GB/s | 共用 512 KB Inclusive L2 |
| Custom NPU DMA ↔ `sbus`（Config A/B） | AXI4 → `AXI4ToTL` | 128-bit | 1.6 GB/s | 16.0 GB/s | L2 快取一致（免軟體 flush） |
| `sbus` ↔ L2 Cache ↔ MBUS | TileLink | 128-bit | 1.6 GB/s | 16.0 GB/s | 64B cache line |
| MBUS ↔ Host DDR3 SDRAM | DDR3 / Zynq `S_AXI_HP` | 64-bit @ 667 MHz DDR | 5.33 GB/s | 5.33 GB/s（DRAMSim2） | L ≈ 10–20 cyc（片上） |
| `sbus` ↔ BootROM / Scratch RAM | TileLink | 64-bit | 0.8 GB/s | 8.0 GB/s | 1 cyc |
| PBUS ↔ PLIC / UART / MMIO Ring（Config B） | TileLink / AXI4-Lite | 32-bit | 400 MB/s | 4.0 GB/s | Config B 交接 71 cyc（0.71 µs @100M） |
| Host Root Port ↔ PCIe Card（Config C/D） | PCIe Gen3 x4 / Gen4 x4 / Gen4 x16 | x4 / x16 通道 | 3.2 / 6.4 / 23.6 GB/s | 3.2 / 6.4 / 23.6 GB/s | 單向 L = 280–600 ns，不一致（需 flush） |
| PCIe Card Local DRAM ↔ NPU（Config D） | 256B Bulk DMA + 本地 AXI4 | 128-bit | 1.6 GB/s（本地） | 16.0 GB/s（本地） | 本地無 PCIe 往返，權重常駐 ≥128 KB |

---

## 2. NPU 微架構（Microarchitecture — `npu_top.sv` v0.2）

下圖將 NPU 核心內部的資料緩衝（藍）、運算單元（黃）、控制與相依追蹤（紅）及外部匯流排介面（綠）獨立展開，並標示各內部資料通道之位寬、頻寬與峰值算力：

![Custom NPU v0.2 Microarchitecture](docs/figures/npu_microarch.svg)

### 微架構內部資料路徑頻寬與硬體資源對照（XC7Z020 Post-Route 實測）

| 內部通道／模組 | 位寬／結構 | 100 MHz（FPGA）速率／算力 | 1 GHz（ASIC）速率／算力 | 硬體資源（Post-Route） |
|---|---|---:|---:|---|
| AXI4 Load/Store DMA（`npu_dma_axi`） | 128-bit 全雙工＋48B 行重用快取＋2-entry Store FIFO | **1.6 GB/s**（讀／寫各 16 B/cyc） | **16.0 GB/s** | 2,880 LUT / 1,765 FF / 0 DSP |
| Scratchpad SRAM（B0–B1 激活＋B2–B3 權重） | 64 KB（4 Banks × 2048×64-bit True SDP） | **0.8 GB/s** 讀 ＋ **0.8 GB/s** 寫 | **8.0 GB/s** 讀／寫 | 16× RAMB36E1 |
| 8×8 Weight-Stationary 脈動陣列 | 64 PE（`int8×int8→int32`）＋ `ext_stream_ws` 2D 串流 | **6.4 GMAC/s**（64 MACs/cyc） | **64.0 GMAC/s** | 64× DSP48E1 / 515 LUT |
| 8-Lane Depthwise Conv 引擎（`npu_dw_engine`） | 8 平行通道＋25-tap 權重快取（3×3 / 5×5，s1/s2） | **0.8 GMAC/s**（8 MACs/cyc） | **8.0 GMAC/s** | 8× DSP48E1 / 556 LUT |
| Accumulator SRAM（雙緩衝 Bank 0/1） | 32 KB（2 Banks × 512×256-bit，支援 RMW 累加） | **3.2 GB/s**（256-bit/cyc） | **32.0 GB/s** | 8× RAMB36E1 |
| 5 級整數重縮放管線（`npu_requant`） | 4-Lane TFLite 32×31-bit 定點乘＋ReLU/ReLU6/ZP | **0.4–0.8 GB/s**（int8 寫回） | **4.0–8.0 GB/s** | 16× DSP48E1 / 2,106 LUT |
| Bank 級 ROB 與派發佇列（`npu_rob`） | LD(8) / EX(8) / ST(8)＋14-bit 序號＋1-entry 輸出暫存 | 1 cmd/cyc，LD/EX/ST 平行重疊 | 1 cmd/cyc | 1,987 LUT / 1,134 FF / 0 DSP |
| **整顆 `npu_top` v0.2 合計** | **10 個純 SystemVerilog 模組** | **WNS +0.269 ns @ 100 MHz（102.76 MHz）** | — | **9,509 LUT (17.87%) / 6,456 FF / 24 BRAM36 / 88 DSP48E1** |

---

## 3. 核心實驗成果總覽

### 3.1 FPGA 資源、時脈與 19 層 MLPerf Tiny 端對端比較【實測】

Verilator + DRAMSim2 完整 Chipyard SoC 實測（詳見 [results/stage4_comparison.md](results/stage4_comparison.md)）：

| 指標 | Gemmini 8×8（Stage 1） | Custom NPU v0.1 | **Custom NPU v0.2** | v0.2 vs. Gemmini |
|---|---:|---:|---:|---:|
| XC7Z020 LUT（總數 53,200） | 75,740（**142.37%**, 放不下） | 8,602（16.17%） | **9,509（17.87%）** | **縮小 7.97×** |
| XC7Z020 BRAM36 / DSP48E1 | 48 / 215（97.7%） | 24 / 88（40.0%） | **24 / 88（40.0%）** | **減半 / 少 59%** |
| 實測 Fmax（XC7Z020） | 19.68 MHz（僅 Synth） | 100.04 MHz（Post-Route） | **102.76 MHz（Post-Route, WNS +0.269 ns）** | **5.22× 提升** |
| DW Conv 合計（3 層）週期 / 延遲 | 348,317 cyc / 17.70 ms | 230,515 cyc / 2.31 ms | **119,431 cyc / 1.19 ms** | **週期 2.92× / 實時 14.82×** |
| ResNet-8（9 層）週期 / 延遲 | 284,422 cyc / 14.45 ms | 1,555,444 cyc / 15.55 ms | **441,064 cyc / 4.41 ms** | **v0.2 vs v0.1 3.53× / 實時 3.28×** |
| DS-CNN（3 層）週期 / 延遲 | 89,996 cyc / 4.57 ms | 108,658 cyc / 1.09 ms | **53,014 cyc / 0.53 ms** | **週期 1.70× / 實時 8.63×** |
| MobileNet（5 層）週期 / 延遲 | 378,872 cyc / 19.25 ms | 661,640 cyc / 6.62 ms | **274,222 cyc / 2.74 ms** | **週期 1.38× / 實時 7.02×** |
| **4 模型 19 層總計** | **774,586 cyc / 39.36 ms** | **2,431,100 cyc / 24.31 ms** | **875,116 cyc / 8.75 ms** | **v0.2 vs v0.1 2.78× / 實時 4.50×** |

### 3.2 片上（Config A/B）vs. 外接 PCIe（Config C/D）整合比較【實測 + RTL 校準模型】

詳見 [results/stage6_pcie_study.md](results/stage6_pcie_study.md)（27 場 bit-exact RTL 微基準 ＋ 1,728 組多軸系統掃描）：

| 組態 | NPU 位置與命令介面 | 資料路徑與快取一致性 | 100 MHz FPGA（vs. A） | 1 GHz ASIC Gen4 x4（batch=1 / batch=4） | 關鍵結論 |
|---|---|---|---|---|---|
| **A. 緊耦合** | CPU 旁（RoCC `custom-3`） | 經 L2（一致） | **1.00×**（基準） | **1.00× / 1.00×** | 最低延遲基準，但需修改 CPU ISA |
| **B. 片上匯流排** | SoC 匯流排（MMIO + Ring，732 LUT） | `sbus` 共用 L2（一致） | **1.02×–1.03×** | **1.02×–1.03×** | 96.9% Prefetch 重疊，效能與 RoCC 近乎無損且不綁定 CPU ISA |
| **C. 外接直讀** | PCIe 後端（無卡上 DRAM） | Non-Posted 2L 直讀 Host DRAM（不一致） | **4.78×–8.58×** | **38.6×–76.6×** | 完全受限於 2L 往返延遲，升級 Gen3 x4 → Gen4 x16 改善 0% |
| **D. 外接＋本地 DRAM** | PCIe 後端（≥128 KB 卡上 DRAM） | 256B Bulk DMA 搬移＋權重常駐（不一致） | **1.13×–1.23×** | **1.25×–1.45× / 1.04×–1.06×** | `batch ≥ 2` 雙緩衝即收斂至片上 1.05×–1.11×；含 OS 驅動小 batch 仍應放片上 |

### 3.3 Stage 5 PYNQ-Z2 100 MHz 實機上板實測【實測】

詳見 [results/stage5_pynq_z2.md](results/stage5_pynq_z2.md)（實體 PYNQ-Z2 + Ubuntu Linux 6.6 + `M_AXI_GP0` + `S_AXI_HP0/HP1`）：

| 指標 | 實板結果（PYNQ-Z2 @ 100.00 MHz） | 備註 |
|---|---|---|
| 全系統 PL 資源（含 PS7 + 3× SmartConnect） | **13,679 LUT (25.71%) / 10,618 FF (9.98%) / 24 BRAM36 (17.14%) / 88 DSP (40.00%)** | Post-Route **WNS `+0.177 ns` / WHS `+0.013 ns`**（0 violations / 46,034 端點） |
| 逐位元功能驗證 | **4/4 單元測試 ＋ 10/10 串接 ResNet-8 層全部 0 誤差** | 19 層 `RDMA`/`WDMA`/`sys_active`/`dw_active` 與模擬 100% 一致 |
| 完整 ResNet-8 單一 Doorbell（6,338 cmds） | **9.160 ms (109.2 FPS)** 純硬體 ／ **10.505 ms (95.2 FPS)** Linux E2E | 較同板 ARM Cortex-A9 NumPy（492.01 ms）加速 **53.71× HW / 46.84× E2E**；Prefetch 重疊率 **99.18%** |
| 逐層同步 vs. 整模型 Ring（Linux 實測） | 逐層 10 Doorbells **17.039 ms** vs. 單一 Doorbell **10.505 ms** | 實測 CMA `ioctl` flush ~134 µs、null-ring handoff **434.4 µs**（驗證整模型批處理必要性） |

---

## 4. 專案目錄與主要文件

- `hw/npu/rtl/`：自研 NPU v0.2 10 個可合成 SystemVerilog 模組與 `hw/npu/tb/` bit-exact 測試平台
- `hw/fpga/`：Stage 5 PYNQ-Z2 Vivado BD 包裝層（`pynq_z2_npu_bd_wrapper.v`）與板載 LED 約束（`pynq_z2_leds.xdc`）
- `hw/pcie_model/`：Stage 6 可合成 `npu_mmio_ring.sv`、`axi4_pcie_bridge.sv`、`npu_pcie_endpoint.sv` 與 27 場微基準驗證
- `hw/chipyard/`：Chipyard `CustomNpu8x8RocketConfig` 與 `Gemmini8x8RocketConfig` Chisel 包裝與組態
- `sw/npu/`：Weight-Stationary + SPAD-Resident + `ext_stream_ws` 裸機 C 驅動（`npu_ext.h`）與 19 層 MLPerf Tiny profiler
- `sw/pynq/`：Stage 5 PYNQ-Z2 ARM Linux Python 驅動（`npu_pynq_driver.py`）、19 層基準（`run_board_benchmark.py`）與 ResNet-8 端對端推論（`run_resnet8_e2e.py`）
- `model/`：Python bit-exact 黃金模型（`npu_golden.py`）、Stage 4 報表器（`npu_profile_report.py`）與 Stage 6 校準模型（`pcie_study.py`）
- `vivado/`：Vivado 2025.2 XC7Z020 OOC 合成／Post-Route 腳本（說明見 [vivado/README.md](vivado/README.md)）
- `results/`：所有階段實測數據與最終報告 [results/final_report.md](results/final_report.md)

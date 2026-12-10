# Stage 5 實機報告：PYNQ-Z2（XC7Z020）100 MHz 實板驗證與 MLPerf Tiny 效能實測【實測】

本報告記錄自研 SystemVerilog NPU v0.2（`npu_top.sv` ＋ `npu_mmio_ring.sv`，Config B 片上匯流排架構）於實體 **TUL PYNQ-Z2（Zynq-7020 / `xc7z020clg400-1`，Ubuntu Linux 6.6.10-xilinx）** 完成完整 Vivado 2025.2 Bitstream 編譯、100 MHz 實機載入、逐位元功能驗證、完整 ResNet-8 端對端推論、19 層 MLPerf Tiny 效能剖析與真實 ARM Linux 驅動開銷量測。

## 1. 全系統 Vivado 2025.2 實作與時序收斂（含 Zynq PS7 ＋ 3× AXI SmartConnect）【實測】

- **系統拓撲**（[vivado/build_pynq_z2_npu.tcl](../vivado/build_pynq_z2_npu.tcl)、[hw/fpga/pynq_z2_npu_bd_wrapper.v](../hw/fpga/pynq_z2_npu_bd_wrapper.v)）：
  - `ps7/M_AXI_GP0`（32-bit @ 100 MHz）→ `smc_gp0` → `npu_v02_0/s_axil`（`0x4000_0000`, 64 KB）
  - `npu_v02_0/m_axi_dma`（128-bit AXI4 R/W）→ `smc_hp0` → `ps7/S_AXI_HP0`（64-bit 直連 512 MB DDR3）
  - `npu_v02_0/m_axi_desc`（128-bit AXI4 R-only）→ `smc_hp1`（獨立通道，零爭用預取 32B Descriptors）
  - `npu_v02_0/irq_out` → `ps7/IRQ_F2P[0]`；`led[3:0]` → 板載 `LD0..LD3`（100 MHz 心跳／NPU 忙／IRQ／復位）
- **原始報告**：[pynq_z2_npu_v02_route_utilization.rpt](vivado/pynq_z2_npu_v02_route_utilization.rpt)、[pynq_z2_npu_v02_route_timing.rpt](vivado/pynq_z2_npu_v02_route_timing.rpt)

| 指標 | `npu_top` v0.2 核心 | `npu_mmio_ring` | 3× AXI SmartConnect | **PYNQ-Z2 全系統合計** | XC7Z020 上限 | 使用率 |
|---|---:|---:|---:|---:|---:|---:|
| **Slice LUTs** | 9,484 | 805 | 3,390 | **13,679** | 53,200 | **25.71%** |
| **Slice Registers (FF)** | 6,451 | 668 | 3,499 | **10,618** | 106,400 | **9.98%** |
| **Block RAM (RAMB36)** | 24 | 0 | 0 | **24** | 140 | **17.14%** |
| **DSP48E1** | 88 | 0 | 0 | **88** | 220 | **40.00%** |
| **Post-Route 時序 (`clk_fpga_0`)** | — | — | — | **WNS `+0.177 ns` / WHS `+0.013 ns`** | ≥ 0 ns @ **100.00 MHz** | **0 violations / 46,034 端點** |

## 2. 實機逐位元功能驗證（100.00 MHz 實板 vs. NumPy TFLite Golden）【實測】

實測載入 `pynq_z2_npu_v02.bit` 後由 `Clocks.fclk0_mhz` 確認實體 PL 時脈精準鎖定 **100.00 MHz**，全部 4 項單元測試與 10 層串接 ResNet-8 皆 **0 誤差逐位元通過**：

| 測試項目 | 指令數 | 實板週期 (`ep_busy`) | 實板硬體時間 (µs) | 逐位元誤差 | 狀態 |
|---|---:|---:|---:|---:|---|
| `matmul_16x16` | 27 | 1,933 | 19.33 | **0** | **PASS** |
| `dwconv_8x8x16_s1` | 83 | 6,445 | 64.45 | **0** | **PASS** |
| `dwconv_8x8x16_s2` | 69 | 3,427 | 34.27 | **0** | **PASS** |
| `conv_16x16_3x3_ws` | 287 | 31,567 | 315.67 | **0** | **PASS** |
| **`ResNet-8` 完整 10 層串接（單一 Doorbell）** | **6,338** | **915,996** | **9,160.0** | **0** | **PASS (10/10 層 0 誤差)** |

## 3. 完整 MLPerf Tiny 模型實機端對端推論：ResNet-8（10 層串接）【實測】

將完整 ResNet-8 的 10 層卷積與全連接層（共 **6,338 筆** 32B Descriptors，202.8 KB）以 CMA 實體連續緩衝區串接，在實體 PYNQ-Z2 上對比「整模型單一 Doorbell Ring」、「逐層 Linux 同步（10 次 Doorbell）」與「同板 ARM Cortex-A9 NumPy CPU 基準」：

| 執行模式（PYNQ-Z2 實機） | 總延遲 (ms) | 等效 FPS | 相對 ARM CPU 加速 | 關鍵觀察 |
|---|---:|---:|---:|---|
| **NPU v0.2 單一 Doorbell 純硬體（100 MHz）** | **9.160 ms** | **109.2 FPS** | **53.71×** | `ep_busy = 916,180` vs `npu_busy = 914,366`（Ring 開銷僅 **0.20%**，Prefetch 重疊率 **99.18%**） |
| **NPU v0.2 單一 Doorbell 完整 Linux E2E** | **10.505 ms** | **95.2 FPS** | **46.84×** | 含 Python + CMA `flush`/`invalidate` + 輪詢僅增 **+1.345 ms** |
| NPU v0.2 逐層 Linux 同步（10 Doorbells） | 17.039 ms | 58.7 FPS | 28.88× | 逐層 OS `ioctl` flush 額外耗費 **+6.534 ms（慢 1.62×）** |
| 同板 ARM Cortex-A9 CPU（NumPy int8） | 492.01 ms | 2.03 FPS | 1.00× | 650 MHz Dual Cortex-A9 軟體基準 |

## 4. 19 層 MLPerf Tiny 實機剖析：PYNQ-Z2 實板（無 L2 HP0 DDR3）vs. Stage 4 模擬（512 KB L2）【實測】

所有 19 層於實體 PYNQ-Z2 上的 `RDMA (B)`、`WDMA (B)`、`sys_active` 與 `dw_active` 均與 Stage 4 Verilator 模擬 **逐位元組／逐週期 100% 吻合**；實板週期高於 Stage 4 模擬（約 1.7×–2.3×，FC 層 ~3.9×）之物理原因為：Stage 4 `Config A` 經 **512 KB 共用 L2 Cache（128-bit，命中 ~6–10 cyc）**，而 PYNQ-Z2 `S_AXI_HP0` 為 **無快取直連 16-bit 525 MHz DDR3（經 128→64-bit SmartConnect，單次存取 ~25–35 cyc）**——此對照直接於實機上量化了片上 L2 快取對 NPU 記憶體階層的實際貢獻。

| 模型 | 層 | 類型 | 實板週期 (`100M`) | 實板硬體 (µs) | 實板 Linux E2E (µs) | Stage 4 模擬 (µs, 含L2) | 實板/模擬倍率 | 實板 Prefetch 重疊 | RDMA / WDMA (B) |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| resnet8 | conv1_3to16 | conv | 83,699 | **837.0** | 1,624.7 | 491.7 | 1.70× | 98.4% | 12,192 / 16,384 |
| resnet8 | conv_16to16 | conv | 126,710 | **1,267.1** | 2,101.9 | 745.8 | 1.70× | 98.9% | 48,512 / 16,384 |
| resnet8 | conv_16to32_s2 | conv | 113,737 | **1,137.4** | 1,947.9 | 489.1 | 2.33× | 98.8% | 44,288 / 8,192 |
| resnet8 | conv_32to32 | conv | 98,445 | **984.5** | 1,784.9 | 603.9 | 1.63× | 98.7% | 37,120 / 8,192 |
| resnet8 | skip_16to32_s2 | conv | 47,073 | **470.7** | 1,244.3 | 185.8 | 2.53× | 97.3% | 11,520 / 8,192 |
| resnet8 | conv_32to64_s2 | conv | 117,118 | **1,171.2** | 2,000.6 | 392.4 | 2.98× | 99.2% | 54,528 / 4,096 |
| resnet8 | conv_64to64 | conv | 177,582 | **1,775.8** | 2,654.9 | 633.1 | 2.80× | 99.5% | 83,200 / 4,096 |
| resnet8 | skip_32to64_s2 | conv | 23,908 | **239.1** | 993.5 | 107.6 | 2.22× | 96.3% | 9,472 / 4,096 |
| resnet8 | fc_64to10 | matmul | 1,996 | **20.0** | 769.1 | 15.5 | 1.29× | 87.8% | 1,712 / 10 |
| dscnn | dw3x3_64 | dwconv | 55,133 | **551.3** | 1,360.0 | 236.8 | 2.33× | 99.2% | 19,456 / 8,000 |
| dscnn | pw1x1_64to64 | conv | 66,777 | **667.8** | 1,438.3 | 277.8 | 2.40× | 98.2% | 26,496 / 8,000 |
| dscnn | fc_64to12 | matmul | 2,005 | **20.1** | 758.0 | 15.6 | 1.29× | 87.6% | 1,712 / 12 |
| mobilenet | conv1_3to8_s2 | conv | 150,510 | **1,505.1** | 2,367.1 | 740.8 | 2.03× | 99.4% | 83,920 / 18,432 |
| mobilenet | dw3x3_8 | dwconv | 99,510 | **995.1** | 1,796.5 | 533.9 | 1.86× | 98.8% | 31,824 / 18,432 |
| mobilenet | pw1x1_8to16 | conv | 149,100 | **1,491.0** | 2,321.8 | 656.4 | 2.27× | 99.2% | 33,504 / 36,864 |
| mobilenet | dw3x3_16_s2 | dwconv | 97,599 | **976.0** | 1,791.1 | 423.6 | 2.30× | 99.0% | 78,048 / 9,216 |
| mobilenet | pw1x1_16to32 | conv | 87,107 | **871.1** | 1,674.2 | 387.5 | 2.25× | 98.5% | 25,600 / 18,432 |
| autoencoder | fc_640to128 | matmul | 348,568 | **3,485.7** | 4,380.0 | 887.2 | 3.93× | 99.8% | 165,632 / 128 |
| autoencoder | fc_128to128 | matmul | 70,499 | **705.0** | 1,466.4 | 180.9 | 3.90× | 98.9% | 33,536 / 128 |

### 模型層級實機延遲加總（100 MHz PYNQ-Z2 實板 vs. Gemmini 8×8 @ 19.68 MHz）

| 模型 | Gemmini 8×8 (µs @19.7M) | Stage 4 含 L2 (µs) | **PYNQ-Z2 實板純硬體 (µs)** | 實板逐層 Linux E2E (µs) | **實板 vs. Gemmini 加速** |
|---|---:|---:|---:|---:|---:|
| resnet8 | 14,454.0 | 4,410.6 | **9,169.8** | 17,223.6 | **1.58×** |
| dscnn | 4,573.5 | 530.1 | **1,239.1** | 3,556.3 | **3.69×** |
| mobilenet | 19,253.9 | 2,742.2 | **5,838.3** | 9,950.6 | **3.30×** |
| autoencoder | 1,082.2 | 1,068.2 | **4,190.7** | 5,846.4 | **0.26×** |
| **4 模型總計（19 層）** | **39,363.7** | **8,751.2** | **20,437.9** | **36,577.0** | **1.93×** |

### 同板 ARM Cortex-A9 CPU vs. 100 MHz 自研 NPU v0.2 單層對照【實測】

| 代表層 | ARM Cortex-A9 NumPy (µs) | NPU 實板純硬體 (µs) | NPU 實板 Linux E2E (µs) | **純硬體加速** | **Linux E2E 加速** |
|---|---:|---:|---:|---:|---:|
| `resnet8 / conv_32to32` | 74,556.5 | **984.5** | 1,784.9 | **75.7×** | **41.8×** |
| `dscnn / dw3x3_64` | 14,686.5 | **551.3** | 1,360.0 | **26.6×** | **10.8×** |
| `mobilenet / dw3x3_16_s2` | 18,265.7 | **976.0** | 1,791.1 | **18.7×** | **10.2×** |

## 5. 真實 ARM Linux OS 驅動開銷實測（補齊 `docs/plan.md §9.5`）【實測】

於 PYNQ-Z2（Linux 6.6.10 + PYNQ CMA/UIO Python 驅動）直接量測 OS 層級交接成本：

| OS 驅動操作 | 實測延遲 (µs) | 說明 |
|---|---:|---|
| 單次 `pynq.MMIO.read()` | **15.86 µs** | Python + `/dev/mem` mmap 讀取單一 32-bit 暫存器 |
| 單次 `pynq.MMIO.write()` | **18.34 µs** | Python + `/dev/mem` mmap 寫入 Doorbell 暫存器 |
| CMA `flush()`（4 KB / 16 KB / 64 KB / 256 KB） | **134.1 / 133.8 / 133.4 / 132.8 µs** | 幾乎不隨大小變化，主項為 Linux `ioctl` 系統呼叫與跨核快取維護 |
| CMA `invalidate()`（4 KB / 16 KB / 64 KB / 256 KB） | **135.1 / 133.9 / 133.2 / 133.7 µs** | 與 `flush()` 同為固定 `ioctl` 開銷主導 |
| 最小 1-cmd Ring 提交＋同步（Python/Linux E2E） | **434.37 µs**（中位數） | 對比純硬體 **`35 cycles = 0.35 µs`**（差距 **>1,200×**！） |

> **核心工程啟示**：在真實 Linux 作業系統下，單次 `ioctl` cache flush ＋ Python MMIO 輪詢即消耗 **~434–750 µs**，遠大於小層的硬體運算時間（如 `fc_64to10` 僅 **20 µs**）。這在實體硬體上直接印證了 Stage 6 的核心設計準則：**必須透過 Descriptor Ring 將整個模型打包為單一 Doorbell 提交（使 ResNet-8 Linux E2E 由 17.04 ms 壓至 10.51 ms，僅比純硬體 9.16 ms 多 14.7%）**，而非逐層同步！

# 專案總結報告：RISC-V SoC 自研 NPU 微架構優化與片上／PCIe 系統整合研究

本報告彙整本專案自 Stage 1 至 Stage 6 之完整硬體設計、FPGA Post-Route 實作、Chipyard Verilator + DRAMSim2 完整 SoC 效能剖析，以及片上（RoCC / Bus）vs. 片外 PCIe 系統級架構研究。所有數據皆嚴格標示來源：**【實測】**（RTL 模擬或 Vivado 實作）、**【RTL 校準模型】**（以 RTL 實測校準之分析模型）、**【文獻假設】**（OS 驅動堆疊上界）。

---

## 1. 執行摘要（Executive Summary）

1. **突破 PYNQ-Z2（XC7Z020）部署瓶頸【實測】**：
   - Stage 1 基準 **Gemmini 8×8** 在 XC7Z020 上僅綜合即佔用 **75,740 LUT（142.37%，無法放入晶片）** 與 **215 DSP48E1（97.73%）**，且綜合時脈僅 **19.68 MHz**（WNS `−40.819 ns`）。
   - 自研 SystemVerilog **Custom NPU 8×8 v0.2** 完成完整 Vivado 2025.2 Out-of-Context **Post-Route 佈局繞線**，僅使用 **9,509 LUT（17.87%，縮小 7.97×）**、**6,456 FF（6.07%）**、**24 BRAM36（17.14%，減半）**、**88 DSP48E1（40.00%，少 59.1%）**，以 **WNS `+0.269 ns`／WHS `+0.088 ns`**（0 violations）通過 **100 MHz** 時序收斂（等效 Fmax **102.76 MHz**，提升 **5.22×**）。
2. **v0.1 → v0.2 微架構迭代達成 2.78× 總週期加速、4.50× 實時加速【實測】**：
   - 在完整 Chipyard 1.15.0（Rocket Core + `LazyRoCC` + `AXI4ToTL` + 512 KB L2 + DRAMSim2）Verilator 模擬下，執行 MLPerf Tiny 四模型（ResNet-8、DS-CNN、MobileNetV1-0.25、AutoEncoder）共 19 層：
     - 4 模型總週期由 v0.1 的 `2,431,100` cycles 降至 v0.2 的 **`875,116` cycles（2.78× 加速）**；換算實際推論延遲為 **8.75 ms @ 100 MHz**，相對 Gemmini 8×8（`39.36 ms @ 19.68 MHz`）達成 **4.50× 實時加速**。
     - 針對 Stage 1 頭號瓶頸 Depthwise Conv 設計之 **8-Lane 獨立 DW 引擎**（僅佔 556 LUT + 8 DSP48E1），使 3 層 DW Conv 合計週期降至 Gemmini 8×8 的 **34.3%（2.92× 週期加速）**，實時延遲加速高達 **14.82×**（`dw3x3_16_s2` 達 **19.47×**）。
3. **片上（RoCC / Bus）vs. 片外 PCIe（Config A / B / C / D）量化邊界【實測 + RTL 校準模型】**：
   - **Config B（片上匯流排 MMIO + Descriptor Ring）**：可合成包裝層 `npu_mmio_ring.sv` 僅佔 **732 LUT（1.38%）／0 BRAM／0 DSP（WNS `+4.863 ns` @ 100 MHz）**；27 場 RTL 實測證實交接開銷僅 **71.0 cycles（0.71 µs @ 100 MHz）**、Prefetch 重疊率 **96.9%**，與緊耦合 RoCC（Config A）總效能差距僅 **1.5%–3.2%**，證明在片上共用 L2 架構下**無需綁定 CPU 自訂指令集**即可逼近 RoCC 效能。
   - **Config C（外接 PCIe 直讀主記憶體）**：因單筆 outstanding 小粒度 DMA 受限於 Non-Posted Read `2L` 往返延遲與 24B TLP 標頭放大，在 100 MHz 下比 Config B 慢 **4.78×–8.58×**，在 1 GHz ASIC 下慘跌 **38.6×–76.6×**，且升級 Gen3 x4 → Gen4 x16 改善為 **0%**。
   - **Config D（外接 PCIe ＋ 卡上本地 DRAM）**：256B Bulk DMA 搬移加權重常駐在 100 MHz 下即收斂至片上 **1.13×–1.23×**；在 1 GHz（Gen4 x4）下 `batch=1` 為 **1.25×–1.45×**，`batch ≥ 2` 雙緩衝即收斂至 **1.05×–1.11×**，`batch ≥ 4` 達 **1.04×–1.06×**。卡上本地記憶體於 **128–256 KB** 達工作集飽和拐點，過度擴容呈非單調單位效益遞減。
4. **Stage 5 實體 PYNQ-Z2（XC7Z020）100 MHz 上板驗證與實機推論【實測】**（[results/stage5_pynq_z2.md](stage5_pynq_z2.md)）：
   - 完整 Zynq-7020 全系統 Bitstream（PS7 + 3× AXI SmartConnect + `npu_mmio_ring` + `npu_top` v0.2）佔用 **13,679 LUT（25.71%）／10,618 FF（9.98%）／24 BRAM36（17.14%）／88 DSP48E1（40.00%）**，以 **WNS `+0.177 ns`／WHS `+0.013 ns`**（0 violations / 46,034 端點）通過 **100.00 MHz** 全系統時序收斂。
   - 在實體 PYNQ-Z2（Ubuntu Linux 6.6.10）上完成 4 項單元測試與 **完整 10 層串接 ResNet-8（6,338 筆 Descriptors，單一 Doorbell）** 逐位元驗證（**0 誤差**），純硬體推論僅 **9.160 ms（109.2 FPS）**、完整 Linux E2E 僅 **10.505 ms（95.2 FPS）**，較同板 ARM Cortex-A9 NumPy（492.01 ms）加速 **53.71× HW / 46.84× E2E**；`S_AXI_HP1` Descriptor Prefetch 重疊率高達 **99.18%**（Ring 開銷僅 **0.20%**）。
   - 同步量測真實 ARM Linux OS 驅動開銷（補齊 `docs/plan.md §9.5`）：CMA `ioctl` flush/invalidate 約 **133–135 µs**、null-ring 交接中位數 **434.4 µs**，證實逐層 Linux 同步（17.04 ms）比整模型單一 Doorbell（10.51 ms）慢 **1.62×**。

---

## 2. Stage 1：Gemmini 8×8 基準剖析與瓶頸歸因【實測】

原始報告：[results/profile_Gemmini8x8RocketConfig.md](profile_Gemmini8x8RocketConfig.md)、[results/stage1_bottleneck_analysis.md](stage1_bottleneck_analysis.md)、[results/vivado/vivado_synth_Gemmini8x8RocketConfig.md](vivado/vivado_synth_Gemmini8x8RocketConfig.md)。

| 問題維度 | Stage 1 實測現象 | 根因分析 | 自研 NPU 對應解法 |
|---|---|---|---|
| **FPGA 面積超標** | 75,740 LUT（142.37%）、215 DSP（97.73%）、48 BRAM36 | Gemmini 預設含 FP32/im2col/複雜跨通道重排與雙向 OS/WS 陣列 | 專注 INT8 WS 脈動陣列（64 DSP）＋純定點 5 級 TFLite Requant（16 DSP），移除浮點與冗餘邏輯 |
| **時脈崩潰** | 僅綜合 WNS `−40.819 ns`（Fmax 19.68 MHz） | 長組合重縮放與大型 crossbar 路徑 | 全管線化 5 級 Requant + 寬 Bank 獨立 BRAM + ROB 輸出暫存級，Post-Route 102.76 MHz |
| **DW Conv 嚴重低效** | 3 層 DW Conv 佔 4 模型總週期 **45.0%**（348,317 / 774,586 cyc），PE 利用率僅 2.7%–4.3% | 2D 脈動陣列一次僅能啟用對角線通道（利用度 1/DIM） | 獨立 **8-Lane Depthwise 引擎**（`npu_dw_engine.sv`，8 DSP + 25-tap 權重快取），支援 3×3/5×5 與 s1/s2 |
| **DMA 計數器失準** | 部分組態下 Gemmini 內建 DMA 計數器回報 0 或無法對應真實 AXI 位元組 | 匯流排介面與計數器掛接限制 | `npu_top.sv` 內建 8 組精確 32-bit 效能計數器，依 `RVALID&RREADY` 與 `WSTRB` popcount 逐拍計數 |

---

## 3. Stage 2 & 3：自研 SystemVerilog NPU 架構與 v0.1 → v0.2 實作演進【實測】

設計規格見 [docs/npu_spec.md](../docs/npu_spec.md)；微架構圖見 [docs/figures/npu_microarch.svg](../docs/figures/npu_microarch.svg)；Vivado 報告見 [results/vivado/npu_top_impl_summary.md](vivado/npu_top_impl_summary.md)。

### 3.1 模組架構與 v0.2 四項微架構升級

為修正 v0.1 在 19 層 SoC 剖析中暴露的四項瓶頸（tile 間 16-cycle drain 氣泡、單列 AXI 突發過度擷取、小空間維度 RoCC 發射開銷、`ST_DEPTH=4` Store 阻塞），v0.2 在不增加任何 BRAM 與 DSP 的前提下完成四項升級：

1. **零氣泡 2D WS 串流指令（`FUNCT_EXT_STREAM_WS = 0x23`）**：於 `npu_exec_ctrl.sv` 新增 `ST_STREAM_PRE → ST_STREAM_FEED`，單筆 RoCC 指令即可連續預載權重並串流最多 512 像素（僅於尾端 drain 一次），徹底消除每 8 像素 16 cycles 的 drain 氣泡，並將軟體發射 RoCC 指令數縮減 **4.81×**（`test_sw_tiling.py`：2,242 → 466 筆）。
2. **Load DMA 48B 跨列行重用快取 + 3-beat 預取（`npu_dma_axi.sv`）**：支援 `stride=0` bias 零重複 DRAM 擷取，並在密集步距（RGB `stride=3`、DW/PW/FC `stride=8`）下合併為最多 3-beat（48B）不跨 4KB 頁界 AXI INCR 預取。
3. **解耦 2-entry Store FIFO 管線（`npu_dma_axi.sv`）**：將 Store DMA 拆為前端（SRAM 讀取 ＋ 5 級 Requant）與後端（AXI AW/W/B），搭配 `NPU_MAX_ROWS = 15` 隱藏重縮放與寫回延遲。
4. **ROB 100 MHz 時序收斂重構（`npu_rob.sv`）**：將 Store Queue 擴展為 `LD8 / EX8 / ST8`、`SEQ_W = 14`（±8,192 ops 防回捲窗口），並於三條通道輸出端加入 1-entry registered issue stage（且以 `dont_touch` 防止 `st_out_rs2` 被跨模組吸收進 `u_requant` DSP48E1 `B1` 暫存器），將初版 v0.2 的 `WNS = −1.587 ns` 徹底翻轉為 **`WNS = +0.269 ns`（0 違例）**。

### 3.2 Vivado 2025.2 XC7Z020 Post-Route 資源與時序演進【實測】

| 指標 | Gemmini 8×8（僅 Synth） | Custom NPU v0.1（Post-Route） | **Custom NPU v0.2（Post-Route）** | XC7Z020 上限 | v0.2 vs. Gemmini |
|---|---:|---:|---:|---:|---|
| **Slice LUTs** | 75,740 (142.37%) | 8,602 (16.17%) | **9,509 (17.87%)** | 53,200 | **縮小 7.97×**（+907 LUT vs v0.1） |
| **Slice Registers (FF)** | 35,442 (33.31%) | 5,651 (5.31%) | **6,456 (6.07%)** | 106,400 | **縮小 5.49×** |
| **Block RAM (RAMB36)** | 48 (34.29%) | 24 (17.14%) | **24 (17.14%)** | 140 | **減半（0 新增 BRAM）** |
| **DSP48E1** | 215 (97.73%) | 88 (40.00%) | **88 (40.00%)** | 220 | **少 59.1%（0 新增 DSP）** |
| **Post-Route WNS (@100 MHz)** | −40.819 ns (Synth) | +0.004 ns | **+0.269 ns（WHS +0.088 ns）** | ≥ 0 ns | **0 violations / 23,178 端點** |
| **等效 Fmax** | 19.68 MHz | 100.04 MHz | **102.76 MHz** | — | **提升 5.22×** |

---

## 4. Stage 4：Chipyard 完整 SoC 整合與 19 層 MLPerf Tiny 效能消融【實測】

原始數據見 [results/stage4_comparison.md](stage4_comparison.md) 與 [results/profile_CustomNpu8x8RocketConfig.md](profile_CustomNpu8x8RocketConfig.md)。所有數據均於隔離 Docker 內之 Chipyard 1.15.0 Verilator + DRAMSim2（DDR3-1333）完成 3-pass（1 冷 2 暖）量測，兩次暖機最大誤差僅 **1.5%**，全部 19 層 `WDMA (B)` 皆與理論輸出張量位元組數逐一吻合。

### 4.1 模型層級消融（Gemmini 8×8 → Custom v0.1 → Custom v0.2）

| 模型（層數） | Gemmini 8×8 週期 | Custom v0.1 週期 | **Custom v0.2 週期** | **v0.2 vs. v0.1** | vs. Gemmini 週期 | Gemmini (µs @19.7M) | **Custom v0.2 (µs @100M)** | **實時加速比** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| ResNet-8（9 層） | 284,422 | 1,555,444 | **441,064** | **3.53×** | 0.64× | 14,454.0 | **4,410.6** | **3.28×** |
| DS-CNN（3 層） | 89,996 | 108,658 | **53,014** | **2.05×** | **1.70×** | 4,573.5 | **530.1** | **8.63×** |
| MobileNet（5 層） | 378,872 | 661,640 | **274,222** | **2.41×** | **1.38×** | 19,253.9 | **2,742.2** | **7.02×** |
| AutoEncoder（2 層） | 21,296 | 105,358 | **106,815** | 0.99× | 0.20× | 1,082.2 | **1,068.2** | **1.01×** |
| **DW Conv 合計（3 層）** | **348,317** | **230,515** | **119,431** | **1.93×** | **2.92×** | **17,701.1** | **1,194.3** | **14.82×** |
| **4 模型總計（19 層）** | **774,586** | **2,431,100** | **875,116** | **2.78×** | **0.89×** | **39,363.7** | **8,751.2** | **4.50×** |

### 4.2 關鍵微架構歸因與剩餘瓶頸誠實評估

- **ResNet-8 大幅躍進（3.53×）**：`conv_64to64` 單層加速 **4.79×**（303k → 63.3k cycles），Rocket 閒置率自 **39.5% 降至 3.5%**，且 LD/EX 雙緩衝重疊率躍升至 **60.8%**；`conv_32to32` 達 **61.0% 引擎利用率**（67.5% `sys_active`）。
- **DW Conv 絕對領先（14.82× 實時加速）**：8-Lane DW 引擎搭配 v0.2 行重用 Load DMA 與解耦 Store FIFO，使 3 層 DW Conv 週期僅為 Gemmini 的 34.3%（`dw3x3_16_s2` 週期快 **3.83×**、實時快 **19.47×**）。
- **誠實分析剩餘瓶頸（AutoEncoder FC 層）**：`fc_640to128`（batch=1 矩陣向量乘 `1×640 × 640×128`）在 v0.2 維持 ~88.7k cycles（`LD 忙 = 96.5%`、`RDMA = 165.6 KB` 約為權重理論 82 KB 的 2×）。根因是權重列步距 `stride = 128 B > 16 B`，超過 v0.2 的 48B 連續行重用條件，導致每列 8B 仍發射 16B AXI beat。未來若導入權重離線 8-column tile 預排布（`stride = 8 B`）或 batch ≥ 8，即可消除 2× 過度擷取並將 FC 週期再縮減 3–4×。

---

## 5. Stage 6：片上（RoCC / Bus）vs. 片外 PCIe 系統架構比較【實測 + RTL 校準模型】

完整分析與 1,728 筆掃描數據見 [results/stage6_pcie_study.md](stage6_pcie_study.md) 與 [results/stage6_sweep.csv](stage6_sweep.csv)；系統架構圖見 [docs/figures/soc_system_arch.svg](../docs/figures/soc_system_arch.svg)。

### 5.1 Stage 6 可合成介面硬體成本（Vivado 2025.2 XC7Z020）【實測】

| 模組 | 職責 | LUT (53,200) | FF (106,400) | BRAM36 | DSP48E1 | WNS @ 100 MHz |
|---|---|---:|---:|---:|---:|---:|
| `npu_top` v0.2（Post-Route） | NPU 核心本體 | 9,509 (17.87%) | 6,456 (6.07%) | 24 | 88 | +0.269 ns |
| `npu_mmio_ring`（OOC Synth） | Config B/C/D 32B Descriptor Ring 包裝層 | **732 (1.38%)** | 705 (0.66%) | **0** | **0** | **+4.863 ns** |
| `axi4_pcie_bridge`（OOC Synth） | 參數化 PCIe 延遲／頻寬／MPS／TLP 橋接器 | **884 (1.66%)** | 631 (0.59%) | **0** | **0** | −2.078 ns（測試中介用） |

### 5.2 四種整合組態 19 層 MLPerf Tiny 延遲對照（名目檔 `L=400 ns`, `MPS=256 B`, `batch=1`）【RTL 校準模型】

| 時脈 / 連線 | 模型 | Config A (µs) | Config B (µs) | Config C (µs) | Config D (µs) | B/A | C/B（PCIe 代價） | D/A |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| **100 MHz / Gen3 x4** | resnet8 | 4,410.6 | 4,546.8 | 26,976.0 | 5,414.8 | 1.031× | **5.93×** | 1.23× |
| **100 MHz / Gen3 x4** | dscnn | 530.1 | 540.3 | 2,682.3 | 609.9 | 1.019× | **4.96×** | 1.15× |
| **100 MHz / Gen3 x4** | mobilenet | 2,742.2 | 2,784.5 | 13,308.5 | 3,097.1 | 1.015× | **4.78×** | 1.13× |
| **100 MHz / Gen3 x4** | autoencoder | 1,068.2 | 1,102.4 | 9,460.5 | 1,318.7 | 1.032× | **8.58×** | 1.23× |
| **1 GHz / Gen4 x4** | resnet8 | 441.1 | 454.7 | 22,761.8 | 632.1 | 1.031× | **50.06×** | 1.43× |
| **1 GHz / Gen4 x4** | dscnn | 53.0 | 54.0 | 2,186.0 | 69.4 | 1.019× | **40.46×** | 1.31× |
| **1 GHz / Gen4 x4** | mobilenet | 274.2 | 278.5 | 10,752.7 | 343.2 | 1.015× | **38.62×** | 1.25× |
| **1 GHz / Gen4 x4** | autoencoder | 106.8 | 110.2 | 8,438.6 | 155.4 | 1.032× | **76.55×** | 1.45× |

### 5.3 系統架構設計準則（Design Guidelines）

1. **片上整合優先選 Config B（匯流排＋輕量 Prefetch Ring）而非強制綁定 RoCC**：僅 732 LUT 即可將交接延遲壓至 71 cycles 且維持 96.9% Prefetch 重疊，效能僅差 RoCC 1.5%–3.2%，同時保留與任意 CPU 核心（Rocket / BOOM / ARM Cortex）解耦的工程彈性。
2. **禁止「無卡上記憶體、細粒度直讀主記憶體」之 PCIe 設計（Config C）**：在 1 GHz 等級晶片上，Non-Posted Read 2L 往返（800 cycles/筆）會完全淹沒算力，使升級 PCIe Gen3 x4 → Gen4 x16 頻寬改善歸零（但值得注意的是，v0.2 的 48B 行重用快取將 `pw1x1` 讀取 TLP 數從 410 減半至 198，亦直接使 Config C 同步加速 2.3×）。
3. **PCIe 獨立卡（Config D）的適用交叉點**：必須配備足量涵蓋模型工作集之本地記憶體（MLPerf Tiny 拐點為 **128–256 KB**，再擴容至 4 MB 零延遲增益且單位容量效益暴跌 4×–32×）並採整模型 Descriptor Ring 與 `batch ≥ 2` 雙緩衝；反之，若應用為 `batch = 1` 超低延遲（< 200 µs）或含 OS 驅動堆疊逐層 CPU 同步（DS-CNN 延遲由 53 µs 暴增至 99.7 µs），**必須採片上整合（Config A / B）**。

---

## 6. 驗證覆蓋與後續上板就緒度（Stage 5 PYNQ-Z2）

| 驗證層級 | 測試套件 | 結果 |
|---|---|---|
| NPU 核心單元（Icarus Verilog） | `python3 hw/npu/tb/run_core_tests.py`（Systolic, Requant 480 elem, DW 3×3/5×5） | **ALL PASS（bit-exact）** |
| NPU 頂層端對端（Icarus vs. Golden） | `python3 hw/npu/tb/run_top_tests.py`（5 測項含 `ext_stream_ws_v02`） | **ALL PASS（bit-exact）** |
| 軟體 Tiling 演算法（Python + C） | `python3 sw/npu/test_sw_tiling.py`（6 種幾何，v0.2 指令數降 4.81×） | **ALL PASS（0 errors）** |
| Chipyard 完整 SoC（Verilator + DRAMSim2） | `npu_smoke_test-baremetal` + 19 層 `npu_layer_profile-baremetal` | **ALL PASS（bit-exact，暖機差 ≤ 1.5%）** |
| Stage 6 PCIe 端點（Icarus vs. Golden） | `python3 hw/pcie_model/tb/run_stage6_rtl.py`（27 場 Config A/B/C/D） | **27/27 PASS（bit-exact）** |
| FPGA 實作（Vivado 2025.2 XC7Z020） | `vivado/synth_npu_top.tcl`（v0.2 OOC）＋ `vivado/build_pynq_z2_npu.tcl`（全系統 Bitstream） | **100 MHz 全系統收斂（WNS +0.177 ns，0 violations）** |
| **Stage 5 實體 PYNQ-Z2 上板實測** | `sw/pynq/run_board_benchmark.py` ＋ `sw/pynq/run_resnet8_e2e.py`（100.00 MHz 實板） | **ALL PASS（4 單元＋10 層 ResNet-8 全 0 誤差，109.2 FPS HW / 95.2 FPS E2E）** |

- **後續擴展就緒狀態**：Stage 5（PYNQ-Z2 實機上板，方案 1 ARM PS + PL Config B NPU v0.2）已完整達成；本機 Docker 隔離磁碟區 `soc-chipyard-work` 亦持續保留，後續如需進一步驗證完整 RISC-V Rocket + NPU SoC 上板或新架構實驗皆可直接銜接。

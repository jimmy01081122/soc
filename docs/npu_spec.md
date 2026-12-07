# 自製 NPU 微架構與指令集規格書（第 2 階段）

版本 v0.1（2026-12-07）。本文件承接 [docs/plan.md](plan.md) 第 2 階段目標，結合第 1 階段的 **Verilator RTL profiling** 與 **Vivado 2025.2 OOC 合成實測**，定案第一版自製 SystemVerilog NPU（`npu_top.sv`）的指令集、微架構、資源與時序預算，以及驗證策略。

---

## 1. 第 1 階段基準發現與設計目標

### 1.1 第 1 階段實測瓶頸摘要（Gemmini 8×8，XC7Z020）

根據 [profile_Gemmini8x8RocketConfig.md](../results/profile_Gemmini8x8RocketConfig.md)、[profile_comparison.md](../results/profile_comparison.md) 與 [vivado_synth_Gemmini8x8RocketConfig.md](../results/vivado/vivado_synth_Gemmini8x8RocketConfig.md)：

| 面向 | 第 1 階段實測數據（Gemmini 8×8） | 根因分析 |
|---|---|---|
| **FPGA LUT** | **75,740 / 53,200（142.37%）**，無法放入 XC7Z020 | 64 顆雙 dataflow（WS+OS）PE 未推成 DSP（占 28,288 LUT）；FP32 縮放占 8,332 LUT；硬體迴圈與複雜 ROB 占 ~13.5k LUT |
| **FPGA DSP** | **215 / 220（97.73%）** | 8×8 陣列使用 **0 顆 DSP**；**184 顆（85.6%）**耗在 `LoopConv`（163）與 `LoopMatmul`（21）位址乘法，24 顆耗在 FP32 縮放 |
| **FPGA BRAM** | **48 BRAM36 等效（96 個 RAMB18E1，34.29%）** | Accumulator 32 KB 被切成 64 個 `512×8` byte lane，各占 1 個 RAMB18E1，未合併寬度 |
| **時序（Fmax）** | 合成後 **WNS = -40.819 ns**（路徑 50.211 ns，推估 **~19.7 MHz**） | `spad/acc_scale_unit` 的單週期組合邏輯 FP32 `MulAddRecFN` 達 57 層邏輯 |
| **計算效能瓶頸** | ResNet-8 標準 3×3 conv 利用率 **72.6%–78.4%**；但 **depthwise conv 僅 0.8%–2.1%** | `dwconv` 占 MobileNet 總週期 **75.5%**、DS-CNN **69.2%**；傳統 2D systolic array 在通道獨立卷積時幾乎全空 |

### 1.2 自製 NPU（v0.1）設計目標

1. **相容性**：相容 Gemmini 核心指令子集（`mvin`／`mvout`／`preload`／`compute_*`／`config_*`／`flush`／`counter_op`），在預設相容模式下與 **Spike + libgemmini** 逐位元一致。
2. **FPGA 可放進且達標 Fmax（XC7Z020，8×8 組態）**：
   - Slice LUTs：**≤ 25,000（< 47%）**（為未來 SoC 預留一半以上空間）
   - DSP48E1：**≤ 100（< 46%）**
   - Block RAM（36Kb 等效）：**≤ 30（< 22%）**
   - Post-route Fmax：**≥ 100 MHz（10.0 ns，經 Vivado `impl` 實測收斂）**
3. **效能優化**：標準 conv / matmul 維持與 Gemmini 同等級利用率，同時透過專用 **Depthwise Conv 加速模式**將 MobileNet／DS-CNN 的 `dwconv` 利用率自 0.8%–2.1% 拉升至 **≥ 40%**。
4. **第 6 階段可重用性**：NPU 核心僅接收統一 `(funct7, rs1, rs2)` 命令流與單一 AXI4 Master 記憶體介面，第 4 階段接 RoCC（組態 A），第 6 階段切換 MMIO + descriptor ring（組態 B/C/D）時 **NPU 核心不需修改**。

---

## 2. 頂層介面與參數組態

### 2.1 參數組態（模擬 16×16 vs FPGA 8×8）

| 參數 | FPGA 預設（PYNQ-Z2） | 模擬對照組（論文規格） | 說明 |
|---|---:|---:|---|
| `DIM` | `8` | `16` | Systolic array 維度（`DIM × DIM`）與 DW 引擎通道寬度 |
| `ELEM_W` | `8` | `8` | 輸入 / 權重 / 輸出元素位寬（`int8`） |
| `ACC_W` | `32` | `32` | 累加器元素位寬（`int32`） |
| `SPAD_BANKS` | `4` | `4` | Scratchpad bank 數 |
| `SPAD_BANK_ROWS` | `2048` | `4096` | 每 bank 列數（8×8 合計 64 KB；16×16 合計 256 KB） |
| `ACC_BANKS` | `2` | `2` | Accumulator bank 數 |
| `ACC_BANK_ROWS` | `512` | `512` | 每 bank 列數（8×8 合計 32 KB；16×16 合計 64 KB） |
| `AXI_DATA_W` | `128` | `128` | AXI4 Master 資料匯流排寬度（對齊 Chipyard 128-bit System Bus） |
| `AXI_ADDR_W` | `32` | `32` | 實體位址寬度（baremetal machine mode 無 TLB） |
| `AXI_ID_W` | `4` | `4` | AXI4 Transaction ID 寬度 |

### 2.2 `npu_top.sv` 頂層埠定義

```text
npu_top
├── clk, rst_n                       // 單一時脈域，同步低電位重置
├── cmd_valid / cmd_ready            // 統一命令輸入握手（來自 RoCC 轉接或 MMIO 轉接）
├── cmd_funct[6:0]                   // 指令功能碼（對齊 RISC-V custom-3 funct7）
├── cmd_rs1[63:0], cmd_rs2[63:0]     // 指令雙 64-bit 運算元
├── cmd_rd[4:0], cmd_xd              // 回寫目的暫存器與寫回旗標（counter_op 用）
├── resp_valid / resp_ready          // 回應通道（回傳 counter 值或狀態）
├── resp_rd[4:0], resp_data[63:0]
├── busy                             // 任一佇列或管線非空即為 1（對應 RoCC busy / fence）
├── interrupt                        // 錯誤或完成中斷（第 6 階段 MMIO 模式用）
└── m_axi_*                          // 單一標準 AXI4 Master（AR/R/AW/W/B，供 Load/Store DMA 共用）
```

> **轉接層職責分離**：
> - **第 4 階段（組態 A）**：Chisel `LazyRoCC` 包裝將 Rocket RoCC `cmd`/`resp`/`busy` 直連至 `npu_top`，並用 `AXI4ToTL` 將 `m_axi_*` 接到 `tlNode`；RoCC 的 `ptw` 介面接空。
> - **第 6 階段（組態 B/C/D）**：新增 `npu_mmio_adapter.sv`，由 CPU 以標準 RISC-V `sd`/`ld` 寫入 doorbell 與 DRAM descriptor ring（每筆 descriptor 為 24 B：`funct7 + rs1 + rs2`），轉成完全相同的 `cmd_*` 握手送入 `npu_top`。

---

## 3. 指令集規格（RISC-V `custom-3` RoCC ＋ 自製擴充）

採用 **RISC-V 官方保留的 `custom-3` opcode（`7'b1111011` = `0x7b`）**，R-type 格式，無需修改 GCC/LLVM（透過 `.insn`／inline asm 巨集編譯）。上游 Gemmini（commit `8c3f9923`）已占用 `funct7 = 0x00–0x18` 與 `0x7E`；本 NPU 的自製擴充統一配置於 **`funct7 = 0x20–0x2F`**，確保零衝突。

### 3.1 `LocalAddr` 32-bit 位址格式（對齊 Gemmini）

| Bits | 欄位 | 說明 |
|---|---|---|
| `[31]` | `is_acc_addr` | `0` = Scratchpad，`1` = Accumulator |
| `[30]` | `accumulate` | 寫入 Accumulator 時：`0` = 覆寫，`1` = 與原值累加 |
| `[29]` | `read_full_acc_row` | `mvout` 讀取 Accumulator 時：`0` = 經縮放/激活輸出 `int8`，`1` = 輸出原始 `int32` |
| `[28:26]` | `reserved` | 保留（填 0） |
| `[25:14]` | `garbage` | 全 1 表示無效／空位址（不讀寫 SRAM，例如不載入 bias 或不輸出） |
| `[13]` | `garbage_bit` | `1` 時視為無效位址 |
| `[12:0]` | `addr` | 本地列位址（8×8：Scratchpad 用 `[12:0]` 共 8192 列，高 2 bit 選 bank；Accumulator 用 `[9:0]` 共 1024 列，最高 1 bit 選 bank） |

### 3.2 第一版 Gemmini 相容子集

| 指令 | `funct7` | `rs1` 主要欄位 | `rs2` 主要欄位 | v0.1 支援與備註 |
|---|---|---|---|---|
| `config_ex` | `0x00` | `[1:0]=2'b00`；`[2]` dataflow（僅支援 WS=`1`）；`[4:3]` activation（0=NONE, 1=ReLU）；`[8]` a_transpose；`[9]` b_transpose | `[31:0]` in_shift（右移位數）；`[63:32]` acc_scale（相容模式識別 `1.0f` 或 2 的次方） | **只留 WS**；OS 模式視為不支援（assertion / 忽略） |
| `config_ld` | `0x00` | `[1:0]=2'b01`；`[2]` shrink；`[4:3]` id（0/1/2 對應 mvin/2/3）；`[11:8]` pixel_repeats；`[28:16]` block_stride；`[63:32]` scale | `[39:0]` dram_stride（bytes） | v0.1 支援 `scale = 1.0f`（identity），不實作 FP32 載入縮放 |
| `config_st` | `0x00` | `[1:0]=2'b10`；`[3:2]` activation（0=NONE, 1=ReLU） | `[31:0]` dram_stride；`[63:32]` acc_scale（`0xFFFFFFFF` 維持原值） | 不實作硬體 max-pool（`pool_stride` 須為 0） |
| `mvin` | `0x02` | `[63:0]` 來源 DRAM 實體位址 | `[31:0]` 目的 `LocalAddr`；`[38:32]` cols；`[51:48]` rows | 使用 Load 設定 `id=0` |
| `mvin2` | `0x01` | 同 `mvin` | 同 `mvin` | 使用 Load 設定 `id=1` |
| `mvin3` | `0x0E` | 同 `mvin` | 同 `mvin` | 使用 Load 設定 `id=2` |
| `mvout` | `0x03` | `[63:0]` 目的 DRAM 實體位址 | `[31:0]` 來源 `LocalAddr`；`[38:32]` cols；`[51:48]` rows | 支援由 Accumulator 經 requant/ReLU 寫回 `int8`，或 `read_full_acc_row=1` 寫回 `int32` |
| `preload` | `0x06` | `[31:0]` B（權重）`LocalAddr`；`[47:32]` B_cols；`[63:48]` B_rows | `[31:0]` C（輸出 Acc）`LocalAddr`；`[47:32]` C_cols；`[63:48]` C_rows | WS 模式預載權重至雙緩衝並綁定輸出 Acc 位址 |
| `compute_preloaded` | `0x04` | `[31:0]` A（輸入）`LocalAddr`；`[47:32]` A_cols；`[63:48]` A_rows | `[31:0]` D（bias/preload）`LocalAddr`；`[47:32]` D_cols；`[63:48]` D_rows | 切換新預載權重並執行乘加 |
| `compute_accumulated` | `0x05` | 同 `compute_preloaded` | 同 `compute_preloaded` | 沿用陣列內既有權重執行乘加 |
| `flush` | `0x07` | `[0]` skip | 保留 | 無 TLB，作為全管線排空同步（或 no-op） |
| `counter_op` | `0x7E` | `[0]` reset；`[1]` snapshot；`[2]` snapshot_reset；`[3]` config_en；`[6:4]` counter_idx；`[14:8]` event_id | 保留 | 經 `resp_data` 回傳 32-bit 效能計數值 |

**v0.1 明確不實作項目（刻意精簡以符合 XC7Z020 預算）**：
- `LoopConv`（`0x0F–0x15`）與 `LoopMatmul`（`0x08–0x0D, 0x18`）——移除即省 **184 顆 DSP + 9,098 LUT**；v0.1 由軟體（`gemmini.h` 的 software-loop 路徑）發送底層 tile 指令，並於第 4 階段實測 8×8 陣列是否出現 CPU 發射瓶頸。若實測掉速顯著，**v0.2 補上以強度折減（`addr <= addr + stride` 累加器步進、0 顆 DSP）實作的輕量硬體迴圈展開器**，兼顧效能並省下 Gemmini 的 184 顆 DSP。
- Output-Stationary（OS）dataflow、FP32 載入/輸出縮放、`config_norm`、硬體 max-pool、與虛擬記憶體 TLB。

### 3.3 自製擴充指令（`funct7 = 0x20–0x2F`）

| 指令 | `funct7` | `rs1` 欄位 | `rs2` 欄位 | 說明 |
|---|---|---|---|---|
| `ext_config_requant` | `0x20` | `[0]` int_requant_en（`0`=Gemmini 相容模式，`1`=TFLite 整數 requant 模式）；`[2:1]` activation（0=NONE, 1=ReLU, 2=ReLU6）；`[13:8]` rshift（0..31）；`[23:16]` out_zp（`int8` zero-point） | `[31:0]` mult（`int32` 量化乘數，Q0.31 定點格式） | 設定 Accumulator 輸出之流水線整數 requant 參數；預設 `int_requant_en=0` 不影響舊測試 |
| `ext_config_dw` | `0x21` | `[3:0]` k_h（1..7）；`[7:4]` k_w（1..7）；`[11:8]` stride（1..4）；`[23:16]` in_w（輸入寬度，最大 255）；`[31:24]` out_w（輸出寬度） | `[15:0]` in_row_stride（Scratchpad 相鄰輸入列間隔）；`[31:16]` out_row_stride（Accumulator 輸出列間隔） | 設定 Depthwise Conv 幾何與步距參數 |
| `ext_exec_dw` | `0x22` | `[31:0]` 輸入起始 `LocalAddr`（Scratchpad，每列存 `DIM` 個相鄰通道）；`[63:32]` 權重起始 `LocalAddr`（Scratchpad，共 `k_h × k_w` 列，每列存 `DIM` 個通道權重） | `[31:0]` 輸出起始 `LocalAddr`（Accumulator，支援 `accumulate` 位元）；`[39:32]` out_rows（本次計算列數）；`[47:40]` out_cols（本次計算行數） | 啟動 1D 通道並行 Depthwise Conv，由 Execute 佇列排程並納入 ROB 相依追蹤 |

---

## 4. 核心微架構設計

### 4.1 內部架構方塊圖

```mermaid
flowchart TB
    CMD["cmd_valid/ready (funct7, rs1, rs2)"] --> DEC["Command Decoder"]
    DEC --> ROB["Lightweight ROB (Bank-Level Dependency Tracker)"]
    DEC --> CSR["Config & Perf Counters (8x 32-bit)"]

    ROB --> LDQ["Load Queue (depth 8)"]
    ROB --> EXQ["Execute Queue (depth 8)"]
    ROB --> STQ["Store Queue (depth 4)"]

    subgraph DMA_BLK["Shared AXI4 Master DMA (128-bit)"]
        LD_CTRL["Load Controller (mvin/2/3)"]
        ST_CTRL["Store Controller (mvout)"]
        AXI_ARB["AXI4 Master Arbiter (AR/R, AW/W/B)"]
        LD_CTRL <--> AXI_ARB
        ST_CTRL <--> AXI_ARB
    end

    LDQ --> LD_CTRL
    STQ --> ST_CTRL

    subgraph MEM_BLK["Wide-Bank On-Chip SRAM (100% BRAM)"]
        SPAD["Scratchpad (4x 2048x64b = 64 KB, 16 RAMB36)"]
        ACC["Accumulator (2x 512x256b = 32 KB, 8 RAMB36)"]
    end

    subgraph EX_BLK["Execute Unit"]
        EX_CTRL["Execute Controller"]
        SYS["WS-Only 8x8 Systolic Array (64x DSP48E1)"]
        DW["8-Lane Depthwise Conv Engine (8x DSP48E1)"]
        EX_CTRL --> SYS
        EX_CTRL --> DW
    end

    EXQ --> EX_CTRL
    LD_CTRL --> SPAD
    LD_CTRL --> ACC
    SPAD --> SYS
    SPAD --> DW
    SYS --> ACC
    DW --> ACC

    ACC --> REQ["4-Stage Pipelined Int Requant + Activation"]
    REQ --> ST_CTRL
    SPAD --> ST_CTRL
    AXI_ARB <--> AXI_OUT["m_axi_* (128-bit AXI4)"]
```

### 4.2 優化一：純 WS Systolic Array ＋ 強制 DSP48E1

- **痛點**：Gemmini 的 64 顆 PE 同時支援 WS/OS 與雙向轉置控制，且 `MacUnit` 為組合邏輯 `int8 × int8 + int32`，Vivado 全部推成 LUT（`28,288 LUT / 0 DSP`）。
- **設計**：
  - 每個 PE 僅支援 **Weight-Stationary（WS）**：
    - 雙緩衝權重暫存器 `w_preload[7:0]`（垂直向下預載）與 `w_active[7:0]`（`swap` 信號觸發載入至運算端），可在計算當下 tile 時同時背景預載下一塊權重。
    - 水平傳遞輸入 `a_in[7:0] -> a_out[7:0]`（每級暫存器）。
    - 垂直累加 `psum_in[31:0] -> psum_out[31:0]`。
  - **DSP48E1 推論保證**：
    - 在 MAC 模組標註 `(* use_dsp = "yes" *)`，並將乘法運算元（`a_reg`, `w_active`）與輸出累加暫存器（`p_reg`）對齊 DSP48E1 內部 **AREG/BREG → MREG → PREG**（或 1 級 PREG）管線結構：
      $$P[t] = \text{sext}(A[t-1]) \times \text{sext}(W_{\text{active}}) + \text{psum\_in}[t-1]$$
    - 每個 PE 穩定對應 **1 顆 DSP48E1**（8×8 = **64 顆 DSP48E1**），PE 外圍僅剩約 50–80 LUT（資料繞線與雙緩衝控制），整體 `Mesh` 預估從 28,288 LUT 降至 **~4,500 LUT**。
    - 輸入側保留標準三角形 skew 移位暫存器（SRL16E / FF），輸出側 deskew 後寫入 Accumulator。

### 4.3 優化二：4-Stage 流水線整數 Requantization（取代 FP32 縮放）

- **痛點**：Gemmini `acc_scale_unit` 單週期執行 `int32 → RecFN → FP32 MulAdd → Round → int8`，耗用 5,056 LUT + 16 DSP，並造成 **50.211 ns（57 層邏輯）**的致命關鍵路徑。
- **設計**：以 4 級全流水線整數管線處理 Accumulator 讀出向量（每拍處理 4 個元素，2 拍完成一列 8 個 `int32`，或 8-lane 並聯視 DSP 餘量而定；預設 **4-lane 並聯**，配合 128-bit AXI4 輸出完全不掉速）：

| Stage | 運算內容 | 硬體資源（4-lane） | 預估延遲 |
|---|---|---|---|
| **S1** | 讀取 Accumulator `int32`；判斷 `int_requant_en` 與相容模式（identity / shift） | MUX + FF | < 2.5 ns |
| **S2** | 有號定點乘法：`prod[63:0] = acc_i32 × mult_i32`（若為相容模式則 bypass） | 每 lane 2 顆 DSP48E1（4-lane = **8 顆 DSP**） | < 5.0 ns（DSP 內 MREG/PREG） |
| **S3** | Rounding Right Shift（TFLite `RoundingDivideByPOT`：`+ (1 << (rshift-1))` 並處理 tie-breaking）＋ `out_zp` 加法 | 桶式移位器 + 32-bit 加法器 | < 4.5 ns |
| **S4** | Activation（`NONE` / `ReLU` / `ReLU6`）＋ 飽和夾限至 `[-128, 127]`，打包為 `int8` 輸出 | 比較器 + MUX + FF | < 2.5 ns |

- **相容性保證**：
  - 當 `int_requant_en = 0`（預設），`mvout` 支援 `ACC_SCALE_IDENTITY`（直接對 `acc_i32` 做 ReLU 與 `[-128, 127]` 飽夾）及 2 的次方算術右移捨入，與 [layer_profile.c](file:///home/a/soc/sw/profile/layer_profile.c) 及 `gemmini-rocc-tests` 整數測試逐位元一致。
  - 當 `int_requant_en = 1`，即啟用 TFLite int8 量化規格的整數 requantization（對應 MLPerf Tiny TFLite 模型）。

### 4.4 優化三：8-Lane Depthwise Conv 加速引擎

- **痛點**：第 1 階段 profiling 顯示 `dwconv` 佔 MobileNet 總週期 **75.5%**、DS-CNN **69.2%**，但 Gemmini 8×8 利用率僅 **0.8%–2.1%**（因為每個輸出通道只與單一輸入通道卷積，8×8 矩陣對角線以外的 56 顆 PE 全數閒置，加上頻繁的 im2col 與軟體迴圈開銷）。
- **設計**：實作獨立且極輕量的 **1D 通道並行 Depthwise 引擎（`DIM` = 8 lanes）**：
  - **資料佈局（NHWC，與 Gemmini Scratchpad 原生相容）**：
    - Scratchpad 每列存放 1 個空間像素 `(h, w)` 的連續 `DIM`（8）個通道 `int8` activation。
    - 權重在 Scratchpad 連續存放 `k_h × k_w` 列，第 `t` 列存放第 `t` 個 kernel tap 的 `DIM`（8）個通道 `int8` weight。
  - **硬體執行流程**：
    - 內部滑動視窗 FSM 依 `ext_config_dw` 的 `(k_h, k_w, stride, in_w, out_w)` 產生 Scratchpad 位址（全用計數器加/減法，**0 顆額外位址乘法 DSP**）。
    - 每週期自 Scratchpad 讀出 1 列 activation（8× `int8`）與 1 列 weight（8× `int8`，或快取於 9×64-bit 小暫存器檔中以省掉權重重複讀 SRAM！），送入 **8 顆專用 DSP48E1** 同步完成 8 個通道的 MAC。
    - 對於 3×3 Depthwise Conv：**每 9 個週期即產出 8 個通道的完整 1 個輸出 pixel**，直接寫入 Accumulator（支援 `accumulate=1` 累加 bias）。
  - **開銷與效益估算**：
    - 額外硬體成本：**8 顆 DSP48E1** ＋ **~1,200 LUT**（含 9×64-bit 權重快取暫存器與位址計數器），不影響 2D systolic array 時序。
    - 實測對照（以 `mobilenet/dw3x3_8` 為例，48×48×8，3×3，165,888 MACs）：
      - Gemmini 8×8 實測：**123,790 週期**（利用率 2.1%）
      - 8-lane DW 引擎：理想 20,736 週期；加計 DMA 搬移與開銷預估 **~26,000–32,000 週期**（**~4× 加速**），MobileNet 整體預期加速 **2.5×–3×**。

### 4.5 優化四：寬 Bank SRAM 組織與 BRAM 推論規範

- **痛點**：Gemmini Accumulator（32 KB）在 RTL 被切成 64 個獨立 `512×8` 模組，導致 Vivado 分配 **64 個 RAMB18E1**（僅用到每個 RAMB18 容量的 22%）。
- **重新組織**：

| 記憶體 | 8×8 總容量 | Bank 組織 | 單 Bank 幾何 | 寫入遮罩 | 預期 BRAM 用量 | 對比 Gemmini |
|---|---:|---|---|---|---|---|
| **Scratchpad** | 64 KB | 4 banks | `2048 × 64-bit`（SDP） | 8-bit byte-WE | 4 × 4 = **16 RAMB36E1** | 持平（32 RAMB18 = 16 RAMB36） |
| **Accumulator** | 32 KB | 2 banks | `512 × 256-bit`（SDP，4× `512×64b` 並聯） | 32-bit byte-WE（或 8-bit word-WE） | 2 × 4 = **8 RAMB36E1** | **省 75%**（64 RAMB18 → 16 RAMB18 等效） |
| **合計** | 96 KB | — | — | — | **24 RAMB36E1（17.1%）** | 省 24 個 BRAM36 Tile |

- **RTL 撰寫規範**：所有 SRAM 封裝於獨立的 `npu_sram_sdp.sv`（同步寫、1 週期同步讀、無非同步 reset、加上 `(* ram_style = "block" *)`），確保 Verilator 與 Vivado 皆能正確模擬且 100% 推論為 `RAMB36E1`。

### 4.6 簡化版 ROB（相依追蹤）與 AXI4 DMA

- **Bank 級相依追蹤（取代 Gemmini 區間算術 ROB）**：
  - Load Queue（depth 8）、Execute Queue（depth 8）、Store Queue（depth 4）各自按順序執行（in-order within queue），跨佇列（LD ↔ EX ↔ ST）採 **bank 級 bitmask（4-bit SPAD + 2-bit ACC = 6-bit mask）** 檢查 RAW / WAR / WAW 相依性。
  - 優點：完全消除 `ReservationStation` 內的除法/乘法器（Gemmini 耗 4,417 LUT + 2 DSP），預估僅需 **~1,000 LUT / 0 DSP**，同時保留完整的雙緩衝（double-buffering：Bank 0/1 做 load、Bank 2/3 做 execute）重疊能力。
- **AXI4 Master DMA（128-bit）**：
  - 單一 AXI4 Master（Read 通道專屬 LoadController，Write 通道專屬 StoreController，可全雙工同時讀寫）。
  - 支援最大 16-beat INCR burst、自動處理非對齊尾端 byte strobe（`WSTRB`）。
  - **準確效能計數器**：直接統計 AXI `RVALID & RREADY` 與 `WVALID & WREADY` 的實際傳輸位元組數，修正第 1 階段 Gemmini `RDMA_BYTES_REC` 回報 0 的問題；另增 `DW_ACTIVE_CYCLES`、`EX_LD_OVERLAP_CYCLES` 等計數事件供第 4／第 6 階段分析。

---

## 5. XC7Z020（PYNQ-Z2）資源與時序預算

以 **8×8 組態（64 KB Scratchpad / 32 KB Accumulator）** 估算，與第 1 階段 Vivado 2025.2 實測對照：

| 模組 | 預估 LUT | 預估 FF | 預估 BRAM36 | 預估 DSP48E1 | 對照 Gemmini 實測 |
|---|---:|---:|---:|---:|---|
| WS Systolic Array（8×8 PE + skew） | ~5,000 | ~5,500 | 0 | 64 | Gemmini `Mesh`：28,288 LUT / 0 DSP |
| 8-Lane Depthwise Engine | ~1,200 | ~1,000 | 0 | 8 | Gemmini 無專用引擎 |
| Execute Controller | ~1,500 | ~1,200 | 0 | 0 | Gemmini `ExecuteController` 扣除 Mesh：3,493 LUT |
| 4-Stage Int Requant（4-lane） | ~1,500 | ~1,500 | 0 | 8 | Gemmini `acc_scale + vsm`：8,332 LUT / 24 DSP |
| Scratchpad + Accumulator 控制與 SRAM | ~2,500 | ~2,000 | 24 | 0 | Gemmini `spad` 扣除 scale/DMA：~8,700 LUT / 48 BRAM36 |
| AXI4 Load / Store DMA | ~3,500 | ~3,000 | 0 | 0 | Gemmini `reader + writer + ctrl`：~7,700 LUT / 5 DSP |
| Decoder + 簡化 ROB + Counters | ~2,300 | ~2,300 | 0 | 0 | Gemmini `RS + queues + counters + TLB`：~10,800 LUT / 2 DSP |
| 安全餘裕（~20%） | ~3,500 | ~3,500 | 0 | 0 | — |
| **自製 NPU 8×8 總預算** | **~21,000** | **~20,000** | **24** | **80** | **Gemmini：75,740 LUT / 33,476 FF / 48 BRAM36 / 215 DSP** |
| **XC7Z020 占比（上限）** | **39.5%**（53,200） | **18.8%**（106,400） | **17.1%**（140） | **36.4%**（220） | **預留 > 60% LUT 與 > 80% BRAM 給 Rocket SoC** |

- **時序目標**：
  - OOC Synthesis（10.0 ns）：WNS > +1.5 ns
  - OOC Implementation（`opt_design` + `place_design` + `route_design`）：**Post-route Fmax ≥ 100 MHz（WNS ≥ 0 ns @ 10.0 ns）**

---

## 6. 驗證策略與開發檢核點

### 6.1 第 2 階段剩餘產出（寫 RTL 之前完成）
1. **Python 指令級 Golden Model（`model/npu_golden.py`）**：
   - 模擬 `(funct7, rs1, rs2)` 指令流、Scratchpad、Accumulator、WS 乘加、整數 Requant、與 Depthwise Conv。
   - 以相同測試案例比對 **Spike + libgemmini** 輸出，確認相容子集逐位元一致。
2. **Python 週期效能模型（`model/npu_perf.py`）**：
   - 以第 1 階段 [profile_Gemmini8x8RocketConfig.csv](../results/profile_Gemmini8x8RocketConfig.csv) 校正參數（誤差目標 ≤ 15%）。
   - 預估加入 8-lane DW 引擎後 MLPerf Tiny 四個模型的加速比，作為第 4 階段實測對照基準。

### 6.2 第 3 階段 RTL 增量驗證（搭配本機 Vivado）
依模組由底向上開發，每階段皆須通過 **Verilator lint + cocotb 隨機測試（對 `npu_golden.py`）＋ 本機 Vivado OOC 合成/實作**：
1. `npu_pe_ws.sv` ＋ `npu_systolic_array.sv`：確認 Vivado 推論精確為 **64 顆 DSP48E1**、LUT < 6,000、post-route ≥ 125 MHz。
2. `npu_requant.sv`：確認 4-stage pipeline 無時序瓶頸（≥ 125 MHz）且數值與 TFLite / golden 逐位元相符。
3. `npu_dw_engine.sv`：驗證 3×3 / 5×5、stride 1/2、padding 與累加模式，確認使用 **8 顆 DSP48E1**。
4. `npu_sram_sdp.sv` ＋ `npu_spad_acc.sv`：確認 Vivado `report_ram_utilization` 精確為 **24 個 RAMB36E1**、0 LUTRAM 溢出。
5. `npu_dma_axi.sv` ＋ `npu_rob.sv` ＋ `npu_top.sv`：整顆 NPU 跑 cocotb matmul / conv / dwconv 回歸，並執行 `synth_ooc.tcl` 加 `impl` 驗證 XC7Z020 資源與 post-route Fmax 達標。

---

## 7. 待核可細項（確認後進入 Python 模型與第 3 階段）

以下三項已在規格中給出預設推薦值，核可或調整後即可開始實作 `model/` 與 `hw/npu/rtl/`：

1. **Requant 乘法器寬度**：預設採標準 TFLite **32×31-bit**（4-lane 共 8 顆 DSP48E1，精度與 TFLite 逐位元相容）；若想再省 4 顆 DSP 可改 32×16-bit Q15。
2. **DW 引擎硬體歸屬**：預設為**獨立 8-lane DW 引擎（8 顆 DSP48E1）**，換取乾淨走線與高 Fmax；另一方案是複用 Systolic Array 第 0 列（省 8 顆 DSP 但控制 MUX 較複雜）。
3. **Accumulator `read_full_acc_row`**：預設支援 `mvout` 輸出未縮放的 32-bit Accumulator 行（方便單元驗證與 CPU 端 debug）。

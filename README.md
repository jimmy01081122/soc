# soc

RISC-V SoC 加自製 NPU 的研究專案。以 Gemmini（DAC 2021）為參考基準：

1. 用 SystemVerilog 重寫一顆和 Gemmini 指令集相容的 NPU，並在微架構上做優化。
2. 比較同一顆 NPU 整合在晶片內和外接 PCIe 的差異。

整體計畫見 [docs/plan.md](docs/plan.md)；Vivado FPGA 合成說明見 [vivado/README.md](vivado/README.md)。

## 系統架構

### 1. SoC 與自製 NPU 架構（組態 A：Chipyard Rocket + RoCC）

```mermaid
flowchart TB
    subgraph ChipTop["ChipTop (Chipyard)"]
        subgraph RocketTile["Rocket Tile"]
            Rocket["Rocket Core (RV64GC)"]
            L1["L1 I$ / D$"]
            Rocket --- L1
        end

        subgraph RoCCWrap["LazyRoCC 包裝 (Chisel)"]
            subgraph NPU["npu_top.sv (SystemVerilog BlackBox)"]
                Adapter["命令轉接層 (RoCC / MMIO)"]
                Decode["命令解碼與相依追蹤 (ROB)"]
                Load["Load Pipeline (mvin)"]
                Exec["Execute Pipeline (Systolic PE Array)"]
                Store["Store Pipeline (mvout)"]
                SPAD["Scratchpad SRAM"]
                ACC["Accumulator SRAM"]
                Perf["效能計數器"]
                DMA["DMA (AXI4 Master)"]

                Adapter --> Decode
                Decode --> Load
                Decode --> Exec
                Decode --> Store
                Load <--> SPAD
                Exec <--> SPAD
                Exec <--> ACC
                Store <--> ACC
                Load <--> DMA
                Store <--> DMA
                Decode -.-> Perf
            end
            Bridge["AXI4ToTL → tlNode"]
            DMA <--> Bridge
        end

        SBUS["System Bus (128-bit TileLink)"]
        L2["L2 Inclusive Cache"]
        MBUS["Memory Bus → DRAM"]

        Rocket <-->|"RoCC cmd / resp / busy"| Adapter
        L1 <--> SBUS
        Bridge <--> SBUS
        SBUS <--> L2
        L2 <--> MBUS
    end
```

### 2. 整合方式比較（晶片內 vs 外接 PCIe）

同一顆 NPU 核心透過薄命令轉接層與參數化 AXI4 Master，對照四種整合組態（詳見 [docs/plan.md §9](docs/plan.md)）：

```mermaid
flowchart LR
    subgraph A["A. 緊耦合 (RoCC)"]
        A_CPU["Rocket Core"] <-->|"自訂指令"| A_NPU["NPU Core"]
        A_NPU <-->|"快取一致"| A_L2["L2 Cache"]
        A_L2 <--> A_DRAM["主機 DRAM"]
    end

    subgraph B["B. 晶片內匯流排"]
        B_CPU["Rocket Core"] <-->|"MMIO + Ring"| B_NPU["NPU Core"]
        B_NPU <-->|"System Bus (一致)"| B_L2["L2 Cache"]
        B_L2 <--> B_DRAM["主機 DRAM"]
    end

    subgraph C["C. 外接 PCIe (直讀主記憶體)"]
        C_CPU["Rocket Core"] <-->|"MMIO / Flush"| C_PCIE["PCIe 時序模型"]
        C_PCIE <-->|"DMA 跨 PCIe (不一致)"| C_NPU["NPU Core"]
        C_PCIE <--> C_DRAM["主機 DRAM"]
    end

    subgraph D["D. 外接 PCIe (含卡上 DRAM)"]
        D_CPU["Rocket Core"] <-->|"MMIO / Flush"| D_PCIE["PCIe 時序模型"]
        D_PCIE <--> D_HDRAM["主機 DRAM"]
        D_PCIE <-->|"整批搬移"| D_LDRAM["卡上本地 DRAM"]
        D_LDRAM <--> D_NPU["NPU Core"]
    end
```

| 組態 | NPU 位置 | 命令介面 | 資料路徑 | Cache 一致性 |
|---|---|---|---|---|
| **A. 緊耦合** | CPU 核心旁（RoCC） | 自訂指令 | 經 L2 | 一致 |
| **B. 晶片內匯流排** | 同晶片 SoC 匯流排 | MMIO + descriptor ring | 系統匯流排、共用 L2 | 一致 |
| **C. 外接直讀** | PCIe 後端 | MMIO 經 PCIe | 每次 DMA 經 PCIe 讀主機 DRAM | 不一致（需 flush） |
| **D. 外接＋本地 DRAM** | PCIe 後端（含卡上 DRAM） | MMIO 經 PCIe | 先搬至本地 DRAM 再計算 | 不一致（需 flush） |

# Verilator 模擬器建置：CustomNpu8x8RocketConfig

由 `scripts/build_sim.sh` 產生，2026-12-07 16:04 UTC。

| 項目 | 值 |
|---|---|
| 結果 | ok |
| 平行度（make -j） | 8 |
| 總耗時 | 314 秒 |
| 建置期間最低可用記憶體 | 9361 MiB（共 14986 MiB） |
| 建置期間最高 swap 用量 | 0 MiB |
| 磁碟增加 | 781 MiB |
| generated-src 大小 | 397M |
| 模擬器執行檔 | 15M |

各階段時間（距建置開始的秒數，每 5 秒取樣一次）：

- 230 秒：Verilog 已產生（firtool 完成）
- 256 秒：Verilator 轉換完成，開始編譯 C++

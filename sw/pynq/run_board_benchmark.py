#!/usr/bin/env python3
"""Stage 5 Real-Hardware PYNQ-Z2 Benchmark & Verification Suite.

Runs on the PYNQ-Z2 ARM Cortex-A9 (Ubuntu Linux + PYNQ Overlay):
  1. Bit-exact verification of matmul_16x16, dwconv_3x3_s1, dwconv_3x3_s2, conv_3x3_s1_ws
     against exact integer TFLite reference (0 errors required).
  2. Real ARM Linux OS driver overhead microbenchmarks (MMIO, CMA flush/invalidate,
     doorbell+sync) fulfilling docs/plan.md §9.5.
  3. Full 19-layer MLPerf Tiny benchmark (ResNet-8, DS-CNN, MobileNetV1-0.25, AutoEncoder)
     recording 100 MHz hardware cycle counters, npu_top internal counters, and real Linux
     end-to-end wall-clock latency.
  4. ARM Cortex-A9 NumPy CPU baseline comparison on representative layers.
"""

from __future__ import annotations

import json
import sys
import time
from typing import Dict, List, Tuple

import numpy as np

from npu_pynq_driver import (
    ACT_NONE,
    ACT_RELU,
    CommandBuilder,
    PynqNpuDriver,
    REG_RING_MASK,
    REG_RING_BASE_HI,
)


def tflite_requant_ref(acc: np.ndarray, mult: int, rshift: int, out_zp: int, act: int) -> np.ndarray:
    """Bit-exact TFLite MultiplyByQuantizedMultiplier + RDM / rounding-right-shift."""
    a64 = acc.astype(np.int64)
    prod = a64 * np.int64(mult)
    # Matching hw/npu/rtl/npu_requant.sv (SaturatingRoundingDoublingHighMul + RShift)
    nudge = np.where(prod >= 0, np.int64(1 << 30), np.int64(1 - (1 << 30)))
    # Handle int32_min * int32_min overflow (not triggered here)
    ab_x2_high32 = (prod + nudge) >> np.int64(31)
    if rshift > 0:
        mask = (np.int64(1) << np.int64(rshift)) - 1
        rem = ab_x2_high32 & mask
        thresh = (mask >> np.int64(1)) + np.where(ab_x2_high32 < 0, np.int64(1), np.int64(0))
        scaled = (ab_x2_high32 >> np.int64(rshift)) + np.where(rem > thresh, np.int64(1), np.int64(0))
    else:
        scaled = ab_x2_high32
    val = scaled + np.int64(out_zp)
    if act == ACT_RELU:
        val = np.maximum(val, np.int64(out_zp))
    return np.clip(val, -128, 127).astype(np.int8)


def conv2d_ref(inp: np.ndarray, wt: np.ndarray, bias: np.ndarray, stride: int, pad: int, mult: int, rshift: int, out_zp: int, act: int) -> np.ndarray:
    in_r, in_c, in_ch = inp.shape
    k, _, _, out_ch = wt.shape
    out_r = (in_r + 2 * pad - k) // stride + 1
    out_c = (in_c + 2 * pad - k) // stride + 1
    padded = np.pad(inp, ((pad, pad), (pad, pad), (0, 0)), mode="constant")
    acc = np.zeros((out_r, out_c, out_ch), dtype=np.int64)
    for kr in range(k):
        for kc in range(k):
            patch = padded[kr : kr + out_r * stride : stride, kc : kc + out_c * stride : stride, :]
            acc += np.tensordot(patch.astype(np.int64), wt[kr, kc].astype(np.int64), axes=([2], [0]))
    acc += bias.astype(np.int64)
    return tflite_requant_ref(acc, mult, rshift, out_zp, act)


def dwconv2d_ref(inp: np.ndarray, wt: np.ndarray, bias: np.ndarray, stride: int, pad: int, mult: int, rshift: int, out_zp: int, act: int) -> np.ndarray:
    in_r, in_c, ch = inp.shape
    k = wt.shape[0]
    out_r = (in_r + 2 * pad - k) // stride + 1
    out_c = (in_c + 2 * pad - k) // stride + 1
    padded = np.pad(inp, ((pad, pad), (pad, pad), (0, 0)), mode="constant")
    acc = np.zeros((out_r, out_c, ch), dtype=np.int64)
    for kr in range(k):
        for kc in range(k):
            patch = padded[kr : kr + out_r * stride : stride, kc : kc + out_c * stride : stride, :]
            acc += patch.astype(np.int64) * wt[kr, kc].astype(np.int64)
    acc += bias.astype(np.int64)
    return tflite_requant_ref(acc, mult, rshift, out_zp, act)


def run_bitexact_tests(drv: PynqNpuDriver) -> List[dict]:
    rng = np.random.default_rng(2026)
    results = []
    mult, rshift, out_zp = 1500000000, 7, -5

    # 1. matmul_16x16
    I, J, K = 16, 16, 16
    a = drv.allocate((I, K), dtype=np.int8)
    b = drv.allocate((K, J), dtype=np.int8)
    bias = drv.allocate((J,), dtype=np.int32)
    c = drv.allocate((I, J), dtype=np.int8)
    a[:] = rng.integers(-64, 64, size=(I, K), dtype=np.int8)
    b[:] = rng.integers(-64, 64, size=(K, J), dtype=np.int8)
    bias[:] = rng.integers(-500, 500, size=(J,), dtype=np.int32)
    c[:] = 0
    a.flush(); b.flush(); bias.flush(); c.flush()

    cb = CommandBuilder()
    cb.ext_config_requant(True, mult, rshift, out_zp, ACT_RELU)
    cb.tiled_matmul_ws(I, J, K, a.physical_address, b.physical_address, bias.physical_address, c.physical_address, ACT_RELU)
    cb.flush()
    drv.clear_ring_counters()
    drv.submit_and_wait(cb.pack_u32())
    c.invalidate()
    rc = drv.read_ring_counters()

    ref = tflite_requant_ref(a.astype(np.int64) @ b.astype(np.int64) + bias.astype(np.int64), mult, rshift, out_zp, ACT_RELU)
    errs = int(np.count_nonzero(np.asarray(c) != ref))
    results.append({"test": "matmul_16x16", "errs": errs, "ep_busy": rc["ep_busy"], "cmds": len(cb.cmds)})
    print(f"[SMOKE] matmul_16x16: errs={errs} ep_busy={rc['ep_busy']} cmds={len(cb.cmds)}")
    a.freebuffer(); b.freebuffer(); bias.freebuffer(); c.freebuffer()

    # 2. dwconv_8x8x16 (s1 and s2)
    for name, stride in [("dwconv_8x8x16_s1", 1), ("dwconv_8x8x16_s2", 2)]:
        in_r = in_c = 8
        ch = 16
        k, pad = 3, 1
        out_r = (in_r + 2 * pad - k) // stride + 1
        out_c = (in_c + 2 * pad - k) // stride + 1
        inp = drv.allocate((in_r, in_c, ch), dtype=np.int8)
        wt = drv.allocate((k, k, ch), dtype=np.int8)
        bias = drv.allocate((ch,), dtype=np.int32)
        out = drv.allocate((out_r, out_c, ch), dtype=np.int8)
        inp[:] = rng.integers(-64, 64, size=inp.shape, dtype=np.int8)
        wt[:] = rng.integers(-32, 32, size=wt.shape, dtype=np.int8)
        bias[:] = rng.integers(-200, 200, size=bias.shape, dtype=np.int32)
        out[:] = 0
        inp.flush(); wt.flush(); bias.flush(); out.flush()

        cb = CommandBuilder()
        cb.ext_config_requant(True, mult, rshift, out_zp, ACT_RELU)
        cb.tiled_dwconv(in_r, in_c, ch, k, stride, pad, out_r, out_c, inp.physical_address, wt.physical_address, bias.physical_address, out.physical_address, ACT_RELU)
        cb.flush()
        drv.clear_ring_counters()
        drv.submit_and_wait(cb.pack_u32())
        out.invalidate()
        rc = drv.read_ring_counters()

        ref = dwconv2d_ref(np.asarray(inp), np.asarray(wt), np.asarray(bias), stride, pad, mult, rshift, out_zp, ACT_RELU)
        errs = int(np.count_nonzero(np.asarray(out) != ref))
        results.append({"test": name, "errs": errs, "ep_busy": rc["ep_busy"], "cmds": len(cb.cmds)})
        print(f"[SMOKE] {name}: errs={errs} ep_busy={rc['ep_busy']} cmds={len(cb.cmds)}")
        inp.freebuffer(); wt.freebuffer(); bias.freebuffer(); out.freebuffer()

    # 3. conv_16x16x16_to_16 (3x3 s1 pad1 via ext_stream_ws)
    in_r = in_c = 16
    in_ch = out_ch = 16
    k, stride, pad = 3, 1, 1
    out_r = out_c = 16
    inp = drv.allocate((in_r, in_c, in_ch), dtype=np.int8)
    wt = drv.allocate((k, k, in_ch, out_ch), dtype=np.int8)
    bias = drv.allocate((out_ch,), dtype=np.int32)
    out = drv.allocate((out_r, out_c, out_ch), dtype=np.int8)
    inp[:] = rng.integers(-48, 48, size=inp.shape, dtype=np.int8)
    wt[:] = rng.integers(-32, 32, size=wt.shape, dtype=np.int8)
    bias[:] = rng.integers(-300, 300, size=bias.shape, dtype=np.int32)
    out[:] = 0
    inp.flush(); wt.flush(); bias.flush(); out.flush()

    cb = CommandBuilder()
    cb.ext_config_requant(True, mult, rshift, out_zp, ACT_RELU)
    cb.tiled_conv_ws(in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c, inp.physical_address, wt.physical_address, bias.physical_address, out.physical_address, ACT_RELU)
    cb.flush()
    drv.clear_ring_counters()
    drv.submit_and_wait(cb.pack_u32())
    out.invalidate()
    rc = drv.read_ring_counters()

    ref = conv2d_ref(np.asarray(inp), np.asarray(wt), np.asarray(bias), stride, pad, mult, rshift, out_zp, ACT_RELU)
    errs = int(np.count_nonzero(np.asarray(out) != ref))
    results.append({"test": "conv_16x16_3x3_ws", "errs": errs, "ep_busy": rc["ep_busy"], "cmds": len(cb.cmds)})
    print(f"[SMOKE] conv_16x16_3x3_ws: errs={errs} ep_busy={rc['ep_busy']} cmds={len(cb.cmds)}")
    inp.freebuffer(); wt.freebuffer(); bias.freebuffer(); out.freebuffer()

    if any(r["errs"] != 0 for r in results):
        raise RuntimeError(f"Bit-exact smoke test FAILED: {results}")
    return results


def run_os_overhead_bench(drv: PynqNpuDriver) -> dict:
    """Measure real ARM Cortex-A9 Linux OS driver overheads (docs/plan.md §9.5)."""
    # 1. Single MMIO read/write latency
    N = 1000
    t0 = time.perf_counter_ns()
    for _ in range(N):
        _ = drv.mmio.read(REG_RING_MASK)
    t1 = time.perf_counter_ns()
    mmio_rd_us = (t1 - t0) / (1000.0 * N)

    t0 = time.perf_counter_ns()
    for _ in range(N):
        drv.mmio.write(REG_RING_BASE_HI, 0)
    t1 = time.perf_counter_ns()
    mmio_wr_us = (t1 - t0) / (1000.0 * N)

    # 2. CMA cache flush & invalidate across buffer sizes
    cache_ops = {}
    for kb in (4, 16, 64, 256):
        buf = drv.allocate((kb * 1024,), dtype=np.uint8)
        buf[:] = 1
        M = 200
        tf0 = time.perf_counter_ns()
        for _ in range(M):
            buf.flush()
        tf1 = time.perf_counter_ns()
        ti0 = time.perf_counter_ns()
        for _ in range(M):
            buf.invalidate()
        ti1 = time.perf_counter_ns()
        cache_ops[f"{kb}KB"] = {
            "flush_us": round((tf1 - tf0) / (1000.0 * M), 2),
            "invalidate_us": round((ti1 - ti0) / (1000.0 * M), 2),
        }
        buf.freebuffer()

    # 3. Minimal 1-cmd descriptor ring submit + sync latency (pure Linux+PYNQ handoff)
    cb = CommandBuilder()
    cb.flush()
    packed = cb.pack_u32()
    handoffs = []
    hw_cycs = []
    for _ in range(100):
        drv.clear_ring_counters()
        t0 = time.perf_counter_ns()
        drv.submit_and_wait(packed)
        t1 = time.perf_counter_ns()
        handoffs.append((t1 - t0) / 1000.0)
        hw_cycs.append(drv.read_ring_counters()["ep_busy"])

    res = {
        "mmio_read_us": round(mmio_rd_us, 3),
        "mmio_write_us": round(mmio_wr_us, 3),
        "cache_ops": cache_ops,
        "null_ring_handoff_p50_us": round(float(np.median(handoffs)), 2),
        "null_ring_handoff_mean_us": round(float(np.mean(handoffs)), 2),
        "null_ring_hw_cycles_p50": int(np.median(hw_cycs)),
    }
    print(f"[OS_OVERHEAD] {json.dumps(res)}")
    return res


# Exact 19 MLPerf Tiny layers matching sw/npu/npu_layer_profile.c
MLPERF_LAYERS = [
    # (model, layer, kind, in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c)
    ("resnet8", "conv1_3to16", "conv", 32, 32, 3, 16, 3, 1, 1, 32, 32),
    ("resnet8", "conv_16to16", "conv", 32, 32, 16, 16, 3, 1, 1, 32, 32),
    ("resnet8", "conv_16to32_s2", "conv", 32, 32, 16, 32, 3, 2, 1, 16, 16),
    ("resnet8", "conv_32to32", "conv", 16, 16, 32, 32, 3, 1, 1, 16, 16),
    ("resnet8", "skip_16to32_s2", "conv", 32, 32, 16, 32, 1, 2, 0, 16, 16),
    ("resnet8", "conv_32to64_s2", "conv", 16, 16, 32, 64, 3, 2, 1, 8, 8),
    ("resnet8", "conv_64to64", "conv", 8, 8, 64, 64, 3, 1, 1, 8, 8),
    ("resnet8", "skip_32to64_s2", "conv", 16, 16, 32, 64, 1, 2, 0, 8, 8),
    ("resnet8", "fc_64to10", "matmul", 1, 1, 64, 10, 1, 1, 0, 1, 1),
    ("dscnn", "dw3x3_64", "dwconv", 25, 5, 64, 64, 3, 1, 1, 25, 5),
    ("dscnn", "pw1x1_64to64", "conv", 25, 5, 64, 64, 1, 1, 0, 25, 5),
    ("dscnn", "fc_64to12", "matmul", 1, 1, 64, 12, 1, 1, 0, 1, 1),
    ("mobilenet", "conv1_3to8_s2", "conv", 96, 96, 3, 8, 3, 2, 1, 48, 48),
    ("mobilenet", "dw3x3_8", "dwconv", 48, 48, 8, 8, 3, 1, 1, 48, 48),
    ("mobilenet", "pw1x1_8to16", "conv", 48, 48, 8, 16, 1, 1, 0, 48, 48),
    ("mobilenet", "dw3x3_16_s2", "dwconv", 48, 48, 16, 16, 3, 2, 1, 24, 24),
    ("mobilenet", "pw1x1_16to32", "conv", 24, 24, 16, 32, 1, 1, 0, 24, 24),
    ("autoencoder", "fc_640to128", "matmul", 1, 1, 640, 128, 1, 1, 0, 1, 1),
    ("autoencoder", "fc_128to128", "matmul", 1, 1, 128, 128, 1, 1, 0, 1, 1),
]


def run_mlperf_19_layers(drv: PynqNpuDriver) -> List[dict]:
    # Pre-allocate shared CMA scratch buffers large enough for any layer
    inp_buf = drv.allocate((96 * 96 * 32,), dtype=np.int8)
    wt_buf = drv.allocate((3 * 3 * 64 * 64 + 640 * 128,), dtype=np.int8)
    bias_buf = drv.allocate((128,), dtype=np.int32)
    out_buf = drv.allocate((48 * 48 * 32,), dtype=np.int8)
    inp_buf[:] = 3
    wt_buf[:] = 2
    bias_buf[:] = 10
    out_buf[:] = 0
    inp_buf.flush(); wt_buf.flush(); bias_buf.flush(); out_buf.flush()

    layer_results = []
    for (model, layer, kind, in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c) in MLPERF_LAYERS:
        cb = CommandBuilder()
        cb.ext_config_requant(True, 1073741824, 6, 0, ACT_RELU)
        if kind == "conv":
            cb.tiled_conv_ws(in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c, inp_buf.physical_address, wt_buf.physical_address, bias_buf.physical_address, out_buf.physical_address, ACT_RELU)
            macs = out_r * out_c * out_ch * k * k * in_ch
        elif kind == "dwconv":
            cb.tiled_dwconv(in_r, in_c, in_ch, k, stride, pad, out_r, out_c, inp_buf.physical_address, wt_buf.physical_address, bias_buf.physical_address, out_buf.physical_address, ACT_RELU)
            macs = out_r * out_c * in_ch * k * k
        else:
            cb.tiled_matmul_ws(in_r, out_ch, in_ch, inp_buf.physical_address, wt_buf.physical_address, bias_buf.physical_address, out_buf.physical_address, ACT_RELU)
            macs = in_r * out_ch * in_ch
        cb.flush()
        packed = cb.pack_u32()

        # 1 cold + 5 warm runs
        cold_ep = 0
        warm_eps = []
        warm_hw_us = []
        warm_e2e_us = []
        last_rc = {}
        last_nc = {}

        for p in range(6):
            drv.reset_npu_counters()
            drv.clear_ring_counters()
            t0 = time.perf_counter_ns()
            inp_buf.flush()
            tim = drv.submit_and_wait(packed)
            out_buf.invalidate()
            t1 = time.perf_counter_ns()
            rc = drv.read_ring_counters()
            if p == 0:
                cold_ep = rc["ep_busy"]
            else:
                warm_eps.append(rc["ep_busy"])
                warm_hw_us.append(tim["t_hw_us"])
                warm_e2e_us.append((t1 - t0) / 1000.0)
                last_rc = rc
            if p == 5:
                last_nc = drv.read_npu_counters()

        warm_cyc = float(np.mean(warm_eps))
        row = {
            "model": model,
            "layer": layer,
            "kind": kind,
            "macs": macs,
            "cmds": len(cb.cmds),
            "cold_cycles": int(cold_ep),
            "warm_cycles": round(warm_cyc, 1),
            "hw_us_100mhz": round(warm_cyc / 100.0, 2),
            "linux_hw_wait_us": round(float(np.mean(warm_hw_us)), 2),
            "linux_e2e_us": round(float(np.mean(warm_e2e_us)), 2),
            "ep_desc_fetch": int(last_rc["desc_fetch"]),
            "ep_npu_busy": int(last_rc["npu_busy"]),
            "ep_ovl": int(last_rc["desc_npu_ovl"]),
            "busy": int(last_nc["busy"]),
            "sys_active": int(last_nc["sys_active"]),
            "dw_active": int(last_nc["dw_active"]),
            "ld_busy": int(last_nc["ld_busy"]),
            "st_busy": int(last_nc["st_busy"]),
            "ld_ex_overlap": int(last_nc["ld_ex_overlap"]),
            "rdma_bytes": int(last_nc["rdma_bytes"]),
            "wdma_bytes": int(last_nc["wdma_bytes"]),
        }
        layer_results.append(row)
        print(
            f"[LAYER] {model:11s} {layer:15s} cyc={warm_cyc:9.1f} "
            f"hw={row['hw_us_100mhz']:7.1f}us linux_e2e={row['linux_e2e_us']:7.1f}us "
            f"rdB={row['rdma_bytes']:7d} wrB={row['wdma_bytes']:6d}"
        )

    inp_buf.freebuffer(); wt_buf.freebuffer(); bias_buf.freebuffer(); out_buf.freebuffer()
    return layer_results


def run_arm_cpu_baseline() -> Dict[str, float]:
    """Quick ARM Cortex-A9 NumPy baseline on representative layers for speedup context."""
    rng = np.random.default_rng(1)
    out = {}
    # ResNet-8 conv_32to32 (16x16x32 -> 16x16x32, 3x3)
    inp = rng.integers(-32, 32, size=(16, 16, 32), dtype=np.int8)
    wt = rng.integers(-32, 32, size=(3, 3, 32, 32), dtype=np.int8)
    bias = np.zeros((32,), dtype=np.int32)
    t0 = time.perf_counter_ns()
    _ = conv2d_ref(inp, wt, bias, 1, 1, 1073741824, 6, 0, ACT_RELU)
    t1 = time.perf_counter_ns()
    out["resnet8_conv_32to32_arm_numpy_us"] = round((t1 - t0) / 1000.0, 1)

    # DS-CNN dw3x3_64 (25x5x64)
    inp_d = rng.integers(-32, 32, size=(25, 5, 64), dtype=np.int8)
    wt_d = rng.integers(-32, 32, size=(3, 3, 64), dtype=np.int8)
    bias_d = np.zeros((64,), dtype=np.int32)
    t0 = time.perf_counter_ns()
    _ = dwconv2d_ref(inp_d, wt_d, bias_d, 1, 1, 1073741824, 6, 0, ACT_RELU)
    t1 = time.perf_counter_ns()
    out["dscnn_dw3x3_64_arm_numpy_us"] = round((t1 - t0) / 1000.0, 1)

    # MobileNet dw3x3_16_s2 (48x48x16)
    inp_m = rng.integers(-32, 32, size=(48, 48, 16), dtype=np.int8)
    wt_m = rng.integers(-32, 32, size=(3, 3, 16), dtype=np.int8)
    bias_m = np.zeros((16,), dtype=np.int32)
    t0 = time.perf_counter_ns()
    _ = dwconv2d_ref(inp_m, wt_m, bias_m, 2, 1, 1073741824, 6, 0, ACT_RELU)
    t1 = time.perf_counter_ns()
    out["mobilenet_dw3x3_16_s2_arm_numpy_us"] = round((t1 - t0) / 1000.0, 1)

    print(f"[ARM_CPU_BASELINE] {json.dumps(out)}")
    return out


def main() -> None:
    bit_path = sys.argv[1] if len(sys.argv) > 1 else "/home/xilinx/stage5/pynq_z2_npu_v02.bit"
    out_json = sys.argv[2] if len(sys.argv) > 2 else "/home/xilinx/stage5/stage5_board_results.json"

    print(f"Loading bitstream: {bit_path}")
    drv = PynqNpuDriver(bit_path)
    from pynq.ps import Clocks
    fclk0_mhz = float(Clocks.fclk0_mhz)
    print(f"Overlay loaded! IP={drv.ip_name}, FCLK0={fclk0_mhz:.2f} MHz, RING_MASK=0x{drv.mmio.read(REG_RING_MASK):08x}")

    smoke = run_bitexact_tests(drv)
    os_ovh = run_os_overhead_bench(drv)
    layers = run_mlperf_19_layers(drv)
    arm_base = run_arm_cpu_baseline()

    payload = {
        "board": "PYNQ-Z2 (xc7z020clg400-1)",
        "fclk0_mhz": fclk0_mhz,
        "ip_name": drv.ip_name,
        "smoke_tests": smoke,
        "os_overhead": os_ovh,
        "mlperf_19_layers": layers,
        "arm_cpu_baseline": arm_base,
    }
    with open(out_json, "w") as f:
        json.dump(payload, f, indent=2)
    print(f"ALL_STAGE5_BOARD_TESTS_PASSED -> {out_json}")


if __name__ == "__main__":
    main()

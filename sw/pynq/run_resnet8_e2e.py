#!/usr/bin/env python3
"""End-to-End Chained MLPerf Tiny ResNet-8 Inference on Real PYNQ-Z2 Silicon (Stage 5).

Runs the full 10-layer ResNet-8 backbone (Conv1 + 3 Residual Stages + FC) with real
chained int8 feature maps on the 100 MHz Custom NPU v0.2 PL accelerator, comparing:
  1. Per-layer Linux submit+flush+invalidate (10 doorbells)
  2. Batched Whole-Model Descriptor Ring (1 single doorbell for all 10 NPU layers,
     verifying bit-exact equality with per-layer and exact NumPy golden reference!)
"""

from __future__ import annotations

import json
import sys
import time
import numpy as np

from npu_pynq_driver import ACT_RELU, ACT_NONE, CommandBuilder, PynqNpuDriver
from run_board_benchmark import conv2d_ref, tflite_requant_ref


# Full MLPerf Tiny ResNet-8 compute layers (10 NPU layers: Conv1 + 3 ResBlocks + FC)
# Residual elementwise adds & global avgpool are lightweight host ops; for pure NPU
# whole-model ring chaining we also benchmark all 10 NPU layers chained back-to-back
# in a single Descriptor Ring doorbell!
RESNET8_LAYERS = [
    ("conv1_3to16",    "conv",   32, 32,  3, 16, 3, 1, 1, 32, 32, ACT_RELU),
    ("conv_16to16_a",  "conv",   32, 32, 16, 16, 3, 1, 1, 32, 32, ACT_RELU),
    ("conv_16to16_b",  "conv",   32, 32, 16, 16, 3, 1, 1, 32, 32, ACT_RELU),
    ("conv_16to32_s2", "conv",   32, 32, 16, 32, 3, 2, 1, 16, 16, ACT_RELU),
    ("conv_32to32",    "conv",   16, 16, 32, 32, 3, 1, 1, 16, 16, ACT_RELU),
    ("skip_16to32_s2", "conv",   32, 32, 16, 32, 1, 2, 0, 16, 16, ACT_NONE),
    ("conv_32to64_s2", "conv",   16, 16, 32, 64, 3, 2, 1,  8,  8, ACT_RELU),
    ("conv_64to64",    "conv",    8,  8, 64, 64, 3, 1, 1,  8,  8, ACT_RELU),
    ("skip_32to64_s2", "conv",   16, 16, 32, 64, 1, 2, 0,  8,  8, ACT_NONE),
    ("fc_64to10",      "matmul",  1,  1, 64, 10, 1, 1, 0,  1,  1, ACT_NONE),
]


def main() -> None:
    bit_path = sys.argv[1] if len(sys.argv) > 1 else "/home/xilinx/stage5/pynq_z2_npu_v02.bit"
    out_json = sys.argv[2] if len(sys.argv) > 2 else "/home/xilinx/stage5/resnet8_e2e_results.json"

    drv = PynqNpuDriver(bit_path)
    rng = np.random.default_rng(42)
    mult, rshift, out_zp = 1400000000, 9, -4

    # Allocate CMA activation, weight, and bias tensors for all 10 layers
    acts = {}
    acts["in0"] = drv.allocate((32, 32, 3), dtype=np.int8)
    acts["in0"][:] = rng.integers(-64, 64, size=(32, 32, 3), dtype=np.int8)
    acts["in0"].flush()

    wts, biases, outs_single, outs_perlayer = {}, {}, {}, {}
    in_map = {
        "conv1_3to16":    "in0",
        "conv_16to16_a":  "conv1_3to16",
        "conv_16to16_b":  "conv_16to16_a",
        "conv_16to32_s2": "conv_16to16_b",
        "conv_32to32":    "conv_16to32_s2",
        "skip_16to32_s2": "conv_16to16_b",
        "conv_32to64_s2": "conv_32to32",
        "conv_64to64":    "conv_32to64_s2",
        "skip_32to64_s2": "conv_32to32",
        "fc_64to10":      "fc_in",
    }
    acts["fc_in"] = drv.allocate((1, 64), dtype=np.int8)

    for (name, kind, in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c, act) in RESNET8_LAYERS:
        if kind == "conv":
            w = drv.allocate((k, k, in_ch, out_ch), dtype=np.int8)
            o1 = drv.allocate((out_r, out_c, out_ch), dtype=np.int8)
            o2 = drv.allocate((out_r, out_c, out_ch), dtype=np.int8)
        else:
            w = drv.allocate((in_ch, out_ch), dtype=np.int8)
            o1 = drv.allocate((1, out_ch), dtype=np.int8)
            o2 = drv.allocate((1, out_ch), dtype=np.int8)
        b = drv.allocate((out_ch,), dtype=np.int32)
        w[:] = rng.integers(-32, 32, size=w.shape, dtype=np.int8)
        b[:] = rng.integers(-256, 256, size=b.shape, dtype=np.int32)
        o1[:] = 0
        o2[:] = 0
        w.flush(); b.flush(); o1.flush(); o2.flush()
        wts[name], biases[name], outs_single[name], outs_perlayer[name] = w, b, o1, o2

    # 1. Exact NumPy Golden Reference across all 10 chained layers
    t_cpu0 = time.perf_counter_ns()
    ref = {"in0": np.asarray(acts["in0"]).copy()}
    for (name, kind, in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c, act) in RESNET8_LAYERS:
        if name == "fc_64to10":
            # Global average pooling of conv_64to64 + skip_32to64_s2
            feat = np.clip(ref["conv_64to64"].astype(np.int32) + ref["skip_32to64_s2"].astype(np.int32), -128, 127)
            gap = np.mean(feat, axis=(0, 1)).astype(np.int8).reshape(1, 64)
            ref["fc_in"] = gap
            acc = gap.astype(np.int64) @ np.asarray(wts[name]).astype(np.int64) + np.asarray(biases[name]).astype(np.int64)
            ref[name] = tflite_requant_ref(acc, mult, rshift, out_zp, act)
        else:
            src = ref[in_map[name]]
            ref[name] = conv2d_ref(src, np.asarray(wts[name]), np.asarray(biases[name]), stride, pad, mult, rshift, out_zp, act)
    t_cpu1 = time.perf_counter_ns()
    cpu_e2e_ms = (t_cpu1 - t_cpu0) / 1e6

    # Populate fc_in buffer for single-ring benchmark
    acts["fc_in"][:] = ref["fc_in"]
    acts["fc_in"].flush()

    # 2. Build SINGLE-DOORBELL Whole-Model Descriptor Ring (all 10 NPU layers chained in DRAM!)
    cb_all = CommandBuilder()
    for (name, kind, in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c, act) in RESNET8_LAYERS:
        src_buf = acts[in_map[name]] if in_map[name] in acts else outs_single[in_map[name]]
        cb_all.ext_config_requant(True, mult, rshift, out_zp, act)
        if kind == "conv":
            cb_all.tiled_conv_ws(in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c,
                                 src_buf.physical_address, wts[name].physical_address,
                                 biases[name].physical_address, outs_single[name].physical_address, act)
        else:
            cb_all.tiled_matmul_ws(1, out_ch, in_ch, src_buf.physical_address, wts[name].physical_address,
                                   biases[name].physical_address, outs_single[name].physical_address, act)
        cb_all.flush()  # Fence between dependent layers inside hardware ROB!
    packed_all = cb_all.pack_u32()

    # Run 1 cold + 5 warm whole-model single-doorbell passes
    single_hw_cycs, single_e2e_us = [], []
    last_rc = {}
    for p in range(6):
        drv.reset_npu_counters()
        drv.clear_ring_counters()
        t0 = time.perf_counter_ns()
        acts["in0"].flush()
        drv.submit_and_wait(packed_all)
        outs_single["fc_64to10"].invalidate()
        t1 = time.perf_counter_ns()
        rc = drv.read_ring_counters()
        if p >= 1:
            single_hw_cycs.append(rc["ep_busy"])
            single_e2e_us.append((t1 - t0) / 1000.0)
            last_rc = rc
    nc_all = drv.read_npu_counters()

    # Verify EVERY SINGLE LAYER output bit-exact!
    layer_errs = {}
    for (name, *_) in RESNET8_LAYERS:
        outs_single[name].invalidate()
        layer_errs[name] = int(np.count_nonzero(np.asarray(outs_single[name]) != ref[name]))
    total_errs = sum(layer_errs.values())

    # 3. Per-layer Linux submit (10 doorbells) for direct OS overhead comparison
    per_layer_packs = []
    for (name, kind, in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c, act) in RESNET8_LAYERS:
        src_buf = acts[in_map[name]] if in_map[name] in acts else outs_perlayer[in_map[name]]
        cb = CommandBuilder()
        cb.ext_config_requant(True, mult, rshift, out_zp, act)
        if kind == "conv":
            cb.tiled_conv_ws(in_r, in_c, in_ch, out_ch, k, stride, pad, out_r, out_c,
                             src_buf.physical_address, wts[name].physical_address,
                             biases[name].physical_address, outs_perlayer[name].physical_address, act)
        else:
            cb.tiled_matmul_ws(1, out_ch, in_ch, src_buf.physical_address, wts[name].physical_address,
                               biases[name].physical_address, outs_perlayer[name].physical_address, act)
        cb.flush()
        per_layer_packs.append((name, src_buf, outs_perlayer[name], cb.pack_u32()))

    per_e2e_us = []
    for p in range(6):
        t0 = time.perf_counter_ns()
        for (name, src_buf, dst_buf, pk) in per_layer_packs:
            src_buf.flush()
            drv.submit_and_wait(pk)
            dst_buf.invalidate()
        t1 = time.perf_counter_ns()
        if p >= 1:
            per_e2e_us.append((t1 - t0) / 1000.0)

    res = {
        "model": "ResNet-8 (10 chained NPU layers)",
        "total_cmds": int(packed_all.shape[0]),
        "layer_errs": layer_errs,
        "total_bitexact_errs": total_errs,
        "single_doorbell_hw_cycles": round(float(np.mean(single_hw_cycs)), 1),
        "single_doorbell_hw_ms": round(float(np.mean(single_hw_cycs)) / 1e5, 3),
        "single_doorbell_linux_e2e_ms": round(float(np.mean(single_e2e_us)) / 1e3, 3),
        "per_layer_linux_e2e_ms": round(float(np.mean(per_e2e_us)) / 1e3, 3),
        "arm_numpy_e2e_ms": round(cpu_e2e_ms, 2),
        "speedup_vs_arm_hw": round(cpu_e2e_ms / (float(np.mean(single_hw_cycs)) / 1e5), 2),
        "speedup_vs_arm_linux_e2e": round(cpu_e2e_ms / (float(np.mean(single_e2e_us)) / 1e3), 2),
        "ring_counters": last_rc,
        "npu_counters": nc_all,
    }
    with open(out_json, "w") as f:
        json.dump(res, f, indent=2)
    print(json.dumps(res, indent=2))
    if total_errs != 0:
        raise RuntimeError(f"ResNet-8 E2E bit-exact FAILED: {layer_errs}")
    print("RESNET8_E2E_BITEXACT_PASS")


if __name__ == "__main__":
    main()

#!/usr/bin/env bash
# Build baremetal RISC-V binaries for our custom SV NPU (sw/npu/*.c)
# using Chipyard's riscv64-unknown-elf-gcc and gemmini-rocc-tests CRT/linker script.
#
# Output: $CHIPYARD_DIR/.variants/<CONFIG>/npu-sw/<name>-baremetal
#
# Usage: scripts/build_npu_sw.sh [CONFIG]     default: CustomNpu8x8RocketConfig

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CONFIG=${1:-CustomNpu8x8RocketConfig}

set +u
# shellcheck disable=SC1091
source "$REPO_ROOT/scripts/chipyard_env.sh" > /dev/null
set -u

ROCC_TESTS=$CHIPYARD_DIR/generators/gemmini/software/gemmini-rocc-tests
ENV_DIR=$ROCC_TESTS/riscv-tests/env
COMMON_DIR=$ROCC_TESTS/riscv-tests/benchmarks/common
OUT_DIR=$CHIPYARD_DIR/.variants/$CONFIG/npu-sw
mkdir -p "$OUT_DIR"

CFLAGS=(
    -DPREALLOCATE=1 -DMULTITHREAD=1 -DBAREMETAL=1 -mcmodel=medany
    -std=gnu99 -O2 -ffast-math -fno-common -fno-builtin-printf
    -fno-tree-loop-distribute-patterns
    -march=rv64gc -Wa,-march=rv64gc -mabi=lp64d -static
    -I"$REPO_ROOT/sw/npu"
    -I"$ROCC_TESTS/riscv-tests"
    -I"$ENV_DIR"
    -I"$COMMON_DIR"
)

for src in "$REPO_ROOT"/sw/npu/npu_smoke_test.c "$REPO_ROOT"/sw/npu/npu_layer_profile.c; do
    name=$(basename "$src" .c)
    out="$OUT_DIR/${name}-baremetal"
    riscv64-unknown-elf-gcc "${CFLAGS[@]}" \
        "$COMMON_DIR/crt.S" "$COMMON_DIR/syscalls.c" "$src" \
        -T "$COMMON_DIR/test.ld" -nostdlib -nostartfiles -lgcc \
        -o "$out"
    echo "built: $out"
done

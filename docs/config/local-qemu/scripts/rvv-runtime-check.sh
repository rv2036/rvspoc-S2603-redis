#!/bin/sh
set -eu

source_root=${1:-/source}
work_root=${S2603_WORK_ROOT:-/work/rvv-runtime-check}
march=${S2603_MARCH:-rv64gcv}

rm -rf "$work_root"
mkdir -p "$work_root"
cp "$source_root/src/rvv_runtime.h" "$work_root/"

cat >"$work_root/rvv-runtime-check.c" <<'EOF'
#include <stdio.h>
#include "rvv_runtime.h"

int main(void) {
    size_t vlen = redisRvvVlenBytes();

    if (!redisRvvAvailable() || vlen == 0 || !redisRvvUse(vlen * 4, 1)) return 1;
    if (redisRvvUse(vlen * 4 - 1, 1)) return 1;
    printf("RVV_RUNTIME_CHECK_PASS vlen_bytes=%zu\n", vlen);
    return 0;
}
EOF

cd "$work_root"
riscv64-linux-gnu-gcc -O3 -march="$march" -mabi=lp64d -I. rvv-runtime-check.c -o rvv-runtime-check
qemu-rvv ./rvv-runtime-check

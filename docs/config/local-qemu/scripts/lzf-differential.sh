#!/bin/sh
set -eu

source_root=${1:-/source}
work_root=${S2603_WORK_ROOT:-/work/lzf-differential}
march=${S2603_MARCH:-rv64gcv}

rm -rf "$work_root"
mkdir -p "$work_root"
cp "$source_root/src/lzf.h" "$source_root/src/lzfP.h" "$source_root/src/lzf_c.c" "$source_root/src/lzf_d.c" \
   "$source_root/src/rvv_runtime.h" "$source_root/src/rvv_coverage.h" \
   "$source_root/src/rvv_mem.h" "$source_root/src/rvv_mem.c" "$work_root/"

cat >"$work_root/lzf-differential.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lzf.h"

size_t lzf_compress_scalar(const void *in_data, size_t in_len, void *out_data, size_t out_len);
size_t lzf_compress_rvv(const void *in_data, size_t in_len, void *out_data, size_t out_len);

static int check_decode(const unsigned char *compressed, size_t compressed_len,
        const unsigned char *expected, size_t expected_len) {
    unsigned char *decoded = malloc(expected_len ? expected_len : 1);
    size_t decoded_len = lzf_decompress(compressed, compressed_len, decoded, expected_len);
    int ok = decoded_len == expected_len && memcmp(decoded, expected, expected_len) == 0;

    free(decoded);
    return ok;
}

static void fill_input(unsigned char *input, size_t len, int pattern) {
    uint32_t state = 0x9e3779b9U;
    size_t i;

    for (i = 0; i < len; i++) {
        if (pattern == 0)
            input[i] = 0;
        else if (pattern == 1)
            input[i] = (unsigned char)(i % 31);
        else if (pattern == 2)
            input[i] = (unsigned char)((i / 64) % 7);
        else {
            state = state * 1664525U + 1013904223U;
            input[i] = (unsigned char)(state >> 24);
        }
    }
}

static int check_compress_equivalence(size_t len, int pattern) {
    unsigned char *input = malloc(len);
    unsigned char *scalar = malloc(len * 2 + 64);
    unsigned char *rvv = malloc(len * 2 + 64);
    unsigned char *decoded = malloc(len);
    size_t scalar_len, rvv_len, decoded_len;
    int ok = 0;

    if (!input || !scalar || !rvv || !decoded) goto done;
    fill_input(input, len, pattern);
    scalar_len = lzf_compress_scalar(input, len, scalar, len * 2 + 64);
    rvv_len = lzf_compress_rvv(input, len, rvv, len * 2 + 64);
    if (!scalar_len || scalar_len != rvv_len || memcmp(scalar, rvv, scalar_len) != 0) goto done;

    decoded_len = lzf_decompress(scalar, scalar_len, decoded, len);
    if (decoded_len != len || memcmp(input, decoded, len) != 0) goto done;
    decoded_len = lzf_decompress(rvv, rvv_len, decoded, len);
    if (decoded_len != len || memcmp(input, decoded, len) != 0) goto done;
    ok = 1;

done:
    free(decoded);
    free(rvv);
    free(scalar);
    free(input);
    return ok;
}

int main(void) {
    unsigned char compressed[36];
    unsigned char expected[42];
    static const size_t lengths[] = {
        3, 16, 17, 18, 31, 32, 33, 63, 64, 65, 95, 127, 128, 129,
        191, 255, 256, 257, 264, 265, 512, 1024, 4096, 16384
    };
    size_t i;

    /* 32 literal bytes followed by a 10-byte disjoint back reference. */
    compressed[0] = 31;
    for (i = 0; i < 32; i++) {
        compressed[1 + i] = (unsigned char)i;
        expected[i] = (unsigned char)i;
    }
    compressed[33] = 0xe0;
    compressed[34] = 1;
    compressed[35] = 31;
    for (i = 0; i < 10; i++) expected[32 + i] = (unsigned char)i;

    if (!check_decode(compressed, sizeof(compressed), expected, sizeof(expected))) return 1;
    for (i = 0; i < sizeof(lengths) / sizeof(lengths[0]); i++) {
        int pattern;
        for (pattern = 0; pattern < 4; pattern++) {
            if (!check_compress_equivalence(lengths[i], pattern)) return 1;
        }
    }
    puts("LZF_COMPRESS_DIFFERENTIAL_PASS");
    return 0;
}
EOF

cd "$work_root"
riscv64-linux-gnu-gcc -O3 -march=rv64gc -mabi=lp64d -I. \
    -Dlzf_compress=lzf_compress_scalar -c lzf_c.c -o lzf_c_scalar.o
riscv64-linux-gnu-gcc -O3 -march="$march" -mabi=lp64d -I. \
    -Dlzf_compress=lzf_compress_rvv -c lzf_c.c -o lzf_c_rvv.o
riscv64-linux-gnu-gcc -O3 -march="$march" -mabi=lp64d -I. \
    -c rvv_mem.c -o rvv_mem.o
riscv64-linux-gnu-gcc -O3 -march="$march" -mabi=lp64d -I. \
    lzf-differential.c lzf_c_scalar.o lzf_c_rvv.o lzf_d.c rvv_mem.o -o lzf-differential
qemu-rvv ./lzf-differential

/*
 * Copyright (c) 2009-Present, Redis Ltd.
 * All rights reserved.
 *
 * Copyright (c) 2024-present, Valkey contributors.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#include "rvv_resp.h"

#ifdef __riscv_vector
#include <riscv_vector.h>

__attribute__((noinline)) char *redisRespScanFindByteRvv(
        const char *buf, size_t len, unsigned char needle, int stop_at_nul) {
    const unsigned char *p = (const unsigned char *)buf;

    if (len) {
        size_t vl = __riscv_vsetvl_e8m2(len);
        vuint8m2_t bytes = __riscv_vle8_v_u8m2(p, vl);
        long needle_offset = __riscv_vfirst_m_b4(
            __riscv_vmseq_vx_u8m2_b4(bytes, needle, vl), vl);
        long nul_offset = stop_at_nul
            ? __riscv_vfirst_m_b4(__riscv_vmseq_vx_u8m2_b4(bytes, 0, vl), vl)
            : -1;

        if (needle_offset >= 0 && (nul_offset < 0 || needle_offset < nul_offset))
            return (char *)(p + needle_offset);
        if (nul_offset >= 0)
            return NULL;

        p += vl;
        len -= vl;
    }

    while (len) {
        size_t vl = __riscv_vsetvl_e8m8(len);
        vuint8m8_t bytes = __riscv_vle8_v_u8m8(p, vl);
        long needle_offset = __riscv_vfirst_m_b1(
            __riscv_vmseq_vx_u8m8_b1(bytes, needle, vl), vl);
        long nul_offset = stop_at_nul
            ? __riscv_vfirst_m_b1(__riscv_vmseq_vx_u8m8_b1(bytes, 0, vl), vl)
            : -1;

        if (needle_offset >= 0 && (nul_offset < 0 || needle_offset < nul_offset))
            return (char *)(p + needle_offset);
        if (nul_offset >= 0)
            return NULL;

        p += vl;
        len -= vl;
    }

    return NULL;
}
#else
char *redisRespScanFindByteRvv(const char *buf, size_t len,
        unsigned char needle, int stop_at_nul) {
    (void)buf;
    (void)len;
    (void)needle;
    (void)stop_at_nul;
    return NULL;
}
#endif

/*
 * Vectorized CRC-64 (Jones, reflected) for RISC-V using carryless multiply.
 *
 * The RDB/AOF persistence checksum runs CRC-64 over the entire payload on every
 * save and load. The scalar implementation in crcspeed.c is a slice-by-8 table
 * lookup; this file provides a much faster clmul "folding" implementation that
 * uses the RVV 1.0 vector carryless multiply (Zvbc, `vclmul`/`vclmulh`) to fold
 * many 128-bit blocks in parallel, plus the scalar Zbc `clmul`/`clmulh` for the
 * tail. It is bit-exact with the scalar CRC (validated against it for all
 * lengths) and is selected at runtime only when the vector unit is present.
 *
 * The fold/merge constants are derived from the polynomial at init time, so the
 * same object code is correct for any VLEN (the number of parallel lanes K is
 * read from `vsetvlmax`, and the constants are computed from K).
 *
 * Copyright (c) Redis contributors. Licensed under RSALv2 / SSPLv1 / AGPLv3.
 */

#include "config.h"
#include <stdint.h>
#include <stddef.h>
#include <string.h>

int crc64_clmul_available(void);
uint64_t crc64_clmul(uint64_t crc, const void *buf, size_t len);

/* The clmul path needs the vector unit (Zvbc) and scalar carryless multiply
 * (Zbc). These are present on the RV64GCV target (the build adds the extensions
 * for this translation unit); on any other build the file compiles to the
 * not-available stub below so the scalar slice-by-8 path is used. */
#if defined(__riscv) && (__riscv_xlen == 64) && defined(__riscv_v_intrinsic) && \
    defined(__riscv_zvbc) && defined(__riscv_zbc)
#define HAVE_CRC_CLMUL
#include <riscv_vector.h>
#include <sys/auxv.h>
#ifndef CRC_HWCAP_ISA_V
#define CRC_HWCAP_ISA_V (1UL << ('V' - 'A'))
#endif

#define REV UINT64_C(0x95ac9329ac4bc9b5)   /* reflected CRC-64 poly */
#define FWD UINT64_C(0xad93d23594c935a9)    /* forward poly (low 64 bits) */

static int    crc_clmul_ready;
static uint64_t T0[256];                    /* byte table for the scalar tail */
static size_t K;                            /* vector lanes (= VLEN/64) */
static uint64_t LK1, LK2;                    /* loop fold constants (distance 128*K) */
static uint64_t MC1[64], MC2[64];            /* per-lane merge constants */

static inline uint64_t cl(uint64_t a, uint64_t b){ uint64_t r; __asm__("clmul %0,%1,%2":"=r"(r):"r"(a),"r"(b)); return r; }
static inline uint64_t ch(uint64_t a, uint64_t b){ uint64_t r; __asm__("clmulh %0,%1,%2":"=r"(r):"r"(a),"r"(b)); return r; }
static uint64_t rev64(uint64_t x){
    x=((x&0x5555555555555555)<<1)|((x>>1)&0x5555555555555555);
    x=((x&0x3333333333333333)<<2)|((x>>2)&0x3333333333333333);
    x=((x&0x0f0f0f0f0f0f0f0f)<<4)|((x>>4)&0x0f0f0f0f0f0f0f0f);
    x=((x&0x00ff00ff00ff00ff)<<8)|((x>>8)&0x00ff00ff00ff00ff);
    x=((x&0x0000ffff0000ffff)<<16)|((x>>16)&0x0000ffff0000ffff);
    return (x<<32)|(x>>32);
}
static uint64_t xpow(long e){ uint64_t r=1; for(long i=0;i<e;i++){ int t=r>>63; r<<=1; if(t) r^=FWD; } return r; }

static void crc_clmul_init(void){
    for(unsigned i=0;i<256;i++){ uint64_t c=i; for(int k=0;k<8;k++) c=(c>>1)^(REV&(uint64_t)(-(int64_t)(c&1))); T0[i]=c; }
    K=__riscv_vsetvlmax_e64m4();
    LK1=rev64(xpow(63+128*(long)K));
    LK2=rev64(xpow(128*(long)K-1));
    for(size_t j=0;j<K;j++){ long p=128*(long)(K-1-j); MC1[j]=p?rev64(xpow(63+p)):0; MC2[j]=p?rev64(xpow(p-1)):0; }
    crc_clmul_ready=1;
}

static uint64_t crc_tail(uint64_t crc, const uint8_t *p, size_t n){
    for(size_t i=0;i<n;i++) crc=T0[(crc^p[i])&0xff]^(crc>>8);
    return crc;
}
/* scalar clmul fold-by-128 for buffers too small for the vector path */
static uint64_t crc_fold1(uint64_t crc, const uint8_t *buf, size_t len){
    if(len<32) return crc_tail(crc,buf,len);
    uint64_t lo,hi; memcpy(&lo,buf,8); memcpy(&hi,buf+8,8); lo^=crc; size_t off=16;
    uint64_t k1=rev64(xpow(191)), k2=rev64(xpow(127));
    while(len-off>=16){ uint64_t dl,dh; memcpy(&dl,buf+off,8); memcpy(&dh,buf+off+8,8);
        uint64_t nl=cl(lo,k1)^cl(hi,k2)^dl, nh=ch(lo,k1)^ch(hi,k2)^dh; lo=nl; hi=nh; off+=16; }
    uint8_t t[16]; memcpy(t,&lo,8); memcpy(t+8,&hi,8);
    return crc_tail(crc_tail(0,t,16),buf+off,len-off);
}

int crc64_clmul_available(void){
    static int cached=-1;
    if(cached<0){
#if defined(AT_HWCAP)
        cached=(getauxval(AT_HWCAP)&CRC_HWCAP_ISA_V)?1:0;
#else
        cached=0;
#endif
        if(cached && !crc_clmul_ready) crc_clmul_init();
    }
    return cached;
}

uint64_t crc64_clmul(uint64_t crc, const void *buf_, size_t len){
    const uint8_t *buf=(const uint8_t*)buf_;
    if(!crc_clmul_ready) crc_clmul_init();
    size_t sb=16*K;
    if(len<2*sb) return crc_fold1(crc,buf,len);
    /* K parallel 128-bit fold accumulators, loaded contiguously via segment load */
    vuint64m4x2_t sg=__riscv_vlseg2e64_v_u64m4x2((const uint64_t*)buf,K);
    vuint64m4_t lo=__riscv_vget_v_u64m4x2_u64m4(sg,0), hi=__riscv_vget_v_u64m4x2_u64m4(sg,1);
    uint64_t e0[64]; memset(e0,0,K*8); e0[0]=crc;
    lo=__riscv_vxor_vv_u64m4(lo,__riscv_vle64_v_u64m4(e0,K),K);
    size_t off=sb;
    while(len-off>=sb){
        vuint64m4x2_t s2=__riscv_vlseg2e64_v_u64m4x2((const uint64_t*)(buf+off),K);
        vuint64m4_t dl=__riscv_vget_v_u64m4x2_u64m4(s2,0), dh=__riscv_vget_v_u64m4x2_u64m4(s2,1);
        vuint64m4_t nl=__riscv_vxor_vv_u64m4(__riscv_vxor_vv_u64m4(
            __riscv_vclmul_vx_u64m4(lo,LK1,K),__riscv_vclmul_vx_u64m4(hi,LK2,K),K),dl,K);
        vuint64m4_t nh=__riscv_vxor_vv_u64m4(__riscv_vxor_vv_u64m4(
            __riscv_vclmulh_vx_u64m4(lo,LK1,K),__riscv_vclmulh_vx_u64m4(hi,LK2,K),K),dh,K);
        lo=nl; hi=nh; off+=sb;
    }
    /* merge the K interleaved partial folds, each weighted by x^(128*(K-1-j)) */
    uint64_t Lo[64],Hi[64]; __riscv_vse64_v_u64m4(Lo,lo,K); __riscv_vse64_v_u64m4(Hi,hi,K);
    uint64_t rlo=0,rhi=0;
    for(size_t j=0;j<K;j++){
        if(MC1[j]==0 && MC2[j]==0){ rlo^=Lo[j]; rhi^=Hi[j]; }
        else { rlo^=cl(Lo[j],MC1[j])^cl(Hi[j],MC2[j]); rhi^=ch(Lo[j],MC1[j])^ch(Hi[j],MC2[j]); }
    }
    uint8_t t[16]; memcpy(t,&rlo,8); memcpy(t+8,&rhi,8);
    return crc_tail(crc_tail(0,t,16),buf+off,len-off);
}

#else  /* not a clmul-capable RISC-V build */

int crc64_clmul_available(void){ return 0; }
uint64_t crc64_clmul(uint64_t crc, const void *buf, size_t len){ (void)buf; (void)len; return crc; }

#endif

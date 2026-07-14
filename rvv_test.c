/* Bit-exact self-test for Redis src/rvv.c kernels (S2603).
 * Guard-padded buffers: operate in the middle, compare the WHOLE buffer against
 * a libc-written twin -> catches wrong bytes AND any out-of-range write. */
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include "rvv.h"

static int fails = 0;
static long checks = 0;
#define OK(cond, ...) do { checks++; if(!(cond)){ printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); if(++fails>40) { printf("too many fails\n"); return 1; } } } while(0)

#define GUARD 64
#define MAXSZ 66000

static uint8_t *A, *B, *S;   /* two twins + a source */

static int sign(int x){ return x<0?-1:(x>0?1:0); }
static size_t ref_mismatch(const uint8_t*a,const uint8_t*b,size_t n){ for(size_t i=0;i<n;i++) if(a[i]!=b[i]) return i; return n; }

int main(void){
    size_t cap = MAXSZ + 2*GUARD;
    A = malloc(cap); B = malloc(cap); S = malloc(cap);
    for(size_t i=0;i<cap;i++) S[i] = (uint8_t)(i*131 + 7);

    /* ---- memset ---- */
    int vals[] = {0x00, 0x5a, 0xff};
    for(size_t sz=0; sz<=520; sz++) for(int off=0; off<8; off++) for(int vi=0; vi<3; vi++){
        memset(A,0xAA,cap); memset(B,0xAA,cap);
        rvv_memset(A+GUARD+off, vals[vi], sz);
        memset   (B+GUARD+off, vals[vi], sz);
        OK(!memcmp(A,B,cap), "memset sz=%zu off=%d val=%02x", sz, off, vals[vi]);
    }
    /* ---- memcpy (non-overlapping) ---- */
    for(size_t sz=0; sz<=520; sz++) for(int doff=0; doff<8; doff++) for(int soff=0; soff<8; soff++){
        memset(A,0xAA,cap); memset(B,0xAA,cap);
        rvv_memcpy(A+GUARD+doff, S+soff, sz);
        memcpy   (B+GUARD+doff, S+soff, sz);
        OK(!memcmp(A,B,cap), "memcpy sz=%zu doff=%d soff=%d", sz, doff, soff);
    }
    /* ---- memmove (overlapping both directions) ---- */
    for(size_t sz=1; sz<=300; sz++) for(int shift=-40; shift<=40; shift++){
        if(shift==0) continue;
        memset(A,0xAA,cap); memset(B,0xAA,cap);
        memcpy(A+GUARD+100, S, sz); memcpy(B+GUARD+100, S, sz);
        rvv_memmove(A+GUARD+100+shift, A+GUARD+100, sz);
        memmove    (B+GUARD+100+shift, B+GUARD+100, sz);
        OK(!memcmp(A,B,cap), "memmove sz=%zu shift=%d", sz, shift);
    }
    /* ---- memcmp (sign must match libc) ---- */
    for(size_t sz=1; sz<=300; sz++){
        memcpy(A,S,sz); memcpy(B,S,sz);
        OK(sign(rvv_memcmp(A,B,sz))==0, "memcmp equal sz=%zu", sz);
        for(size_t p=0;p<sz;p+=(sz/7+1)){
            B[p]^=0x80;
            OK(sign(rvv_memcmp(A,B,sz))==sign(memcmp(A,B,sz)), "memcmp diff sz=%zu p=%zu", sz, p);
            B[p]^=0x80;
        }
    }
    /* ---- memchr ---- */
    for(size_t sz=0; sz<=300; sz++){
        memset(A,'x',sz);
        OK(rvv_memchr(A,'z',sz)==memchr(A,'z',sz), "memchr absent sz=%zu", sz);
        for(size_t p=0;p<sz;p+=(sz/9+1)){
            A[p]='z';
            OK(rvv_memchr(A,'z',sz)==memchr(A,'z',sz), "memchr sz=%zu p=%zu", sz, p);
            A[p]='x';
        }
    }
    /* ---- mismatch ---- */
    for(size_t sz=0; sz<=300; sz++){
        memcpy(A,S,sz); memcpy(B,S,sz);
        OK(rvv_mismatch(A,B,sz)==ref_mismatch(A,B,sz), "mismatch equal sz=%zu", sz);
        for(size_t p=0;p<sz;p+=(sz/9+1)){
            B[p]^=0xff;
            OK(rvv_mismatch(A,B,sz)==ref_mismatch(A,B,sz), "mismatch sz=%zu p=%zu", sz, p);
            B[p]^=0xff;
        }
    }
    /* ---- large sizes ---- */
    size_t big[]={1024,4096,65536};
    for(int i=0;i<3;i++){ size_t sz=big[i];
        memset(A,0xAA,cap); memset(B,0xAA,cap);
        rvv_memcpy(A+GUARD,S,sz); memcpy(B+GUARD,S,sz); OK(!memcmp(A,B,cap),"memcpy big=%zu",sz);
        memset(A,0xAA,cap); memset(B,0xAA,cap);
        rvv_memset(A+GUARD,0x5a,sz); memset(B+GUARD,0x5a,sz); OK(!memcmp(A,B,cap),"memset big=%zu",sz);
    }

    printf(fails? "\n%d FAILURES in %ld checks\n" : "\nALL PASS (%d fails, %ld checks)\n", fails, checks);
    return fails!=0;
}

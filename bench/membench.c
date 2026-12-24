// membench.c - memory-heavy kernels: working sets well beyond the 16 KiB D$
//
// Meant for a slow memory (tests/bench runs them with a fixed 30-cycle
// latency). Same reporting as bench.c: {cycles, instructions, checksum} per
// kernel, streamed out by crt0.

#include <stdint.h>

#define N_KERNELS 7
uint32_t results[N_KERNELS * 3];
__asm__(".globl results_end\n.set results_end, results + 7*3*4");

static inline uint32_t rdcycle(void)   { uint32_t v; __asm__ volatile("csrr %0, mcycle"   : "=r"(v)); return v; }
static inline uint32_t rdinstret(void) { uint32_t v; __asm__ volatile("csrr %0, minstret" : "=r"(v)); return v; }

void *memset(void *d, int c, unsigned n) { uint8_t *p = d; while (n--) *p++ = (uint8_t)c; return d; }
void *memcpy(void *d, const void *s, unsigned n) {
    uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d;
}

#ifndef N                                      // (bench/boom also runs larger ones)
#define N 8192                                 // 64 KiB per array
#define M 2048                                 // elements a kernel works on (16 KiB)
#endif
// (padding staggers the arrays, so equal indices don't share a cache set)
static struct { uint64_t a[N], p0[76], b[N], p1[76], c[N]; } m;
#define a m.a
#define b m.b
#define c m.c

// a[i] = b[i] + 3 * c[i]: three streams, misses can overlap
static uint32_t k_triad(void) {
    for (int i = 0; i < M; i++) a[i] = b[i] + 3 * c[i];
    return (uint32_t)(a[17] ^ a[M - 1]);
}

static uint32_t k_copy(void) {
    for (int i = M; i < 2 * M; i++) a[i] = b[i];
    return (uint32_t)a[M + M / 2];
}

// one load per line, four independent streams with a little work between
static uint32_t k_stride(void) {
    uint64_t s0 = 0, s1 = 1, s2 = 2, s3 = 3;
    for (int i = 0; i < N / 4; i += 4) {
        s0 += b[i];             s1 ^= b[i + N / 4];
        s2 += b[i + N / 2] * 3; s3 ^= b[i + 3 * N / 4] >> 1;
    }
    return (uint32_t)(s0 ^ s1 ^ s2 ^ s3);
}

// linked list in random order: every miss depends on the previous one
static uint32_t k_chase(void) {
    uint64_t p = 0;
    for (int i = 0; i < 1024; i++) p = c[p];
    return (uint32_t)p;
}

// random read-modify-write of a 64 KiB table
static uint32_t k_update(void) {
    uint32_t x = 1;
    for (int i = 0; i < 1024; i++) {
        x = x * 1664525u + 1013904223u;
        a[(x >> 12) & (N - 1)] += x;
    }
    return (uint32_t)(a[5] ^ a[77] ^ a[1000]);
}

// count values: the store's address comes from a load, so the next loads can
// only go ahead if they don't wait for it. Now and then two neighbours hit
// the same counter, and going ahead was wrong.
static uint32_t hist[256];
static uint32_t k_histogram(void) {
    for (int i = 2 * M; i < 3 * M; i++) hist[(b[i] >> 40) & 255]++;
    return hist[3] * 65536 + hist[200];
}

// a[c[i]] = i, c is a permutation: load an index, store through it
static uint32_t k_scatter(void) {
    for (int i = 0; i < M; i++) a[c[i]] = (uint64_t)i;
    return (uint32_t)(a[1] ^ a[999]);
}

typedef uint32_t (*kernel_t)(void);

int main(void) {
    // c: a random number generator's next value, one cycle through the whole table
    for (int i = 0; i < N; i++) {
        b[i] = (uint64_t)i * 0x9E3779B97F4A7C15ull;
        c[i] = (1664525u * (uint32_t)i + 1013904223u) & (N - 1);
    }
    kernel_t ks[N_KERNELS] = {k_triad, k_copy, k_stride, k_chase, k_update, k_histogram, k_scatter};
    for (int k = 0; k < N_KERNELS; k++) {
        // write back the modified lines the last one left, or this one pays for them
        __asm__ volatile(".option push\n .option arch, +zifencei\n fence.i\n .option pop" ::: "memory");
        uint32_t c0 = rdcycle(), i0 = rdinstret();
        uint32_t h = ks[k]();
        uint32_t c1 = rdcycle(), i1 = rdinstret();
        results[3 * k + 0] = c1 - c0;
        results[3 * k + 1] = i1 - i0;
        results[3 * k + 2] = h;
    }
    return 0;
}

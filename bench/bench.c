// bench.c - small freestanding benchmark kernels (no libc)
//
// Each kernel runs twice; the second run is measured with mcycle/minstret
// (warm caches and predictor, like a steady-state loop). For each kernel
// main() records {cycles, instructions, checksum}; crt0 streams the results
// out so the RTL can be compared with the reference ISS (checksums) and
// across core versions (cycles).

#include <stdint.h>

#ifndef WARM
#define WARM 1                                 // runs before the measured one
#endif

#define N_KERNELS 4
uint32_t results[N_KERNELS * 3];
__asm__(".globl results_end\n.set results_end, results + 4*3*4");

static inline uint32_t rdcycle(void)   { uint32_t v; __asm__ volatile("csrr %0, mcycle"   : "=r"(v)); return v; }
static inline uint32_t rdinstret(void) { uint32_t v; __asm__ volatile("csrr %0, minstret" : "=r"(v)); return v; }

// GCC may emit calls to these even in freestanding code
void *memset(void *d, int c, unsigned n) { uint8_t *p = d; while (n--) *p++ = (uint8_t)c; return d; }
void *memcpy(void *d, const void *s, unsigned n) {
    uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d;
}

// ---------------------------------------------------------------- kernels
#define MAT 16
static int32_t ma[MAT][MAT], mb[MAT][MAT], mc[MAT][MAT];

static uint32_t k_matmul(void) {
    for (int i = 0; i < MAT; i++)
        for (int j = 0; j < MAT; j++) {
            int32_t s = 0;
            for (int k = 0; k < MAT; k++) s += ma[i][k] * mb[k][j];
            mc[i][j] = s;
        }
    uint32_t h = 0;
    for (int i = 0; i < MAT; i++)
        for (int j = 0; j < MAT; j++) h = h * 31 + (uint32_t)mc[i][j];
    return h;
}

#define NSORT 512
static int32_t arr[NSORT];

static void qsort_r(int32_t *a, int lo, int hi) {
    while (lo < hi) {
        int32_t p = a[(lo + hi) / 2];
        int i = lo, j = hi;
        while (i <= j) {
            while (a[i] < p) i++;
            while (a[j] > p) j--;
            if (i <= j) { int32_t t = a[i]; a[i] = a[j]; a[j] = t; i++; j--; }
        }
        if (j - lo < hi - i) { qsort_r(a, lo, j); lo = i; }
        else                 { qsort_r(a, i, hi); hi = j; }
    }
}

static uint32_t k_qsort(void) {
    uint32_t x = 12345;
    for (int i = 0; i < NSORT; i++) { x = x * 1103515245u + 12345u; arr[i] = (int32_t)(x >> 8); }
    qsort_r(arr, 0, NSORT - 1);
    uint32_t h = 0;
    for (int i = 0; i < NSORT; i++) h = h * 33 ^ (uint32_t)arr[i];
    return h;
}

#define NCRC 2048
static uint8_t crcbuf[NCRC];

static uint32_t k_crc32(void) {
    for (int i = 0; i < NCRC; i++) crcbuf[i] = (uint8_t)(i * 7 + 3);
    uint32_t c = 0xFFFFFFFFu;
    for (int i = 0; i < NCRC; i++) {
        c ^= crcbuf[i];
        for (int b = 0; b < 8; b++) c = (c >> 1) ^ (0xEDB88320u & -(c & 1));
    }
    return ~c;
}

#define NSIEVE 4096
static uint8_t sieve[NSIEVE];

static uint32_t k_sieve(void) {
    for (int i = 0; i < NSIEVE; i++) sieve[i] = 1;
    uint32_t count = 0;
    for (int i = 2; i < NSIEVE; i++)
        if (sieve[i]) {
            count++;
            for (int j = 2 * i; j < NSIEVE; j += i) sieve[j] = 0;
        }
    return count;
}

// ---------------------------------------------------------------- driver
typedef uint32_t (*kernel_t)(void);

int main(void) {
    for (int i = 0; i < MAT; i++)
        for (int j = 0; j < MAT; j++) { ma[i][j] = i * 3 - j; mb[i][j] = j * 5 + i; }

    kernel_t ks[N_KERNELS] = {k_matmul, k_qsort, k_crc32, k_sieve};
    for (int k = 0; k < N_KERNELS; k++) {
        for (int w = 0; w < WARM; w++) ks[k]();    // warm-up
        uint32_t c0 = rdcycle(), i0 = rdinstret();
        uint32_t h = ks[k]();
        uint32_t c1 = rdcycle(), i1 = rdinstret();
        results[3 * k + 0] = c1 - c0;
        results[3 * k + 1] = i1 - i0;
        results[3 * k + 2] = h;
    }
    return 0;
}

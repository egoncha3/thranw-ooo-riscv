/* What riscv-tests' Dhrystone needs from its library, for bench/crt0.S: results = {cycles, instructions, runs, correct} */
#include <stddef.h>
#include <stdarg.h>
#include <string.h>
#define RD(csr) ({ unsigned long v; __asm__ volatile("csrr %0, " #csr : "=r"(v)); v; })
unsigned int results[4]; __asm__(".globl results_end\n.set results_end, results + 16");
static unsigned long c0, i0;
void setStats(int on) {
    if (on) { i0 = RD(minstret); c0 = RD(mcycle); }
    else    { results[0] = RD(mcycle) - c0; results[1] = RD(minstret) - i0; results[2] = DHRY_RUNS; }
}
extern int Int_Glob, Bool_Glob, Arr_2_Glob[50][50]; extern char Ch_1_Glob, Ch_2_Glob;
int printf(const char *f, ...) {
    results[3] = Int_Glob == 5 && Bool_Glob == 1 && Ch_1_Glob == 'A' && Ch_2_Glob == 'B' && Arr_2_Glob[8][7] == DHRY_RUNS + 10;
    return 0;
}
/* as in riscv-tests' syscalls.c: bytes for strcpy, doublewords where they can be used for strcmp and memcpy */
char *strcpy(char *d, const char *s) { char *p = d; while ((*p++ = *s++)); return d; }
int strcmp(const char *a, const char *b) {
    if ((((size_t)a | (size_t)b) & 7) == 0) {
        const unsigned long *x = (const void *)a, *y = (const void *)b, k = 0x7f7f7f7f7f7f7f7ful;
        while (*x == *y && (((*x & k) + k) | *x | k) == ~0ul) { x++; y++; }
        a = (const void *)x; b = (const void *)y;
    }
    while (*a && *a == *b) { a++; b++; }
    return (unsigned char)*a - (unsigned char)*b;
}
void *memcpy(void *d, const void *s, size_t n) {
    if ((((size_t)d | (size_t)s | n) & 7) == 0) { unsigned long *a = d; const unsigned long *b = s; for (n /= 8; n; n--) *a++ = *b++; }
    else { char *a = d; const char *b = s; while (n--) *a++ = *b++; }
    return d;
}
void *memset(void *d, int c, size_t n) { char *a = d; while (n--) *a++ = c; return d; }

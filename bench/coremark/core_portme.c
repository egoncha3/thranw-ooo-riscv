/* CoreMark port for the bare rv64_soc simulation (see run.sh) */
#include "coremark.h"
#include "core_portme.h"
volatile ee_s32 seed1_volatile = 0x0, seed2_volatile = 0x0, seed3_volatile = 0x66;   /* performance run */
volatile ee_s32 seed4_volatile = ITERATIONS, seed5_volatile = 0;
ee_u32 default_num_contexts = 1;
static ee_u64 t0, t1, i0, i1;
#define RD(csr) ({ ee_u64 v; __asm__ volatile("csrr %0, " #csr : "=r"(v)); v; })
void start_time(void) { i0 = RD(minstret); t0 = RD(mcycle); }
void stop_time(void)  { t1 = RD(mcycle); i1 = RD(minstret); }
CORE_TICKS get_time(void) { return t1 - t0; }
secs_ret time_in_secs(CORE_TICKS ticks) { return ticks / 1000000; }      /* as if at 1 MHz */
void uart_send_char(char c) { *(volatile unsigned char *)0xF0001000UL = c; }
void portable_init(core_portable *p, int *argc, char *argv[]) { p->portable_id = 1; }
void portable_fini(core_portable *p) {
    p->portable_id = 0;
    ee_printf("cycles %lu instructions %lu iterations %d\n", t1 - t0, i1 - i0, (int)ITERATIONS);
    *(volatile unsigned int *)0xF0000000UL = 1;
    for (;;) ;
}
void *memcpy(void *d, const void *s, size_t n) { char *a = d; const char *b = s; while (n--) *a++ = *b++; return d; }
void *memset(void *d, int c, size_t n) { char *a = d; while (n--) *a++ = c; return d; }
size_t strlen(const char *s) { const char *p = s; while (*p) p++; return p - s; }
/* (crt0.S wants these; the program ends before it uses them) */
unsigned int results[1] __attribute__((used)); __asm__(".globl results_end\n.set results_end, results");

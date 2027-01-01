/* zdma_standin.c - plays one channel of the ARM's DMA engine for tests/unit/test_host.py: a thread that watches the channel's registers
 * in the file that stands for physical memory. What it can't show: whether the real engine behaves like the manual.
 * fault: 1 reports a bus error, 2 never ends, 3 copies a wrong byte, 4 a register that can't be written, 5 copies one doubleword too little */
#include <pthread.h>
#include <stdint.h>
#include <string.h>

static volatile uint32_t *z; static uint8_t *memory;
static volatile int running, fault; static volatile unsigned copies, bad; static volatile uint64_t bytes;
static pthread_t thread;

static uint64_t address(int r) { return z[r / 4] | (uint64_t)z[r / 4 + 1] << 32; }
static int known(uint64_t a, uint64_t n) {                      /* the processor's window or the bounce buffer */
    return (a >= 0x480000000ull && a + n <= 0x4F0000000ull) || (a >= 0x10000000 && a + n <= 0x10200000);
}
static void *engine(void *x) {
    while (running) {
        if (fault == 4) z[0x12C / 4] = 7;
        if (z[0x100 / 4] == 0xFFF) { z[0x100 / 4] = 0; __sync_synchronize(); }      /* writing ones clears */
        if (!(z[0x200 / 4] & 1)) continue;
        __sync_synchronize();
        uint64_t from = address(0x128), to = address(0x138); uint32_t n = z[0x130 / 4];
        if (z[0x140 / 4] != n || z[0x134 / 4] || z[0x144 / 4] || z[0x110 / 4] || z[0x120 / 4] != 0x0483D20F || z[0x10C / 4] != 0xFFF ||
            z[0x100 / 4] || !known(from, n) || !known(to, n) || from % 64 != to % 64) { bad++; z[0x200 / 4] = 0; z[0x100 / 4] = 1; continue; }
        if (fault == 2) continue;
        memcpy(memory + to, memory + from, fault == 5 ? n - 8 : n);
        if (fault == 3) memory[to + n / 2] ^= 1;
        copies++; bytes += n;
        __sync_synchronize();
        z[0x200 / 4] = 0; __sync_synchronize(); z[0x100 / 4] = fault == 1 ? 1 << 9 : 1 << 10;
    }
    return x;
}
void standin_start(void *m, int f) { memory = m; z = (void *)(memory + 0xFD570000ull); fault = f; running = 1; pthread_create(&thread, 0, engine, 0); }
void standin_fault(int f) { fault = f; }
void standin_stop(void) { running = 0; pthread_join(thread, 0); }
unsigned standin_copies(void) { return copies; }
unsigned standin_bad(void) { return bad; }

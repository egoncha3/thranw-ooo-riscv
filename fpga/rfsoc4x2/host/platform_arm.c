/* platform_arm.c - rv64host on the board: registers and memory window through /dev/mem, keyboard, TAP interface
 *
 * Both areas are device memory for the ARM: only aligned accesses (memcpy may fault), done in order, and a
 * write is over when the processor's side has answered. Between the two areas the order comes from `dsb`.
 *
 * Two things make it faster, and both can be missing (then it works as without them):
 *  - The processor's interrupt irq_host (pl_ps_irq0, GIC 121) through Linux's UIO driver. PYNQ's device tree has a node
 *    "fabric" for exactly this line. Without it, or with --poll, the ARM looks every 200 us.
 *  - --dma: copies of 256 bytes and more by one channel of the ARM's own DMA engine (FPD GDMA, "ZDMA" in the manual), 256 bytes per
 *    transaction instead of 8. Linux's driver for it offers nothing to programs, so the channel's registers are used directly, while
 *    the driver keeps its clock on and doesn't use the channel itself. The data goes through a 2 MiB page whose physical address
 *    is known. The engine doesn't see the ARM's caches: they are cleaned by hand. Nothing is taken on trust: registers are read back,
 *    the first copies compared, and after any error or timeout the ARM copies by itself again.
 *
 * RV64HOST_MEM=<file> takes a file instead of /dev/mem, RV64HOST_UIO=<device, or number of an open file> another interrupt
 * (tests/unit/test_host.py; the DMA engine's stand-in there is tests/unit/zdma_standin.c). */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <linux/if.h>
#include <linux/if_tun.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "platform.h"

#define REGS      0x80000000ull                                 /* the addresses of fpga/rfsoc4x2/build.tcl */
#define REGS_SIZE 0x10000u
#define WINDOW    0x400000000ull                                /* + the processor's address */
#define RAM       0x80000000u
#define RAM_SIZE  0x70000000u

static volatile uint32_t *regs;
static volatile uint8_t *ram;
static int phys = -1, standin;                                  /* /dev/mem, or a file in its place */

static void barrier(void) {
#ifdef __aarch64__
    __asm__ volatile("dsb sy" ::: "memory");
#else
    __sync_synchronize();
#endif
}
static void open_board(void) {
    const char *name = getenv("RV64HOST_MEM") ? getenv("RV64HOST_MEM") : "/dev/mem";
    int fd = open(name, O_RDWR | O_SYNC);
    if (fd < 0) { fprintf(stderr, "rv64host: %s: %s (run it with sudo)\n", name, strerror(errno)); exit(1); }
    void *r = mmap(NULL, REGS_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, REGS);
    void *m = mmap(NULL, RAM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, WINDOW + RAM);
    if (r == MAP_FAILED || m == MAP_FAILED) { fprintf(stderr, "rv64host: mapping %s: %s\n", name, strerror(errno)); exit(1); }
    regs = r; ram = m;
    phys = fd; standin = getenv("RV64HOST_MEM") != NULL;
}

uint32_t reg_rd(uint32_t off) { uint32_t v = regs[off / 4]; barrier(); return v; }
void reg_wr(uint32_t off, uint32_t v) { barrier(); regs[off / 4] = v; }

static void by_hand_rd(uint32_t a, void *to, size_t n) {
    uint8_t *p = to; volatile uint8_t *m = ram + (a - RAM);
    for (; n && (uintptr_t)m & 7; n--) *p++ = *m++;
    for (; n >= 8; n -= 8, m += 8, p += 8) { uint64_t v = *(volatile uint64_t *)m; memcpy(p, &v, 8); }
    for (; n; n--) *p++ = *m++;
    barrier();
}
static void by_hand_wr(uint32_t a, const void *from, size_t n) {
    const uint8_t *p = from; volatile uint8_t *m = ram + (a - RAM);
    for (; n && (uintptr_t)m & 7; n--) *m++ = *p++;
    for (; n >= 8; n -= 8, m += 8, p += 8) { uint64_t v; memcpy(&v, p, 8); *(volatile uint64_t *)m = v; }
    for (; n; n--) *m++ = *p++;
    barrier();
}

/* ------------------------------------------------------------------ DMA engine */
enum { Z_ISR = 0x100, Z_IDS = 0x10C, Z_CTRL0 = 0x110, Z_DATA = 0x120, Z_SRC = 0x128, Z_DST = 0x138, Z_CTRL2 = 0x200 };
#define Z_DONE    (1u << 10)
#define Z_ERRORS  0x3F9u                                        /* bus errors, overflows, a wrong register access */
#define Z_BURSTS  0x0483D20Fu                                   /* 16 beats of 16 bytes, INCR: the value after a reset */
#define CHANNEL   0xFD500000ull                                 /* + 0x10000 * 0..7 */
#define HUGE      (2u << 20)
#define CHUNK     (256u << 10)
#define DMA_MIN   256
static volatile uint32_t *z;
static uint8_t *bounce; static uint64_t bounce_at;
static int dma_on, dma_trial;                                   /* dma_trial: copies still to be compared completely */
static char z_power[300];

static void dma_off(const char *f, ...) {
    va_list a; char s[300];
    va_start(a, f); vsnprintf(s, sizeof s, f, a); va_end(a);
    fprintf(stderr, "rv64host: no DMA: %s. The ARM copies by itself\r\n", s);
    dma_on = 0;
}
static int text_file(const char *name, const char *write_, char *read_, size_t max) {
    int fd = open(name, write_ ? O_WRONLY : O_RDONLY); if (fd < 0) return 1;
    ssize_t n = write_ ? write(fd, write_, strlen(write_)) : read(fd, read_, max - 1);
    close(fd);
    if (n < 0) return 1;
    if (!write_) { read_[n] = 0; read_[strcspn(read_, "\n")] = 0; }
    return 0;
}
static void clock_back(void) { if (z_power[0]) text_file(z_power, "auto", NULL, 0); }
/* A channel that Linux knows and doesn't use, its clock on. Reading the registers of one without a clock would hang the ARM */
static uint64_t find_channel(void) {
    if (standin) return CHANNEL + 0x70000;
    for (int c = 7; c >= 0; c--) {
        char name[300], v[64]; glob_t g;
        snprintf(name, sizeof name, "/sys/bus/platform/drivers/xilinx-zynqmp-dma/fd5%d0000.dma*", c);
        if (glob(name, 0, NULL, &g)) continue;
        snprintf(name, sizeof name, "%s/dma/dma*/in_use", g.gl_pathv[0]);
        snprintf(z_power, sizeof z_power, "%s/power/control", g.gl_pathv[0]);
        char state[300]; snprintf(state, sizeof state, "%s/power/runtime_status", g.gl_pathv[0]);
        globfree(&g);
        int used = glob(name, 0, NULL, &g) || text_file(g.gl_pathv[0], NULL, v, sizeof v) || strcmp(v, "0");
        globfree(&g);
        if (used || text_file(z_power, "on", NULL, 0)) { z_power[0] = 0; continue; }
        for (int i = 0; i < 50; i++) {
            if (!text_file(state, NULL, v, sizeof v) && !strcmp(v, "active")) return CHANNEL + 0x10000 * c;
            usleep(1000);
        }
        clock_back(); z_power[0] = 0;
    }
    return 0;
}
static uint64_t physical(const void *p) {                       /* 0: not known */
    uint64_t e = 0; long page = sysconf(_SC_PAGESIZE);
    int fd = open("/proc/self/pagemap", O_RDONLY); if (fd < 0) return 0;
    if (pread(fd, &e, 8, (uintptr_t)p / page * 8) != 8 || !(e >> 63)) e = 0;
    close(fd);
    return (e & ((1ull << 55) - 1)) * page;
}
static int find_buffer(void) {
    if (standin) {
        bounce_at = 0x10000000;
        bounce = mmap(NULL, HUGE, PROT_READ | PROT_WRITE, MAP_SHARED, phys, bounce_at);
        return bounce == MAP_FAILED;
    }
    for (int i = 0; i < 2; i++) {
        bounce = mmap(NULL, HUGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB, -1, 0);
        if (bounce != MAP_FAILED) break;
        char v[32], w[32];                                      /* none free: Linux is asked for one more */
        if (i || text_file("/proc/sys/vm/nr_hugepages", NULL, v, sizeof v)) return 1;
        snprintf(w, sizeof w, "%d", atoi(v) + 1);
        if (text_file("/proc/sys/vm/nr_hugepages", w, NULL, 0)) return 1;
    }
    memset(bounce, 0, HUGE);
    bounce_at = physical(bounce);
    return !bounce_at || bounce_at % HUGE;                      /* (another page size than 2 MiB) */
}
static void clean_cache(const uint8_t *p, size_t n) {           /* written back and forgotten */
#ifdef __aarch64__
    uint64_t ctr; __asm__ ("mrs %0, ctr_el0" : "=r"(ctr));
    uintptr_t line = 4u << (ctr >> 16 & 15), a = (uintptr_t)p & ~(line - 1);
    for (; a < (uintptr_t)p + n; a += line) __asm__ volatile("dc civac, %0" :: "r"(a) : "memory");
#else
    (void)p; (void)n;
#endif
    barrier();
}
static uint32_t z_rd(uint32_t r) { uint32_t v = z[r / 4]; barrier(); return v; }
static void z_wr(uint32_t r, uint32_t v) { barrier(); z[r / 4] = v; }
static int dma_copy(uint64_t from, uint64_t to, uint32_t n) {   /* 0: done */
    const uint32_t d[8] = { from, from >> 32, n, 0, to, to >> 32, n, 0 };
    z_wr(Z_IDS, 0xFFF);                                         /* (the interrupt belongs to Linux's driver) */
    z_wr(Z_CTRL0, 0); z_wr(Z_DATA, Z_BURSTS);                   /* addresses from registers, not from a list */
    for (int i = 0; i < 8; i++) z_wr((i < 4 ? Z_SRC : Z_DST - 16) + 4 * i, d[i]);
    for (int i = 0; i < 8; i++) {
        uint32_t v = z_rd((i < 4 ? Z_SRC : Z_DST - 16) + 4 * i);
        if (v != d[i]) { dma_off("register %d reads %#x after writing %#x", i, v, d[i]); return 1; }
    }
    z_wr(Z_ISR, 0xFFF);
    double t = seconds(); uint32_t v;
    while ((v = z_rd(Z_ISR)) & (Z_DONE | Z_ERRORS)) if (seconds() - t > 0.05) { dma_off("its status stays at %#x", v); return 1; }
    z_wr(Z_CTRL2, 1);
    while (!((v = z_rd(Z_ISR)) & (Z_DONE | Z_ERRORS)))
        if (seconds() - t > 0.1) { z_wr(Z_CTRL2, 0); dma_off("a copy of %u bytes doesn't end", n); return 1; }
    if (v & Z_ERRORS) { dma_off("error %#x copying %#llx to %#llx", v, (unsigned long long)from, (unsigned long long)to); return 1; }
    return 0;
}
int mem_dma(int on) {
    dma_on = 0;
    if (!on) return 0;
    if (!z) {
        uint64_t c = find_channel();
        if (!c) { dma_off("Linux has no free channel xilinx-zynqmp-dma"); return 1; }
        atexit(clock_back);
        void *r = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, phys, c);
        if (r == MAP_FAILED) { dma_off("its registers: %s", strerror(errno)); return 1; }
        if (find_buffer()) { dma_off("no 2 MiB page with a known address"); return 1; }
        z = r;
    }
    dma_on = 1; dma_trial = 32;
    return 0;
}

/* The ends up to the next 64 bytes by hand, the rest by the engine */
static size_t ends(uint32_t a, size_t n) { size_t k = -a & 63; return k < n ? k : n; }
void mem_rd(uint32_t a, void *to, size_t n) {
    uint8_t *p = to;
    if (dma_on && n >= DMA_MIN) {
        size_t k = ends(a, n);
        by_hand_rd(a, p, k); a += k; p += k; n -= k;
        while (dma_on && n >= 64) {
            k = (n < CHUNK ? n : CHUNK) & ~63ull;
            clean_cache(bounce, k);
            if (dma_copy(WINDOW + a, bounce_at, k)) break;
            clean_cache(bounce, k);                             /* (what the ARM has fetched ahead meanwhile) */
            memcpy(p, bounce, k);
            if (dma_trial) {
                static uint8_t c[CHUNK]; dma_trial--;
                by_hand_rd(a, c, k);
                if (memcmp(c, p, k)) { dma_off("it read something else at %#x than the ARM", a); break; }
            }
            a += k; p += k; n -= k;
        }
    }
    by_hand_rd(a, p, n);
}
void mem_wr(uint32_t a, const void *from, size_t n) {
    const uint8_t *p = from;
    if (dma_on && n >= DMA_MIN) {
        size_t k = ends(a, n);
        by_hand_wr(a, p, k); a += k; p += k; n -= k;
        while (dma_on && n >= 64) {
            k = (n < CHUNK ? n : CHUNK) & ~63ull;
            memcpy(bounce, p, k);
            clean_cache(bounce, k);
            if (dma_copy(bounce_at, WINDOW + a, k)) break;
            static uint8_t c[CHUNK]; size_t skip = dma_trial ? 0 : k - 8;       /* always the end: then it has arrived */
            if (dma_trial) dma_trial--;
            by_hand_rd(a + skip, c, k - skip);
            if (memcmp(c, p + skip, k - skip)) { dma_off("what it wrote to %#x isn't there", a); break; }
            a += k; p += k; n -= k;
        }
    }
    by_hand_wr(a, p, n);
}
void idle(int busy) { if (!busy) usleep(200); }
double seconds(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }

uint64_t today(void) { struct timespec t; clock_gettime(CLOCK_REALTIME, &t); return t.tv_sec * 1000000ull + t.tv_nsec / 1000; }

/* ------------------------------------------------------------------ keyboard */
static struct termios before;
static int raw, ended;
static void restore(void) { if (raw) tcsetattr(0, TCSANOW, &before); raw = 0; }
static void on_signal(int s) { restore(); signal(s, SIG_DFL); raise(s); }
int key(void) {
    static int first = 1;
    if (first) {                                                /* every key goes to the processor, also Ctrl-C */
        first = 0;
        if (isatty(0) && !tcgetattr(0, &before)) {
            struct termios t = before;
            cfmakeraw(&t);
            raw = 1; atexit(restore); signal(SIGTERM, on_signal); signal(SIGHUP, on_signal);
            tcsetattr(0, TCSANOW, &t);
        }
    }
    struct pollfd p = { 0, POLLIN, 0 }; uint8_t c;
    if (ended || poll(&p, 1, 0) <= 0) return -1;
    if (read(0, &c, 1) != 1) { ended = 1; return -1; }
    return raw && c == 0x1D ? -2 : c;                           /* Ctrl-] */
}
void put(const void *text, size_t n) {
    for (const char *p = text; n; ) { ssize_t k = write(1, p, n); if (k < 0) { if (errno == EINTR || errno == EAGAIN) continue; return; } p += k; n -= k; }
}

/* ------------------------------------------------------------------ network */
static int tap = -1;
int net_open(const char *name) {
    struct ifreq r; memset(&r, 0, sizeof r);
    strncpy(r.ifr_name, name, IFNAMSIZ - 1); r.ifr_flags = IFF_TAP | IFF_NO_PI;
    tap = open("/dev/net/tun", O_RDWR | O_NONBLOCK);
    if (tap < 0 || ioctl(tap, TUNSETIFF, &r)) { fprintf(stderr, "rv64host: network interface %s: %s (net.sh makes one)\n", name, strerror(errno)); return 1; }
    return 0;
}
int net_rd(void *frame, size_t max) { ssize_t n = read(tap, frame, max); return n > 0 ? n : 0; }
void net_wr(const void *frame, size_t n) { if (write(tap, frame, n) < 0) return; }       /* (full: lost, as on a wire) */

/* ------------------------------------------------------------------ interrupt */
static int uio_open(void) {
    const char *name = getenv("RV64HOST_UIO"); char path[300], v[64]; int fd = -1;
    if (name && name[0] >= '0' && name[0] <= '9') return atoi(name);
    if (name) return open(name, O_RDWR);
    if (standin) return -1;
    glob_t g;
    if (!glob("/sys/class/uio/uio*", 0, NULL, &g))
        for (size_t i = 0; i < g.gl_pathc && fd < 0; i++) {
            snprintf(path, sizeof path, "%s/name", g.gl_pathv[i]);
            if (text_file(path, NULL, v, sizeof v) || strncmp(v, "fabric", 6)) continue;
            snprintf(path, sizeof path, "/dev/%s", strrchr(g.gl_pathv[i], '/') + 1);
            fd = open(path, O_RDWR);
        }
    globfree(&g);
    return fd;
}
int wait_event(int net, double max) {
    static int uio = -2; uint32_t one = 1;
    if (uio == -2) uio = uio_open();
    if (uio < 0 || write(uio, &one, 4) != 4) return -1;         /* lets it through once; Linux then blocks it until the next time */
    struct pollfd p[3] = { { uio, POLLIN, 0 }, { ended ? -1 : 0, POLLIN, 0 }, { net ? tap : -1, POLLIN, 0 } };
    if (poll(p, 3, (int)(max * 1000) + 1) <= 0) return 0;
    if (!(p[0].revents & POLLIN)) return 2;
    return read(uio, &one, 4) == 4 ? 1 : -1;
}

int main(int argc, char **argv) {
    if (argc > 1) open_board();
    return host_main(argc, argv);
}

/* platform_arm.c - rv64host on the board: registers and memory window through /dev/mem, keyboard, TAP interface
 *
 * Both areas are device memory for the ARM: only aligned accesses (memcpy may fault), done in order, and a
 * write is over when the processor's side has answered. Between the two areas the order comes from `dsb`.
 * RV64HOST_MEM=<file> takes a file instead of /dev/mem (tests/unit/test_host.py). */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/if.h>
#include <linux/if_tun.h>
#include <poll.h>
#include <signal.h>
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
    close(fd);
}

uint32_t reg_rd(uint32_t off) { uint32_t v = regs[off / 4]; barrier(); return v; }
void reg_wr(uint32_t off, uint32_t v) { barrier(); regs[off / 4] = v; }

void mem_rd(uint32_t a, void *to, size_t n) {
    uint8_t *p = to; volatile uint8_t *m = ram + (a - RAM);
    for (; n && (uintptr_t)m & 7; n--) *p++ = *m++;
    for (; n >= 8; n -= 8, m += 8, p += 8) { uint64_t v = *(volatile uint64_t *)m; memcpy(p, &v, 8); }
    for (; n; n--) *p++ = *m++;
    barrier();
}
void mem_wr(uint32_t a, const void *from, size_t n) {
    const uint8_t *p = from; volatile uint8_t *m = ram + (a - RAM);
    for (; n && (uintptr_t)m & 7; n--) *m++ = *p++;
    for (; n >= 8; n -= 8, m += 8, p += 8) { uint64_t v; memcpy(&v, p, 8); *(volatile uint64_t *)m = v; }
    for (; n; n--) *m++ = *p++;
    barrier();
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

int main(int argc, char **argv) {
    if (argc > 1) open_board();
    return host_main(argc, argv);
}

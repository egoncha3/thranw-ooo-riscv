/* rv64host.c - runs on the ARM cores beside the RISC-V processor (docs/board.md): loads it, starts and stops it,
 * is its terminal, and plays its disk, network card and random number generator (virtio).
 *
 * The same file is built into the simulator (linux/board_sim.cpp), so it is tested before there is a board.
 * Everything that differs is in platform.h. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "platform.h"
#include "programs.h"

/* ------------------------------------------------------------------ registers */
enum { ID = 0x00, CFG = 0x04, HZ = 0x08, CTRL = 0x0C, STATUS = 0x10, EVENTS = 0x14, EXIT = 0x18, TOCORE = 0x1C, CON_TX = 0x20,
       CON_RX = 0x24, LOST = 0x28, IRQ_EN = 0x2C, INSTS = 0x30, PC = 0x34, PCH = 0x38, CYCLES = 0x3C, SCRATCH = 0x40 };
enum { RUN = 1, CON_WAIT = 2 };                                 /* CTRL */
enum { MEM_OK = 1, ON = 2, EXITED = 4 };                        /* STATUS */
enum { V_ID = 0x00, V_STATUS = 0x04, V_NOTIFY = 0x08, V_INT = 0x0C, V_RESET = 0x10, V_GEN = 0x14, V_READY = 0x18, V_DEVF = 0x20,
       V_DRVF = 0x28, V_QUEUE = 0x40, V_CONFIG = 0x80 };
#define VREG(d, r) (0x1000u + 0x100u * (d) + (r))

#define RAM      0x80000000u
#define RAM_MAX  0x70000000u                                    /* 1.75 GiB */
#define FIRMWARE 0x80080000u
#define KERNEL   0x80200000u
#define DTB      0x82200000u
#define INITRD   0x82400000u
#define REBOOT   0x7777u                                        /* what Linux writes to TOHOST to restart */

static int verbose, irqs_on;                                    /* irqs_on: IRQ_EN is set */
static void say(const char *f, ...) {
    va_list a; char s[400];
    va_start(a, f); int n = vsnprintf(s, sizeof s, f, a); va_end(a);
    if (n > (int)sizeof s - 1) n = sizeof s - 1;
    fwrite(s, 1, n, stderr); fflush(stderr);
}
static int fail(const char *f, ...) {
    va_list a; char s[400];
    va_start(a, f); vsnprintf(s, sizeof s, f, a); va_end(a);
    say("rv64host: %s\r\n", s);
    return 1;
}

/* ------------------------------------------------------------------ start, stop */
static int stop_core(void) {
    reg_wr(CTRL, 0);
    for (int i = 0; i < 10000; i++) {
        if (!(reg_rd(STATUS) & ON)) return 0;
        idle(1);
    }
    return fail("the processor doesn't stop: its memory accesses never end (STATUS %#x)", reg_rd(STATUS));
}
static int check_board(void) {
    uint32_t id = reg_rd(ID);
    if (id != 0x52563634) return fail("no processor at the control registers: read %#010x, expected 0x52563634. Is the bitstream loaded?", id);
    return 0;
}
static int check_memory(void) {
    if (check_board()) return 1;
    for (int i = 0; i < 5000; i++) {
        if (reg_rd(STATUS) & MEM_OK) return 0;
        idle(0);
    }
    return fail("the DDR4 memory has not calibrated (STATUS bit 0 is 0)");
}
static void start_core(int wait) {
    while (reg_rd(CON_TX) & 0x100) ;                            /* old output */
    reg_wr(EXIT, 0); reg_wr(IRQ_EN, 0); irqs_on = 0;
    reg_wr(CTRL, RUN | (wait ? CON_WAIT : 0));
}

/* ------------------------------------------------------------------ files */
struct blob { uint8_t *p; size_t n; };
static int read_file(const char *name, struct blob *b) {
    FILE *f = fopen(name, "rb"); struct stat st;
    if (!f || fstat(fileno(f), &st) || !S_ISREG(st.st_mode)) { if (f) fclose(f); return fail("%s: %s", name, f ? "not a file" : strerror(errno)); }
    b->n = st.st_size; b->p = malloc(b->n + 1);
    size_t got = fread(b->p, 1, b->n, f); fclose(f);
    return got == b->n ? 0 : fail("%s: can't read it", name);
}
static int load(const char *what, uint32_t at, const void *p, size_t n, uint32_t end) {
    if (n > end - at) return fail("%s is too big: %zu bytes at %#x", what, n, at);
    double t = seconds(); mem_wr(at, p, n); t = seconds() - t;
    if (verbose) say("  %-10s %#010x, %zu bytes, %.1f MB/s\r\n", what, at, n, t > 0 ? n / t / 1e6 : 0.);
    /* read some of it back: every 64 KiB, and the end */
    for (size_t o = 0; o < n; o += 65536) {
        uint8_t c[64]; size_t k = n - o < sizeof c ? n - o : sizeof c;
        mem_rd(at + o, c, k);
        if (memcmp(c, (const uint8_t *)p + o, k)) return fail("%s: memory at %#zx doesn't hold what was written", what, at + o);
    }
    return 0;
}

/* ------------------------------------------------------------------ device tree: change a property in place */
static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static void set32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }
static uint8_t *fdt_find(struct blob *b, const char *node, const char *prop, uint32_t *len) {
    if (b->n < 40 || be32(b->p) != 0xd00dfeed || be32(b->p + 4) > b->n) return NULL;
    uint32_t total = be32(b->p + 4), at = be32(b->p + 8), strings = be32(b->p + 12), in = 0;
    if (at > total || strings > total) return NULL;
    while (at + 4 <= total) {
        uint32_t token = be32(b->p + at); at += 4;
        if (token == 1) {                                       /* a node begins: by its name up to the @ */
            const char *name = (char *)b->p + at; size_t n = strnlen(name, total - at);
            in = n >= strlen(node) && !strncmp(name, node, strlen(node)) && (name[strlen(node)] == 0 || name[strlen(node)] == '@');
            at += (n + 4) & ~3u;
        } else if (token == 3) {
            if (at + 8 > total) return NULL;
            uint32_t n = be32(b->p + at), s = strings + be32(b->p + at + 4);
            if (s >= total || n > total - at - 8) return NULL;
            if (in && !strncmp((char *)b->p + s, prop, total - s)) { *len = n; return b->p + at + 8; }
            at += 8 + ((n + 3) & ~3u);
        } else if (token == 2) in = 0;
        else if (token != 4) return NULL;
    }
    return NULL;
}
static int fdt_word(struct blob *b, const char *node, const char *prop, int word, uint32_t v) {
    uint32_t n; uint8_t *p = fdt_find(b, node, prop, &n);
    if (!p || n < 4u * (word + 1)) return fail("device tree: no %s/%s", node, prop);
    set32(p + 4 * word, v);
    return 0;
}
static int fdt_text(struct blob *b, const char *node, const char *prop, const char *text) {
    uint32_t n; uint8_t *p = fdt_find(b, node, prop, &n);
    if (!p || strlen(text) >= n) return fail("device tree: %s/%s: %s", node, prop, p ? "no room for a text that long" : "not there");
    memset(p, 0, n); memcpy(p, text, strlen(text));
    return 0;
}

/* The kernel's command line, with the date for systemd: the processor has no clock that knows it. Others ignore it. */
static int fdt_args(struct blob *b, const char *text) {
    uint32_t n; char s[512]; uint8_t *p = fdt_find(b, "chosen", "bootargs", &n);
    if (!p) return fail("device tree: no chosen/bootargs");
    snprintf(s, sizeof s, "%s systemd.clock_usec=%llu", text ? text : (char *)p, (unsigned long long)today());
    return fdt_text(b, "chosen", "bootargs", s);
}

/* ------------------------------------------------------------------ virtio */
enum { DISK, NET, RANDOM, DEVICES };
enum { RX = 0, TX = 1 };
#define F(n)      (1ull << (n))
#define F_ALWAYS  (F(32) | F(33) | F(36))                       /* VERSION_1, ACCESS_PLATFORM (Linux cleans its caches), ORDER_PLATFORM */
#define QMAX 128
struct queue { int ready; uint32_t num, desc, drv, dev; uint16_t seen; };
struct piece { uint32_t addr, len; int write; };
static struct queue queues[DEVICES][2];
static int disk = -1, disk_ro, net_on, no_enter, polling;
static uint64_t disk_size;
static struct { unsigned long reads, writes, sent, received, bad, interrupts; } stats;

static uint16_t rd16(uint32_t a) { uint16_t v; mem_rd(a, &v, 2); return v; }
static void wr16(uint32_t a, uint16_t v) { mem_wr(a, &v, 2); }
static int in_ram(uint32_t a, uint32_t n) { return a >= RAM && n <= RAM_MAX && a - RAM <= RAM_MAX - n; }

static int queue_ready(int d, int q) {
    struct queue *u = &queues[d][q];
    if (u->ready) return 1;
    if (!(reg_rd(VREG(d, V_READY)) >> q & 1) || !(reg_rd(VREG(d, V_STATUS)) & 4)) return 0;
    uint32_t v[4];
    for (int i = 0; i < 4; i++) v[i] = reg_rd(VREG(d, V_QUEUE + 16 * q + 4 * i));
    if (v[0] == 0 || v[0] > QMAX || (v[0] & (v[0] - 1)) || !in_ram(v[1], 16 * v[0]) || !in_ram(v[2], 6 + 2 * v[0]) || !in_ram(v[3], 6 + 8 * v[0])) {
        stats.bad++; return 0;
    }
    u->num = v[0]; u->desc = v[1]; u->drv = v[2]; u->dev = v[3];
    u->seen = rd16(u->dev + 2);                                 /* (also after this program was restarted: everything taken was answered) */
    return u->ready = 1;
}
/* The next request: its pieces, and its number for `done`. 0: none, -1: nonsense */
static int next(int d, int q, struct piece *p, uint16_t *head) {
    struct queue *u = &queues[d][q];
    if (!queue_ready(d, q) || rd16(u->drv + 2) == u->seen) return 0;
    *head = rd16(u->drv + 4 + 2 * (u->seen % u->num));
    u->seen++;
    uint16_t i = *head;
    for (int n = 0; n < QMAX; ) {
        struct { uint64_t addr; uint32_t len; uint16_t flags, next; } e;
        if (i >= u->num) break;
        mem_rd(u->desc + 16 * i, &e, 16);
        if (e.addr >> 32 || !in_ram(e.addr, e.len) || (e.flags & 4)) break;
        p[n++] = (struct piece){ e.addr, e.len, (e.flags & 2) != 0 };
        if (!(e.flags & 1)) return n;
        i = e.next;
    }
    stats.bad++;
    return -1;
}
static void done(int d, int q, uint16_t head, uint32_t len) {
    struct queue *u = &queues[d][q];
    uint16_t at = u->seen - 1;                                  /* one is answered before the next is taken */
    uint32_t e[2] = { head, len };
    mem_wr(u->dev + 4 + 8 * (at % u->num), e, 8);
    wr16(u->dev + 2, at + 1);
}
static void interrupt(int d, int q) {
    if (!(rd16(queues[d][q].drv) & 1)) reg_wr(VREG(d, V_INT), 1);
}

static uint8_t buf[1 << 20];
static size_t gather(const struct piece *p, int n, size_t skip, size_t max) {   /* what the driver sent, into buf */
    size_t got = 0;
    for (int i = 0; i < n && got < max; i++) if (!p[i].write) {
        size_t s = skip < p[i].len ? skip : p[i].len, k = p[i].len - s;
        skip -= s;
        if (k > max - got) k = max - got;
        mem_rd(p[i].addr + s, buf + got, k); got += k;
    }
    return got;
}
static size_t scatter(const struct piece *p, int n, const uint8_t *from, size_t len) {
    size_t put_ = 0;
    for (int i = 0; i < n && put_ < len; i++) if (p[i].write) {
        size_t k = p[i].len < len - put_ ? p[i].len : len - put_;
        mem_wr(p[i].addr, from + put_, k); put_ += k;
    }
    return put_;
}

static uint32_t disk_request(const struct piece *p, int n) {
    struct { uint32_t type, zero; uint64_t sector; } h;
    uint8_t status = 0; uint32_t len = 0;
    if (n < 2 || p[0].write || p[0].len != 16 || !p[n - 1].write || p[n - 1].len < 1) { stats.bad++; return 0; }
    mem_rd(p[0].addr, &h, 16);
    uint64_t at = h.sector * 512, size = 0;
    for (int i = 1; i < n - 1; i++) size += p[i].len;
    if (h.type <= 1) {
        if (h.sector > disk_size / 512 || size > disk_size - at || (h.type == 1 && disk_ro)) status = 1;
        for (int i = 1; i < n - 1 && !status; i++)
            for (uint32_t o = 0; o < p[i].len && !status; ) {
                uint32_t k = p[i].len - o < sizeof buf ? p[i].len - o : sizeof buf;
                if (p[i].write != (h.type == 0)) { status = 1; break; }
                if (h.type == 1) mem_rd(p[i].addr + o, buf, k);
                ssize_t r = h.type ? pwrite(disk, buf, k, at) : pread(disk, buf, k, at);
                if (r != (ssize_t)k) { status = 1; break; }
                if (h.type == 0) { mem_wr(p[i].addr + o, buf, k); len += k; }
                at += k; o += k;
            }
        if (h.type) stats.writes++; else stats.reads++;
    } else if (h.type == 4) status = fdatasync(disk) ? 1 : 0;
    else if (h.type == 8) { static const char id[20] = "rv64host"; len = scatter(p + 1, n - 2, (const uint8_t *)id, 20); }
    else status = 2;
    mem_wr(p[n - 1].addr, &status, 1);
    return len + 1;
}

/* Everything that waits in one queue. For NET/RX: what has come from outside */
static int serve_queue(int d, int q) {
    struct piece p[QMAX]; uint16_t head; int n, any = 0;
    while (any < 64) {                                          /* (then the console gets a turn) */
        if (d == NET && q == RX) {
            struct queue *u = &queues[d][q];
            if (!queue_ready(d, q) || rd16(u->drv + 2) == u->seen) break;  /* no room: the frame waits in the interface */
            memset(buf, 0, 12); buf[10] = 1;                    /* virtio_net_hdr: one buffer */
            int len = net_rd(buf + 12, 1514);
            if (len <= 0) break;
            if ((n = next(d, q, p, &head)) < 0) n = 0;
            done(d, q, head, scatter(p, n, buf, len + 12));
            stats.received++;
        } else {
            if (!(n = next(d, q, p, &head))) break;
            uint32_t len = 0;
            if (n > 0 && d == DISK) len = disk_request(p, n);
            if (n > 0 && d == NET) { net_wr(buf, gather(p, n, 12, 1514)); stats.sent++; }
            if (n > 0 && d == RANDOM) {
                int f = open("/dev/urandom", O_RDONLY);
                ssize_t r = read(f, buf, 256); close(f);
                len = scatter(p, n, buf, r > 0 ? r : 0);
            }
            done(d, q, head, len);
        }
        any++;
    }
    if (any) interrupt(d, q);
    return any;
}
static void devices_config(int d, uint32_t id, uint64_t features, const uint32_t *config, int words) {
    for (int i = 0; i < 16; i++) reg_wr(VREG(d, V_CONFIG + 4 * i), i < words ? config[i] : 0);
    reg_wr(VREG(d, V_DEVF), (uint32_t)(features | F_ALWAYS));
    reg_wr(VREG(d, V_DEVF + 4), (features | F_ALWAYS) >> 32);
    reg_wr(VREG(d, V_ID), id);
}
static void devices_setup(const uint8_t *mac) {
    uint32_t c[4] = { disk_size / 512, disk_size / 512 >> 32, 0, QMAX - 2 }, m[2] = { 0, 0 };
    memcpy(m, mac, 6);
    devices_config(DISK, disk >= 0 ? 2 : 0, F(2) | F(9) | (disk_ro ? F(5) : 0), c, 4);     /* SEG_MAX, FLUSH, RO */
    devices_config(NET, net_on ? 1 : 0, F(5), m, 2);                                       /* MAC */
    devices_config(RANDOM, 4, 0, NULL, 0);
    reg_wr(VREG(DEVICES, V_ID), 0);
}
static int serve_devices(uint32_t events) {
    int any = 0;
    for (int d = 0; d < DEVICES; d++) if (events >> (8 + d) & 1) {
        if (reg_rd(VREG(d, V_RESET))) {
            memset(queues[d], 0, sizeof queues[d]);
            reg_wr(VREG(d, V_RESET), 1);
        }
        uint32_t n = reg_rd(VREG(d, V_NOTIFY));
        reg_wr(VREG(d, V_NOTIFY), n);                           /* first cleared, then served: nothing is lost */
        for (int q = 0; q < 2; q++) if (n >> q & 1) {
            int k;
            while ((k = serve_queue(d, q)) == 64) any = 1;
            any |= k;
        }
    }
    if (net_on) any |= serve_queue(NET, RX);
    return any;
}

/* ------------------------------------------------------------------ console */
static int console(void) {                                      /* 1: there was something, -2: the user leaves */
    uint8_t s[512]; size_t n = 0; uint32_t v; int any = 0, c;
    while (n < sizeof s && (v = reg_rd(CON_TX)) & 0x100) { s[n++] = v; if (!(v >> 16) || v >> 16 == 1) break; }
    if (n) { put(s, n); any = 1; }
    static int room;
    while ((c = key()) != -1) {
        if (c == -2) return -2;
        while (!room && !(room = reg_rd(CON_RX))) if (!(reg_rd(STATUS) & ON)) return any;
        reg_wr(CON_RX, c); room--; any = 1;
    }
    return any;
}
static void where(void) {
    uint32_t a = reg_rd(INSTS), c = reg_rd(CYCLES), lo = reg_rd(PC), hi = reg_rd(PCH), hz = reg_rd(HZ);
    say("  running %s, exit code %s %#x, PC %#llx, %u instructions, %u console bytes lost\r\n", reg_rd(STATUS) & ON ? "yes" : "no",
        reg_rd(STATUS) & EXITED ? "there:" : "none, last", reg_rd(EXIT), (unsigned long long)hi << 32 | lo, a, reg_rd(LOST));
    (void)c; (void)hz;
}
/* Nothing to do for a while: until the processor's interrupt, a key or a frame. If the interrupt doesn't come although there
 * is something, three times in a row, it isn't connected as expected: then as before, a look every now and then */
#define EV_ALL 0x0F03u
static void rest(void) {
    static int missed;
    if (polling) { idle(0); return; }
    if (!irqs_on) { reg_wr(IRQ_EN, EV_ALL); irqs_on = 1; }
    struct queue *u = &queues[NET][RX];
    int r = wait_event(net_on && u->ready && rd16(u->drv + 2) != u->seen, 0.05);    /* (no room for a frame: no reason to wake up) */
    if (r == 1) { missed = 0; stats.interrupts++; }
    if (r == 0 && reg_rd(EVENTS) & EV_ALL && ++missed == 3) {
        say("rv64host: the processor's interrupt doesn't arrive: polling\r\n"); r = -1;
    }
    if (r < 0) { polling = 1; reg_wr(IRQ_EN, 0); irqs_on = 0; }
}
/* Console and devices until the processor writes an exit code (returned), the user leaves (-2) or `limit` seconds pass (-3) */
static long long serve(double limit) {
    double t0 = seconds(); int quiet = 0;
    for (;;) {
        uint32_t ev = reg_rd(EVENTS);
        int c = console();
        if (c == -2) return -2;
        int any = serve_devices(ev) | c;
        if (ev & 2 && !(ev & 1)) return reg_rd(EXIT);           /* (after its last words) */
        quiet = any ? 0 : quiet + 1;
        if (quiet >= 50) rest(); else if (quiet) idle(1);
        if (limit > 0 && seconds() - t0 > limit) return -3;
    }
}

/* ------------------------------------------------------------------ commands */
static int status(void) {
    if (check_board()) return 1;
    uint32_t c = reg_rd(CFG), a = reg_rd(CYCLES); double t = seconds();
    while (seconds() - t < 0.002) idle(1);
    a = reg_rd(CYCLES) - a; t = seconds() - t;
    say("processor: %s, %s, L2 %u KiB, built for %.1f MHz, measured %.1f MHz\r\n", c & 1 ? "out-of-order" : "in-order", c & 2 ? "F and D" : "no F and D",
        c >> 16, reg_rd(HZ) / 1e6, a / t / 1e6);
    say("memory: %s\r\n", reg_rd(STATUS) & MEM_OK ? "calibrated" : "NOT calibrated");
    where();
    return 0;
}
static int test_registers(void) {
    if (check_board()) return 1;
    for (int i = 0; i < 1000; i++) {
        uint32_t v = 0x9E3779B9u * (i + 1);
        reg_wr(SCRATCH, v);
        if (reg_rd(SCRATCH) != v) return fail("register: wrote %#x, read %#x", v, reg_rd(SCRATCH));
    }
    say("registers: good (1000 values)\r\n");
    return 0;
}
static uint64_t mix(uint32_t a) { uint64_t x = (a + 1ull) * 0x9E3779B97F4A7C15ull; return x ^ x >> 29; }
static int test_memory(uint32_t mb) {                           /* 4 KiB in every MiB, through the ARM's window */
    static uint64_t w[512], r[512];
    if (check_memory() || stop_core()) return 1;
    for (int pass = 0; pass < 2; pass++)
        for (uint32_t m = 0; m < mb; m++) {
            uint32_t at = RAM + (m << 20) + (m % 251 << 12);
            for (int i = 0; i < 512; i++) w[i] = mix(at + 8 * i);
            if (!pass) { mem_wr(at, w, 4096); continue; }
            mem_rd(at, r, 4096);
            for (int i = 0; i < 512; i++)
                if (w[i] != r[i]) return fail("memory at %#x: wrote %016llx, read %016llx", at + 8 * i, (unsigned long long)w[i], (unsigned long long)r[i]);
        }
    for (int i = 0; i < 64; i++) {                              /* every size and alignment */
        uint8_t b[80]; memset(b, 0xA5, sizeof b);
        mem_wr(RAM + 0x1000, b, 80); mem_wr(RAM + 0x1000 + i % 9, "0123456789abcdef", i % 17); mem_rd(RAM + 0x1000, b, 80);
        for (int k = 0; k < 80; k++) {
            uint8_t want = k >= i % 9 && k < i % 9 + i % 17 ? "0123456789abcdef"[k - i % 9] : 0xA5;
            if (b[k] != want) return fail("memory: %d bytes at offset %d: byte %d is %#x, expected %#x", i % 17, i % 9, k, b[k], want);
        }
    }
    say("memory from the ARM: good (4 KiB in each of %u MiB)\r\n", mb);
    return 0;
}
static long long run_words(const uint32_t *p, size_t n, double limit) {
    if (check_memory() || stop_core() || load("program", RAM, p, n, RAM + 0x10000)) return -1;
    memset(queues, 0, sizeof queues);
    start_core(1);
    return serve(limit);
}
static int hello(int wait) {                                    /* wait: for the user's q. Otherwise only the line */
    if (wait) say("(type something: the processor echoes it. q ends it)\r\n");
    if (!wait) {
        if (check_memory() || stop_core() || load("program", RAM, prog_hello, sizeof prog_hello, RAM + 0x10000)) return 1;
        start_core(1);
        reg_wr(CON_RX, 'q');
        long long r = serve(5);
        say("\r\n");
        if (r != 1) { where(); return fail("the processor should have said hello and ended with 1: %lld", r); }
        say("hello: good\r\n");
        return stop_core();
    }
    long long r = run_words(prog_hello, sizeof prog_hello, 0);
    say("\r\n");
    return stop_core() || r != 1;
}
static int memtest(uint32_t mb) {
    if (check_board()) return 1;
    reg_wr(TOCORE, mb);
    say("memory from the processor, %u MiB: ", mb);
    long long r = run_words(prog_memtest, sizeof prog_memtest, 0);
    say("\r\n");
    if (r == -2) return stop_core() || 1;
    if (r != 1) { where(); stop_core(); return fail("memory: the processor found an error at %#llx", (unsigned long long)r & ~7ull); }
    say("memory from the processor: good\r\n");
    return stop_core();
}

/* How fast are copies and the interrupt? Both ways of copying, with the contents compared */
static int speed(void) {
    enum { N = 4 << 20 };
    static uint64_t w[N / 8], r[N / 8];
    if (status() || check_memory() || stop_core()) return 1;
    double t = seconds(); for (int i = 0; i < 1000; i++) reg_rd(SCRATCH);
    say("one register access: %.2f us\r\n", (seconds() - t) * 1e3);
    for (int dma = 0; dma < 2; dma++) {
        if (mem_dma(dma)) break;
        for (int warm = 0; warm < 2; warm++) {                  /* (the first copies are compared inside) */
            for (int i = 0; i < N / 8; i++) w[i] = mix(i + N * (2 * dma + warm));
            double a = seconds(); mem_wr(RAM + (1 << 20), w, N); a = seconds() - a;
            double b = seconds(); mem_rd(RAM + (1 << 20), r, N); b = seconds() - b;
            if (memcmp(w, r, N)) { mem_dma(0); return fail("what was read isn't what was written"); }
            double c = seconds(); for (int i = 0; i < 64; i++) mem_wr(RAM + (1 << 20) + 4096 * i, w + 512 * i, 4096);
            c = (seconds() - c) / 64;
            if (warm) say("%-4s 4 MiB: write %.1f MB/s, read %.1f MB/s; 4 KiB written in %.1f us\r\n", dma ? "DMA" : "ARM", N / a / 1e6, N / b / 1e6, c * 1e6);
        }
    }
    mem_dma(0);
    if (load("program", RAM, prog_hello, sizeof prog_hello, RAM + 0x10000)) return 1;
    start_core(1); reg_wr(IRQ_EN, 1);
    t = seconds(); int e = wait_event(0, 0.05);
    if (e == 2) e = wait_event(0, 0.05);                          /* (a key) */
    t = seconds() - t; reg_wr(IRQ_EN, 0);
    if (e < 0) say("interrupt: no UIO device for it, rv64host polls\r\n");
    else if (e != 1) say("interrupt: doesn't arrive (EVENTS %#x), rv64host will poll\r\n", reg_rd(EVENTS));
    else say("interrupt: arrives, %.1f us after the processor's start\r\n", t * 1e6);
    return stop_core();
}

static const char *usage =
    "rv64host status                 what is there, does it run, where is it\n"
    "rv64host test [MiB]             registers, memory from the ARM, hello, memory from the processor\n"
    "rv64host speed                  copies by the ARM and by its DMA engine, the interrupt\n"
    "rv64host hello                  a program that echoes what you type\n"
    "rv64host run FILE               any program linked for 0x8000_0000\n"
    "rv64host boot [options]         Linux\n"
    "rv64host attach [options]       console and devices of a Linux that already runs\n"
    "rv64host stop\n"
    "  --dir DIR       where firmware.bin, Image, board.dtb and disk.img are (default: .)\n"
    "  --disk FILE     disk image; --ro: never write to it; --no-disk\n"
    "  --initrd FILE   a root file system in memory\n"
    "  --net TAP       network through this TAP interface\n"
    "  --mem MiB       RAM for Linux (default 1792: all)\n"
    "  --append TEXT   kernel command line instead of the device tree's\n"
    "  --limit S       give up after so many seconds\n"
    "  --dma           big copies by the ARM's DMA engine (try `speed` first)\n"
    "  --poll          look for work all the time instead of waiting for the interrupt\n"
    "  --no-enter      attach: without pressing enter for a new prompt\n"
    "Ctrl-] leaves the console; the processor goes on until `stop`.\n";

int host_main(int argc, char **argv) {
    const char *cmd = argc > 1 ? argv[1] : "", *dir = ".", *diskname = NULL, *tap = NULL, *append = NULL, *arg = NULL, *initrd = NULL;
    uint32_t mb = RAM_MAX >> 20; double limit = 0; int no_disk = 0, dma = 0;
    char name[1024];
    for (int i = 2; i < argc; i++) {
        const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!strcmp(a, "--ro")) { disk_ro = 1; continue; }
        if (!strcmp(a, "--no-disk")) { no_disk = 1; continue; }
        if (!strcmp(a, "--no-enter")) { no_enter = 1; continue; }
        if (!strcmp(a, "--poll")) { polling = 1; continue; }
        if (!strcmp(a, "--dma")) { dma = 1; continue; }
        if (!strcmp(a, "-v")) { verbose = 1; continue; }
        if (strncmp(a, "--", 2)) { arg = a; continue; }
        if (!v) return fail("%s: what?", a);
        i++;
        if (!strcmp(a, "--dir")) dir = v;
        else if (!strcmp(a, "--disk")) diskname = v;
        else if (!strcmp(a, "--initrd")) initrd = v;
        else if (!strcmp(a, "--net")) tap = v;
        else if (!strcmp(a, "--append")) append = v;
        else if (!strcmp(a, "--mem")) mb = strtoul(v, NULL, 0);
        else if (!strcmp(a, "--limit")) limit = atof(v);
        else return fail("unknown option %s", a);
    }
    if (mb < 4 || mb > RAM_MAX >> 20) return fail("--mem: 4 to %u", RAM_MAX >> 20);

    if (!strcmp(cmd, "status")) return status();
    if (!strcmp(cmd, "stop")) return check_board() || stop_core();
    if (!strcmp(cmd, "speed")) return speed();
    if (!strcmp(cmd, "hello")) return hello(1);
    if (!strcmp(cmd, "test")) {
        if (arg) mb = strtoul(arg, NULL, 0);
        if (mb < 2 || mb > RAM_MAX >> 20) return fail("test: 2 to %u MiB", RAM_MAX >> 20);
        return status() || test_registers() || test_memory(mb) || hello(0) || memtest(mb);
    }
    if (!strcmp(cmd, "run")) {
        struct blob b;
        if (!arg || read_file(arg, &b)) return fail("run: which file?");
        if (check_memory() || stop_core() || load(arg, RAM, b.p, b.n, RAM + RAM_MAX)) return 1;
        start_core(1);
        long long r = serve(limit);
        say("\r\nexit code %lld\r\n", r); where();
        return stop_core() || r != 1;
    }
    int attach = !strcmp(cmd, "attach");
    if (!attach && strcmp(cmd, "boot")) { fputs(usage, stderr); return 2; }

    if (check_memory()) return 1;
    if (dma) mem_dma(1);                                        /* (if not: it has said why, and goes on without) */
    if (!no_disk) {
        if (diskname) snprintf(name, sizeof name, "%s", diskname); else snprintf(name, sizeof name, "%s/disk.img", dir);
        struct stat st;
        disk = open(name, disk_ro ? O_RDONLY : O_RDWR);
        if (disk < 0 || fstat(disk, &st)) return fail("%s: %s", name, strerror(errno));
        disk_size = (uint64_t)st.st_size & ~511ull;
    }
    if (tap) { if (net_open(tap)) return 1; net_on = 1; }
    static const uint8_t mac[6] = { 0x02, 0x52, 0x56, 0x36, 0x34, 0x01 };        /* (a locally administered address) */

    if (attach) {
        if (!(reg_rd(STATUS) & ON)) return fail("the processor isn't running");
        memset(queues, 0, sizeof queues);
        reg_wr(CTRL, RUN | CON_WAIT);
        if (!no_enter) reg_wr(CON_RX, '\r');
        /* requests that nobody answered meanwhile */
        serve_devices(0xFF00);
        for (int d = 0; d < DEVICES; d++) for (int q = 0; q < 2; q++) if (!(d == NET && q == RX)) serve_queue(d, q);
    }
    for (;;) {
        if (!attach) {
            struct blob fw, k, t;
            char *f[3] = { "firmware.bin", "Image", "board.dtb" }; struct blob *b[3] = { &fw, &k, &t };
            if (stop_core()) return 1;
            for (int i = 0; i < 3; i++) { snprintf(name, sizeof name, "%s/%s", dir, f[i]); if (read_file(name, b[i])) return 1; }
            uint32_t hz = reg_rd(HZ);
            if (fdt_word(&t, "cpus", "timebase-frequency", 0, hz) || fdt_word(&t, "serial", "clock-frequency", 0, hz) ||
                fdt_word(&t, "memory", "reg", 3, mb << 20) || fdt_args(&t, append)) return 1;
            uint32_t end = RAM + (mb << 20);
            if (initrd) {
                struct blob r;
                if (read_file(initrd, &r) || load("initrd", INITRD, r.p, r.n, end) || fdt_word(&t, "chosen", "linux,initrd-start", 1, INITRD) ||
                    fdt_word(&t, "chosen", "linux,initrd-end", 1, INITRD + r.n)) return 1;
                free(r.p);
            }
            if (load("start", RAM, prog_start, sizeof prog_start, FIRMWARE) || load("firmware", FIRMWARE, fw.p, fw.n, KERNEL) || load("kernel", KERNEL, k.p, k.n, DTB) ||
                load("devices", DTB, t.p, t.n, INITRD)) return 1;
            free(fw.p); free(k.p); free(t.p);
            memset(queues, 0, sizeof queues);
            devices_setup(mac);
            start_core(1);
        }
        attach = 0;
        long long r = serve(limit);
        if (verbose) say("\r\n  disk: %lu reads, %lu writes; network: %lu sent, %lu received; %lu bad requests; %lu interrupts\r\n", stats.reads, stats.writes, stats.sent, stats.received, stats.bad, stats.interrupts);
        if (r == -2) {                                          /* leave it alone, but it must not wait for us */
            reg_wr(IRQ_EN, 0); reg_wr(CTRL, RUN);
            say("\r\n(the processor goes on; its disk and network stand still until `attach`)\r\n");
            return 0;
        }
        if (disk >= 0) fdatasync(disk);
        if (r == REBOOT) { say("\r\n(restart)\r\n"); continue; }
        say("\r\n(%s)\r\n", r == 1 ? "the processor switched itself off" : r == -3 ? "time is up" : "the processor ended with an error");
        if (r != 1) { say("  exit code %lld\r\n", r); where(); }
        return stop_core() || r != 1;
    }
}

// smptest.c - what two processors can get wrong together, seen from a Linux program: smptest [scale, default 1] [only test number]
//
// Prints one line per test with numbers that don't depend on timing (linux/smptest.expected), and lines with "#" that do.
// It runs on one processor too, with the same output. Static, without floating point.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

static int cpus, scale = 1, errors;
#define CHECK(c, ...) do { if (!(c)) { __atomic_add_fetch(&errors, 1, __ATOMIC_RELAXED); printf("WRONG line %d: ", __LINE__); printf(__VA_ARGS__); puts(""); } } while (0)
#define A64 _Alignas(64)

static void pin(int cpu) {
    cpu_set_t s; CPU_ZERO(&s); CPU_SET(cpu % cpus, &s);
    if (sched_setaffinity(0, sizeof s, &s)) { perror("sched_setaffinity"); exit(1); }
    int now = sched_getcpu();
    CHECK(now == cpu % cpus, "on cpu %d instead of %d", now, cpu % cpus);
}
static uint64_t mix(uint64_t x) { x ^= x >> 31; x *= 0x9E3779B97F4A7C15u; return x ^ x >> 29; }

typedef void (*fn)(int);
struct arg { fn f; int n; };
static void* start(void* p) { struct arg a = *(struct arg*)p; pin(a.n); a.f(a.n); return 0; }
static void threads(int n, fn f) {
    pthread_t t[8]; struct arg a[8];
    for (int i = 0; i < n; i++) { a[i] = (struct arg){f, i}; if (pthread_create(&t[i], 0, start, &a[i])) { perror("pthread_create"); exit(1); } }
    for (int i = 0; i < n; i++) pthread_join(t[i], 0);
}
// (spins, but lets others run: with one processor nothing would go on otherwise)
#define WAIT(c) do { for (int k_ = 0; !(c); k_++) if (k_ > 200 || cpus == 1) sched_yield(); } while (0)

// ---- 1: atomics, LR/SC, a lock made of them, bytes of one line
static A64 uint64_t count, cas_count, swaps; static A64 uint32_t small; static A64 int lock; static A64 uint64_t plain; static A64 uint8_t bytes[32];
static uint64_t swapped[4];
static void atomics(int me) {
    for (int i = 0; i < 2000 * scale; i++) {
        __atomic_fetch_add(&count, me + 1, __ATOMIC_RELAXED);
        __atomic_fetch_add(&small, 1, __ATOMIC_ACQ_REL);
        uint64_t old = __atomic_load_n(&cas_count, __ATOMIC_RELAXED);
        while (!__atomic_compare_exchange_n(&cas_count, &old, old + 3, 1, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) ;
        swapped[me] += __atomic_exchange_n(&swaps, me * 100000 + i + 1, __ATOMIC_RELAXED);
        WAIT(!__atomic_exchange_n(&lock, 1, __ATOMIC_ACQUIRE));
        plain++;
        __atomic_store_n(&lock, 0, __ATOMIC_RELEASE);
        bytes[me * 3] += 7;                                      // (nobody else writes this byte)
        __asm__ volatile("" ::: "memory");
    }
}
static void t_atomics(void) {
    threads(4, atomics);
    uint64_t sum = swaps, want = 0; for (int i = 0; i < 4; i++) { sum += swapped[i]; for (int k = 0; k < 2000 * scale; k++) want += i * 100000 + k + 1; }
    for (int i = 0; i < 4; i++) CHECK(bytes[3 * i] == (uint8_t)(7 * 2000 * scale), "byte %d is %d", i, bytes[3 * i]);
    CHECK(sum == want, "a swapped value was lost or came twice");
    printf("1 atomics: %lu %u %lu, under a lock %lu\n", (long)count / scale, small / scale, (long)cas_count / scale, (long)plain / scale);
}

// ---- 2: message passing and store buffering with fences
static A64 uint64_t data[4], flag; static A64 uint64_t sx; static A64 uint64_t sy; static A64 uint64_t round_[2]; static uint64_t saw[2]; static int both0, stale;
static void messages(int me) {
    for (uint64_t i = 1; i <= 2000u * scale; i++) {
        if (me == 0) {
            WAIT(__atomic_load_n(&flag, __ATOMIC_ACQUIRE) == 2 * i - 2);
            for (int k = 0; k < 4; k++) data[k] = mix(i + k);
            __atomic_store_n(&flag, 2 * i - 1, __ATOMIC_RELEASE);
        } else {
            WAIT(__atomic_load_n(&flag, __ATOMIC_ACQUIRE) == 2 * i - 1);
            for (int k = 0; k < 4; k++) stale += data[k] != mix(i + k);
            __atomic_store_n(&flag, 2 * i, __ATOMIC_RELEASE);
        }
    }
}
static void meet(int me, uint64_t r) { __atomic_store_n(&round_[me], r, __ATOMIC_SEQ_CST); WAIT(__atomic_load_n(&round_[1 - me], __ATOMIC_SEQ_CST) >= r); }
static void dekker(int me) {
    uint64_t *mine = me ? &sy : &sx, *other = me ? &sx : &sy;
    for (uint64_t i = 1; i <= 2000u * scale; i++) {
        meet(me, 2 * i - 1);
        __atomic_store_n(mine, i, __ATOMIC_RELAXED);
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        saw[me] = __atomic_load_n(other, __ATOMIC_RELAXED);
        meet(me, 2 * i);
        if (!me) both0 += saw[0] < i && saw[1] < i;
    }
}
static void t_order(void) {
    threads(2, messages); threads(2, dekker);
    CHECK(!stale, "%d words older than their message", stale);
    CHECK(!both0, "%d times both missed the other's store", both0);
    printf("2 order: %d old words, %d missed stores\n", stale, both0);
}

// ---- 3: futexes: mutex, condition variable, a small queue
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t more = PTHREAD_COND_INITIALIZER, room = PTHREAD_COND_INITIALIZER;
static uint32_t queue[4]; static unsigned in, out; static uint64_t got, got_n; static int done_producers;
static void queue_user(int me) {
    const int n = 300 * scale;
    if (me < 2) {
        for (int i = 0; i < n; i++) {
            pthread_mutex_lock(&mu);
            while (in - out == 4) pthread_cond_wait(&room, &mu);
            queue[in++ % 4] = me * n + i + 1;
            pthread_cond_signal(&more);
            pthread_mutex_unlock(&mu);
        }
        pthread_mutex_lock(&mu); done_producers++; pthread_cond_broadcast(&more); pthread_mutex_unlock(&mu);
    } else
        for (;;) {
            pthread_mutex_lock(&mu);
            while (in == out && done_producers < 2) pthread_cond_wait(&more, &mu);
            if (in == out) { pthread_mutex_unlock(&mu); return; }
            got += queue[out++ % 4]; got_n++;
            pthread_cond_signal(&room);
            pthread_mutex_unlock(&mu);
        }
}
static _Atomic uint32_t ball;
static void futex(_Atomic uint32_t* a, int op, uint32_t v) { syscall(SYS_futex, a, op | 128, v, 0, 0, 0); }
static void pingpong(int me) {
    for (uint32_t i = 0; i < 500u * scale; i++) {
        uint32_t b;
        while ((b = atomic_load(&ball)) % 2 != (uint32_t)me) futex(&ball, 0, b);
        atomic_store(&ball, b + 1);
        futex(&ball, 1, 1);
    }
}
static void t_futex(void) {
    threads(4, queue_user); threads(2, pingpong);
    const uint64_t n = 600 * scale;
    CHECK(got == n * (n + 1) / 2, "sum %lu", (long)got);
    printf("3 futexes: %lu passed through the queue, ball hit %u times\n", (long)got_n / scale, ball / scale);
}

// ---- 4: processes with shared memory, pipes, copy on write
static void t_processes(void) {
    uint64_t* sh = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    enum { PAGES = 16 }; uint64_t* cow = mmap(0, PAGES * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    int bad = 0, n = 0;
    for (int r = 0; r < 10 * scale; r++) {
        int p[2]; if (pipe(p)) { perror("pipe"); exit(1); }
        for (int i = 0; i < PAGES; i++) cow[512 * i] = r * 100 + i;
        pid_t kid[3];
        fflush(stdout);
        for (int k = 0; k < 3; k++)
            if (!(kid[k] = fork())) {
                pin(k);
                int wrong = 0;
                for (int i = 0; i < PAGES; i++) { wrong += cow[512 * i] != (uint64_t)(r * 100 + i); cow[512 * i] = k; }
                for (int i = 0; i < 200; i++) __atomic_fetch_add(&sh[k % 2], 1, __ATOMIC_RELAXED);
                for (int i = 0; i < PAGES; i++) wrong += cow[512 * i] != (uint64_t)k;
                char c = wrong; if (write(p[1], &c, 1) != 1) _exit(2);
                _exit(40 + k);
            }
        for (int i = 0; i < PAGES; i++) cow[512 * i + 1] = i;            // while they copy the pages
        for (int k = 0; k < 3; k++) { char c; if (read(p[0], &c, 1) != 1 || c) bad++; }
        for (int k = 0; k < 3; k++) { int st; waitpid(kid[k], &st, 0); if (!WIFEXITED(st) || WEXITSTATUS(st) != 40 + k) bad++; n++; }
        for (int i = 0; i < PAGES; i++) if (cow[512 * i] != (uint64_t)(r * 100 + i)) bad++;
        close(p[0]); close(p[1]);
    }
    CHECK(!bad, "%d mistakes", bad);
    printf("4 processes: %d, shared counters %lu %lu\n", n / scale, (long)sh[0] / scale, (long)sh[1] / scale);
}

// ---- 5: a thread that changes the processor all the time, and takes its registers and its memory along
static uint64_t result5[3]; static long moves;
static void wander(int me) {
    uint64_t a = me, b = ~a, c = 5; uint64_t mem[32] = {0}; int last = sched_getcpu();
    for (int i = 0; i < 400 * scale; i++) {
        if (me < 2) { pin(me + i); if (sched_getcpu() != last) __atomic_fetch_add(&moves, 1, __ATOMIC_RELAXED); last = sched_getcpu(); }
        for (int k = 0; k < 40; k++) { a = mix(a + b); b += c ^ mem[k & 31]; c = c * 3 + k; mem[(k * 7) & 31] += a; }
    }
    for (int k = 0; k < 32; k++) a ^= mem[k];
    result5[me] = a ^ b ^ c;
}
static void t_migrate(void) {
    threads(3, wander);
    uint64_t was[3]; memcpy(was, result5, sizeof was);
    threads(3, wander);                                          // (the same again; the values for scale 1 are in smptest.expected)
    CHECK(!memcmp(was, result5, sizeof was), "another result the second time");
    printf("5 moving: %016lx %016lx %016lx\n", (long)result5[0], (long)result5[1], (long)result5[2]);
    printf("# %ld times to the other processor\n", moves);
}

// ---- 6: page tables changed while the other processor uses them
static uint64_t* volatile page; static _Atomic int state6, stop6; static __thread sigjmp_buf back; static long faults;
static void on_segv(int s) { (void)s; siglongjmp(back, 1); }
static long late_writes, wrong_pages;
static void tlb(int me) {
    if (me == 1) {                                               // writes all the time; when it mustn't, waits until it may again
        while (!atomic_load(&stop6)) {
            if (sigsetjmp(back, 1)) { __atomic_fetch_add(&faults, 1, __ATOMIC_RELAXED); WAIT(atomic_load(&state6) == 0 || atomic_load(&stop6)); }
            for (int i = 0; i < 50 && !atomic_load(&stop6); i++) (*(volatile uint64_t*)page)++;
            if (cpus == 1) sched_yield();
        }
        return;
    }
    for (int i = 0; i < 100 * scale; i++) {
        for (int k = 0; k < 20; k++) sched_yield();
        atomic_store(&state6, 1);
        if (mprotect(page, 4096, PROT_READ)) { perror("mprotect"); exit(1); }
        uint64_t v = *(volatile uint64_t*)page;                  // from here on nobody can write it
        for (int k = 0; k < 300; k++) if (*(volatile uint64_t*)page != v) { late_writes++; break; }
        if (mprotect(page, 4096, PROT_READ | PROT_WRITE)) { perror("mprotect"); exit(1); }
        atomic_store(&state6, 0);
    }
    atomic_store(&stop6, 1);
}
static uint64_t* volatile shown; static _Atomic uint32_t turn6;
static void remap(int me) {                                      // another page at the same address: the old one mustn't be seen any more
    for (uint32_t i = 0; i < 100u * scale; i++) {
        WAIT(atomic_load(&turn6) == 2 * i + me);
        if (me == 0) {
            uint64_t* p = mmap(shown, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | (shown ? MAP_FIXED : 0), -1, 0);
            if (p == MAP_FAILED) { perror("mmap"); exit(1); }
            p[i % 512] = i + 1; shown = p;
        } else {
            wrong_pages += shown[i % 512] != i + 1;
            if (i % 512) wrong_pages += shown[i % 512 - 1] != 0;
        }
        atomic_store(&turn6, 2 * i + me + 1);
    }
}
static void t_tlb(void) {
    page = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    struct sigaction sa = {.sa_handler = on_segv}; sigaction(SIGSEGV, &sa, 0);
    threads(2, tlb); threads(2, remap);
    signal(SIGSEGV, SIG_DFL);
    CHECK(!late_writes, "%ld pages written after mprotect", late_writes);
    CHECK(!wrong_pages, "%ld times the old page", wrong_pages);
    printf("6 page tables: %ld late writes, %ld old pages\n", late_writes, wrong_pages);
    printf("# %ld page faults on purpose\n", faults);
}

// ---- 7: code written on one processor, run on the other
static uint32_t* code7; static _Atomic uint32_t turn7; static long old_code;
static void patch(int me) {
    for (uint32_t i = 0; i < 200u * scale; i++) {
        WAIT(atomic_load(&turn7) == 2 * i + me);
        if (me == 0) {
            code7[0] = 0x00000513 | (i % 2000) << 20;            // li a0, i % 2000
            code7[1] = 0x00008067;                               // ret
            syscall(259, code7, code7 + 2, 0);                   // riscv_flush_icache, for all threads
        } else
            old_code += ((long (*)(void))code7)() != (long)(i % 2000);
        atomic_store(&turn7, 2 * i + me + 1);
    }
}
static void t_code(void) {
    code7 = mmap(0, 4096, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    threads(2, patch);
    CHECK(!old_code, "%ld calls ran old code", old_code);
    printf("7 code: %ld old instructions\n", old_code);
}

// ---- 8: signals from the other processor
static pthread_t to8[2]; static _Atomic int ready8, got8[2];
static void on_usr(int s) { (void)s; atomic_fetch_add(&got8[pthread_equal(pthread_self(), to8[1])], 1); }
static void signals(int me) {
    to8[me] = pthread_self(); atomic_fetch_add(&ready8, 1);
    WAIT(atomic_load(&ready8) == 2);
    for (int i = 0; i < 200 * scale; i++) {
        int before = i;                                          // (one at a time: a pending signal isn't counted twice)
        WAIT(atomic_load(&got8[1 - me]) >= before);
        pthread_kill(to8[1 - me], SIGUSR1);
        WAIT(atomic_load(&got8[1 - me]) > before);
    }
    atomic_fetch_add(&ready8, 1);
    WAIT(atomic_load(&ready8) == 4);
}
static void t_signals(void) {
    struct sigaction sa = {.sa_handler = on_usr, .sa_flags = SA_RESTART}; sigaction(SIGUSR1, &sa, 0);
    threads(2, signals);
    printf("8 signals: %d %d\n", got8[0] / scale, got8[1] / scale);
}

// ---- 9: new pages of code: written on one processor, run on both, also when the other was off meanwhile and has old code in its I$.
// The code comes from a file, as programs do: the kernel has to see to the I$ itself. A deleted file's page is likely to be the next one's.
static int cpu1(int on) {                                        // 1: done
    int f = open("/sys/devices/system/cpu/cpu1/online", O_WRONLY);
    if (f < 0) return 0;
    int ok = write(f, on ? "1" : "0", 1) == 1;
    close(f);
    return ok;
}
static void t_new_code(void) {
    long old = 0, offs = 0, same = 0; static uint64_t before[4000];
    const int n = 40 * scale, maps = open("/proc/self/pagemap", O_RDONLY);
    for (int i = 0; i < n; i++) {
        char name[64]; snprintf(name, sizeof name, "/tmp/smptest.%d", (int)getpid());
        const int off = i % 4 == 3;                              // every fourth time the other one is off while the code is written
        uint32_t text[1024]; for (int k = 0; k < 1022; k++) text[k] = 0x00000013;                        // nop
        text[1022] = 0x00000513 | (uint32_t)(i % 2000) << 20; text[1023] = 0x00008067;                   // li a0, i % 2000; ret
        pin(0);
        if (off && cpus > 1) { if (cpu1(0)) offs++; else if (offs) CHECK(0, "the processor doesn't go off: %s", strerror(errno)); }
        int f = open(name, O_RDWR | O_CREAT | O_TRUNC, 0700);
        if (f < 0 || write(f, text, 4096) != 4096) { perror(name); exit(1); }
        long (*run)(void) = mmap(0, 4096, PROT_READ | PROT_EXEC, MAP_PRIVATE, f, 0);
        if (run == MAP_FAILED) { perror("mmap"); exit(1); }
        if (i % 2) old += run() != i % 2000;                     // (else the other one is the first to run it)
        if (off && offs && cpus > 1) CHECK(cpu1(1), "the processor doesn't come back: %s", strerror(errno));
        pin(1);
        old += run() != i % 2000;
        uint64_t e = 0;
        if (pread(maps, &e, 8, (uintptr_t)run / 4096 * 8) == 8) { e &= (1ull << 55) - 1; for (int k = 0; e && k < i && k < 4000; k++) if (before[k % 4000] == e) { same++; break; } before[i % 4000] = e; }
        munmap((void*)run, 4096); close(f); unlink(name);
    }
    close(maps);
    CHECK(!old, "%ld calls ran old code", old);
    printf("9 new code: %ld old pages\n", old);
    printf("# processor 1 was off %ld times; %ld times a page that had been used before\n", offs, same);
}

int main(int argc, char** argv) {
    static void (*const all[])(void) = {t_atomics, t_order, t_futex, t_processes, t_migrate, t_tlb, t_code, t_signals, t_new_code};
    setvbuf(stdout, 0, _IOLBF, 0);
    cpus = sysconf(_SC_NPROCESSORS_ONLN);
    if (argc > 1) scale = atoi(argv[1]);
    const int only = argc > 2 ? atoi(argv[2]) : 0;
    printf("# smptest on %d processor(s), scale %d\n", cpus, scale);
    for (int i = 0; i < 9; i++) if (!only || only == i + 1) all[i]();
    printf("smptest: %d errors\n", errors);
    return errors != 0;
}

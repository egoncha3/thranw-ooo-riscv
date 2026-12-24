// branchbench.c - kernels whose speed depends on branch prediction
//
// Same scheme as bench.c: every kernel runs twice, the second run is measured,
// and main() records {cycles, instructions, checksum} per kernel.
//
//   lexer   : tokenizer, a switch over character classes
//   interp  : bytecode interpreter, an indirect jump per instruction
//   bsearch : binary searches with random keys (hard to predict)
//   tree    : binary-tree insert and recursive walk
//   recurse : Ackermann-like recursion, deep call / return chains
//   match   : naive string search, short inner loops that end early
//   lz      : small LZ-style compressor, hash hits and match lengths
//   calls   : many small functions, more branch sites than a small BTB holds

#include <stdint.h>

#ifndef WARM
#define WARM 1                                 // runs before the measured one
#endif

#define N_KERNELS 8
uint32_t results[N_KERNELS * 3];
__asm__(".globl results_end\n.set results_end, results + 4*3*8");

static inline uint32_t rdcycle(void)   { uint32_t v; __asm__ volatile("csrr %0, mcycle"   : "=r"(v)); return v; }
static inline uint32_t rdinstret(void) { uint32_t v; __asm__ volatile("csrr %0, minstret" : "=r"(v)); return v; }

// GCC may emit calls to these even in freestanding code
void *memset(void *d, int c, unsigned long n) { uint8_t *p = d; while (n--) *p++ = (uint8_t)c; return d; }
void *memcpy(void *d, const void *s, unsigned long n) {
    uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d;
}

static uint32_t seed;
static uint32_t rnd(void) { seed = seed * 1103515245u + 12345u; return seed >> 8; }

// ---------------------------------------------------------------- lexer
static const char text[] =
    "int main(void) { int sum = 0; for (int i = 0; i < 100; i++) { sum += i * 3; }\n"
    "  if (sum >= 0x1F4 && sum != 1234) { return sum - 42; } /* done */ else return -1; }\n"
    "static long scale(long value, long factor) { while (factor > 1) { value <<= 1; factor >>= 1; }\n"
    "  return value; } // powers of two only\n"
    "char *name = \"a string, with (some) text\"; double ratio = 3.25; int table[16] = {1, 2, 3};\n";

static uint32_t k_lexer(void) {
    uint32_t h = 0;
    for (int pass = 0; pass < 4; pass++) {
        const char *p = text;
        while (*p) {
            char c = *p;
            if (c == ' ' || c == '\n') { p++; continue; }
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_') {
                uint32_t v = 0;
                while ((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') || *p == '_' ||
                       (*p >= '0' && *p <= '9')) v = v * 31 + (uint8_t)*p++;
                h = h * 33 + v; continue;
            }
            if (c >= '0' && c <= '9') {
                uint32_t v = 0;
                while (*p >= '0' && *p <= '9') v = v * 10 + (uint32_t)(*p++ - '0');
                h ^= v; continue;
            }
            switch (c) {
            case '"': p++; while (*p != '"') { h += (uint8_t)*p; p++; } p++; break;
            case '/': if (p[1] == '/') { while (*p != '\n') p++; }
                      else if (p[1] == '*') { p += 2; while (!(p[0] == '*' && p[1] == '/')) p++; p += 2; }
                      else p++;
                      break;
            case '=': case '<': case '>': case '!': case '+': case '-': case '&':
                      if (p[1] == '=' || p[1] == c) { h = h * 7 + 2; p += 2; } else { h = h * 7 + 1; p++; }
                      break;
            case '(': case '{': case '[': h += 0x100; p++; break;
            case ')': case '}': case ']': h -= 0x101; p++; break;
            default:  h ^= (uint8_t)c; p++;
            }
        }
    }
    return h;
}

// ---------------------------------------------------------------- interp
enum { PUSH, ADD, MUL, DUP, SWAP, DEC, JNZ, POPR, GETR, XOR, HALT };
static const uint8_t prog[] = {
    PUSH, 0, POPR, 0, PUSH, 200,                       // r0 = 0, counter
    DUP, DUP, MUL, GETR, 0, ADD, POPR, 0,              // r0 += n * n
    DUP, PUSH, 5, XOR, GETR, 0, ADD, POPR, 0,          // r0 += n ^ 5
    DEC, DUP, JNZ, 6, HALT };

static uint32_t __attribute__((noinline)) k_interp(void) {
    static const void *const op[] = { &&push, &&add, &&mul, &&dup, &&swap, &&dec, &&jnz, &&popr, &&getr, &&xor, &&halt };
    uint32_t st[16], r[4] = {0};
    int sp = 0, pc = 0;
    #define NEXT goto *op[prog[pc++]]
    NEXT;
push: st[sp++] = prog[pc++]; NEXT;
add:  sp--; st[sp - 1] += st[sp]; NEXT;
mul:  sp--; st[sp - 1] *= st[sp]; NEXT;
dup:  st[sp] = st[sp - 1]; sp++; NEXT;
swap: { uint32_t t = st[sp - 1]; st[sp - 1] = st[sp - 2]; st[sp - 2] = t; } NEXT;
dec:  st[sp - 1]--; NEXT;
jnz:  if (st[--sp]) pc = prog[pc]; else pc++; NEXT;
popr: r[prog[pc++]] = st[--sp]; NEXT;
getr: st[sp++] = r[prog[pc++]]; NEXT;
xor:  sp--; st[sp - 1] ^= st[sp]; NEXT;
halt: return r[0];
}

// ---------------------------------------------------------------- bsearch
#define NKEYS 256
static uint32_t keys[NKEYS];
static uint32_t k_bsearch(void) {
    uint32_t v = 0, h = 0;
    seed = 99;
    for (int i = 0; i < NKEYS; i++) { v += 1 + (rnd() & 15); keys[i] = v; }
    for (int n = 0; n < 400; n++) {
        uint32_t want = rnd() % v;
        int lo = 0, hi = NKEYS - 1;
        while (lo <= hi) {
            int m = (lo + hi) >> 1;
            if (keys[m] == want) { h += (uint32_t)m; break; }
            if (keys[m] < want) lo = m + 1; else hi = m - 1;
        }
        h = h * 3 + (uint32_t)lo;
    }
    return h;
}

// ---------------------------------------------------------------- tree
#define NNODES 200
static struct node { struct node *l, *r; uint32_t key; } nodes[NNODES];
static uint32_t __attribute__((noinline)) walk(const struct node *n, uint32_t h) {
    if (!n) return h;
    h = walk(n->l, h);
    h = h * 31 + n->key;
    return walk(n->r, h);
}
static uint32_t k_tree(void) {
    struct node *root = 0;
    seed = 7;
    for (int i = 0; i < NNODES; i++) {
        struct node *n = &nodes[i], **at = &root;
        n->l = n->r = 0; n->key = rnd() & 0xFFFF;
        while (*at) at = (n->key < (*at)->key) ? &(*at)->l : &(*at)->r;
        *at = n;
    }
    return walk(root, 1) ^ walk(root, 2);
}

// ---------------------------------------------------------------- recurse
static uint32_t __attribute__((noinline)) fib(uint32_t n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
static uint32_t __attribute__((noinline)) hanoi(int n, int a, int b, int c) {
    if (n == 0) return 0;
    uint32_t x = hanoi(n - 1, a, c, b);
    x = x * 3 + (uint32_t)(a * 4 + b);
    return x + hanoi(n - 1, c, b, a);
}
static uint32_t k_recurse(void) { return fib(13) * 1000003u + hanoi(8, 0, 1, 2); }

// ---------------------------------------------------------------- match
static uint32_t k_match(void) {
    static const char *const pat[] = { "return", "factor", "sum", "/* done */", "table[", "while (f", "zzz", "in" };
    uint32_t h = 0;
    for (int k = 0; k < 8; k++)
        for (int i = 0; text[i]; i++) {
            int j = 0;
            while (pat[k][j] && text[i + j] == pat[k][j]) j++;
            if (!pat[k][j]) h = h * 31 + (uint32_t)i;
        }
    return h;
}

// ---------------------------------------------------------------- lz
static uint8_t  lzin[1024], lzout[1400];
static uint16_t lzhash[256];
static uint32_t k_lz(void) {
    seed = 3;
    for (int i = 0; i < 1024; i++) {
        uint32_t r = rnd();
        lzin[i] = (i > 64 && (r & 7)) ? lzin[i - 1 - (int)((r >> 5) & 31) * ((r >> 12) & 1)]
                                      : (uint8_t)text[(r >> 4) % (sizeof text - 1)];
    }
    memset(lzhash, 0, sizeof lzhash);
    int o = 0, i = 0;
    while (i < 1024 - 4) {
        uint32_t w = lzin[i] | (uint32_t)lzin[i + 1] << 8 | (uint32_t)lzin[i + 2] << 16;
        uint32_t x = (w * 2654435761u) >> 24;
        int m = lzhash[x];
        lzhash[x] = (uint16_t)i;
        int len = 0;
        if (m < i) while (len < 18 && i + len < 1024 && lzin[m + len] == lzin[i + len]) len++;
        if (len >= 3) { lzout[o++] = (uint8_t)(0x80 | len); lzout[o++] = (uint8_t)(i - m); i += len; }
        else          { lzout[o++] = lzin[i++] & 0x7F; }
    }
    uint32_t h = (uint32_t)o;
    for (int k = 0; k < o; k++) h = h * 33 ^ lzout[k];
    return h;
}

// ---------------------------------------------------------------- calls
#define F(n) static uint32_t __attribute__((noinline)) f##n(uint32_t x) { \
    if (x & (1u << (n % 13))) x += n; else x ^= n * 5u;                    \
    for (int i = 0; i < (n & 3); i++) x = x * 9 + 1;                       \
    return (x & 64) ? x - n : x + 3; }
F(0) F(1) F(2) F(3) F(4) F(5) F(6) F(7) F(8) F(9) F(10) F(11) F(12) F(13) F(14) F(15)
F(16) F(17) F(18) F(19) F(20) F(21) F(22) F(23) F(24) F(25) F(26) F(27) F(28) F(29) F(30) F(31)
static uint32_t k_calls(void) {
    uint32_t x = 1;
    for (int i = 0; i < 24; i++) {
        #define C(n) x = f##n(x);
        C(0) C(1) C(2) C(3) C(4) C(5) C(6) C(7) C(8) C(9) C(10) C(11) C(12) C(13) C(14) C(15)
        C(16) C(17) C(18) C(19) C(20) C(21) C(22) C(23) C(24) C(25) C(26) C(27) C(28) C(29) C(30) C(31)
    }
    return x;
}

// ---------------------------------------------------------------- driver
typedef uint32_t (*kernel_t)(void);

int main(void) {
    static const kernel_t ks[N_KERNELS] = { k_lexer, k_interp, k_bsearch, k_tree, k_recurse, k_match, k_lz, k_calls };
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

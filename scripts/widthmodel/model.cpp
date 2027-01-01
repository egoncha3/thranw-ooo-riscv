// Trace-driven timing model of the out-of-order core: what would more width bring?
//
//     g++ -O2 -march=native -std=c++17 -o build/widthmodel scripts/widthmodel/model.cpp
//     build/widthmodel TRACE KEY=VALUE ...       (traces: trace.sh)
//
// Without options it is the core in rtl/ (P below has every key). It runs cycle by cycle over the correct
// path only: a mispredict (from the trace) stops fetch until the branch has been resolved. Caches, TLBs and
// memory are modelled from the addresses. Left out: wrong-path fetches and loads, loads that read too early
// (they wait here for the stores that they depend on), rename and register-file ports.
#include <algorithm>
#include <cstring>
#include <deque>
#include <map>
#include <vector>
#include "itrace.h"
using namespace std;
typedef uint64_t u64; typedef uint32_t u32;

static map<string, int> P = {
    {"fb", 16},       // bytes per fetch, an aligned block
    {"pb", 24},       // parcel buffer
    {"dw", 3}, {"cw", 3}, {"alu", 3}, {"br", 1},        // dispatch, commit, ALU ports, ports that take branches
    {"cfd", 1},       // branches and jumps dispatched per cycle
    {"ld", 1},        // memory ports (AGU + lookup); the first alone takes atomics, devices and walks
    {"ld2", 0},       // what the second one takes: 0 everything, 1 store addresses only, 2 loads only
    {"bank", 0},      // banks of the D$ (0: two full read ports), by address bit 3 up; two loads of one bank: the younger waits
    {"sd", 1},        // store-data ports
    {"steer", 0},     // 1: every ALU operation gets its port at dispatch, the one with the fewest waiting
    {"rob", 32}, {"iq", 16}, {"sq", 16}, {"rck", 8}, {"lmq", 8}, {"mshr", 4}, {"ck", 32},
    {"redir", 2},     // cycles from a branch's EX to the first fetch of the right path
    {"fe", 2},        // cycles from fetch to dispatch
    {"ldlat", 2},     // load hit: select to select
    {"ldfast", 0},    // loads a cycle faster: 1 those with sp, gp or tp as base, 2 those whose base was there a cycle before they could go
    {"fwd0", 0},      // 1: loads that take all their data from a waiting store have it at once (as if renamed)
    {"brd", 2},       // a branch can commit so long after its issue
    {"wl", 1},        // 1: lines that four stores overwrite one after the other aren't read
    {"rr", 0},        // extra cycles between select and EX (register-read stage)
    {"fuse", 0},      // neighbours that run as one, a sum of: 1 lui/auipc + addi, 2 ... + load, 4 slli + srli, 8 slli + add, 16 add/addi + load,
                      // 32 slt + branch, 64 two ld and 128 two sd of one 16-byte block, 256, 512 the same for smaller sizes,
                      // 1024 other ALU operation + beqz/bnez, 2048 two ALU operations, the second overwriting the first
    {"cheap", 0},     // pairs for existing hardware, a sum of: 1 lui/auipc + addi, 2 slli by 1..3 + add, 4 slli + srli by 32, 8 shift + andi, 16 andi + beqz/bnez
    {"sq2", 0},       // 1: a pair of stores takes two store-queue entries and sends its data in two cycles
    {"l2", 0},        // second-level cache, KiB
    {"l2lat", 7}, {"mem", 3}, {"pf", 4}, {"perfd", 0}, {"perfi", 0}, {"perfb", 0},
    {"skip", 0}, {"n", 0}, {"prof", 0}, {"tlb", 1},
    {"tlb2", 128},    // second-level TLB, entries (0: none)
    {"ickb", 16}, {"icw", 4}, {"dckb", 16}, {"dcw", 4},      // first-level caches: KiB, ways
    {"mve", 0},       // 1: register copies and "li 0" take no issue-queue entry and no time; 2: any "li" too
    {"csrr", 0},      // 1: CSR reads run like ALU operations, 2: writes too (not satp)
    {"fnc", 0},       // 1: FENCE costs nothing, 2: atomics don't wait to be the oldest either
    {"sred", 0},      // 1: SFENCE.VMA, FENCE.I, xRET: fetch goes on without waiting for them
    {"dpf", 4}, {"ijp", 1}};    // stride prefetcher, steps ahead; I$ prefetches jump targets


enum { ALU, BR, MUL, DIV, FP, FDIV, LD, ST, AMO, SYS };
struct Op { uint8_t cls = ALU, rd = 0, s1 = 0, s2 = 0, s3 = 0, size = 0, f = 0; int32_t imm = 0; };   // f: for fusion
enum { U_LUI = 1, U_AUIPC, U_ADDI, U_SLLI, U_SRLI, U_ADD, U_SLT, U_BZ, U_ADDIW };

static Op decode(u32 i) {
    Op o; auto b = [&](int hi, int lo) { return i >> lo & ((1u << (hi - lo + 1)) - 1); };
    if ((i & 3) == 3) {
        u32 op = i & 0x7f, rd = b(11, 7), r1 = b(19, 15), r2 = b(24, 20), f3 = b(14, 12), f7 = b(31, 25);
        switch (op) {
        case 0x37: o.rd = rd; o.f = U_LUI; break;
        case 0x17: o.rd = rd; o.f = U_AUIPC; break;
        case 0x6f: o.cls = BR; o.rd = rd; break;
        case 0x67: o.cls = BR; o.rd = rd; o.s1 = r1; break;
        case 0x63: o.cls = BR; o.s1 = r1; o.s2 = r2; if (!r2 && f3 < 2) o.f = U_BZ; break;
        case 0x03: o.cls = LD; o.rd = rd; o.s1 = r1; o.size = 1 << (f3 & 3); o.imm = int32_t(i) >> 20; break;
        case 0x07: o.cls = LD; o.rd = rd + 32; o.s1 = r1; o.size = 1 << (f3 & 3); o.imm = int32_t(i) >> 20; break;
        case 0x23: o.cls = ST; o.s1 = r1; o.s2 = r2; o.size = 1 << (f3 & 3); break;
        case 0x27: o.cls = ST; o.s1 = r1; o.s2 = r2 + 32; o.size = 1 << (f3 & 3); break;
        case 0x13: case 0x1b: o.rd = rd; o.s1 = r1;
            o.f = f3 == 0 ? (op == 0x13 ? U_ADDI : U_ADDIW) : f3 == 1 && f7 < 2 ? U_SLLI : f3 == 5 && f7 < 2 ? U_SRLI : f3 == 2 || f3 == 3 ? U_SLT : 0; break;
        case 0x33: case 0x3b: o.rd = rd; o.s1 = r1; o.s2 = r2;
            if (f7 == 1) o.cls = f3 & 4 ? DIV : MUL; else o.f = (f3 == 0 && f7 == 0) ? U_ADD : (f3 == 2 || f3 == 3) ? U_SLT : 0; break;
        case 0x2f: o.cls = AMO; o.rd = rd; o.s1 = r1; o.s2 = r2; o.size = 1 << (f3 & 3); break;
        case 0x0f: o.cls = f3 == 1 ? SYS : AMO; o.size = 0; if (f3 == 2) o.s1 = r1; break;
        case 0x73: o.cls = SYS; o.rd = rd; if (f3 && f3 < 4) o.s1 = r1; break;
        case 0x43: case 0x47: case 0x4b: case 0x4f: o.cls = FP; o.rd = rd + 32; o.s1 = r1 + 32; o.s2 = r2 + 32; o.s3 = b(31, 27) + 32; break;
        case 0x53: { u32 k = f7 >> 2; o.cls = (k == 3 || k == 11) ? FDIV : FP; o.size = f7 & 1 ? 8 : 4;
            o.rd = (k == 20 || k == 24 || k == 28) ? rd : rd + 32; o.s1 = (k == 26 || k == 30) ? r1 : r1 + 32;
            if (k < 8 || k == 20) o.s2 = r2 + 32; } break;
        }
        return o;
    }
    u32 q = i & 3, f3 = i >> 13, rd = b(11, 7), r2 = b(6, 2), p1 = 8 + b(9, 7), p2 = 8 + b(4, 2);
    if (q == 0) switch (f3) {
        case 0: o.rd = p2; o.s1 = 2; o.f = U_ADDI; break;
        case 1: case 3: o.cls = LD; o.rd = p2 + (f3 == 1 ? 32 : 0); o.s1 = p1; o.size = 8; break;
        case 2: o.cls = LD; o.rd = p2; o.s1 = p1; o.size = 4; break;
        case 5: case 7: o.cls = ST; o.s2 = p2 + (f3 == 5 ? 32 : 0); o.s1 = p1; o.size = 8; break;
        case 6: o.cls = ST; o.s2 = p2; o.s1 = p1; o.size = 4; break;
    } else if (q == 1) switch (f3) {
        case 0: o.rd = o.s1 = rd; o.f = U_ADDI; break;
        case 1: o.rd = o.s1 = rd; o.f = U_ADDIW; break;
        case 2: o.rd = rd; break;
        case 3: o.rd = rd; if (rd == 2) o.s1 = 2; else o.f = U_LUI; break;
        case 4: o.rd = o.s1 = p1; if (b(11, 10) == 3) o.s2 = p2; else if (b(11, 10) == 0) o.f = U_SRLI; break;
        case 5: o.cls = BR; break;
        default: o.cls = BR; o.s1 = p1; o.f = U_BZ;
    } else switch (f3) {
        case 0: o.rd = o.s1 = rd; o.f = U_SLLI; break;
        case 1: case 3: o.cls = LD; o.rd = rd + (f3 == 1 ? 32 : 0); o.s1 = 2; o.size = 8; break;
        case 2: o.cls = LD; o.rd = rd; o.s1 = 2; o.size = 4; break;
        case 4: if (!r2) { if (!rd) o.cls = SYS; else { o.cls = BR; o.s1 = rd; o.rd = b(12, 12); } }
                else { o.rd = rd; o.s2 = r2; if (b(12, 12)) { o.s1 = rd; o.f = U_ADD; } } break;
        case 5: case 7: o.cls = ST; o.s2 = r2 + (f3 == 5 ? 32 : 0); o.s1 = 2; o.size = 8; break;
        case 6: o.cls = ST; o.s2 = r2; o.s1 = 2; o.size = 4; break;
    }
    return o;
}

// Set-associative cache, tree pseudo-LRU for 4 ways, LRU otherwise the same
struct Cache {
    int sets, ways; vector<u64> tag; vector<char> dirty; vector<u32> t; vector<u32> use; u32 now = 0;
    Cache(int kb, int w) : sets(max(1, kb * 32 / w)), ways(w), tag(sets * w, ~0ull), dirty(sets * w), use(sets * w) {}
    int find(u64 l) { int s = l % sets; for (int w = 0; w < ways; w++) if (tag[s * ways + w] == l) return s * ways + w; return -1; }
    void touch(int i) { use[i] = ++now; }
    u64 fill(u64 l, bool& dty) {                                        // returns the line that leaves
        int s = l % sets, v = s * ways;
        for (int w = 0; w < ways; w++) if (use[s * ways + w] < use[v]) v = s * ways + w;
        u64 o = tag[v]; dty = dirty[v] && o != ~0ull; tag[v] = l; dirty[v] = 0; use[v] = ++now; return o;
    }
};
struct Tlb { u64 v[8]; u32 u[8]; u32 n = 0; Tlb() { clear(); }
    void clear() { for (int i = 0; i < 8; i++) v[i] = ~0ull, u[i] = 0; }
    bool look(u64 p) { for (int i = 0; i < 8; i++) if (v[i] == p) { u[i] = ++n; return true; } return false; }
    void fill(u64 p) { int k = 0; for (int i = 1; i < 8; i++) if (u[i] < u[k]) k = i; v[k] = p; u[k] = ++n; } };

struct Tlb2 { vector<u64> v; vector<u32> u; u32 n = 0; int sets; Tlb2(int e) : v(max(e, 4), ~0ull), u(max(e, 4)), sets(max(e, 4) / 4) {}
    bool look(u64 p) { int s = (p ^ p >> 7) % sets * 4; for (int i = s; i < s + 4; i++) if (v[i] == p) { u[i] = ++n; return true; } return false; }
    void fill(u64 p) { int s = (p ^ p >> 7) % sets * 4, k = s; for (int i = s; i < s + 4; i++) if (u[i] < u[k]) k = i; v[k] = p; u[k] = ++n; } };
// Loads that walk in equal steps, by PC (rtl/rv64_dpf.sv)
struct Stride { struct S { u64 pc = 0, last = 0; int64_t step = 0; int n = 0; } t[64];
    int64_t see(u64 pc, u64 a) { S& s = t[(pc >> 1 ^ pc >> 7) & 63]; if (s.pc != pc) { s = S(); s.pc = pc; s.last = a; return 0; }
        int64_t d = a - s.last; s.last = a; if (d && d == s.step) s.n = min(s.n + 1, 3); else { s.step = d; s.n = 0; } return s.n >= 2 ? s.step : 0; } };

// Memory below the first-level caches: when does a line's first doubleword come?
struct Mem {
    Cache l2; bool has; int lat, mem, pf; u64 bus = 0, dram = 0, nx = 0; map<u64, u64> flight; u64 miss = 0, acc = 0;
    Mem() : l2(P["l2"] ? P["l2"] : 1, 4), has(P["l2"]), lat(P["l2lat"]), mem(P["mem"]), pf(P["pf"]) {}
    u64 dramread(u64 t) { u64 s = max(t + mem, dram); dram = s + 4; return s; }                       // whole bursts, one after the other
    void prefetch(u64 l, u64 t) { if ((l & 127) == 0) return; if (l2.find(l) >= 0) return;
        bool d; u64 o = l2.fill(l, d); (void)o; flight[l] = dramread(t); }
    u64 read(u64 l, u64 t) {
        acc++;
        if (!has) { miss++; u64 r = dramread(t + 1); return r; }
        nx = max(nx + 4, t); t = nx;                                    // an operation every 4 cycles
        int i = l2.find(l); u64 r;
        if (i >= 0) { l2.touch(i); r = t + lat - 3; auto f = flight.find(l);
            if (f != flight.end()) { if (f->second + 2 > r) r = f->second + 2; flight.erase(f); for (int k = pf; k; k = 0) prefetch(l + k, t); }
        } else { miss++; bool d; l2.fill(l, d); r = dramread(t + 2) + 2; for (int k = 1; k <= pf; k++) prefetch(l + k, t + 2); }
        r = max(r, bus); bus = r + 4; return r;
    }
    void write(u64 l, u64 t) { if (!has) return; nx = max(nx + 4, t); int i = l2.find(l); bool d; if (i < 0) l2.fill(l, d); else l2.touch(i); }
};

struct E { u64 seq; Op o; u64 ea, done, s1, s2, s3; u64 s2b = 0, disp = 0; bool issued, sdone, miss, two; u64 addr_at, data_at; int nin; u32 ckg; bool stage; int port; u64 leave; uint8_t second; };

int main(int argc, char** argv) {
    if (argc < 2) return 1;
    for (int i = 2; i < argc; i++) { char* e = strchr(argv[i], '='); if (!e || !P.count(string(argv[i], e))) { fprintf(stderr, "? %s\n", argv[i]); return 1; } P[string(argv[i], e)] = atoi(e + 1); }
    FILE* f = fopen(argv[1], "rb"); if (!f) { perror(argv[1]); return 1; }
    fseek(f, 0, SEEK_END); size_t N = ftell(f) / sizeof(IRec); size_t skip = P["skip"]; N -= skip; if (P["n"] && size_t(P["n"]) < N) N = P["n"];
    fseek(f, skip * sizeof(IRec), SEEK_SET); vector<IRec> T(N + 1); if (fread(T.data(), sizeof(IRec), N, f) != N) return 1; fclose(f); T[N] = T[N - 1];
    u64 rtl = 0; for (size_t i = 0; i < N; i++) rtl += T[i].flags & 0xffff;

    const int FB = P["fb"], PB = P["pb"], DW = P["dw"], CW = P["cw"], NALU = P["alu"], NBR = P["br"], NLD = P["ld"], NSD = P["sd"], ROB = P["rob"],
        IQ = P["iq"], SQ = P["sq"], RCK = P["rck"], LMQ = P["lmq"], MSHR = P["mshr"], CK = P["ck"], REDIR = P["redir"], FE = P["fe"],
        LDF = P["ldfast"], FWD0 = P["fwd0"], BRD = P["brd"], WL = P["wl"], SQ2 = P["sq2"], CHEAP = P["cheap"], STEER = P["steer"], LDL = P["ldlat"], RR = P["rr"], FUSE = P["fuse"], CFD = P["cfd"], TLBW = P["tlb"];
    const bool PD = P["perfd"], PI = P["perfi"], PBR = P["perfb"];
    Mem mem; Cache ic(P["ickb"], P["icw"]), dc(P["dckb"], P["dcw"]); Tlb itlb, dtlb;
    struct Fl { u64 line, at; bool dirty; }; vector<Fl> dm, im;                 // misses in flight: first doubleword comes at `at`
    u64 salt = 0;
    auto line = [&](u64 a) { return (a >> 63 ? a : a ^ salt) >> 5; };
    auto page = [&](u64 a) { return a >> 63 ? a >> 21 | 1ull << 60 : (a >= 0x80000000 && a < 0xA0000000) ? 0 : a >> 12 ^ salt; };

    // rename: the entry (sequence number) that writes each register; when its value can be selected on
    u64 wr[64]; memset(wr, 0, sizeof wr);
    const u64 RING = 512; vector<E> R(RING); vector<u64> rdy(RING, 0);         // by seq % RING: select time from which dependents may go
    auto ready = [&](u64 s, u64 head, u64 now) { return s == 0 || s <= head || rdy[s % RING] <= now; };
    u64 head = 1, tail = 1;                        // seq of the oldest, of the next one (0: none)
    struct Q { size_t i; u64 at; u32 g; };         // fetched instructions
    deque<Q> fq; int fparc = 0;
    size_t fi = 0; u64 now = 0, fstall = 0; bool fwait = false; u64 fwaitseq = 0; bool fwtrap = false;
    u32 grp = 0; deque<pair<u32, u64>> dummy; int half = 0; bool crossed = false;
    int sdlate = 0; vector<u64> sq;                                 // stores, oldest first (seq), until written
    u64 sqcom = 0; int iqn = 0, rckn = 0; vector<u64> lm_free, rck_free; u64 divb = 0, fdivb = 0, wbport = 0; vector<u64> agbusy(NLD, 0);
    int portn[8] = {0}, rot = 0; u64 committed = 0; u32 relg = 0; bool sysv = false; u64 sysdone = 0;
    u64 pr[12] = {0}; u64 imiss = 0, dmiss = 0, msp = 0, fused = 0, kinds[12] = {0}, itw = 0, dtw = 0;
    vector<Op> D(N + 1); for (size_t i = 0; i < N; i++) D[i] = decode(T[i].inst); D[N] = Op();
    const int MVE = P["mve"], CSRR = P["csrr"], FNC = P["fnc"], SRED = P["sred"]; vector<char> mv(MVE ? N + 1 : 0, 0); u64 cnt[6] = {0};
    for (size_t i = 0; i < N; i++) { u32 x = T[i].inst, f3 = x >> 12 & 7; Op& o = D[i];
        if ((x & 0x7f) == 0x73 && f3) { cnt[0]++; bool ro = (f3 & 2) && !(x >> 15 & 31); cnt[1] += ro; if ((CSRR && ro) || (CSRR > 1 && x >> 20 != 0x180)) o.cls = ALU; }
        if ((x & 0x7f) == 0x0f && f3 == 0) { cnt[2]++; if (FNC) o = Op(); }
        if (o.cls == AMO) { cnt[3]++; if (FNC > 1) o.cls = LD; }
        if (o.cls == SYS) cnt[4]++;
        if (MVE && o.cls == ALU && o.rd) {
            bool c16 = (x & 3) != 3; int q = x & 3, cf = x >> 13 & 7;
            bool copy = c16 ? q == 2 && cf == 4 && !o.s1 : (x & 0x7f) == 0x13 && f3 == 0 && !(x >> 20) && o.s1;
            bool li = c16 ? q == 1 && cf == 2 : (x & 0x7f) == 0x13 && f3 == 0 && !o.s1;
            bool z = li && (c16 ? !(x >> 2 & 31) && !(x >> 12 & 1) : !(x >> 20));
            if (copy || z || (li && MVE > 1)) { mv[i] = copy ? 1 : 2; cnt[5]++; } } }
    u64 lastnow = 0, lastc = 0; u64 pfline = ~0ull; int pfn = 9;
    auto len = [&](size_t i) { return (T[i].inst & 3) == 3 ? 2 : 1; };
    struct SW { u64 line; u64 at; };
    vector<u64> stq_data(RING, 0);
    Tlb2 tlb2(P["tlb2"]); const bool T2 = P["tlb2"]; const int LD2 = P["ld2"], BANK = P["bank"], DPF = P["dpf"], IJP = P["ijp"]; Stride str; vector<u64> pcs(RING, 0);
    map<u64, u64> jt; vector<u64> hold(RING, 0); u64 lastl = 0; u64 confl = 0, two2 = 0, dpfn = 0; deque<u64> dq;

    while (committed + 4 < N) {          // (the last one may straddle into a block that never comes)
        now++;
        if (committed != lastc) { lastc = committed; lastnow = now; } else if (now - lastnow > 100000) { E& e = R[head % RING];
            fprintf(stderr, "stuck at %llu (cycle %llu): in flight %d, queue %d, checkpoints %d, fetched %zu, fetch waits %d trap %d for %llu, oldest %llu class %d issued %d, sq %zu/%llu lmq %zu misses %zu; fstall %lld parcels %d groups %u, fetch misses %zu, pc %llx\n", (unsigned long long)committed,
                (unsigned long long)now, int(tail - head), iqn, rckn, fq.size(), fwait, fwtrap, (unsigned long long)fwaitseq, (unsigned long long)head, e.o.cls, e.issued, sq.size(), (unsigned long long)sqcom, lm_free.size(), dm.size(), (long long)fstall, fparc, grp - relg, im.size(), (unsigned long long)T[fi].pc); return 1; }
        // ---- refills arrive
        for (size_t k = 0; k < dm.size();) if (dm[k].at + 3 <= now) { dm[k] = dm.back(); dm.pop_back(); } else k++;
        for (size_t k = 0; k < im.size();) if (im[k].at + 3 <= now) { im[k] = im.back(); im.pop_back(); } else k++;
        for (size_t k = 0; k < lm_free.size();) if (lm_free[k] <= now) { lm_free[k] = lm_free.back(); lm_free.pop_back(); } else k++;
        for (size_t k = 0; k < rck_free.size();) if (rck_free[k] <= now) { rck_free[k] = rck_free.back(); rck_free.pop_back(); rckn--; } else k++;
        auto dget = [&](u64 l, bool st, u64& at) -> int {                       // 1 hit, 2 miss (data at `at`), 0 no room
            int i = dc.find(l);
            if (PD) return 1;
            for (auto& m : dm) if (m.line == l) { at = m.at; if (st) return 0; return 2; }
            if (i >= 0) { dc.touch(i); if (st) dc.dirty[i] = 1; return 1; }
            if ((int)dm.size() >= MSHR) return 0;
            bool d; u64 o = dc.fill(l, d); if (d) mem.write(o, now); at = mem.read(l, now + 1) + 1; dm.push_back({l, at, false}); dmiss++; return 2;
        };
        // ---- commit
        for (int c = 0; c < CW && head < tail; c++) {
            E& e = R[head % RING]; if (!e.issued || e.done >= now) break;
            if (e.o.cls == ST) sqcom += SQ2 && e.o.size == 16 ? 2 : 1;
            if (e.stage) { e.stage = false; iqn--; }
            committed += e.nin; relg = e.ckg; head++;
            if (e.o.cls == SYS) break;
        }
        // ---- the store at the head of the queue is written; refills start early for those behind
        if (sqcom) {
            u64 at; E& e = R[sq[0] % RING];
            if ((e.ea >> 28 & 0xf) >= 0xE && e.ea < 0x100000000ull) { sq.erase(sq.begin()); sqcom--; }
            else if (WL && sqcom >= 4 && !(e.ea & 31) && dc.find(line(e.ea)) < 0 && [&] { for (auto& m : dm) if (m.line == line(e.ea)) return false;
                     for (int k = 0; k < 4; k++) { E& t = R[sq[k] % RING]; if (t.o.size != 8 || t.ea != e.ea + 8 * k) return false; } return true; }()) {
                bool d; u64 o = dc.fill(line(e.ea), d); if (d) mem.write(o, now); dc.dirty[dc.find(line(e.ea))] = 1; sq.erase(sq.begin()); sqcom--; }
            else if (dget(line(e.ea), true, at) == 1) { sq.erase(sq.begin()); sqcom--; }
            else for (u64 k = 1; k < sqcom; k++) { u64 l = line(R[sq[k] % RING].ea); if (WL && k + 3 < sq.size() && !(R[sq[k] % RING].ea & 31) && R[sq[k] % RING].o.size == 8 && R[sq[k + 3] % RING].ea == R[sq[k] % RING].ea + 24) { k += 3; continue; } bool have = dc.find(l) >= 0; if (!have) { if ((int)dm.size() < MSHR) dget(l, false, at); break; } }
        }
        // ---- issue
        // (one prefetch per cycle, if a refill is free)
        if (!dq.empty() && (int)dm.size() < MSHR - 1) { u64 l = dq.front(); dq.pop_front(); bool have = dc.find(l) >= 0; u64 at; if (!have) { u64 k = dmiss; dget(l, false, at); dpfn += dmiss - k; dmiss = k; } }
        u32 banks = 0; int nl = 0;
        int alu = 0, own = 0, usedp = 0, sdn = sdlate, ldn = 0, a0 = 0; bool seen_amo = false; sdlate = 0;
        for (int pass = 0; pass < 2; pass++)            // branches, MUL, FP choose first; ALU operations take the ports left
        for (u64 s = head; s < tail; s++) {
            E& e = R[s % RING];
            bool p0 = e.o.cls >= BR && e.o.cls <= FDIV;
            if (pass == 1 && p0) continue;
            if (e.stage && e.leave <= now) { e.stage = false; iqn--; }
            if (pass == 0 && !p0) continue;
            if (e.o.cls == ST && !e.sdone && e.s2 != ~0ull && sdn < NSD && ready(e.s2, head - 1, now) && ready(e.s2b, head - 1, now)) {
                const bool l2 = SQ2 && e.o.size == 16; sdlate += l2;
                e.sdone = true; sdn++; e.data_at = now + 2 + RR + l2; if (e.addr_at) { e.done = max(e.addr_at, e.data_at) - 1; e.issued = true; e.leave = now + 1; e.stage = true; }
                }
            if (e.issued) continue;
            if (e.o.cls == SYS) { if (s == head && now > e.done) { e.issued = true; e.done = now + 1; rdy[s % RING] = now + 2; sysdone = now + 2; } continue; }
            bool r = ready(e.s1, head - 1, now) && ready(e.s3, head - 1, now) && (e.o.cls == ST || ready(e.s2, head - 1, now));
            switch (e.o.cls) {
            case ALU: if (!r) break;
                if (STEER) { if (usedp >> e.port & 1) break; usedp |= 1 << e.port; portn[e.port]--; }
                else if (alu + own >= NALU) break;
                alu++; e.issued = true; e.stage = true; e.leave = now + 1; e.done = now + 1 + RR; rdy[s % RING] = now + 1; break;
            case BR: case MUL: case DIV: case FP: case FDIV: {
                if (!r || own >= (e.o.cls == BR ? NBR : 1)) break;
                if (e.o.cls != BR && a0) break;
                if (e.o.cls == MUL && now == wbport) break;
                if (e.o.cls == DIV && now < divb) break; if (e.o.cls == FDIV && now < fdivb) break;
                own++; if (STEER) { usedp |= 1; portn[0]--; } if (e.o.cls != BR) a0 = 1;
                e.issued = true; e.stage = true; e.leave = now + 1; u64 l = 1;
                if (e.o.cls == MUL) l = 2; if (e.o.cls == FP) { l = 6; }
                if (e.o.cls == DIV) { l = 4 + e.ea; divb = now + l; } if (e.o.cls == FDIV) { l = e.o.size == 8 ? 34 : 19; fdivb = now + l; }
                e.done = now + (e.o.cls == BR ? BRD : l) + RR; rdy[s % RING] = now + l;
                if (e.o.cls == BR) { rck_free.push_back(now + 3 + RR);
                    if (fwait && fwaitseq == s) { fwait = false; fstall = now + 1 + RR + REDIR; } } }
                break;
            case LD: case ST: case AMO: {
                if (e.o.cls == AMO) { if (s == head && r && !sqcom && ldn < NLD && now >= agbusy[0]) { ldn++; u64 at = now + 3; if (e.ea) { int h; while ((h = dget(line(e.ea), false, at)) == 0) { dm.clear(); } if (h == 1) at = now + 3; }
                        at = max(at, now + 3) + 1; e.issued = true; e.stage = true; e.leave = at; e.done = at + 1; rdy[s % RING] = at; agbusy[0] = at; } seen_amo = true; break; }
                if (!r || seen_amo || ldn >= NLD || now < agbusy[0] || now < hold[s % RING]) break;
                if (e.o.cls == ST && e.addr_at) break;
                if (LD2 && ldn == 1 && nl == (e.o.cls == LD) && LD2 == 1) break;             // one load, one store address
                if (LD2 == 2 && e.o.cls == ST && ldn > nl) break;                          // (stores: the first port only)
                u64 extra = 0;
                if (TLBW && !dtlb.look(page(e.ea))) {                       // walk: when oldest, older stores committed
                    if (T2 && tlb2.look(page(e.ea))) { dtlb.fill(page(e.ea)); ldn++; e.issued = false; e.s1 = 0; rdy[s % RING] = ~0ull; e.done = 0; hold[s % RING] = now + 4; break; }
                    if (s != head) break;
                    dtlb.fill(page(e.ea)); tlb2.fill(page(e.ea)); dtw++; extra = T2 ? 7 : 11; agbusy[0] = now + extra; }
                if (e.o.cls == ST) { ldn++; e.addr_at = now + extra + 2 + RR; if (e.sdone) { e.issued = true; e.done = max(e.addr_at, e.data_at) - 1; e.stage = true; e.leave = now + extra + 2; } break; }
                // a load: older stores to the same bytes?
                bool wait = false, fwd = false;
                for (size_t k = sq.size(); k-- > 0;) { if (sq[k] >= s) continue; E& t = R[sq[k] % RING];
                    if (t.ea < e.ea + e.o.size && e.ea < t.ea + t.o.size) { if (!t.addr_at || !t.sdone || t.data_at > now + 2 || t.addr_at > now + 2) wait = true; fwd = t.ea <= e.ea && t.ea + t.o.size >= e.ea + e.o.size; break; } }
                if (wait) break;
                if (BANK && !fwd) { u32 b = 1u << (e.ea >> 3 & (BANK - 1)); if (banks & b) { confl++; break; } banks |= b; }
                nl++; if (nl == 2) two2++;
                ldn++; u64 at = 0; int h = 1;
                if (e.ea >= 0xE0000000ull && e.ea < 0x100000000ull) { if (s != head || sqcom) { ldn--; break; } extra += 8; }
                else if (e.ea < 0x80000000ull && !salt && e.ea < 0x20000000) { if (s != head || sqcom) { ldn--; break; } extra += 8; }
                else if (!fwd) { h = dget(line(e.ea), false, at); if (h == 2 && (int)lm_free.size() >= LMQ) h = 0; }
                if (h && DPF) if (int64_t d = str.see(pcs[s % RING], e.ea)) { u64 a = e.ea + d * DPF; if (a >> 12 == e.ea >> 12 && dq.size() < 4 && line(a) != line(e.ea)) dq.push_back(line(a)); }
                if (h == 0) { agbusy[0] = now + 1; if (s != head) {} break; }
                u64 v = now + extra + LDL;
                if ((LDF & 1 && e.o.s1 >= 2 && e.o.s1 <= 4) || (LDF & 2 && now > 0 && ready(e.s1, head - 1, now - 1) && e.disp < now)) v--;
                if (FWD0 && fwd) v = now;
                if (h == 2) { v = max(v, at + (e.ea >> 3 & 3) + 1); lm_free.push_back(v); }
                e.issued = true; e.stage = true; e.leave = now + extra + 3; rdy[s % RING] = v + 0; e.done = v + 1 + RR; if (h == 2) e.done = v; }
                break;
            }
        }
        // ---- dispatch
        int n = 0, cf = 0; const char* why = 0; int wi = 0;
        while (n < DW) {
            if (sysv) { if (sysdone && now >= sysdone) { sysv = false; sysdone = 0; } else { wi = 1; break; } }
            if (fq.empty() || fq.front().at + FE > now) { wi = fwait || now < fstall + FE + 1 ? 2 : 3; break; }
            size_t i = fq.front().i; Op o = D[i]; bool two = false, f_add = false; Op o2 = D[i + 1];
            if ((int)(tail - head) >= ROB) { wi = 4; break; }
            if (o.cls != SYS && iqn >= IQ) { wi = 5; break; }
            if (o.cls == ST && (int)sq.size() + SQ2 >= SQ) { wi = 6; break; }
            if (o.cls == BR && (cf >= CFD || rckn >= RCK)) { wi = 7; break; }
            if (o.cls == SYS && n) { wi = 1; break; }
            if ((FUSE || CHEAP) && fq.size() > 1 && fq[1].at + FE <= now && !(T[i + 1].flags & F_TRAP)) {
                bool same = o.rd && o.cls == ALU && o2.rd == o.rd && o2.s1 == o.rd && !o2.s2, li = o.f == U_LUI || o.f == U_AUIPC;
                bool near = o.s1 == o2.s1 && o.size == o2.size && T[i].ea >> 4 == T[i + 1].ea >> 4 && (T[i + 1].ea == T[i].ea + o.size || T[i].ea == T[i + 1].ea + o.size);
                int k = same && li && (o2.f == U_ADDI || o2.f == U_ADDIW) ? 1 : same && li && o2.cls == LD ? 2 : same && o.f == U_SLLI && o2.f == U_SRLI ? 4 :
                    o.rd && o.f == U_SLLI && o2.f == U_ADD && o2.rd == o.rd && (o2.s1 == o.rd) != (o2.s2 == o.rd) ? 8 : same && (o.f == U_ADD || o.f == U_ADDI) && o2.cls == LD ? 16 :
                    o.rd && o.f == U_SLT && o2.f == U_BZ && o2.s1 == o.rd ? 32 : o.cls == LD && o2.cls == LD && o.size == 8 && near && o.rd != o.s1 ? 64 :
                    o.cls == ST && o2.cls == ST && o.size == 8 && near ? 128 : o.cls == LD && o2.cls == LD && near && o.rd != o.s1 ? 256 : o.cls == ST && o2.cls == ST && near ? 512 :
                    o.rd && o.cls == ALU && o2.f == U_BZ && o2.s1 == o.rd ? 1024 : same && o2.cls == ALU ? 2048 : 0;
                // what existing hardware does in one go: a constant; sh1add..sh3add; zext.w; a shift with a mask; a branch on masked bits
                auto field = [](u32 x) { return (x & 3) == 3 ? int(x >> 20 & 63) : int(x >> 7 & 32 | x >> 2 & 31); };
                auto andi = [](u32 x) { return (x & 0x707f) == 0x7013 || (x & 0xec03) == 0x8801; };
                u32 a = T[i].inst, b = T[i + 1].inst; int cheap = k == 1 ? 1 : k == 8 && field(a) < 4 ? 2 : k == 4 && field(a) == 32 && field(b) == 32 ? 4 :
                    same && (o.f == U_SRLI || o.f == U_SLLI) && andi(b) ? 8 : k == 1024 && andi(a) ? 16 : 0;
                if (cheap & CHEAP) { two = true; kinds[__builtin_ctz(cheap)]++; f_add = cheap == 2; }
                if (FUSE & k) two = true;
 if (two && !cheap) kinds[__builtin_ctz(max(k, 1))]++; if (two && (FUSE & k)) { f_add = k == 8 || (k == 16 && o.s2); }
            }
            E& e = R[tail % RING]; e = E(); e.seq = tail; e.o = o; e.ea = T[i].ea; e.nin = 1; e.disp = now + 1; pcs[tail % RING] = T[i].pc; hold[tail % RING] = 0; e.ckg = fq.front().g;
            auto w = [&](int r) -> u64 { return r ? wr[r] : 0; };
            e.s1 = w(o.s1); e.s2 = w(o.s2); e.s3 = w(o.s3); rdy[tail % RING] = ~0ull;
            if (two) {                                                           // one entry does both
                fused++; e.nin = 2; if (o.rd) wr[o.rd] = tail;
                if (f_add && o.f == U_SLLI) { e.s2 = w(o2.s1 == o.rd ? o2.s2 : o2.s1); if (o2.s1 == o2.s2) e.s2 = 0; }
                if (o.cls == LD || o.cls == ST) { e.o.size *= 2; e.ea = min(e.ea, T[i + 1].ea); }
                else { e.o.cls = o2.cls; e.o.size = o2.size; e.ea = T[i + 1].ea; }
                if (o.cls == ST) { e.s2b = w(o2.s2); e.s3 = 0; }
                if (o2.rd) wr[o2.rd] = tail;
                e.ckg = fq[1].g;
            } else if (MVE && mv[i]) { wr[o.rd] = mv[i] == 1 ? w(o.s1 ? o.s1 : o.s2) : 0; e.issued = true; e.done = now + 1; iqn--; }
            else if (o.rd) wr[o.rd] = tail;
            u64 last = two ? i + 1 : i;
            if (e.o.cls == ST) { sq.push_back(tail); if (SQ2 && e.o.size == 16) sq.push_back(tail); }
            if (e.o.cls >= BR && e.o.cls <= FDIV) portn[0]++;
            if (STEER && e.o.cls == ALU) { int b = -1; for (int k = 0; k < NALU; k++) { int q = STEER == 2 ? (NALU - 1 - k) : (k + rot) % NALU; if (b < 0 || portn[q] < portn[b]) b = q; } if (STEER == 3) { b = rot % NALU; } rot++; e.port = b; portn[b]++; }
            if (e.o.cls == BR) { cf++; rckn++; }
            if (e.o.cls == SYS) { sysv = true; sysdone = 0; e.done = now; } else iqn++;
            if (fwait && !fwtrap && fwaitseq == ~last) fwaitseq = tail;
            for (int k = 0; k < (two ? 2 : 1); k++) { fparc -= len(fq.front().i); fq.pop_front(); }
            tail++; n++;
        }
        pr[0] += n; pr[wi] += DW - n; (void)why;
        // ---- fetch: a trap or serialising redirect waits for everything older
        if (fwait && fwtrap && fq.empty() && head == tail) { fwait = false; fstall = now + 1; }
        bool pushed = false; size_t lastfi = fi;
        if (!fwait && now >= fstall && fi < N && fparc <= PB - FB / 2 && grp - relg < u32(CK)) {
            u64 pc = T[fi].pc, l = line(pc);
            if ((T[fi].flags & F_SATP) && half != 1) { salt = T[fi - 1].ea * 0x9E3779B97F4A7C15ull >> 20 << 12; dtlb.clear(); itlb.clear(); l = line(pc); }
            half = 0; bool ok = true;
            if (TLBW && !itlb.look(page(pc))) { fwait = fwtrap = true; itlb.fill(page(pc)); if (T2 && tlb2.look(page(pc))) { fwait = fwtrap = false; fstall = now + 4; ok = false; half = 1; } else { tlb2.fill(page(pc)); itw++; if (fq.empty() && head == tail) { fwait = false; } fstall = now + (T2 ? 10 : 14); ok = false; half = 1; } }
            if (ok && !PI) {
                int h = ic.find(l); u64 at = 0; bool fl = false;
                for (auto& m : im) if (m.line == l) { fl = true; at = m.at + (pc >> 3 & 3) + 1; }
                if (h >= 0 && (!fl || at <= now)) ic.touch(h);
                else { ok = false; if (!fl && (int)im.size() < 4) { bool d; ic.fill(l, d); im.push_back({l, mem.read(l, now + 1) + 1, false}); imiss++; } if (!fl && im.size() >= 4) {} }
                if (IJP && l != lastl) { if (l != lastl + 1) jt[lastl] = l; lastl = l; auto j = jt.find(l); if (j != jt.end() && ic.find(j->second) < 0 && im.size() < 4) { u64 q = j->second; bool d; ic.fill(q, d); im.push_back({q, mem.read(q, now + 1) + 1, false}); } }
                if (l != pfline) { pfline = l; pfn = 1; }
                else if (pfn <= (IJP ? 1 : 2)) { u64 q = l + pfn; if ((q & 127) && im.size() < 4) { bool have = ic.find(q) >= 0; if (!have) { bool d; ic.fill(q, d); im.push_back({q, mem.read(q, now + 1) + 1, false}); } pfn++; } else if (!(q & 127)) pfn = 9; }
            }
            if (ok) {
                pushed = true; grp++; u64 blk = pc & ~u64(FB - 1);
                while (fi < N) {
                    const IRec& r = T[fi]; if (r.pc < blk || r.pc >= blk + FB) break;
                    bool cross = r.pc + 2 * len(fi) > blk + FB;                  // its second half comes with the next block
                    bool strad = false;
                    bool taken = T[fi + 1].pc != r.pc + 2 * len(fi);
                    if (cross) { if (taken) { fstall = now + 2; strad = true; } }
                    fq.push_back({fi, now + (cross ? 1 : 0), grp}); crossed = cross; fparc += len(fi); fi++;
                    bool miss = !PBR && (r.flags & F_MISS), trap = T[fi].flags & F_TRAP;
                    bool sred = D[fi - 1].cls == SYS && (taken || (T[fi].flags & F_SATP) || (r.inst & 0xfe007fff) == 0x12000073 || r.inst == 0x100f) && (!SRED || (T[fi].flags & F_SATP));
                    if (trap || sred) { fwait = fwtrap = true; msp++; break; }
                    if (miss) { crossed = false; fwait = true; fwtrap = false; fwaitseq = ~u64(fi - 1); msp++; break; }
                    if (taken || cross) break;
                    (void)strad;
                }
            }
        }
        if (!pushed && crossed && !fwait && !fq.empty() && lastfi == fi && fq.back().i == fi - 1) fq.back().at = now + 1;   // its second half isn't here yet
    }
    printf("%-28s insts %9zu cycles %9llu IPC %.3f", strrchr(argv[1], '/') ? strrchr(argv[1], '/') + 1 : argv[1], N, (unsigned long long)now, double(N) / now);
    printf(" | RTL %9llu %.3f  model/RTL %+.1f%%", (unsigned long long)rtl, double(N) / rtl, 100.0 * now / rtl - 100);
    if (P["prof"]) { const char* nm[] = {"used", "system", "redirect", "fetch", "ROB", "IQ", "SQ", "branch"}; printf("\n   slots:"); for (int k = 0; k < 8; k++) printf(" %s %.1f%%", nm[k], 100.0 * pr[k] / (now * DW));
        printf("\n   per 1000: I$ %.1f D$ %.1f L2 %.1f, redirects %.2f, walks I %.2f D %.2f, fused %.1f, prefetches %.1f; two loads in %.1f%% of the cycles, bank conflicts %.2f", 1e3 * imiss / N, 1e3 * dmiss / N, 1e3 * mem.miss / N, 1e3 * msp / N, 1e3 * itw / N, 1e3 * dtw / N, 1e3 * fused / N, 1e3 * dpfn / N, 100.0 * two2 / now, 1e3 * confl / N); }
    if (P["prof"]) printf("\n   per 1000: CSR %.2f (reads %.2f) FENCE %.2f AMO %.2f system %.2f copies %.1f", 1e3 * cnt[0] / N, 1e3 * cnt[1] / N, 1e3 * cnt[2] / N, 1e3 * cnt[3] / N, 1e3 * cnt[4] / N, 1e3 * cnt[5] / N);
    if (FUSE || CHEAP) { printf("\n   pairs per 1000:"); for (int k = 0; k < 12; k++) if (kinds[k]) printf(" %d: %.2f", 1 << k, 1e3 * kinds[k] / N); }
    puts("");
}

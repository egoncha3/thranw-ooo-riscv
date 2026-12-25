// Instruction trace for the width model: one record per committed instruction, from the RTL.
// Registers are followed from the commit port, so that loads and stores can note their address.
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#pragma pack(push, 1)
struct IRec {
    uint64_t pc;
    uint64_t ea;                // address (loads, stores, atomics); divides: number of digit steps
    uint32_t inst;              // as fetched: 16 or 32 bits
    uint32_t flags;             // [15:0] cycles since the commit before it, then the bits below
};
#pragma pack(pop)
enum { F_MISS = 1u << 16,       // branch or jump that was predicted wrong
       F_TRAP = 1u << 17,       // a trap or interrupt was taken before it
       F_SATP = 1u << 18 };     // the address space changed before it

#ifdef ITRACE
#include "Vrv64_soc___024root.h"
class ITrace {
    FILE* f = nullptr; uint64_t x[32] = {0}, last = 0; bool miss[256] = {false}; uint32_t next = 0;
    bool on = !getenv("ITRACE_USER");                     // else: from the first user-mode instruction on
    uint64_t n = 0, limit = getenv("ITRACE_N") ? strtoull(getenv("ITRACE_N"), nullptr, 0) : 0;
    static int64_t sx(uint32_t v, int b) { return int64_t(uint64_t(v) << (64 - b)) >> (64 - b); }
    uint64_t addr(uint32_t i) {
        auto b = [&](int hi, int lo) { return i >> lo & ((1u << (hi - lo + 1)) - 1); };
        if ((i & 3) == 3) {
            uint32_t op = i & 0x7f; uint64_t r = x[b(19, 15)];
            if (op == 0x03 || op == 0x07) return r + sx(i >> 20, 12);
            if (op == 0x23 || op == 0x27) return r + sx(b(31, 25) << 5 | b(11, 7), 12);
            if (op == 0x2f || op == 0x0f) return r;
            if ((op == 0x33 || op == 0x3b) && b(31, 25) == 1 && b(14, 14)) {            // DIV, REM
                uint64_t a = x[b(19, 15)], d = x[b(24, 20)];
                if (op == 0x3b) { a = b(12, 12) ? uint32_t(a) : uint64_t(int64_t(int32_t(a))); d = uint32_t(d); }
                if (!b(12, 12) && int64_t(a) < 0) a = -a;
                return d == 0 || a == 0 ? 0 : (64 - __builtin_clzll(a) + 1) / 2;
            }
            return 0;
        }
        uint32_t q = i & 3, f3 = i >> 13; uint64_t r = x[8 + b(9, 7)], sp = x[2];
        if (q == 0 && f3) {
            uint32_t w = b(12, 10) << 3 | b(6, 6) << 2 | b(5, 5) << 6, d = b(12, 10) << 3 | b(6, 5) << 6;
            return r + (f3 == 2 || f3 == 6 ? w : d);
        }
        if (q == 2) {
            if (f3 == 2) return sp + (b(12, 12) << 5 | b(6, 4) << 2 | b(3, 2) << 6);
            if (f3 == 1 || f3 == 3) return sp + (b(12, 12) << 5 | b(6, 5) << 3 | b(4, 2) << 6);
            if (f3 == 6) return sp + (b(12, 9) << 2 | b(8, 7) << 6);
            if (f3 == 5 || f3 == 7) return sp + (b(12, 10) << 3 | b(9, 7) << 6);
        }
        return 0;
    }
    void commit(uint64_t cyc, unsigned rob, uint64_t pc, uint32_t inst, bool we, unsigned rd, uint64_t data) {
        uint64_t d = cyc - last; last = cyc;
        IRec r = {pc, addr(inst), inst, uint32_t(d > 65535 ? 65535 : d) | next | (miss[rob] ? F_MISS : 0)};
        miss[rob] = false; next = 0;
        if ((inst & 0xfff0707f) == 0x18001073) { next = F_SATP; r.ea = x[inst >> 15 & 31]; }
        if (we && rd < 32) x[rd] = data;
        if (!on && (pc < 0x80000000u || (pc >= 0xA0000000u && !(pc >> 63)))) { on = true; printf("\n[trace starts at cycle %llu]\n", (unsigned long long)cyc); }
        if (!on) return;
        fwrite(&r, sizeof r, 1, f);
        if (limit && ++n >= limit) { fclose(f); exit(0); }
    }
public:
    ITrace() { const char* e = getenv("ITRACE_FILE"); if (e && !(f = fopen(e, "wb"))) { perror(e); exit(1); } }
    ~ITrace() { if (f) fclose(f); }
    template <class T> void cycle(T* t, uint64_t cyc) {              // after the rising edge, as sim_main samples the rest
        if (!f) return;
        auto* r = t->rootp;
        unsigned h = r->rv64_soc__DOT__g_ooo__DOT__u_core__DOT__rob_head & (ROBN - 1);
        if (t->retire_valid)  commit(cyc, h, t->retire_pc, t->retire_inst, t->retire_we, t->retire_rd, t->retire_wdata);
        if (t->retire_valid1) commit(cyc, (h + 1) & (ROBN - 1), t->retire_pc1, t->retire_inst1, t->retire_we1, t->retire_rd1, t->retire_wdata1);
        if (t->retire_valid2) commit(cyc, (h + 2) & (ROBN - 1), t->retire_pc2, t->retire_inst2, t->retire_we2, t->retire_rd2, t->retire_wdata2);
        if (r->rv64_soc__DOT__g_ooo__DOT__u_core__DOT__kill) {               // (what is squashed may have been a mispredict, too)
            unsigned k = r->rv64_soc__DOT__g_ooo__DOT__u_core__DOT__kill_rob; miss[k] = true;
            for (k = (k + 1) & (ROBN - 1); k != h; k = (k + 1) & (ROBN - 1)) miss[k] = false;
        } else if (r->rv64_soc__DOT__g_ooo__DOT__u_core__DOT__redirect) for (bool& m : miss) m = false;
        if (t->trap_valid) next = F_TRAP;
    }
    static const unsigned ROBN = 32;
};
#endif

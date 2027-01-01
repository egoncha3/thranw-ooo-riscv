// Counts cycles per instruction address on the committed path (scripts/profile/kernel.sh): a hook of linux/sim_main.cpp.
// The cycles between two commits belong to the oldest instruction of the second; after a FENCE.I, an SFENCE.VMA, a CSR write or a trap
// to the one before, as fetch starts again. Counts from the first user instruction on. +prof=FILE: text, "pc inst cycles count"
#include <unordered_map>
#include "verilated.h"
class ITrace {
    struct E { uint32_t inst; uint64_t cyc, n; };
    std::unordered_map<uint64_t, E> m;
    uint64_t last = 0, before = 0; bool on = false, refetch = false;
    void add(uint64_t pc, uint32_t inst, uint64_t c, unsigned n = 1) { auto& e = m[pc]; e.inst = inst; e.cyc += c; e.n += n; }
public:
    void cycle(Vrv64_soc* t, uint64_t cyc) {
        if (!t->retire_valid) return;
        if (!on && t->retire_pc >> 32 && !(t->retire_pc >> 63)) { on = true; last = cyc; }
        if (!on) return;
        const bool swap = t->retire_valid1 && t->retire_swap;
        const uint64_t pc = swap ? t->retire_pc1 : t->retire_pc; const uint32_t in = swap ? t->retire_inst1 : t->retire_inst;
        if (refetch) { m[before].cyc += cyc - last; add(pc, in, 0); } else add(pc, in, cyc - last);
        last = cyc; before = pc;
        const uint32_t i = t->retire_inst;
        refetch = !swap && (i == 0x100f || (i & 0xfe007fff) == 0x12000073 || ((i & 0x7f) == 0x73 && (i >> 12 & 3)));
        if (swap) add(t->retire_pc, t->retire_inst, 0);
        else if (t->retire_valid1) add(t->retire_pc1, t->retire_inst1, 0);
        if (t->retire_valid2) add(t->retire_pc2, t->retire_inst2, 0);
    }
    ~ITrace() {
        const char* name = Verilated::commandArgsPlusMatch("prof=");
        FILE* f = fopen(*name ? name + 6 : "prof.txt", "w");
        for (auto& [pc, e] : m) fprintf(f, "%llx %x %llu %llu\n", (unsigned long long)pc, e.inst, (unsigned long long)e.cyc, (unsigned long long)e.n);
        fclose(f);
    }
};

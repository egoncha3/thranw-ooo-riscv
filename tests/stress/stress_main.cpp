// stress_main.cpp - runs one program on rv64_soc and writes what it did, for tests/stress/run.py
//
//   Vrv64_soc +hex=FILE +log=FILE [+max=CYCLES] [+hang=CYCLES] [+irq=SEED,MIN,MAX] [+mem_...]
//
// The same log as tests/common/program_tb.py (which is some 50 times slower), as records of nine
// 64-bit words: a kind, then the fields.
//   1 commit: pc, inst, rd (-1: none), wdata, store address (-1: none), byte enables, data, FP flags
//   2 trap: cause, pc, minstret   3 signature word   4 UART byte   5 end: tohost, cycles, reason

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <string>
#include <vector>
#include "Vrv64_soc.h"
#include "verilated.h"

struct Rec { uint64_t w[9]; };
static std::string arg(const char* name, const char* dflt) {
    const char* m = Verilated::commandArgsPlusMatch(name);
    return *m ? std::string(m + 1 + strlen(name)) : std::string(dflt);
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vrv64_soc* t = new Vrv64_soc;
    const uint64_t max = strtoull(arg("max=", "2000000").c_str(), nullptr, 0), hang = strtoull(arg("hang=", "80000").c_str(), nullptr, 0);
    unsigned iseed = 0, imin = 0, imax = 0;
    const bool irq = sscanf(arg("irq=", "").c_str(), "%u,%u,%u", &iseed, &imin, &imax) == 3;
    std::mt19937 rng(iseed);
    auto gap = [&] { return imin + rng() % (imax - imin + 1); };
    std::vector<Rec> log;
    std::map<unsigned, size_t> late, fp;                       // number -> index in log
    std::map<unsigned, std::pair<uint64_t, uint64_t>> early;   // an FP result that came before its commit
    auto put = [&](uint64_t k, uint64_t a = 0, uint64_t b = 0, uint64_t c = 0) { log.push_back({{k, a, b, c}}); };

    t->clk = 0; t->rst_n = 0; t->ext_irq = 0; t->uart_rx_valid = 0;
    for (int i = 0; i < 8; i++) { t->clk ^= 1; t->eval(); }
    t->rst_n = 1;
    uint64_t cyc = 0, last = 0, next = irq ? gap() : ~0ull, reason = 0, tohost = 0;
    int ending = 0;
    while (true) {
        t->clk = 0; t->eval();
        Verilated::time(cyc);
        t->clk = 1; t->eval(); cyc++;
        if (Verilated::gotFinish()) { reason = 3; break; }
        if (t->retire_valid || t->trap_valid) last = cyc;
        auto lane1 = [&] {
            log.push_back({{1, t->retire_pc1, t->retire_inst1, t->retire_we1 ? t->retire_rd1 : ~0ull, t->retire_wdata1,
                            t->retire_st1 ? t->retire_st_addr1 : ~0ull, t->retire_st_be1, t->retire_st_data1, t->retire_fflags1}});
        };
        if (t->retire_valid1 && t->retire_swap) lane1();             // (the older one)
        const size_t first = log.size();
        if (t->retire_valid) {
            log.push_back({{1, t->retire_pc, t->retire_inst, t->retire_we ? t->retire_rd : ~0ull, t->retire_wdata,
                            t->retire_st ? t->retire_st_addr : ~0ull, t->retire_st_be, t->retire_st_data, t->retire_fflags}});
            if (t->retire_late) late[t->retire_lid] = first;
            if (t->retire_fp) fp[t->retire_fid] = first;
        }
        if (!ending && t->retire_valid1 && !t->retire_swap) lane1();
        if (!ending && t->retire_valid1 && t->retire_valid2)
            log.push_back({{1, t->retire_pc2, t->retire_inst2, t->retire_we2 ? t->retire_rd2 : ~0ull, t->retire_wdata2,
                            t->retire_st2 ? t->retire_st_addr2 : ~0ull, t->retire_st_be2, t->retire_st_data2, t->retire_fflags2}});
        if (t->fp_wb_valid) early[t->fp_wb_id] = {t->fp_wb_data, t->fp_wb_fflags};
        for (auto i = early.begin(); i != early.end();) {
            auto f = fp.find(i->first);
            if (f == fp.end()) { ++i; continue; }
            log[f->second].w[4] = i->second.first; log[f->second].w[8] = i->second.second;
            fp.erase(f); i = early.erase(i);
        }
        if (t->late_wb_valid) {
            auto l = late.find(t->late_wb_lid);
            if (l != late.end()) { log[l->second].w[4] = t->late_wb_data; late.erase(l); }
        }
        if (t->trap_valid) put(2, t->trap_cause, t->trap_pc, t->trap_instret);
        if (irq) {
            if (t->irq_ack)       { t->ext_irq = 0; next = cyc + gap(); }
            else if (cyc >= next) { t->ext_irq = 1; next = ~0ull; }
        }
        if (t->sig_valid)     put(3, t->sig_data);
        if (t->uart_tx_valid) put(4, t->uart_tx_data);
        if (ending && (t->retire_valid || ++ending > 1000)) { reason = 1; break; }       // the TOHOST store itself has committed
        if (t->tohost_valid && t->tohost_data) { tohost = t->tohost_data; ending = 1; }
        if (cyc - last > hang) { reason = 2; break; }
        if (cyc >= max) break;
    }
    put(5, tohost, cyc, reason);
    FILE* f = fopen(arg("log=", "stress.log").c_str(), "wb");
    if (!f) { perror("log"); return 2; }
    fwrite(log.data(), sizeof(Rec), log.size(), f); fclose(f);
    t->final(); delete t;
    return 0;
}

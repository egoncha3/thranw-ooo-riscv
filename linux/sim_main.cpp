// sim_main.cpp - runs rv64_soc as a computer: UART on the terminal, no test bench
//
//   Vsoc +hex=image.hex [+max=CYCLES] [+type=TEXT] [+after=PROMPT] [+quiet] [+trace=FILE]
//
// +trace writes the committed control flow for scripts/bpmodel (format: struct Rec there).
// Ends when the program writes TOHOST, after +max cycles, or when nothing has
// committed for 200000 cycles (a hang; prints the last instructions).
// +type is typed on the UART (\n for enter) each time +after has been printed.

#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include "Vrv64_soc.h"
#include "verilated.h"
#ifdef ITRACE                                  // scripts/widthmodel/trace.sh
#include "itrace.h"
#endif

static std::string arg(const char* name, const char* dflt) {
    const char* m = Verilated::commandArgsPlusMatch(name);
    return *m ? std::string(m + 1 + strlen(name)) : std::string(dflt);
}

// Committed control flow, one record per branch, jump, and any other point where fetch starts again
// (traps, xRET, fences that refetch). "next" is where the program went on, from the next commit or trap.
class Trace {
#pragma pack(push, 1)
    struct Rec { uint64_t pc, next; uint8_t kind, len, rd, rs1; uint32_t insts; } r = {};
#pragma pack(pop)
    FILE* f = nullptr; bool open = false; uint32_t n = 0;
    void close(uint64_t next) {                             // the instruction before went on at `next`
        if (open && (r.kind != 8 || next != r.pc + r.len || refetch)) { r.next = next; fwrite(&r, sizeof r, 1, f); }
        open = false;
    }
    bool refetch = false;
public:
    void start(const std::string& name) { if (!name.empty() && !(f = fopen(name.c_str(), "wb"))) { perror(name.c_str()); exit(1); } }
    ~Trace() { if (f) fclose(f); }
    void commit(uint64_t pc, uint32_t inst) {
        if (!f) return;
        close(pc);
        unsigned op = inst & 0x7f, f3 = inst >> 13 & 7, crs = inst >> 7 & 31;
        r = {pc, 0, 8, uint8_t((inst & 3) == 3 ? 4 : 2), 0, 0, ++n}; open = true;
        refetch = inst == 0x0000100f || (inst & 0xfe007fff) == 0x12000073                       // FENCE.I, SFENCE.VMA
               || (op == 0x73 && inst >> 20 == 0x180 && (inst >> 12 & 3));                      // satp
        if (r.len == 4) {
            if (op == 0x63) r.kind = 0;
            if (op == 0x6f || op == 0x67) { r.kind = op == 0x6f ? 1 : 2; r.rd = crs; r.rs1 = op == 0x67 ? inst >> 15 & 31 : 0; }
        } else if ((inst & 3) == 1) {
            if (f3 >= 6) r.kind = 0;                                                            // C.BEQZ, C.BNEZ
            if (f3 == 5) r.kind = 1;                                                            // C.J
        } else if ((inst & 3) == 2 && f3 == 4 && !(inst & 0x7c) && crs) {                       // C.JR, C.JALR
            r.kind = 2; r.rd = inst >> 12 & 1; r.rs1 = crs;
        }
    }
    void trap(uint64_t epc) {                               // (the handler's first commit closes this one)
        if (!f) return;
        close(epc);
        r = {epc, 0, 8, 0, 0, 0, n}; open = true; refetch = true;
    }
};

static volatile sig_atomic_t poke = 0;       // kill -USR1: print the cycle count and the last PCs

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vrv64_soc* top = new Vrv64_soc;
    const uint64_t imax = strtoull(arg("insts=", "0").c_str(), nullptr, 0);
    uint64_t step = 5000000;
    // +from=user: +insts counts from the first instruction in user mode on (a positive address above 4 GiB)
    bool counting = arg("from=", "") != "user";
    uint64_t c0 = 0, i0 = 0, m0 = 0, user = 0;
    const uint64_t max = strtoull(arg("max=", "2000000000").c_str(), nullptr, 0);
    std::string type, raw = arg("type=", ""), after = arg("after=", "# "), seen;
    for (size_t i = 0; i < raw.size(); i++)
        if (raw[i] == '\\' && i + 1 < raw.size() && raw[i + 1] == 'n') { type += '\n'; i++; } else type += raw[i];
    size_t typed = 0; bool typing = false;
    uint64_t cyc = 0, insts = 0, last = 0, traps = 0, miss = 0, hist[16] = {0}; unsigned h = 0;
    uint64_t rx_at = 0;
    auto t0 = std::chrono::steady_clock::now();
    const char* why = "cycle limit";

    Trace trace; trace.start(arg("trace=", ""));
#ifdef ITRACE
    ITrace itrace;
#endif
    signal(SIGUSR1, [](int) { poke = 1; });
    top->clk = 0; top->rst_n = 0; top->ext_irq = 0; top->uart_rx_valid = 0;
    for (int i = 0; i < 10; i++) { top->clk ^= 1; top->eval(); }
    top->rst_n = 1;
    while (cyc < max) {
        top->clk = 0;
        top->uart_rx_valid = 0;
        if (typing && cyc >= rx_at && typed < type.size()) {
            top->uart_rx_valid = 1; top->uart_rx_data = type[typed++]; rx_at = cyc + 900;     // 115200 baud at 10 MHz
            if (type[typed - 1] == '\n') typing = false;         // one line per prompt
        }
        top->eval();
        top->clk = 1; top->eval(); cyc++;
        if (top->retire_valid1 && top->retire_swap) { insts++; trace.commit(top->retire_pc1, top->retire_inst1); }     // (the older one)
        if (top->retire_valid) { insts++; last = cyc; hist[h++ & 15] = top->retire_pc; trace.commit(top->retire_pc, top->retire_inst); }
        if (top->retire_valid1 && !top->retire_swap) { insts++; trace.commit(top->retire_pc1, top->retire_inst1); }
        if (top->retire_valid2) { insts++; trace.commit(top->retire_pc2, top->retire_inst2); }
        if (top->trap_valid) trace.trap(top->trap_pc);
#ifdef ITRACE
        itrace.cycle(top, cyc);
#endif
        traps += top->trap_valid; miss += top->bp_mispredict;
        if (poke) {
            poke = 0; fprintf(stderr, "\n[cycle %llu, %llu instructions, time %llu]", (unsigned long long)cyc, (unsigned long long)insts, (unsigned long long)(cyc - last));
            for (int i = 0; i < 16; i++) fprintf(stderr, " %llx", (unsigned long long)hist[(h + i) & 15]);
            fprintf(stderr, "\n");
        }
        if (top->uart_tx_valid) {
            char c = top->uart_tx_data;
            putchar(c); fflush(stdout);
            seen += c; if (seen.size() > after.size()) seen.erase(0, 1);
            if (seen == after && typed < type.size()) { typing = true; rx_at = cyc + 20000; seen.clear(); }
        }
        if (top->retire_valid && top->retire_pc >> 32 && !(top->retire_pc >> 63)) {
            user++;
            if (!counting) { counting = true; c0 = cyc; i0 = insts; m0 = miss; step += i0; }
        }
        if (imax && counting && insts >= step) {
            fprintf(stderr, "%llu M instructions: %llu cycles, %llu mispredicts\n", (unsigned long long)step / 1000000,
                    (unsigned long long)cyc, (unsigned long long)miss);
            step += 5000000;
        }
        if (imax && counting && insts - i0 >= imax) { why = "instruction limit"; break; }
        if (top->tohost_valid) { why = top->tohost_data == 1 ? "TOHOST: 1" : "TOHOST: error"; break; }
        if (cyc - last > 200000 && !getenv("NOHANG")) { why = "HANG: nothing committed for 200000 cycles"; break; }
    }
    double s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
    printf("\n--- %s after %llu cycles, %llu instructions (IPC %.2f), %llu traps, %llu mispredicts; %.0f s, %.0f kHz\n", why,
           (unsigned long long)cyc, (unsigned long long)insts, double(insts) / cyc, (unsigned long long)traps,
           (unsigned long long)miss, s, cyc / s / 1000);
    if (i0) printf("--- from the first user instruction on: %llu cycles, %llu instructions (IPC %.2f), %llu mispredicts; %.0f%% of the cycles that commit are in user mode\n",
                   (unsigned long long)(cyc - c0), (unsigned long long)(insts - i0), double(insts - i0) / (cyc - c0),
                   (unsigned long long)(miss - m0), 100.0 * user / (insts - i0));
    if (strncmp(why, "TOHOST: 1", 9)) { printf("last pcs:"); for (int i = 0; i < 16; i++) printf(" %llx", (unsigned long long)hist[(h + i) & 15]); puts(""); }
    top->final(); delete top;
    return strcmp(why, "TOHOST: 1") != 0;
}

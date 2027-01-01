// sim_main.cpp - runs a bare-metal program on rv64_soc or boom_soc (bench/boom): Vtop +hex=FILE [+max=CYCLES]
//
// Prints what the program sends to the UART, every word sent to SIGOUT as "SIG <word>" and a last line
// "END ok|error|limit <cycles>". All measurements are the program's own (mcycle, minstret).
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include "Vtop.h"
#include "verilated.h"

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    const char* m = Verilated::commandArgsPlusMatch("max=");
    const uint64_t max = *m ? strtoull(m + 5, nullptr, 0) : 30000000;
    m = Verilated::commandArgsPlusMatch("hex=");
    FILE* f = *m ? fopen(m + 5, "r") : nullptr;
    if (!f) { fprintf(stderr, "no program: +hex=FILE\n"); return 2; }
    fclose(f);
    Vtop* top = new Vtop;
#ifdef OURS
    top->ext_irq = 0; top->uart_rx_valid = 0;
#endif
    top->clk = 0; top->rst_n = 0;
    for (int i = 0; i < 100; i++) { top->clk ^= 1; top->eval(); }
    top->rst_n = 1;
    const char* why = "limit"; uint64_t cyc = 0;
    while (cyc < max) {
        top->clk = 0; top->eval(); top->clk = 1; top->eval(); cyc++;
        if (top->uart_tx_valid) putchar(top->uart_tx_data);
        if (top->sig_valid) printf("SIG %u\n", top->sig_data);
        if (top->tohost_valid) { why = top->tohost_data == 1 ? "ok" : "error"; break; }
    }
    printf("END %s %llu\n", why, (unsigned long long)cyc);
    top->final(); delete top;
    return strcmp(why, "ok") != 0;
}

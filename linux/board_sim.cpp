// board_sim.cpp - the RFSoC 4x2 without the board: rv64_board_sim, and the ARM's own program (fpga/rfsoc4x2/host/rv64host.c)
// on its two AXI ports.
//
//   Vrv64_board_sim COMMAND ... [+max=CYCLES] [+type=TEXT] [+after=PROMPT] [+leave=CLOCKS] [+date=SECONDS] [+mem_minlat=...]
//
// Commands and options are rv64host's. Only what platform.h asks for is different: a register access is a
// transaction on the simulated bus, and the clock runs only during accesses and pauses. So the ARM thinks in no
// time, but every access takes what it takes. "--net sim" is a small network of its own: 10.0.0.1 answers ARP and ping.
// +type is typed on the console (\n for enter), a line each time +after has been printed.
// \] in it is Ctrl-]: rv64host leaves, and with +leave comes back so many clocks later, as "attach".

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
#include <vector>
#include "Vrv64_board_sim.h"
#include "verilated.h"
#include "../fpga/rfsoc4x2/host/platform.h"

static Vrv64_board_sim* top;
static uint64_t cyc, cyc_max;
static std::string type_, after, seen;
static size_t typed; static bool typing;

[[noreturn]] static void end(const char* why) {
    fflush(stdout);
    fprintf(stderr, "\n--- %s after %llu clocks\n", why, (unsigned long long)cyc);
    exit(3);
}
static std::string arg(const char* name, const char* dflt) {
    const char* m = Verilated::commandArgsPlusMatch(name);
    return *m ? std::string(m + 1 + strlen(name)) : std::string(dflt);
}
static void clock_() {                                  // inputs are set: one clock
    top->clk = 1; top->eval();
    top->clk = 0; top->eval();
    if (++cyc == 300) { top->mem_ok = 1; }              // (the DDR4 controller takes its time)
    if (cyc >= cyc_max) end("cycle limit");
}
template <class V, class R> static void hand(V& valid, R& ready) {
    valid = 1; top->eval();
    for (int i = 0; !ready; i++) { if (i > 1000000) end("BUS HANGS: address or data never taken"); clock_(); }
    clock_(); valid = 0; top->eval();
}
template <class V, class R> static void await_(V& valid, R& ready) {   // the caller reads the data, then takes it with clock_
    ready = 1; top->eval();
    for (int i = 0; !valid; i++) { if (i > 1000000) end("BUS HANGS: no answer"); clock_(); }
}

extern "C" {
uint32_t reg_rd(uint32_t off) {
    top->c_araddr = off; hand(top->c_arvalid, top->c_arready);
    await_(top->c_rvalid, top->c_rready);
    uint32_t v = top->c_rdata; clock_(); top->c_rready = 0;
    return v;
}
void reg_wr(uint32_t off, uint32_t v) {
    top->c_awaddr = off; top->c_wdata = v; top->c_wstrb = 15; top->c_wvalid = 1;
    hand(top->c_awvalid, top->c_awready); top->c_wvalid = 0;
    await_(top->c_bvalid, top->c_bready); clock_(); top->c_bready = 0;
}
// Big blocks go in bursts, small ones (rings, headers) as the ARM would do them: 8 bytes each
static size_t beats(uint32_t a, size_t n) {
    size_t m = (n + 7) / 8, page = (4096 - (a & 4095)) / 8;
    return n < 256 ? 1 : m < page ? (m < 256 ? m : 256) : (page < 256 ? page : 256);
}
void mem_rd(uint32_t a, void* to, size_t n) {
    uint8_t* p = (uint8_t*)to;
    while (n) {
        uint32_t skip = a & 7; size_t b = beats(a & ~7u, n + skip);
        top->h_araddr = a & ~7u; top->h_arlen = b - 1; top->h_arsize = 3; top->h_arburst = 1;
        hand(top->h_arvalid, top->h_arready);
        while (b--) {
            await_(top->h_rvalid, top->h_rready);
            uint64_t v = top->h_rdata; clock_();
            size_t k = 8 - skip < n ? 8 - skip : n;
            memcpy(p, (uint8_t*)&v + skip, k); p += k; n -= k; a += k; skip = 0;
        }
        top->h_rready = 0;
    }
}
void mem_wr(uint32_t a, const void* from, size_t n) {
    const uint8_t* p = (const uint8_t*)from;
    while (n) {
        uint32_t skip = a & 7; size_t b = beats(a & ~7u, n + skip);
        top->h_awaddr = a & ~7u; top->h_awlen = b - 1; top->h_awsize = 3; top->h_awburst = 1;
        hand(top->h_awvalid, top->h_awready);
        while (b--) {
            uint64_t v = 0; size_t k = 8 - skip < n ? 8 - skip : n;
            memcpy((uint8_t*)&v + skip, p, k);
            top->h_wdata = v; top->h_wstrb = ((1u << k) - 1) << skip; top->h_wlast = b == 0;
            hand(top->h_wvalid, top->h_wready);
            p += k; n -= k; a += k; skip = 0;
        }
        await_(top->h_bvalid, top->h_bready); clock_(); top->h_bready = 0;
    }
}
void idle(int busy) { for (int i = busy ? 200 : 2000; i; i--) clock_(); }
double seconds(void) { return cyc / 100e6; }
uint64_t today(void) { return strtoull(arg("date=", "1798106400").c_str(), nullptr, 0) * 1000000 + cyc / 100; }     // (always the same: every run is alike)

int key(void) {
    if (!typing || typed >= type_.size()) return -1;
    char c = type_[typed++];
    if (c == '\n') typing = false;                      // one line per prompt
    if (c == '\x1d') return -2;
    return (uint8_t)c;
}
void put(const void* text, size_t n) {
    fwrite(text, 1, n, stdout); fflush(stdout);
    for (size_t i = 0; i < n; i++) {
        seen += ((const char*)text)[i]; if (seen.size() > after.size()) seen.erase(0, 1);
        if (seen == after && typed < type_.size()) { typing = true; seen.clear(); }
    }
}

// --- a network with one other machine
static std::deque<std::vector<uint8_t>> inbox;
static const uint8_t MAC[6] = {2, 0, 0, 0, 0, 1}, IP[4] = {10, 0, 0, 1};
static unsigned pings;
int net_open(const char* name) { if (strcmp(name, "sim")) { fprintf(stderr, "only --net sim here\n"); return 1; } return 0; }
int net_rd(void* f, size_t max) {
    if (inbox.empty()) return 0;
    size_t n = inbox.front().size(); if (n > max) n = max;
    memcpy(f, inbox.front().data(), n); inbox.pop_front();
    return n;
}
void net_wr(const void* f, size_t n) {
    std::vector<uint8_t> p((const uint8_t*)f, (const uint8_t*)f + n);
    if (n < 34) return;
    auto swap = [&](size_t a, size_t b, size_t k) { for (size_t i = 0; i < k; i++) std::swap(p[a + i], p[b + i]); };
    if (p[12] == 8 && p[13] == 6 && n >= 42 && p[21] == 1 && !memcmp(&p[38], IP, 4)) {      // who has 10.0.0.1?
        p[21] = 2; swap(22, 32, 10); memcpy(&p[22], MAC, 6);
    } else if (p[12] == 8 && p[13] == 0 && p[23] == 1 && !memcmp(&p[30], IP, 4) && n >= 42 && p[34] == 8) {
        swap(26, 30, 4); p[34] = 0;
        uint32_t sum = (p[36] << 8 | p[37]) + 0x0800; sum = (sum & 0xFFFF) + (sum >> 16);   // the checksum loses the 8
        p[36] = sum >> 8; p[37] = sum; pings++;
    } else return;
    memcpy(&p[0], &p[6], 6); memcpy(&p[6], MAC, 6);
    inbox.push_back(p);
}
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    std::vector<char*> mine;
    for (int i = 0; i < argc; i++) if (argv[i][0] != '+') mine.push_back(argv[i]);
    cyc_max = strtoull(arg("max=", "3000000000").c_str(), nullptr, 0);
    after = arg("after=", "# ");
    std::string raw = arg("type=", "");
    for (size_t i = 0; i < raw.size(); i++)
        if (raw[i] == '\\' && i + 1 < raw.size() && raw[i + 1] == 'n') { type_ += '\n'; i++; }
        else if (raw[i] == '\\' && i + 1 < raw.size() && raw[i + 1] == ']') { type_ += '\x1d'; i++; }
        else type_ += raw[i];
    top = new Vrv64_board_sim;
    top->rst_n = 0; top->clk = 0; top->eval();
    for (int i = 0; i < 5; i++) clock_();
    top->rst_n = 1; top->eval();
    int r;
    mine.push_back(nullptr);
    r = host_main(mine.size() - 1, mine.data());
    if (r == 0 && strlen(arg("leave=", "").c_str())) {          // left with Ctrl-] (\\] in +type): alone for so many clocks, then attached again
        for (uint64_t n = strtoull(arg("leave=", "").c_str(), nullptr, 0); n; n--) clock_();
        for (char*& a : mine) if (a && !strcmp(a, "boot")) a = (char*)"attach";
        typing = false;
        r = host_main(mine.size() - 1, mine.data());
    }
    fflush(stdout);
    fprintf(stderr, "--- %llu clocks, %u pings answered\n", (unsigned long long)cyc, pings);
    top->final(); delete top;
    return r;
}

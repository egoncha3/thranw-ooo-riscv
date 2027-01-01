// How far ahead should the L2 prefetch? The D$'s misses (16 KiB, 4 ways) on a recorded trace, against a 256 KiB L2 whose
// prefetch keeps N lines ahead: cycles that loads and stores wait for memory, an upper limit as nothing overlaps.
//   l2ahead TRACE [memory latency]
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>
using namespace std;
struct Rec { uint32_t pc, a, cyc, n; };
struct Line { uint32_t tag = ~0u; uint64_t at = 0; uint32_t ready = 0; bool pf = false; };
struct Cache { int sets, ways; vector<Line> l; uint64_t now = 0;
    Cache(int kb, int w) : sets(kb * 32 / w), ways(w), l(kb * 32) {}
    Line* find(uint32_t x) { Line* s = &l[size_t(x % sets) * ways]; for (int i = 0; i < ways; i++) if (s[i].tag == x) return s + i; return nullptr; }
    Line* put(uint32_t x) { Line* s = &l[size_t(x % sets) * ways], *v = s; for (int i = 1; i < ways; i++) if (s[i].at < v->at) v = s + i; *v = Line(); v->tag = x; v->at = ++now; return v; } };
int main(int argc, char** argv) {
    FILE* f = fopen(argv[1], "rb"); fseek(f, 0, SEEK_END); size_t n = ftell(f) / 16; rewind(f); vector<Rec> t(n); n = fread(t.data(), 16, n, f);
    uint32_t lat = argc > 2 ? atoi(argv[2]) : 30; double ki = t.back().n / 1000., mc = t.back().cyc / 100.;
    printf("lines ahead, across pages | misses/1000: loads, stores | late/1000: loads, stores | waiting, %% of all cycles: loads, stores | memory reads/1000, prefetches used\n");
    for (int cross = 0; cross < 2; cross++) for (int N : {0, 1, 2, 3, 4, 6, 8}) {
        Cache d(16, 4), l2(256, 4); uint64_t m[2] = {}, late[2] = {}, w[2] = {}, rm = 0, pf = 0, used = 0; uint32_t bus = 0;
        auto mem = [&](uint32_t t0) { rm++; if (int32_t(bus - t0) < 0) bus = t0; bus += 4; return bus + lat + 5; };        // one line per 4 cycles
        for (auto& r : t) { uint32_t x = r.a >> 5; int st = r.a & 1; if (Line* p = d.find(x)) { p->at = ++d.now; continue; } d.put(x);
            Line* p = l2.find(x); bool first = p && p->pf, hit = p;
            if (p) { p->at = ++l2.now; if (first) { used++; p->pf = false; } int32_t q = p->ready - r.cyc; if (first && q > 0) { late[st]++; w[st] += q; } }
            else { p = l2.put(x); p->ready = mem(r.cyc); m[st]++; w[st] += p->ready - r.cyc; }
            if (first || !hit) for (int k = 1; k <= N; k++) if (cross || (x + k) >> 7 == x >> 7) if (!l2.find(x + k)) { Line* q = l2.put(x + k); q->pf = true; q->ready = mem(r.cyc); pf++; } }
        printf("%d %-24s| %5.2f %5.2f | %5.2f %5.2f | %4.1f%% %4.1f%% | %5.2f %3.0f%%\n", N, cross ? "yes" : "no", m[0] / ki, m[1] / ki, late[0] / ki, late[1] / ki, w[0] / mc, w[1] / mc, rm / ki, pf ? 100. * used / pf : 0.);
        if (!N && cross) continue;
    }
}

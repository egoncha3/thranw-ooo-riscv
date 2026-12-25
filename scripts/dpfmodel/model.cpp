// Data prefetchers in front of a 16 KiB, 4-way D$ and a 256 KiB L2 (which has its own next-2-lines
// prefetch), on a recorded address trace (scripts/record.py data): what misses remain, what it costs in traffic.
//   model TRACE cost_l2_hit cost_l2_miss [memory latency]     (costs: cycles a load miss takes on average, from the RTL)
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
using namespace std;
struct Rec { uint32_t pc, a, cyc, n; };
struct Line { uint32_t tag = ~0u; uint64_t at = 0; uint32_t ready = 0; bool pf = false; };
struct Cache {
    int sets, ways; vector<Line> l; uint64_t now = 0;
    Cache(int kb, int w) : sets(kb * 32 / w), ways(w), l(kb * 32) {}
    Line* find(uint32_t x) { Line* s = &l[size_t(x % sets) * ways]; for (int i = 0; i < ways; i++) if (s[i].tag == x) return s + i; return nullptr; }
    Line* put(uint32_t x) { Line* s = &l[size_t(x % sets) * ways], *v = s; for (int i = 1; i < ways; i++) if (s[i].at < v->at) v = s + i;
        *v = Line(); v->tag = x; v->at = ++now; return v; }
    void use(Line* p) { p->at = ++now; }
};
struct Stride { uint32_t pc = 0, last = 0; int st = 0, conf = 0; };
struct Stream { uint32_t line = 0; int dir = 0, conf = 0; uint64_t at = 0; };
enum { NONE, NL, TNL, STRIDE, STREAM, STRIDE_NL };
struct Cfg { const char* name; int kind, ahead, size; int buf; int mc; };
int main(int argc, char** argv) {
    FILE* f = fopen(argv[1], "rb"); fseek(f, 0, SEEK_END); size_t n = ftell(f) / 16; rewind(f);
    vector<Rec> t(n); n = fread(t.data(), 16, n, f);
    double ch = atof(argv[2]), cm = atof(argv[3]); int lat = argc > 4 ? atoi(argv[4]) : 30;
    const int LH = 7, LM = lat + 9;
    double ki = t.back().n / 1000.0, base = 0;
    printf("%zu accesses, %.0f k instructions\n", n, ki);
    printf("%-26s| load misses/1000: L2 hit, L2 miss, late | stores | prefetches/1000, used | L2 reads/1000 | memory reads/1000 | est. cycles saved, %% of %u M\n", "", t.back().cyc / 1000000);
    Cfg cs[] = {{"none", NONE, 0, 0, 0, 0}, {"next line on a miss", NL, 1, 0, 0, 0}, {"tagged next line", TNL, 1, 0, 0, 0}, {"tagged next line, buffer 16", TNL, 1, 0, 16, 0}, {"tagged next 2", TNL, 2, 0, 0, 0},
        {"stride 64, 1 ahead", STRIDE, 1, 64, 0, 2}, {"stride 64, 2 ahead", STRIDE, 2, 64, 0, 2}, {"stride 64, 4 ahead", STRIDE, 4, 64, 0, 2}, {"stride 256, 2 ahead", STRIDE, 2, 256, 0, 2}, {"stride 256, 4 ahead", STRIDE, 4, 256, 0, 2},
        {"stride 256, 2, buffer 16", STRIDE, 2, 256, 16, 2}, {"stream 8, 1 ahead", STREAM, 1, 8, 0, 1}, {"stream 8, 2 ahead", STREAM, 2, 8, 0, 1}, {"stream 8, 4 ahead", STREAM, 4, 8, 0, 1},
        {"stream 16, 2 ahead", STREAM, 2, 16, 0, 1}, {"stream 8, 2, buffer 16", STREAM, 2, 8, 16, 1}, {"stream 8, 2, 3 in a row", STREAM, 2, 8, 0, 2}, {"stream 8 + stride 64, 2", STRIDE_NL, 2, 64, 0, 2}};
    for (auto& c : cs) {
        Cache d(16, 4), l2(256, 4); vector<Line> buf(c.buf); vector<Stride> tab(c.size + 1); Stream str[16]; uint64_t now = 0;
        uint64_t lh = 0, lm = 0, late = 0, sm = 0, pf = 0, used = 0, r2 = 0, rm = 0; double cost = 0;
        auto fetch2 = [&](uint32_t x, uint32_t t0) -> pair<uint32_t, bool> {     // read of the L2: when is it there, did it hit
            r2++; Line* p = l2.find(x); bool hit = p, first = p && p->pf; uint32_t when = t0 + LH;
            if (p) { l2.use(p); p->pf = false; if (int32_t(p->ready - t0) > LH) { when = p->ready; hit = int32_t(p->ready - t0) < LM / 2; } }
            else { rm++; p = l2.put(x); p->ready = when = t0 + LM; }
            for (int k = first ? 2 : 1; (first || !hit) && k <= 2; k++) { uint32_t y = x + k; if (y >> 7 == x >> 7 && !l2.find(y)) { rm++; Line* q = l2.put(y); q->pf = true; q->ready = t0 + LM + 4 * k; } }
            return {when, hit};
        };
        auto prefetch = [&](uint32_t x, uint32_t from, uint32_t t0) {
            if (x >> 7 != from >> 7 || d.find(x)) return;
            for (auto& b : buf) if (b.tag == x) return;
            pf++; auto r = fetch2(x, t0);
            Line* p; if (c.buf) { p = &*min_element(buf.begin(), buf.end(), [](const Line& a, const Line& b) { return a.at < b.at; }); *p = Line(); p->tag = x; p->at = ++now; } else p = d.put(x);
            p->pf = true; p->ready = r.first;
        };
        auto stream = [&](uint32_t x, uint32_t t0) {                              // on a miss or first use
            int n = min(c.size, 16); if (c.kind == STRIDE_NL) n = 8;
            for (int i = 0; i < n; i++) if (str[i].at && (x == str[i].line + 1 || x == str[i].line - 1 || x == str[i].line)) {
                Stream& s = str[i]; int dir = int(x - s.line); s.at = ++now; if (!dir) return;
                if (dir == s.dir) s.conf++; else { s.dir = dir; s.conf = 1; } s.line = x;
                int need = c.kind == STRIDE_NL ? 1 : c.mc; if (s.conf >= need) for (int k = 1; k <= c.ahead; k++) prefetch(x + k * dir, x, t0); return; }
            Stream* v = str; for (int i = 1; i < n; i++) if (str[i].at < v->at) v = &str[i]; *v = {x, 0, 0, ++now};
        };
        for (auto& r : t) {
            uint32_t x = r.a >> 5; bool st = r.a & 1, other = r.a & 2, miss = false, first = false; Line* p = d.find(x);
            if (!p) for (auto& b : buf) if (b.tag == x) { Line k = b; b.tag = ~0u; b.at = 0; p = d.put(x); p->ready = k.ready; p->pf = true; break; }
            if (p) {
                d.use(p); first = p->pf; if (first) { used++; p->pf = false; }
                int32_t w = p->ready - r.cyc;
                if (first && w > 0 && !st) { late++; cost += w > LH ? min(cm, cm * w / LM) : ch * w / LH; }
            } else {
                miss = true; auto q = fetch2(x, r.cyc); p = d.put(x); p->ready = q.first;
                if (st) sm++; else if (q.second) { lh++; cost += ch; } else { lm++; cost += cm; }
            }
            if (other) continue;
            if ((c.kind == NL && miss) || (c.kind == TNL && (miss || first))) for (int k = (first ? c.ahead : 1); k <= c.ahead; k++) prefetch(x + k, x, r.cyc);
            if ((c.kind == STREAM || c.kind == STRIDE_NL) && (miss || first)) stream(x, r.cyc);
            if ((c.kind == STRIDE || c.kind == STRIDE_NL) && !st && r.pc) {
                Stride& s = tab[(r.pc >> 1 ^ r.pc >> 9) % c.size];
                if (s.pc != r.pc) s = {r.pc, r.a, 0, 0};
                else { int dl = int(r.a & ~3u) - int(s.last & ~3u); if (dl == s.st && dl) { if (s.conf < 3) s.conf++; } else { s.conf = 0; s.st = dl; } s.last = r.a;
                    if (s.conf >= c.mc && abs(s.st) < 2048) { int step = abs(s.st) < 32 ? (s.st > 0 ? 32 : -32) : s.st; uint32_t was = 0;
                        if (abs(s.st) >= 32 || (r.a >> 5) != ((r.a - s.st) >> 5) || s.conf == c.mc) for (int k = 1; k <= c.ahead; k++) { uint32_t y = (r.a + k * step) >> 5; if (y != was) prefetch(y, x, r.cyc); was = y; } } }
            }
        }
        if (c.kind == NONE) base = cost;
        printf("%-26s| %5.2f %5.2f %5.2f | %5.2f | %5.2f %3.0f%% | %5.2f | %5.2f | %5.2f M %5.1f%%\n", c.name, lh / ki, lm / ki, late / ki, sm / ki, pf / ki, pf ? 100. * used / pf : 0., r2 / ki, rm / ki,
               (base - cost) / 1e6, 100 * (base - cost) / t.back().cyc);
    }
}

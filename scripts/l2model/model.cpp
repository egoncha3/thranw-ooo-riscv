// Hit rates of a second-level cache, from the bursts that reached the RAM (trace.sh).
//   model TRACE [thousands of instructions, default 45000]
// Least recently used. A line that is written whole is not fetched. "buddy": a read that
// misses also fetches the other half of its 64 bytes. "N": it fetches the next N lines, and the first
// use of a prefetched line the one N further on, all within 4 KiB.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>
struct Req { uint32_t a; uint8_t w, id, one; };
const char* names[] = {" 1 ", " 2 ", " 3 ", " 4 "};
struct Line { uint32_t tag; uint64_t at; bool v, d, pf; };
int main(int argc, char** argv) {
    std::vector<Req> t; char k; unsigned id, len, a;
    FILE* f = fopen(argv[1], "r");
    while (fscanf(f, " %c %x %x %x", &k, &id, &len, &a) == 4) t.push_back({a, k == 'W', (uint8_t)id, len == 0});
    double ki = argc > 2 ? atof(argv[2]) : 45000;
    size_t rd = 0, rdi = 0; for (auto& r : t) if (!r.w) { rd++; rdi += (r.id & 12) == 8; }
    printf("reads %.2f per 1000 instructions (I$ %.2f, rest %.2f), writes %.2f\n", rd / ki, rdi / ki, (rd - rdi) / ki, (t.size() - rd) / ki);
    printf("  KB ways line buddy | read hits  I$    D$   | misses/1000 (D$) | fetched, written back (32-byte units/1000) | prefetches used\n");
    for (int kb : {64, 128, 256, 512, 1024, 2048}) for (int ways : {4, 8}) for (int mode = 0; mode < 7; mode++) {
        int lb = mode == 1 ? 6 : 5, sets = (kb << 10) >> lb; sets /= ways;
        std::vector<Line> c(size_t(sets) * ways); uint64_t now = 0;
        bool first = false; size_t hit[2] = {0, 0}, miss[2] = {0, 0}, fetch = 0, wb = 0, pf = 0, pfu = 0;
        auto look = [&](uint32_t line, bool w, bool whole, bool prefetch) {
            Line* s = &c[size_t(line % sets) * ways]; uint32_t tag = line / sets; Line* v = s; now++;
            for (int i = 0; i < ways; i++) if (s[i].v && s[i].tag == tag) {
                if (prefetch) return true;
                s[i].at = now; s[i].d |= w; first = s[i].pf; if (first) { pfu++; s[i].pf = false; } return true;
            }
            for (int i = 0; i < ways; i++) { if (!s[i].v) { v = &s[i]; break; } if (s[i].at < v->at) v = &s[i]; }
            if (v->v && v->d) wb += 1 << (lb - 5);
            *v = {tag, now, true, w, prefetch}; if (!whole) fetch += 1 << (lb - 5); if (prefetch) pf++;
            return false;
        };
        for (auto& r : t) {
            uint32_t line = r.a >> lb; first = false; bool h = look(line, r.w, r.w && !r.one && lb == 5, false);
            if (!r.w) { int d = (r.id & 12) != 8; (h ? hit : miss)[d]++; if (!h && mode == 2) look(line ^ 1, false, false, true);
                auto ahead = [&](int k) { if ((line + k) >> 7 == line >> 7) look(line + k, false, false, true); };
                int n = mode - 2; bool f = first;
                if (mode > 2 && !h) for (int k = 1; k <= n; k++) ahead(k); else if (mode > 2 && f) ahead(n); }
        }
        double H = hit[0] + hit[1];
        printf("%5d %d %3d %s | %5.1f%% %5.1f%% %5.1f%% | %5.2f (%5.2f) | %5.2f %5.2f | %.0f%%\n", kb, ways, 1 << lb, mode > 2 ? names[mode - 3] : mode == 2 ? "yes" : " - ", 100 * H / rd,
               100. * hit[0] / (hit[0] + miss[0] + 1), 100. * hit[1] / (hit[1] + miss[1] + 1), (miss[0] + miss[1]) / ki, miss[1] / ki, fetch / ki, wb / ki, pf ? 100. * pfu / pf : 0.);
    }
}

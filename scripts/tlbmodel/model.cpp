// TLBs on a recorded trace of page accesses (scripts/record.py tlb): first-level sizes, a shared second level, a cache of page-table
// pointers in the walker, and what the flushes cost.   model TRACE cycles_per_pte_read cycles_second_level_hit
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <unordered_map>
#include <unordered_set>
#include <vector>
using namespace std;
struct Ev { uint32_t k, v; };
struct E { bool v = false; uint32_t vpn = 0; uint8_t lv = 0; uint32_t as = 0; uint64_t at = 0; };
static bool hits(const E& e, uint32_t vpn, uint32_t as) { return e.v && e.as == as && e.vpn >> 9 * e.lv == vpn >> 9 * e.lv; }
struct Full { vector<E> e; size_t next = 0; bool lru; uint64_t now = 0; Full(int n, bool l = false) : e(n), lru(l) {}
    bool look(uint32_t v, uint32_t as) { for (auto& x : e) if (hits(x, v, as)) { x.at = ++now; return true; } return false; }
    void fill(uint32_t v, int lv, uint32_t as) { if (e.empty()) return; size_t k = next; if (lru) { k = 0; for (size_t i = 0; i < e.size(); i++) if (!e[i].v) { k = i; break; } else if (e[i].at < e[k].at) k = i; } else next = (next + 1) % e.size(); e[k] = {true, v, uint8_t(lv), as, ++now}; }
    void flush() { for (auto& x : e) x.v = false; }
    void drop(uint32_t v) { for (auto& x : e) if (x.vpn >> 9 * x.lv == v >> 9 * x.lv) x.v = false; } };
struct Set { int sets, ways; vector<E> e; uint64_t now = 0; Set(int n, int w) : sets(n / w), ways(w), e(n) {}
    E* set(uint32_t v) { return &e[size_t(v % sets) * ways]; }
    bool look(uint32_t v, uint32_t as) { if (e.empty()) return false; E* s = set(v); for (int i = 0; i < ways; i++) if (hits(s[i], v, as)) { s[i].at = ++now; return true; } return false; }
    void fill(uint32_t v, uint32_t as) { if (e.empty()) return; E* s = set(v); int k = 0; for (int i = 0; i < ways; i++) if (!s[i].v) { k = i; break; } else if (s[i].at < s[k].at) k = i; s[k] = {true, v, 0, as, ++now}; }
    void flush() { for (auto& x : e) x.v = false; }
    void drop(uint32_t v) { if (!e.empty()) { E* s = set(v); for (int i = 0; i < ways; i++) if (s[i].vpn == v) s[i].v = false; } } };
struct Cfg { const char* name; int l1i, l1d; bool lru; int l2, ways, big, pwc; int mode; };  // mode 0: flush everything; 1: SFENCE with an address drops one page; 2: and ASIDs
int main(int argc, char** argv) {
    FILE* f = fopen(argv[1], "rb"); fseek(f, 0, SEEK_END); size_t n = ftell(f) / 8; rewind(f); vector<Ev> t(n); n = fread(t.data(), 8, n, f);
    double cr = atof(argv[2]), ch = atof(argv[3]);
    unordered_map<uint32_t, int> lev; size_t c[10] = {}; uint32_t first = 0, last = 0; unordered_set<uint32_t> spaces;
    for (auto& e : t) { c[e.k]++; if (e.k == 6) lev[e.v & 0x7FFFFFF] = e.v >> 27; if (e.k == 7) { if (!first) first = e.v; last = e.v; } if (e.k == 3) spaces.insert(e.v); }
    double ki = (last - first) / 1000.;
    size_t lv[3] = {}; for (auto& e : t) if (e.k == 6) lv[e.v >> 27]++;
    printf("%.0f k instructions. data accesses %zu, page changes of fetch %zu; satp writes %zu (%zu values), SFENCE.VMA all %zu, one page %zu, with an ASID %zu\n", ki, c[1] + c[2], c[0], c[3], spaces.size(), c[4], c[5], c[9]);
    printf("walks %zu (4 KiB %zu, 2 MiB %zu, 1 GiB %zu), PTE reads %zu\n", c[6], lv[0], lv[1], lv[2], c[8]);
    printf("%-46s| walks/1000: fetch, data | second level hits | PTE reads/1000 | cycles, M\n", "");
    Cfg cs[] = {{"8 + 8 entries (now)", 8, 8, 0, 0, 1, 0, 0, 0}, {"16 + 16", 16, 16, 0, 0, 1, 0, 0, 0}, {"32 + 32", 32, 32, 0, 0, 1, 0, 0, 0}, {"8 + 8, LRU", 8, 8, 1, 0, 1, 0, 0, 0},
        {"8 + 8, walker caches 4 pointers", 8, 8, 0, 0, 1, 0, 4, 0}, {"8 + 8, walker caches 8 pointers", 8, 8, 0, 0, 1, 0, 8, 0}, {"8 + 8, walker caches 16 pointers", 8, 8, 0, 0, 1, 0, 16, 0},
        {"second level 64", 8, 8, 0, 64, 4, 8, 0, 0}, {"second level 128", 8, 8, 0, 128, 4, 8, 0, 0}, {"second level 256", 8, 8, 0, 256, 4, 8, 0, 0}, {"second level 512", 8, 8, 0, 512, 4, 8, 0, 0}, {"second level 1024", 8, 8, 0, 1024, 4, 8, 0, 0},
        {"512, no 2 MiB pages", 8, 8, 0, 512, 4, 0, 0, 0}, {"512 + 8 pointers", 8, 8, 0, 512, 4, 8, 8, 0}, {"512 + 16 pointers", 8, 8, 0, 512, 4, 8, 16, 0}, {"16 + 16, 512 + 8 pointers", 16, 16, 0, 512, 4, 8, 8, 0}, {"32 + 32, 512 + 8 pointers", 32, 32, 0, 512, 4, 8, 8, 0},
        {"512 + 8, one-page SFENCE drops one page", 8, 8, 0, 512, 4, 8, 8, 1}, {"1024 + 8, one-page SFENCE", 8, 8, 0, 1024, 4, 8, 8, 1}, {"512 + 8, one page, ASIDs", 8, 8, 0, 512, 4, 8, 8, 2}, {"1024 + 8, one page, ASIDs", 8, 8, 0, 1024, 4, 8, 8, 2}, {"1024 + 16, one page, ASIDs", 8, 8, 0, 1024, 4, 8, 16, 2},
        {"only 8 pointers, one-page SFENCE", 8, 8, 0, 0, 1, 0, 8, 1}, {"64, no 2 MiB, 8 pointers, one page", 8, 8, 0, 64, 4, 0, 8, 1}, {"128, no 2 MiB, 8 pointers, one page", 8, 8, 0, 128, 4, 0, 8, 1}, {"256, no 2 MiB, 8 pointers, one page", 8, 8, 0, 256, 4, 0, 8, 1}, {"512, no 2 MiB, 8 pointers, one page", 8, 8, 0, 512, 4, 0, 8, 1}, {"256, no 2 MiB, 4 pointers, one page", 8, 8, 0, 256, 4, 0, 4, 1}, {"16 + 16, 256, no 2 MiB, 8, one page", 16, 16, 0, 256, 4, 0, 8, 1}};
    for (auto& g : cs) {
        Full i1(g.l1i, g.lru), d1(g.l1d, g.lru), big(g.big), p1(g.pwc ? g.pwc : 0), p2(g.pwc ? 4 : 0); Set l2(g.l2, g.ways); uint32_t as = 0; size_t w[2] = {}, h2 = 0, rd = 0;
        for (auto& e : t) switch (e.k) {
            case 0: case 1: case 2: { bool fe = e.k == 0; Full& l = fe ? i1 : d1; if (l.look(e.v, as)) break;
                auto it = lev.find(e.v); int L = it == lev.end() ? 0 : it->second;
                if (l2.look(e.v, as) || big.look(e.v, as)) { h2++; l.fill(e.v, L, as); break; }
                w[!fe]++; int reads = 3 - L;                                      // pointers: p2 to the 2 MiB level's table, p1 to the 4 KiB level's
                if (g.pwc) { if (L == 0 && p1.look(e.v, as)) reads = 1; else if (L <= 1 && p2.look(e.v, as)) reads = 2 - L; if (L == 0 && reads > 1) p1.fill(e.v, 1, as); if (L <= 1 && reads == 3 - L) p2.fill(e.v, 2, as); }
                rd += reads; l.fill(e.v, L, as); if (L) big.fill(e.v, L, as); else l2.fill(e.v, as); break; }
            case 3: if (g.mode == 2) { as = e.v; break; } [[fallthrough]];
            case 4: i1.flush(); d1.flush(); l2.flush(); big.flush(); p1.flush(); p2.flush(); break;
            case 5: if (!g.mode) { i1.flush(); d1.flush(); l2.flush(); big.flush(); p1.flush(); p2.flush(); } else { i1.drop(e.v); d1.drop(e.v); l2.drop(e.v); big.drop(e.v); p1.flush(); p2.flush(); } break;
        }
        printf("%-46s| %5.2f %5.2f | %5.2f | %5.2f | %5.2f\n", g.name, w[0] / ki, w[1] / ki, h2 / ki, rd / ki, (rd * cr + h2 * ch + (w[0] + w[1]) * 2 * (g.l2 != 0)) / 1e6);
    }
}

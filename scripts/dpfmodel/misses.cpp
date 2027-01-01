// What the D$'s misses are, on a recorded trace (scripts/record.py data): first touches, capacity, conflicts, and other shapes.
//   misses TRACE [thousands of instructions at the end to look at, default 45000]
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <list>
#include <unordered_map>
#include <unordered_set>
#include <vector>
using namespace std;
struct Rec { uint32_t pc, a, cyc, n; };
struct Cache { int sets, ways; vector<pair<uint32_t, uint64_t>> l; uint64_t now = 0; Cache(int kb, int w) : sets(kb * 32 / w), ways(w), l(kb * 32, {~0u, 0}) {}
    bool use(uint32_t x) { auto* s = &l[size_t(x % sets) * ways]; int v = 0; for (int i = 0; i < ways; i++) { if (s[i].first == x) { s[i].second = ++now; return true; } if (s[i].second < s[v].second) v = i; } s[v] = {x, ++now}; return false; } };
int main(int argc, char** argv) {
    FILE* f = fopen(argv[1], "rb"); fseek(f, 0, SEEK_END); size_t n = ftell(f) / 16; rewind(f); vector<Rec> t(n); n = fread(t.data(), 16, n, f);
    uint32_t from = t.back().n - 1000 * (argc > 2 ? atoi(argv[2]) : 45000); double ki = (t.back().n - from) / 1000.;
    struct { const char* n; Cache c; size_t m[2] = {}; } s[] = {{"16 KiB, 4 ways (now)", Cache(16, 4)}, {"16 KiB, 8 ways", Cache(16, 8)}, {"32 KiB, 8 ways", Cache(32, 8)}, {"64 KiB, 16 ways", Cache(64, 16)}, {"16 KiB, fully associative", Cache(16, 512)}};
    unordered_set<uint32_t> seen; size_t first[2] = {};
    for (auto& r : t) { uint32_t x = r.a >> 5; int st = r.a & 1; bool in = int32_t(r.n - from) >= 0; for (auto& c : s) if (!c.c.use(x) && in) c.m[st]++; if (seen.insert(x).second && in) first[st]++; }
    printf("misses per 1000 instructions: loads, stores\n");
    for (auto& c : s) printf("%-28s %6.2f %6.2f\n", c.n, c.m[0] / ki, c.m[1] / ki);
    printf("%-28s %6.2f %6.2f\n", "first touch of a line", first[0] / ki, first[1] / ki);
}

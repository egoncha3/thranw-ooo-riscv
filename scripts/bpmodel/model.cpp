// Trace-driven model of rtl/rv64_bpu.sv, to try predictor designs before writing RTL:
//
//     g++ -O2 -std=c++17 -o build/bpmodel scripts/bpmodel/model.cpp
//     build/bpmodel TRACE KEY=VALUE ...          e.g. build/bpmodel build/ubuntu.tr sets=2048
//
// Without options it is the predictor in rtl/ (RTL below); old=1 is the one before (gshare, 128 x 2 BTB).
// Traces: trace.py (kernels), or +trace=FILE of linux/sim_main.cpp (anything that runs on the SoC).
// Check it against the RTL's number of mispredicts before believing anything else. Ubuntu (45 million
// instructions), RTL in-order: old 916139, new about 82000; model: 906067 and 81401.
//
// It follows fetch group by fetch group, as rv64_fetch does, on the correct path only: wrong paths and what
// they train are left out. Training comes `delay` groups after the prediction, and at once after a mispredict
// (by then everything older has been resolved).
//
// Output: mispredicts, by cause:
//   btb-dir / btb-jal / btb-ind   taken branch, direct or indirect jump that the BTB didn't know
//   dir                           known branch, wrong direction        tgt   known direct one, wrong target
//   ind, ret                      known indirect jump / return, wrong target
//   false                         no jump there at all (an alias or old code)
// `ovr`: groups where the tagged tables change the simple predictor's answer (a bubble each, if they answer
// a cycle later). RESYNC: the path had to be picked up again, after a false hit. Per kernel mispredicts
// follow if the trace has markers.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <vector>
using namespace std;
typedef uint64_t u64; typedef uint32_t u32; typedef uint8_t u8;

#pragma pack(push, 1)
struct Rec { u64 pc, next; u8 kind, len, rd, rs1; u32 insts; };   // 0 branch, 1 JAL, 2 JALR, 8 fetch restarts, 9 marker
#pragma pack(pop)

// The RTL's settings
static const char* RTL = "sets=4096 tagw=16 hash=1 lru1=3 stampb=4 stampu=12 tie=1 ras=8 base=0 bb=10 place=2 "
    "tage=5 tb=9 tt=8 h0=4 h1=12 h2=30 h3=80 h4=200 uperiod=0 usealt=0 hist=2 path=2 tagh=1 norec=1 "
    "itt=0 ittage=1 ittlast=2 ittb=9 ittt=8 ih0=32 snap=1 delay=4 stale=1";

static map<string, int> P, used;
static int p(const char* k, int d) { used[k] = 1; auto i = P.find(k); return i == P.end() ? d : i->second; }

enum { BRANCH, JUMP, RET, CALL };

// ---- global history, newest bit in w[0] bit 0
struct Hist {
    static const int W = 5;
    u64 w[W] = {0};
    void push(u32 bits, int n) {
        for (int i = W - 1; i > 0; i--) w[i] = w[i] << n | w[i - 1] >> (64 - n);
        w[0] = w[0] << n | (bits & ((1u << n) - 1));
    }
    u32 fold(int len, int width) const {                       // XOR of `width`-bit pieces of the last `len` bits
        u64 r = 0;
        for (int at = 0; at < len; at += width) {
            int n = len - at < width ? len - at : width, i = at >> 6, s = at & 63;
            u64 v = w[i] >> s; if (s && i + 1 < W) v |= w[i + 1] << (64 - s);
            r ^= v & ((1ull << n) - 1);
        }
        return u32(r);
    }
};

struct Btb { bool v = false; u64 tag = 0; u8 off = 0, kind = 0, len = 0; bool ind = false; u64 tgt = 0; };

static const int MAXT = 8;
struct Ent { u32 tag = ~0u; signed char c = 0; u8 u = 0; };     // tagged direction entry: c -4..3
struct IEnt { u32 tag = ~0u; u64 tgt = 0; u8 c = 0, u = 0; };

struct Look {                                                    // what a group's checkpoint holds
    u64 pc; Hist h;                                              // before the group
    u64 ppc; Hist ph;                                            // the group before it, and its history
    u32 ix[MAXT], tg[MAXT], iix[MAXT], itg[MAXT];
    bool none;                                               // (norec)
    signed char bim[4]; Ent e[MAXT][4]; int way[4];          // (snap=1)
};
struct Train { long at; Look l; Rec r; int kind; bool ind, taken; };

struct Model {
    // --- parameters
    int sets = p("sets", 128), ways = p("ways", 2), tagw = p("tagw", 20);
    int bb = p("bb", 10), gb = p("gb", 10), base = p("base", 2);    // base: 0 bimodal, 1 gshare, 2 with chooser
    int ras_n = p("ras", 4), delay = p("delay", 2);
    int hmode = p("hist", 0);        // 0: outcome of known branches, PATH bits per indirect  1: + path: target bits per taken jump
    int hbits = p("ghr", 12), path = p("path", 3);
    int ib = p("itb", 8), itmode = p("itt", 1);
    int NT = p("tage", 0), tb = p("tb", 9), tt = p("tt", 9), ahead = p("ahead", 1);
    int hl[MAXT], ubits = p("ubits", 1), uperiod = p("uperiod", 18), nalloc = p("nalloc", 1), usealt = p("usealt", 1);
    int tagh = p("tagh", 0);         // history in the tags: 0: up to this group, 1: only up to the one before, one fold
    int snap = p("snap", 0);         // 1: training works from what the prediction read (no second read port)
    int norec = p("norec", 0);       // 1: no tagged lookup (and no training of those tables) for the first group after a redirect
                                     // 2: only TAGE
    int cbits = p("cbits", 3);
    int NI = p("ittage", 0), itb = p("ittb", 7), ittt = p("ittt", 9), ihl[MAXT];
    int l2 = p("l2sets", 0), l2ways = p("l2ways", 2);
    int lru1 = p("lru1", 0);         // replace by 1: a bit per set (indexed like way 0), 2: a bit per entry, set when it trains, which clears the
                                     // other way's, 3: a time stamp per entry (stampb bits, in units of 1 << stampu trainings), instead of real ages
    int tie = p("tie", 0);           // equal stamps: way 0, or 1: any, 2: by a bit per set, 3: any, but an empty way 1 first
    int stampb = p("stampb", 6), stampu = p("stampu", 10);
    int ittlast = p("ittlast", 0);   // tagged indirect targets: 1: the last one, no confidence, 2: one 2-bit confidence per entry
    int hash = p("hash", 0);         // BTB set: 1: way 1 hashed with the tag (skewed), 2: both
    int jal = p("jaldec", 0);
    int place = p("place", 0);       // direction by the branch's place in the block, not by its BTB way: a bimodal counter
                                     // per parcel, tagged tables with a bank per 1: odd / even parcel, 2: half of the block
    int stale = p("stale", 0);       // the group fetched right after a mispredict doesn't see what that one taught yet
    // --- state
    vector<Btb> btb, btb2; vector<u32> age, age2; vector<u8> mru; u32 now = 0;
    vector<signed char> bim[4], gsh[4], cho[4];
    vector<pair<int, u64>> itt; vector<Ent> T[MAXT][4]; vector<IEnt> I[MAXT];
    Hist h, ph; u64 ppc = 0; vector<u64> ras; int alt = 0; u32 rnd = 1; long upd = 0, br_mp = 0;
    deque<Train> q; long grp = 0;
    long resync = 0, mp = 0, ovr = 0, ovr_good = 0, cls[8] = {0}, l2hit = 0, jalfix = 0, prov[MAXT + 1] = {0}, provbad[MAXT + 1] = {0};

    Model() {
        btb.resize(sets * ways); age.assign(sets * ways, 0); mru.assign(sets, 0);
        if (l2) { btb2.resize(l2 * l2ways); age2.assign(l2 * l2ways, 0); }
        for (int w = 0; w < 4; w++) { bim[w].assign(1 << bb, 1); gsh[w].assign(1 << gb, 1); cho[w].assign(1 << gb, 1); }
        itt.assign(1 << ib, {-1, 0});
        static const int dh[5][MAXT] = {{8, 24, 64}, {5, 12, 27, 64}, {4, 9, 20, 44, 96}, {4, 8, 16, 32, 64, 128}, {4, 8, 14, 26, 48, 90, 160}};
        for (int t = 0; t < NT; t++) {
            hl[t] = p(("h" + to_string(t)).c_str(), NT >= 3 ? dh[NT - 3][t] : 8 << (2 * t));
            for (int w = 0; w < (place ? 2 : ways); w++) T[t][w].resize(1 << tb);
        }
        static const int di[MAXT] = {6, 16, 40, 90};
        for (int t = 0; t < NI; t++) { ihl[t] = p(("ih" + to_string(t)).c_str(), di[t]); I[t].resize(1 << itb); }
    }
    static u32 mix(u64 blk, int n) { return u32(blk ^ blk >> n ^ blk >> (2 * n)); }
    void index(Look& l) {
        const Hist& hi = ahead ? l.ph : l.h; u64 b = (ahead ? l.ppc >> 1 : l.pc >> 3), c = l.pc >> 3;
        for (int t = 0; t < NT; t++) {
            l.ix[t] = (mix(b, tb) ^ hi.fold(hl[t], tb) ^ (t * 0x55)) & ((1 << tb) - 1);
            l.tg[t] = (mix(c, tt) ^ (tagh ? l.ph.fold(hl[t], tt) : l.h.fold(hl[t], tt) ^ l.h.fold(hl[t], tt - 1) << 1)) & ((1 << tt) - 1);
        }
        for (int t = 0; t < NI; t++) {
            l.iix[t] = (mix(b, itb) ^ hi.fold(ihl[t], itb)) & ((1 << itb) - 1);
            l.itg[t] = (mix(c, ittt) ^ (tagh ? l.ph.fold(ihl[t], ittt) : l.h.fold(ihl[t], ittt) ^ l.h.fold(ihl[t], ittt - 1) << 1)) & ((1 << ittt) - 1);
        }
    }
    u32 gx(const Look& l) const { return (l.pc >> 3 ^ l.h.w[0]) & ((1 << gb) - 1); }
    bool simple(const Look& l, int w, int off) const {
        if (place) w = off;
        u32 b = l.pc >> 3; bool pb = bim[w][b & ((1 << bb) - 1)] >= 2;
        if (base == 0) return pb;
        bool pg = gsh[w][gx(l)] >= 2;
        return base == 1 ? pg : cho[w][b & ((1 << gb) - 1)] >= 2 ? pg : pb;
    }
    int slot(int w, int off) const { return place == 1 ? off & 1 : place == 2 ? off >> 1 : w; }
    u32 tagof(const Look& l, int t, int off) const { return place ? l.tg[t] << 1 | (place == 1 ? off >> 1 : off & 1) : l.tg[t]; }
    // Direction of the branch in way w; provider table or -1
    bool direction(const Look& l, int w, int off, int* pt = nullptr, bool* altp = nullptr, bool* weak = nullptr) const {
        bool d = simple(l, w, off), a = d; int pr = -1; bool wk = false; int s = slot(w, off);
        if (!l.none) for (int t = 0; t < NT; t++) {
            const Ent& e = T[t][s][l.ix[t]];
            if (e.tag == tagof(l, t, off)) { a = d; d = e.c >= 0; pr = t; wk = e.c == 0 || e.c == -1; wk = wk && !e.u; }
        }
        if (pt) *pt = pr;
        if (altp) *altp = a;
        if (weak) *weak = wk;
        return usealt && wk && alt >= 0 ? a : d;
    }
    u64 btag(u64 pc, int n) const { return (pc >> 3) / n & ((1ull << tagw) - 1); }
    int ent(u64 pc, int w) const {
        u64 b = pc >> 3; if (hash > 1 || (hash && (w & 1))) b ^= b / sets;                  // (the tag stays as it is: no two blocks look the same)
        return int(b % sets) * ways + w;
    }
    int find(u64 pc, int off) const {
        for (int w = 0; w < ways; w++) { const Btb& e = btb[ent(pc, w)]; if (e.v && e.tag == btag(pc, sets) && e.off == off) return w; }
        return -1;
    }
    int victim1(u64 pc) const {
        if (lru1 == 1) return !mru[(pc >> 3) % sets];
        if (lru1 == 3) {                                          // the older one; (an entry not used for too long looks new)
            u32 m = (1 << stampb) - 1, t = now >> stampu;
            u32 a0 = (t - age[ent(pc, 0)]) & m, a1 = (t - age[ent(pc, 1)]) & m;
            if (tie && a0 == a1) return tie == 1 ? now & 1 : tie == 2 ? !mru[(pc >> 3) % sets] : !btb[ent(pc, 1)].v || !(now & 1);
            return a0 < a1;
        }
        if (lru1 == 2) return age[ent(pc, 0)] && !age[ent(pc, 1)];
        int v = 0; for (int w = 0; w < ways; w++) { if (!btb[ent(pc, w)].v) return w; if (age[ent(pc, w)] < age[ent(pc, v)]) v = w; }
        return v;
    }
    int victim(vector<Btb>& B, vector<u32>& A, int base_, int n) {
        int v = 0; for (int w = 0; w < n; w++) { if (!B[base_ + w].v) return w; if (A[base_ + w] < A[base_ + v]) v = w; }
        return v;
    }
    void bump(signed char& c, bool up, int lo, int hi) { if (up) { if (c < hi) c++; } else if (c > lo) c--; }

    void train(const Train& u) {
        const Rec& r = u.r; int off = r.pc >> 1 & 3, w = snap ? u.l.way[off] : find(r.pc, off); bool fresh = false;
        if (snap && u.kind == BRANCH) {
            bim[off][(r.pc >> 3) & ((1 << bb) - 1)] = u.l.bim[off];
            if (!u.l.none) for (int t = 0; t < NT; t++) T[t][off >> 1][u.l.ix[t]] = u.l.e[t][off >> 1];
        }
        now++; upd++;
        if (w < 0) {
            if (!u.taken) return;
            w = victim1(r.pc); fresh = true;
        }
        if (lru1 == 2) { age[ent(r.pc, 0)] = w == 0; age[ent(r.pc, 1)] = w == 1; } else age[ent(r.pc, w)] = lru1 == 3 ? now >> stampu : now;
        mru[(r.pc >> 3) % sets] = w;
        if (u.taken) {
            btb[ent(r.pc, w)] = {true, btag(r.pc, sets), u8(off), u8(u.kind), r.len, u.ind, r.next};
            if (l2) {
                int s2 = (r.pc >> 3) % l2, x = -1;
                for (int i = 0; i < l2ways; i++) { Btb& e = btb2[s2 * l2ways + i]; if (e.v && e.tag == btag(r.pc, l2) && e.off == off) x = i; }
                if (x < 0) x = victim(btb2, age2, s2 * l2ways, l2ways);
                btb2[s2 * l2ways + x] = {true, btag(r.pc, l2), u8(off), u8(u.kind), r.len, u.ind, r.next}; age2[s2 * l2ways + x] = now;
            }
        }
        if (u.kind == BRANCH) {
            int pr; bool a, wk, d = direction(u.l, w, off, &pr, &a, &wk), sp = simple(u.l, w, off); int s = slot(w, off);
            if (!fresh) { prov[pr + 1]++; provbad[pr + 1] += d != u.taken; }
            u32 b = r.pc >> 3; int y = place ? off : w; signed char &cb = bim[y][b & ((1 << bb) - 1)], &cg = gsh[y][gx(u.l)], &cc = cho[y][b & ((1 << gb) - 1)];
            bool pb = cb >= 2, pg = cg >= 2;
            if (fresh && p("initb", 0)) { cb = u.taken ? 2 : 1; }
            else if (pr < 0 || a == sp || !p("basesel", 0)) {
                if (pb != pg) bump(cc, pg == u.taken, 0, 3);
                bump(cb, u.taken, 0, 3); bump(cg, u.taken, 0, 3);
            }
            if (NT && !u.l.none) {
                int hi = (1 << (cbits - 1)) - 1, lo = -hi - 1, umax = (1 << ubits) - 1; bool pd = false;
                if (pr >= 0) {
                    Ent& e = T[pr][s][u.l.ix[pr]]; pd = e.c >= 0;
                    if (wk && pd != a) { if (a == u.taken) { if (alt < 7) alt++; } else if (alt > -8) alt--; }
                    if (pd != a) { if (pd == u.taken) { if (e.u < umax) e.u++; } else if (e.u) e.u--; }
                    bump(e.c, u.taken, lo, hi);
                }
                // a longer history, if the tables' own answer was wrong
                if ((pr >= 0 ? pd : d) != u.taken && pr < NT - 1 && !(fresh && p("nofresh", 1))) {
                    int from = pr + 1, left = nalloc; rnd = rnd * 1103515245 + 12345;
                    if (from < NT - 1 && (rnd >> 16 & 3) == 0) from++;
                    bool got = false;
                    for (int t = from; t < NT && left; t++) {
                        Ent& e = T[t][s][u.l.ix[t]];
                        if (!e.u) { e = {tagof(u.l, t, off), (signed char)(u.taken ? 0 : -1), 0}; got = true; left--; t += nalloc > 1; }
                    }
                    if (!got) for (int t = pr + 1; t < NT; t++) { Ent& e = T[t][s][u.l.ix[t]]; if (e.u) e.u--; }
                }
                if (uperiod && upd % (1l << uperiod) == 0) for (int t = 0; t < NT; t++) for (int k = 0; k < 4; k++) for (Ent& e : T[t][k]) e.u >>= 1;
            }
        }
        if (u.ind && u.l.none && norec == 1) {}
        else if (u.ind && ittlast == 2) for (int t = 0; t < NI; t++) {
            IEnt& e = I[t][u.l.iix[t]]; bool hit = e.tag == u.l.itg[t], good = hit && e.tgt == r.next;
            if (good) { if (e.c < 3) e.c++; } else if (e.c) e.c--; else e = {u.l.itg[t], r.next, 0, 0};
        } else if (u.ind && ittlast) { for (int t = 0; t < NI; t++) I[t][u.l.iix[t]] = {u.l.itg[t], r.next, 1, 0}; }
        else if (u.ind) {
            if (itmode) { auto x = ittx(u.l); itt[x.first] = {x.second, r.next}; }
            int pr = -1; for (int t = 0; t < NI; t++) if (I[t][u.l.iix[t]].tag == u.l.itg[t]) pr = t;
            bool good = false;
            if (pr >= 0) {
                IEnt& e = I[pr][u.l.iix[pr]]; good = e.tgt == r.next;
                if (good) { if (e.c < 3) e.c++; e.u = 1; } else if (e.c) { e.c--; } else { e.tgt = r.next; e.u = 0; }
            }
            if (!good && NI) {
                bool got = false;
                for (int t = pr + 1; t < NI && !got; t++) { IEnt& e = I[t][u.l.iix[t]]; if (!e.u) { e = {u.l.itg[t], r.next, 1, 0}; got = true; } }
                if (!got) for (int t = pr + 1; t < NI; t++) I[t][u.l.iix[t]].u = 0;
            }
        }
    }
    pair<u32, int> ittx(const Look& l) const {
        u32 g = l.h.w[0] & ((1 << hbits) - 1), b = l.pc >> 3;
        return {(b ^ g ^ g >> ib) & ((1 << ib) - 1), int((b ^ g >> 2) & 255)};
    }
    u64 indirect(const Look& l, u64 dflt) const {
        u64 t = dflt;
        if (itmode) { auto x = ittx(l); if (itt[x.first].first == x.second) t = itt[x.first].second; }
        if (!l.none || norec > 1) for (int i = 0; i < NI; i++) { const IEnt& e = I[i][l.iix[i]]; if (e.tag == l.itg[i]) t = e.tgt; }
        return t;
    }

    void run(const vector<Rec>& R) {
        size_t i = 0, N = R.size(); u64 pc = 0x80000000; vector<long> marks; bool after_redirect = false;
        while (i < N) {
            if (R[i].kind == 9) { marks.push_back(mp); i++; continue; }
            grp++;
            while (!q.empty() && q.front().at + delay <= grp) { train(q.front()); q.pop_front(); }
            u64 blk = pc >> 3; int o0 = pc >> 1 & 3;
            Look l; l.pc = pc; l.h = h; l.ppc = ppc; l.ph = ph; index(l); l.none = norec && after_redirect; after_redirect = false;
            if (snap) for (int o = 0; o < 4; o++) {
                l.bim[o] = bim[o][blk & ((1 << bb) - 1)]; l.way[o] = find(pc, o);
                for (int t = 0; t < NT; t++) l.e[t][o] = T[t][o & 1][l.ix[t]];
            }
            // ---- L2 BTB: what the first level lacks (counted: a bubble each)
            if (l2) for (int x = 0; x < l2ways; x++) {
                Btb& e = btb2[blk % l2 * l2ways + x];
                if (e.v && e.tag == btag(pc, l2) && e.off >= o0 && find(pc, e.off) < 0) {
                    int v = ent(pc, victim1(pc)); btb[v] = e; btb[v].tag = btag(pc, sets); age[v] = ++now; l2hit++;
                }
            }
            // ---- prediction
            int st = 9, sw = -1, nt = 9; bool swd = false, sdiff = false;
            for (int o = o0; o < 4 && st == 9; o++) {
                int w = find(pc, o); if (w < 0) continue;
                const Btb& e = btb[ent(pc, w)];
                bool d = e.kind != BRANCH || direction(l, w, o), sd = e.kind != BRANCH || simple(l, w, o);
                if (d != sd) { sdiff = true; swd = sd; }
                if (d) { st = o; sw = w; } else if (nt == 9) nt = o;
            }
            (void)swd;
            Btb e; if (sw >= 0) e = btb[ent(pc, sw)];
            u64 pt = 0; if (sw >= 0) { pt = e.tgt; if (e.kind == RET && !ras.empty()) pt = ras.back(); if (e.ind) pt = indirect(l, pt); }
            ovr += sdiff;
            // ---- what really happens in this block
            u64 cur = pc; bool ended = false; Hist hn = h; bool miss = false;
            while (i < N && !ended) {
                const Rec& r = R[i];
                if (r.kind == 9) { if (r.pc >> 3 == blk) { marks.push_back(mp); i++; continue; } break; }
                if (r.pc >> 3 != blk || r.pc < cur) break;
                int off = r.pc >> 1 & 3; if (off > st) break;                    // (false hit, below)
                if (r.kind == 8) {                                               // fetch starts again behind this one
                    if (nt < off) hn.push(0, 1);
                    i++; ended = true; after_redirect = true; pc = r.next; break;
                }
                bool taken = r.kind != 0 || r.next != r.pc + r.len, link = r.kind && (r.rd == 1 || r.rd == 5), l1 = r.rs1 == 1 || r.rs1 == 5;
                int kind = r.kind == 0 ? BRANCH : link ? CALL : r.kind == 2 && l1 ? RET : JUMP;
                bool ind = r.kind == 2 && kind != RET && !(link && r.rd == r.rs1);
                int w = find(r.pc, off); u64 pn = off == st ? pt : r.pc + r.len; bool ok = pn == r.next;
                if (jal && !ok && r.kind == 1) { jalfix++; ok = true; }
                if (!ok) {
                    miss = after_redirect = true; mp++;
                    cls[w < 0 ? (kind == BRANCH ? 0 : r.kind == 1 ? 1 : kind == RET ? 6 : 2) : kind == BRANCH ? ((off == st) != taken ? 3 : 4) : kind == RET ? 6 : ind ? 5 : 4]++;
                }
                // speculative state behind it (known, or corrected after the mispredict)
                if (taken || !ok) {
                    hn = h;
                    if (hmode == 0) {
                        if (kind == BRANCH) hn.push(taken, 1); else if (ind) hn.push(r.next >> 2, path); else if (nt < off) hn.push(0, 1);
                    } else {                                                      // every taken one, by where it goes
                        if (taken) hn.push(r.next >> 1 ^ r.next >> 4 ^ (hmode > 1 ? r.pc >> 1 : 0), ind ? path : hmode > 1 ? 2 : 1); 
                    }
                }
                if (kind == CALL) { ras.push_back(r.pc + r.len); if ((int)ras.size() > ras_n) ras.erase(ras.begin()); }
                else if (kind == RET && !ras.empty()) ras.pop_back();
                q.push_back({grp, l, r, kind, ind, taken});
                if (!ok) { while (int(q.size()) > (stale ? 1 : 0)) { train(q.front()); q.pop_front(); } }
                cur = r.pc + r.len; i++;
                if (!ok || taken) { ended = true; pc = r.next; if (off == 3 && r.len == 4 && taken) grp++; }
            }
            if (!ended) {
                if (st < 4 && i < N) {
                    mp++; cls[7]++; miss = after_redirect = true;                                 // nothing jumps there
                    for (int w = 0; w < ways; w++) btb[ent(pc, w)].v = false;
                    if (nt < st && hmode == 0) hn.push(0, 1);
                    while (!q.empty()) { train(q.front()); q.pop_front(); }
                    ph = h; ppc = pc; h = hn; pc = (blk << 3 | st << 1) + e.len; if (pc >> 3 != blk) pc = (blk + 1) << 3; continue;
                }
                if (nt < 9 && hmode == 0) hn.push(0, 1);
                pc = (blk + 1) << 3;
                if (i < N && (R[i].pc < pc || R[i].pc - pc > 1 << 20)) { resync++; pc = R[i].pc; }
            }
            (void)miss;
            ph = h; ppc = l.pc; h = hn;
        }
        printf("%8ld mp | btb-dir %ld btb-jal %ld btb-ind %ld | dir %ld tgt %ld ind %ld ret %ld false %ld | ovr %ld", mp, cls[0], cls[1], cls[2],
               cls[3], cls[4], cls[5], cls[6], cls[7], ovr);
        if (resync) printf(" RESYNC %ld", resync);
        if (l2) printf(" l2 %ld", l2hit);
        if (jal) printf(" jalfix %ld", jalfix);
        if (marks.size() > 1) { printf(" |"); for (size_t k = 0; k + 1 < marks.size(); k += 2) printf(" %ld", marks[k + 1] - marks[k]); }
        if (p("prov", 0)) for (int t = 0; t <= NT; t++) printf("\n   T%d: %ld used, %ld wrong", t - 1, prov[t], provbad[t]);
        puts("");
    }
};

int main(int argc, char** argv) {
    for (int i = 2; i < argc; i++) { char* e = strchr(argv[i], '='); if (!e) { fprintf(stderr, "KEY=VALUE, not %s\n", argv[i]); return 1; } P[string(argv[i], e - argv[i])] = atoi(e + 1); }
    if (!p("old", 0)) {
        string all = RTL, one;
        for (size_t at = 0; at < all.size(); at = all.find(' ', at) == string::npos ? all.size() : all.find(' ', at) + 1) {
            one = all.substr(at, all.find(' ', at) - at); size_t e = one.find('=');
            P.insert({one.substr(0, e), atoi(one.c_str() + e + 1)});
        }
    }
    FILE* f = argc > 1 ? fopen(argv[1], "rb") : nullptr; if (!f) { fprintf(stderr, "no trace\n"); return 1; }
    vector<Rec> R; fseek(f, 0, SEEK_END); R.resize(ftell(f) / sizeof(Rec)); rewind(f);
    if (fread(R.data(), sizeof(Rec), R.size(), f) != R.size()) return 1;
    for (u32 n = p("insts", 0); n && !R.empty() && R.back().insts > n; ) R.pop_back();         // (only the first ones)
    Model* m = new Model; m->run(R);
    for (auto& k : P) if (!used.count(k.first) && !strstr(RTL, (k.first + "=").c_str())) fprintf(stderr, "unknown key: %s\n", k.first.c_str());
}

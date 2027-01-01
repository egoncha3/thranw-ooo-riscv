// Protocol model for two coherent D$s and the hub in front of the L2 (docs/two-cores.md). Visits every state of a small machine.
//   run.py compiles and runs it: all rules on, then each rule left out.
//
// Machine: 2 cores; LINES lines that share one D$ set with WAYS ways, so misses replace each other's lines; WORDS words per line.
// Each step is one event; events that the hardware doesn't order may happen in any order. Requests (AR), write addresses (AW),
// write data, confirmations (B), refill beats and probes each move on their own; only write-backs of one core keep their order.
// Data: every copy of a line has a bit per word, "this is the latest value". A store sets the writer's and clears all others'.
// So a load may only ever see a 1, whatever the values are.
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
using namespace std;
typedef uint8_t u8;

const int LMAX = 3;
int LINES = 2, WORDS = 1, SLOTS0 = 1, SLOTS1 = 1, WBS = 1, WAYS = 1, OPS1 = 7;
bool OWNS = false;                               // with SQ: stores write whole lines, and ask for them without their data (OWN)
bool SQ = false;                                 // instead: a store queue in each core. Slot 0 is its head, slot 1 the store behind, whose line is fetched ahead   // SLOTSc: memory instructions of core c at a time (the second only loads);
                                                   // OPS1: what core 1 does: 0 nothing, 1 loads, 2 stores too, 7 everything
size_t LIMIT = 60000000;

enum Rule { ANSWER_AFTER_WB, REQ_AFTER_AW, READ_AFTER_WRITES, WAIT_DONE, ANSWER_BESIDE_REQUEST, FIRST_USE, USE_BY_OWNER, NOT_FOR_LATER, FOR_THE_HEAD, PROBES_IN_ORDER, FAIR_HUB, MISS_AFTER_OWN_WB,
            WRITES_ALWAYS, EXCLUSIVE_ALONE, PROBE_BEFORE_WRITE, RESV_PROBE, RESV_EVICT, LR_WINDOW, LR_PINNED, WINDOW_ENDS, WINDOW_ONCE,
            SPECIAL_LETS_PROBES, PROBE_BEFORE_CBO, STORE_BY_GRANT, OWN_GIVEN_UP, OWN_DOESNT_WAIT, OWN_LEAVES_WAY, PLACE_FOR_PROBE, LR_EXCLUSIVE, NRULES };
const char* RULE[NRULES][2] = {
  {"answer-after-wb", "a D$ answers a probe only when no write-back of that line of its own is unconfirmed"},
  {"request-after-aw", "a miss is requested only after the addresses of all write-backs of the replaced line were accepted"},
  {"read-after-writes", "the hub reads a line only when no accepted write to it is unfinished (the L2 does that today)"},
  {"wait-for-done", "the hub keeps a line busy until the refill has arrived completely"},
  {"answer-beside-request", "a D$ answers a probe even while its own request for that line waits"},
  {"first-use", "a line that arrives is used once by the instruction that wanted it, before a probe or a miss takes it away"},
  {"use-by-owner", "... and only by the very instruction that missed: if that is gone (squashed, SC failed), nobody is waited for"},
  {"not-for-later", "... and not by a store that waits for an older one: its line, fetched ahead, may be taken away at any time"},
  {"for-the-head", "... but by the store at the head of the queue also if a later one had asked for the line"},
  {"probes-in-order", "a D$ serves its probes one after the other: else one line's can take the write-back place from another's again and again"},
  {"fair-hub", "the hub serves the cores in turn, per line"},
  {"miss-after-own-wb", "a miss on a line in the own write-back queue waits for the confirmation (the D$ does that today)"},
  {"writes-always", "the hub accepts write-backs whatever else waits"},
  {"exclusive-alone", "a read gets the line exclusively only if the tag copies show no other holder"},
  {"probe-before-write", "a request to write takes away all other copies first"},
  {"reservation-probe", "a probe that takes a line away ends its reservation"},
  {"reservation-evict", "replacing a line, or fetching it again to write, ends its reservation"},
  {"lr-window", "probes wait between LR and its SC (for a limited time)"},
  {"lr-pinned", "the line isn't replaced between LR and its SC (for a limited time)"},
  {"window-ends", "... and that time ends by itself if no SC comes"},
  {"window-once", "LR lets a waiting probe go first and fetches the line again, unless the line has just arrived for this LR"},
  {"special-lets-probes", "an atomic or CBO that still waits for misses and write-backs doesn't hold up probes"},
  {"probe-before-cbo", "a CBO doesn't clean a line while a probe waits for it: both need a place in the write-back queue"},
  {"store-by-grant", "a store writes only a line that was granted exclusively"},
  {"own-given-up", "a D$ that answers a probe forgets a line that it owns without data for a later store"},
  {"own-doesnt-wait", "... and doesn't wait for that store: only for the one at the head, if the grant has come for it"},
  {"own-leaves-way", "a miss may take the way of such a line; then it is forgotten"},
  {"place-for-probe", "no miss writes its victim back while a probe waits for a place in the write-back queue"},
  {"lr-exclusive", "(a choice, not needed) LR fetches the line to write"}};
bool R[NRULES];

enum Op { NONE, LD, ST, LR, SC, LRSC, AMO, CLEAN };
const char* OPN[] = {"-", "load", "store", "LR", "SC", "LR/SC loop", "AMO", "CBO.CLEAN"};
enum St { I, S, E, M };
enum { FREE, REQ, DATA, OWNED };                   // miss register; OWNED: the line is ours, without data, and not in the D$ yet
enum { Q = 1, ADDR, CONF };                        // write-back: waiting, address accepted, written (confirmation under way)
enum { IDLE, PROBING, READY, FILLING };            // the hub's work on a line

#pragma pack(push, 1)
struct Miss { u8 ph : 2, line : 2, x : 1, got : 2, own : 1, vict : 3, ok : 2, way : 1, hold : 1; };       // vict: line + 1 whose write address goes first
struct Core {
  struct Way { u8 line : 2, st : 2, hold : 2, ok : 2; } y[2];               // the D$; hold: slot + 1 that must use it first
  struct { u8 op : 3, line : 2, ph : 2, word : 1; } s[2];     // ph: 0 waits for its turn, 1 goes; LR/SC loop: 2 between them, 3 SC
  Miss m[2];
  struct { u8 ph : 2, line : 2, ok : 2; } wb[2];
  u8 rv : 1, rline : 2, win : 1, ghost : 1, past : 2;   // reservation; window; "nobody wrote since";
                                                   // past, bit i: slot i has started something since the other slot's instruction waits
  u8 probe[LMAX], turn[LMAX];                      // 0, 1 share, 2 take away; how many came before it
  struct { u8 v : 1, l : 2, x : 1; } t[2];         // the hub's copy of the tags
};
struct State { Core c[2]; struct { u8 ph : 2, core : 1, x : 1, last : 1, mem : 2; } h[LMAX]; };
#pragma pack(pop)
bool operator==(const State& a, const State& b) { return !memcmp(&a, &b, sizeof a); }

enum Cls { PERF, MISS = 4, AW = 8, WD = 10, BR = 12, APPLY = 14, ANSWER = 20, PICK = 26, READ = 32, BEAT = 35, EXPIRE = 39, NCLS = 41, ENV = 63 };
struct Edge { int cls; State s; char what[72]; bool done; };
vector<Edge> out;
string bad;
bool talk = false;

template <class... A> void emit(int cls, const State& s, const char* f, A... a) {
  Edge e; e.cls = cls; e.s = s; e.what[0] = 0; e.done = false;
  if (talk) snprintf(e.what, sizeof e.what, f, a...);
  out.push_back(e);
}
void wrong(const char* s) { if (bad.empty()) bad = s; }

void write_word(State& n, int c, int l, int w) {   // core c writes: every other copy of the word is old now
  u8 k = u8(~(1 << w));
  n.h[l].mem &= k;
  for (int o = 0; o < 2; o++) {
    Core& d = n.c[o];
    for (auto& a : d.y) if (a.st && a.line == l) a.ok = o == c ? a.ok | (1 << w) : a.ok & k;
    for (auto& q : d.wb) if (q.ph && q.line == l) q.ok &= k;
    for (auto& m : d.m) if (m.ph == DATA && m.line == l) m.ok &= k;
    if (o != c && d.rline == l) d.ghost = 0;
  }
}
int wb_of(const Core& d, int l, int upto = 3) { int k = 0; for (auto& q : d.wb) k += q.ph && q.ph <= upto && q.line == l; return k; }
bool room(const Core& d) { return !d.wb[WBS - 1].ph; }
void push(Core& d, int l, int ok) { int i = d.wb[0].ph ? 1 : 0; d.wb[i].ph = Q; d.wb[i].line = l; d.wb[i].ok = ok; }
void pop(Core& d) { d.wb[0] = d.wb[1]; memset(&d.wb[1], 0, sizeof d.wb[1]); }
int slots(int c) { return c ? SLOTS1 : SLOTS0; }
bool sc(const Core& d, int i) { return d.s[i].op == SC || (d.s[i].op == LRSC && d.s[i].ph == 3); }
// Runs alone, after all misses and write-backs of its core, and no load starts beside it (the loads between LR and SC do)
bool special(const Core& d) { return d.s[0].op >= LR && !(d.s[0].op == LRSC && d.s[0].ph == 2); }
bool quiet(const Core& d) { return !d.wb[0].ph && !d.m[0].ph && !d.m[1].ph; }

bool to_write(const Core& d, int i) {
  auto& s = d.s[i];
  return s.op == ST || s.op == AMO || sc(d, i) || ((s.op == LR || s.op == LRSC) && R[LR_EXCLUSIVE]);
}
const Core::Way NOWAY = {0, 0, 0, 0};
const Core::Way& at(const Core& d, int l) { for (auto& a : d.y) if (a.st && a.line == l) return a; return NOWAY; }
Core::Way& at(Core& d, int l) { return d.y[d.y[1].st && d.y[1].line == l]; }                  // (call it only if the line is there)
void drop(Core& d, int l) { if (d.rv && d.rline == l) d.rv = d.rline = d.win = d.ghost = 0; } // the reservation
bool have(const Core& d, int l, bool x) { const auto& a = at(d, l); return a.st && (!x || a.st >= E || !R[STORE_BY_GRANT]); }
bool can_miss(const Core& d, int i, int way) {      // ... and put the line there
  auto& s = d.s[i];
  int l = s.line;
  if (!s.op || s.op == CLEAN || (s.op >= LR && !sc(d, i) && s.ph != 1) || d.m[i].ph) return false;
  if (sc(d, i) && (R[LR_EXCLUSIVE] || !(d.rv && d.rline == l))) return false;                // it fails at once
  if (have(d, l, to_write(d, i))) return false;
  for (auto& m : d.m) if (m.ph && (m.line == l || (m.way == way && !(m.ph == OWNED && !m.hold && R[OWN_LEAVES_WAY])))) return false;               // joins that one; way promised already
  if (R[MISS_AFTER_OWN_WB] && wb_of(d, l)) return false;
  if (R[PLACE_FOR_PROBE] && d.y[way].st == M) for (int k = 0; k < LINES; k++) if (d.probe[k] && at(d, k).st == M && !at(d, k).hold) return false;
  const auto &a = d.y[way], &b = d.y[1 - way];
  if (a.st && a.line != l) {
    if (b.st && b.line == l) return false;                                                   // fetched again: into its own way
    if (R[FIRST_USE] && a.hold) return false;
    if (R[LR_PINNED] && d.rv && d.win && d.rline == a.line) return false;
  } else if (!a.st && b.st && b.line == l) return false;
  return !(a.st == M && !room(d));
}

void next(const State& s) {
  out.clear(); bad.clear();
  for (int c = 0; c < 2; c++) {
    const Core& d = s.c[c];
    for (int i = 0; i < slots(c); i++) {
      auto& p = d.s[i];
      int l = p.line, w = p.word;
      if (!p.op) {                                 // ---- a new instruction, any
        if (i && special(d)) continue;             // (nothing starts beside an atomic or CBO)
        if (SQ) {
          if (i && !d.s[0].op) continue;
          for (int k = 0; k < LINES; k++) {
            State n = s; n.c[c].s[i].op = ST; n.c[c].s[i].line = k;
            emit(ENV, n, "core %d: store line %d%s", c, k, i ? ", behind another" : "");
          }
          continue;
        }
        if (d.s[1 - i].op && d.past >> i & 1) continue;                      // (the reorder buffer is finite)
        for (int op = LD; op <= (i ? LD : c ? OPS1 : CLEAN); op++)
          for (int k = 0; k < LINES; k++) for (int j = 0; j < (op == CLEAN ? 1 : WORDS); j++) {
            State n = s; auto& q = n.c[c].s[i]; q.op = op; q.line = k; q.word = j; q.ph = 0;
            if (d.s[1 - i].op) n.c[c].past |= 1 << i;
            emit(ENV, n, "core %d: %s line %d", c, OPN[op], k);
          }
        continue;
      }
      if (p.op == LD) {                            // ---- wrong path: it never was
        State n = s; Core& e = n.c[c];
        e.s[i].op = e.s[i].line = e.s[i].word = 0; e.past &= 1 << i;
        for (auto& a : e.y) if (a.hold == i + 1) a.hold = 0;
        if (R[USE_BY_OWNER]) e.m[i].own = 0;
        emit(ENV, n, "core %d: load line %d squashed", c, l); out.back().done = true;
      }
      // ---- it does its work
      State n = s; Core& e = n.c[c];
      auto fin = [&](const char* t) {
        e.s[i].op = 0; e.s[i].line = 0; e.s[i].ph = 0; e.s[i].word = 0;
        for (auto& a : e.y) if (a.hold == i + 1) a.hold = 0;
        e.past &= 1 << i;
        if (R[USE_BY_OWNER]) e.m[i].own = 0;
        if (SQ) {                                  // the store behind it is the head now, with its miss and its line
          e.s[0] = d.s[1]; memset(&e.s[1], 0, sizeof e.s[1]);
          if (e.m[1].ph && !e.m[0].ph) { e.m[0] = e.m[1]; memset(&e.m[1], 0, sizeof e.m[1]); }
          for (auto& a : e.y) if (a.hold == 2) a.hold = 1;
        }
        emit(PERF + 2 * c + i, n, "core %d: %s line %d %s", c, OPN[p.op], l, t); out.back().done = true;
      };
      auto store = [&] {
        for (int o = 0; o < 2; o++) if (o != c && at(s.c[o], l).st) wrong("a store while the other D$ holds the line");
        at(e, l).st = M; write_word(n, c, l, w);
      };
      const auto& a = at(d, l);
      bool x = have(d, l, true), reserved = d.rv && d.rline == l;
      if (p.op == LD) {
        int src = have(d, l, false) ? 1 : 0;
        const Miss* m = nullptr;
        for (auto& q : d.m) if (q.ph == DATA && q.line == l && q.got > w) m = &q;
        if (src || m) { if (!((src ? a.ok : m->ok) >> w & 1)) wrong("a load reads an old value"); fin("done"); }
      } else if (OWNS && p.op == ST && !i && (d.m[0].ph == OWNED || (d.m[1].ph == OWNED && d.m[1].line == l))) {
        int k = d.m[0].ph != OWNED;                // (also if it was asked for by the store behind)
        auto& a = e.y[d.m[k].way]; a.line = l; a.st = M; a.hold = 0; a.ok = 0; memset(&e.m[k], 0, sizeof e.m[k]);
        if (at(s.c[1 - c], l).st) wrong("a store while the other D$ holds the line");
        write_word(n, c, l, w); fin("(whole line) done");
      } else if (p.op == ST || (p.op == AMO && p.ph)) {
        if (x && !(SQ && i)) { if (p.op == AMO && !(a.ok >> w & 1)) wrong("an atomic reads an old value"); store(); fin("done"); }
      } else if (p.op >= LR && p.op <= AMO && p.op != SC && !p.ph) {
        if (quiet(d)) { e.s[i].ph = 1; emit(PERF + 2 * c + i, n, "core %d: %s starts", c, OPN[p.op]); }
      } else if (p.op == LRSC && p.ph == 2) {
        e.s[i].ph = 3; emit(PERF + 2 * c + i, n, "core %d: comes to the SC", c);
      } else if (p.op == CLEAN) {
        if (quiet(d) && !(R[PROBE_BEFORE_CBO] && d.probe[l])) { if (a.st == M) { push(e, l, a.ok); at(e, l).st = E; } fin("done"); }
      } else if (p.op == LR || (p.op == LRSC && p.ph == 1)) {
        if (have(d, l, R[LR_EXCLUSIVE]) && !(R[WINDOW_ONCE] && d.probe[l] && a.hold != i + 1)) {
          if (!(a.ok >> w & 1)) wrong("LR reads an old value");
          e.rv = 1; e.rline = l; e.win = 1; e.ghost = 1;
          if (p.op == LR) fin("done");
          else { e.s[i].ph = 2; at(e, l).hold = 0; emit(PERF + 2 * c + i, n, "core %d: LR of the loop, line %d", c, l); }
        }
      } else if (!quiet(d)) {                      // SC: waits
      } else if (!reserved || (!x && R[LR_EXCLUSIVE])) {   // SC without a reservation, or the line is shared by now
        e.rv = e.rline = e.win = e.ghost = 0;
        if (p.op == SC) fin("fails");
        else { e.s[i].ph = 0; e.m[i].own = 0; e.past &= 1; emit(PERF + 2 * c + i, n, "core %d: SC fails, line %d again", c, l); }
      } else if (x) {
        if (!d.ghost) wrong("SC succeeds though the other core has written the line");
        store(); e.rv = e.rline = e.win = e.ghost = 0; fin("succeeds");
      }
      // ---- it misses
      for (int y = 0; y < WAYS; y++) if (can_miss(d, i, y)) {
        State n = s; Core& e = n.c[c];
        for (auto& m : e.m) if (m.ph == OWNED && m.way == y) memset(&m, 0, sizeof m);
        const auto& v = d.y[y];                    // the victim (or the shared copy of the same line)
        Miss& m = e.m[i]; m.ph = REQ; m.line = l; m.x = to_write(d, i); m.got = 0; m.vict = 0; m.ok = 0; m.own = 1; m.way = y;
        if (v.st == M) push(e, v.line, v.ok);
        if (v.st && R[REQ_AFTER_AW] && wb_of(e, v.line, Q)) m.vict = v.line + 1;     // (also one that a CBO has just cleaned)
        if (v.st && R[RESV_EVICT]) drop(e, v.line);
        e.y[y] = NOWAY;
        emit(MISS + 2 * c + i, n, "core %d: miss line %d%s%s", c, l, m.x ? ", to write" : "", v.st == M ? ", writes its victim back" : "");
      }
    }
    for (int i = 0; i < 2; i++) if (d.m[i].ph == DATA) {
      State n = s; Core& e = n.c[c]; Miss& m = e.m[i]; int l = m.line;
      if (++m.got == WORDS) {
        auto& a = e.y[m.way];
        a.line = l; a.st = m.x ? E : S; a.ok = m.ok;
        a.hold = d.m[i].own && d.s[i].op && d.s[i].line == l ? i + 1 : 0;
        if (SQ && i && R[NOT_FOR_LATER]) a.hold = 0;
        if (SQ && R[FOR_THE_HEAD] && d.s[0].op && d.s[0].line == l) a.hold = 1;
        memset(&m, 0, sizeof m);
        if (n.h[l].ph == FILLING && n.h[l].core == c) { n.h[l].ph = IDLE; n.h[l].x = 0; n.h[l].core = 0; }
      }
      emit(BEAT + 2 * c + i, n, "core %d: refill of line %d arrives", c, l);
    }
    if (d.win && d.rv && !(d.s[0].op == LRSC && d.s[0].ph >= 2) && R[WINDOW_ENDS]) {
      State n = s; n.c[c].win = 0; emit(EXPIRE + c, n, "core %d: the time after LR is over", c);
    }
    // ---- write-backs, in order
    for (int i = 0; i < 2; i++) if (d.wb[i].ph == Q && (R[WRITES_ALWAYS] || s.h[d.wb[i].line].ph == IDLE)) {
      State n = s; n.c[c].wb[i].ph = ADDR;
      for (auto& m : n.c[c].m) if (m.vict == d.wb[i].line + 1 && !wb_of(n.c[c], d.wb[i].line, Q)) m.vict = 0;
      emit(AW + c, n, "hub: takes the write address of line %d, core %d", d.wb[i].line, c); break;
    }
    for (int i = 0; i < 2; i++) if (d.wb[i].ph == ADDR) {
      State n = s; n.c[c].wb[i].ph = CONF; n.h[d.wb[i].line].mem = d.wb[i].ok;
      emit(WD + c, n, "hub: line %d of core %d written", d.wb[i].line, c); break;
    }
    if (d.wb[0].ph == CONF) { State n = s; pop(n.c[c]); emit(BR + c, n, "core %d: write-back of line %d confirmed", c, d.wb[0].line); }
    // ---- probes
    for (int l = 0; l < LINES; l++) if (int k = d.probe[l]) {
      const auto& a = at(d, l);
      bool here = a.st;
      int o = -1; for (int i = 0; i < 2; i++) if (d.m[i].ph == OWNED && d.m[i].line == l) o = i;
      if (o >= 0 && (d.m[o].hold || !R[OWN_DOESNT_WAIT])) continue;
      if (R[PROBES_IN_ORDER] && d.turn[l]) continue;
      if (here && R[FIRST_USE] && a.hold) continue;
      if (here && R[LR_WINDOW] && d.rv && d.win && d.rline == l) continue;
      if (!R[ANSWER_BESIDE_REQUEST] && ((d.m[0].ph && d.m[0].line == l) || (d.m[1].ph && d.m[1].line == l))) continue;
      if (!R[SPECIAL_LETS_PROBES] && special(d)) continue;
      if (here && (k == 2 || a.st >= E)) {
        if (a.st == M && !room(d)) continue;
        State n = s; Core& e = n.c[c];
        if (a.st == M) push(e, l, a.ok);
        if (k == 2) { at(e, l) = NOWAY; if (R[RESV_PROBE]) drop(e, l); }
        else at(e, l).st = S;
        emit(APPLY + 3 * c + l, n, "core %d: probe %s line %d%s", c, k == 2 ? "takes" : "shares", l, a.st == M ? ", write-back" : "");
      } else if (!R[ANSWER_AFTER_WB] || !wb_of(d, l)) {
        State n = s; n.c[c].probe[l] = 0; n.h[l].ph = READY;
        if (o >= 0 && R[OWN_GIVEN_UP]) memset(&n.c[c].m[o], 0, sizeof n.c[c].m[o]);
        for (int j = 0; j < LINES; j++) if (d.probe[j] && d.turn[j] > d.turn[l]) n.c[c].turn[j]--;
        n.c[c].turn[l] = 0;
        Core& e = n.c[c];
        for (auto& t : e.t) if (t.v && t.l == l) { if (here) t.x = 0; else t.v = t.l = t.x = 0; }
        emit(ANSWER + 3 * c + l, n, "core %d: answers the probe of line %d", c, l);
      }
    }
    // ---- the hub takes a request
    for (int l = 0; l < LINES; l++) if (s.h[l].ph == IDLE) {
      auto waits = [&](int o) { for (int i = 0; i < 2; i++) { auto& m = s.c[o].m[i]; if (m.ph == REQ && m.line == l && !m.vict) return i; } return -1; };
      int i = waits(c);
      if (i < 0 || (R[FAIR_HUB] && s.h[l].last == c && waits(1 - c) >= 0)) continue;
      State n = s; auto& h = n.h[l]; Core &e = n.c[c], &o = n.c[1 - c];
      h.core = c; h.x = d.m[i].x; h.last = c;
      bool held = false, dirty = false;
      for (auto& t : o.t) if (t.v && t.l == l) { held = true; dirty |= t.x; }
      for (auto& t : e.t) if (t.l == l) t.v = t.l = t.x = 0;
      auto& t = e.t[d.m[i].way]; t.v = 1; t.l = l; // (forgets what this way held before)
      if (held && R[PROBE_BEFORE_WRITE] && (h.x || dirty)) { h.ph = PROBING; o.probe[l] = h.x ? 2 : 1; for (int j = 0; j < LINES; j++) o.turn[l] += j != l && o.probe[j]; }
      else h.ph = READY;
      t.x = h.x || !held || !R[EXCLUSIVE_ALONE];
      emit(PICK + 3 * c + l, n, "hub: takes the request of core %d for line %d", c, l);
    }
  }
  for (int l = 0; l < LINES; l++) if (s.h[l].ph == READY) {
    int c = s.h[l].core, i = s.c[c].m[0].ph == REQ && s.c[c].m[0].line == l ? 0 : 1;
    if (R[READ_AFTER_WRITES] && !OWNS) { bool w = false; for (auto& d : s.c) for (auto& q : d.wb) w |= q.ph == ADDR && q.line == l; if (w) continue; }
    State n = s; Miss& m = n.c[c].m[i];
    m.ph = DATA; m.got = 0; m.ok = s.h[l].mem; m.x = n.c[c].t[m.way].x;
    if (OWNS) {                                    // no data: granted, and the hub is done with the line
      m.ph = OWNED; m.ok = 0; n.h[l].ph = IDLE; n.h[l].x = 0; n.h[l].core = 0;
      m.hold = i == 0 || (R[FOR_THE_HEAD] && s.c[c].s[0].line == l);
      emit(READ + l, n, "hub: line %d granted to core %d, without data", l, c); continue;
    }
    n.h[l].ph = FILLING; if (!R[WAIT_DONE]) { n.h[l].ph = IDLE; n.h[l].x = 0; n.h[l].core = 0; }
    emit(READ + l, n, "hub: line %d read, on its way to core %d%s", l, c, m.x ? ", exclusive" : "");
  }
}

const char* check(const State& s) {                // what must hold in every state
  for (int l = 0; l < LINES; l++) if (at(s.c[0], l).st + at(s.c[1], l).st > 2 && at(s.c[0], l).st && at(s.c[1], l).st) return "one D$ may write a line that the other holds too";
  for (auto& d : s.c) for (auto& m : d.m) if (m.ph == OWNED) {
    bool listed = false;
    for (auto& t : d.t) listed |= t.v && t.l == m.line && t.x;
    if (!listed) return "the hub's tag copy misses a line that a D$ owns";
    for (auto& o : s.c) if (&o != &d && at(o, m.line).st) return "a D$ owns a line that the other holds";
  }
  for (auto& d : s.c) for (auto& a : d.y) if (a.st) {
    bool listed = false;
    for (auto& t : d.t) listed |= t.v && t.l == a.line && (a.st == S || t.x);
    if (!listed) return "the hub's tag copy misses a line of a D$";
    if (a.st != M && !wb_of(d, a.line) && a.ok != s.h[a.line].mem) return "a clean line differs from the L2";
    if (&a == &d.y[1] && d.y[0].st && d.y[0].line == a.line) return "a line twice in one D$";
  }
  return nullptr;
}

// ================================================================ search
vector<State> st; vector<uint32_t> par, tab; size_t mask;
uint64_t hashv(const State& s) { uint64_t h = 1469598103934665603ull; const u8* p = (const u8*)&s; for (size_t i = 0; i < sizeof s; i++) h = (h ^ p[i]) * 1099511628211ull; return h ^ h >> 29; }
void grow() {
  size_t n = tab.empty() ? 1 << 20 : tab.size() * 2; tab.assign(n, 0); mask = n - 1;
  for (size_t i = 0; i < st.size(); i++) { size_t h = hashv(st[i]) & mask; while (tab[h]) h = (h + 1) & mask; tab[h] = i + 1; }
}
uint32_t find(const State& s, bool add, uint32_t from = 0) {
  size_t h = hashv(s) & mask;
  while (tab[h]) { if (st[tab[h] - 1] == s) return tab[h]; h = (h + 1) & mask; }
  if (!add) return 0;
  st.push_back(s); par.push_back(from); tab[h] = st.size();
  if (st.size() * 2 > tab.size()) grow();
  return st.size();
}
void trace(uint32_t i) {                           // how to get there
  vector<uint32_t> p; for (; i; i = par[i - 1]) p.push_back(i);
  talk = true;
  for (size_t k = p.size(); k-- > 1;) { next(st[p[k] - 1]); for (auto& e : out) if (e.s == st[p[k - 1] - 1]) { printf("      %s\n", e.what); break; } }
  talk = false;
}
int fail(const char* why, uint32_t i, bool verbose) {
  size_t n = 0; for (uint32_t k = i; k; k = par[k - 1]) n++;
  printf("FAULT: %s (after %zu steps, %zu states seen)\n", why, n - 1, st.size());
  if (verbose) trace(i);
  return 1;
}

// A way round the loop: from its first state through as many of its different events as one walk finds
void around(uint32_t v, const vector<uint32_t>& loop) {
  vector<uint32_t> in(loop); sort(in.begin(), in.end());
  printf("    then for ever (%zu states), for example:\n", loop.size());
  talk = true;
  vector<uint32_t> prev(in.size(), ~0u), q; vector<string> how(in.size());
  auto id = [&](uint32_t x) { auto p = lower_bound(in.begin(), in.end(), x); return p != in.end() && *p == x ? int(p - in.begin()) : -1; };
  uint32_t start = id(v); q.push_back(start);
  for (size_t k = 0; k < q.size(); k++) {          // shortest way back to the start
    next(st[in[q[k]]]);
    for (auto& e : out) {
      int j = id(find(e.s, false) - 1);
      if (j < 0) continue;
      if (uint32_t(j) == start) {
        vector<string> t{e.what}; for (uint32_t x = q[k]; x != start; x = prev[x]) t.push_back(how[x]);
        for (size_t z = t.size(); z-- > 0;) printf("      %s\n", t[z].c_str());
        talk = false; return;
      }
      if (prev[j] == ~0u) { prev[j] = q[k]; how[j] = e.what; q.push_back(j); }
    }
  }
  talk = false; printf("      nothing: it stands still\n");
}

// Does an instruction of core c, slot i wait for ever? Looks for a loop in which it stays, and in which every kind of event
// (but the start of new instructions) either happens or is impossible at some point: a run that cheats nobody
bool starves(int c, int i, uint32_t& where, vector<uint32_t>& loop) {
  size_t n = st.size();
  vector<uint32_t> num(n, 0), low(n, 0), stack; vector<bool> on(n, false);
  struct F { uint32_t v; uint32_t k; vector<uint32_t> to; };
  vector<F> call; uint32_t cnt = 0;
  const uint64_t ALL = (1ull << NCLS) - 1;
  auto open = [&](uint32_t v) {
    num[v] = low[v] = ++cnt; stack.push_back(v); on[v] = true;
    F f; f.v = v; f.k = 0; next(st[v]);
    for (auto& e : out) if (e.s.c[c].s[i].op && !(e.done && e.cls == PERF + 2 * c + i)) f.to.push_back(find(e.s, false) - 1);
    call.push_back(move(f));
  };
  vector<uint32_t> comp(n, 0); uint32_t nc = 0;
  for (uint32_t r = 0; r < n; r++) {
    if (num[r] || !st[r].c[c].s[i].op) continue;
    open(r);
    while (!call.empty()) {
      F& f = call.back();
      if (f.k < f.to.size()) {
        uint32_t w = f.to[f.k++];
        if (!num[w]) open(w); else if (on[w]) low[f.v] = min(low[f.v], num[w]);
        continue;
      }
      uint32_t v = f.v; call.pop_back();
      if (!call.empty()) low[call.back().v] = min(low[call.back().v], low[v]);
      if (low[v] != num[v]) continue;
      vector<uint32_t> scc; nc++;
      for (;;) { uint32_t w = stack.back(); stack.pop_back(); on[w] = false; comp[w] = nc; scc.push_back(w); if (w == v) break; }
      uint64_t taken = 0, off = 0;
      for (uint32_t w : scc) {
        uint64_t en = 0; next(st[w]);
        for (auto& e : out) if (e.cls < NCLS) {
          en |= 1ull << e.cls;
          if (e.s.c[c].s[i].op && !(e.done && e.cls == PERF + 2 * c + i) && comp[find(e.s, false) - 1] == nc) taken |= 1ull << e.cls;
        }
        off |= ~en;
        if (((taken | off) & ALL) == ALL) break;
      }
      if (((taken | off) & ALL) == ALL) { where = *min_element(scc.begin(), scc.end()) + 1; loop = scc; return true; }
    }
  }
  return false;
}

int main(int ac, char** av) {
  for (bool& r : R) r = true;
  bool verbose = false, live = true;
  for (int i = 1; i < ac; i++) {
    string a = av[i]; auto val = [&] { return atoi(av[++i]); };
    if (a == "--lines") LINES = val(); else if (a == "--words") WORDS = val(); else if (a == "--slots0") SLOTS0 = val();
    else if (a == "--slots1") SLOTS1 = val(); else if (a == "--wbs") WBS = val(); else if (a == "--ways") WAYS = val(); else if (a == "--ops1") OPS1 = val(); else if (a == "--limit") LIMIT = val();
    else if (a == "--sq") SQ = true, SLOTS0 = SLOTS1 = 2; else if (a == "--own") OWNS = SQ = true, SLOTS0 = SLOTS1 = 2; else if (a == "-v") verbose = true; else if (a == "--safety") live = false;
    else if (a == "--rules") { for (auto& r : RULE) printf("%s\t%s\n", r[0], r[1]); return 0; }
    else if (a == "--without") { string w = av[++i]; bool f = false; for (int k = 0; k < NRULES; k++) if (w == RULE[k][0]) R[k] = false, f = true; if (!f) return 2; }
    else return 2;
  }
  State s0; memset(&s0, 0, sizeof s0);
  for (int l = 0; l < LINES; l++) s0.h[l].mem = (1 << WORDS) - 1;
  grow(); find(s0, true);
  size_t edges = 0;
  for (size_t k = 0; k < st.size(); k++) {
    State s = st[k]; next(s); edges += out.size();
    if (!bad.empty()) return fail(bad.c_str(), k + 1, verbose);
    vector<Edge> es = out;
    for (auto& e : es) {
      size_t b = st.size(); uint32_t i = find(e.s, true, k + 1);
      if (st.size() > b) if (const char* w = check(e.s)) return fail(w, i, verbose);
    }
    if (st.size() > LIMIT) { printf("stopped at %zu states, no fault so far\n", st.size()); return 3; }
  }
  if (live) for (int c = 0; c < 2; c++) for (int i = 0; i < slots(c); i++) {
    uint32_t w; vector<uint32_t> loop;
    if (starves(c, i, w, loop)) { char t[96]; snprintf(t, sizeof t, "core %d's %s can wait for ever", c, OPN[st[w - 1].c[c].s[i].op]); fail(t, w, verbose); if (verbose) around(w - 1, loop); return 1; }
  }
  printf("no fault: %zu states, %zu steps%s\n", st.size(), edges, live ? "" : ", waiting for ever not checked");
  return 0;
}

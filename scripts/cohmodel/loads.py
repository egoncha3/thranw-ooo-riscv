"""Model of the out-of-order core's load queue against another core that writes the same word (docs/two-cores.md, section 2).

Three loads of one word (in program order 0, 1, 2) may read in any order; an own store stands before them and may still wait in the
store queue, then they take its value from there. The line comes and goes: probes take it for the other core's writes, misses
replace it. Commit is in order. What must hold: no load sees an older value than a load before it, or than the own store.

A load that has read remembers whether its line has left the D$ since. A load that reads looks for younger ones that have, and
those read again. Rules, each can be left out: python3 loads.py [rule]"""
import sys

RULES = {"flag-probe": "a probe that takes the line flags the loads that have read it",
         "flag-evict": "replacing the line flags them too: from then on no probe comes",
         "flag-forwarded": "... also loads that got their value from the store queue",
         "check-younger": "a load that reads makes flagged younger loads read again"}
N, WRITES = 3, 4
OWN = 99                                                     # the own store's value while it waits in the store queue


def explore(without=None):
    on = {r: r != without for r in RULES}
    # line here, latest version, writes left, own store waits, the least value the next load may show, first load not committed, loads: (value, flagged, forwarded) or None
    start = (True, 0, WRITES, True, OWN, 0, (None,) * N)
    seen, queue = {start: None}, [start]
    for s in queue:
        here, v, left, waits, least, head, loads = s
        succ = []
        lose = lambda rule: tuple(q and (q[0], q[1] or (on[rule] and (on["flag-forwarded"] or not q[2])), q[2]) for q in loads)
        if here:
            succ.append(("the line is replaced", (False, v, left, waits, least, head, lose("flag-evict"))))
            if left:
                succ.append(("a probe takes the line, the other core writes", (False, v + 1, left - 1, waits, least, head, lose("flag-probe"))))
            if waits:                                        # the store leaves the queue: from now on it has a place in the order
                name = lambda x: v + 1 if x == OWN else x
                succ.append(("the own store writes", (True, v + 1, left, False, name(least), head, tuple(q and (name(q[0]), q[1], q[2]) for q in loads))))
        else:
            succ.append(("the line arrives", (True, v, left, waits, least, head, loads)))
            if left:
                succ.append(("the other core writes", (False, v + 1, left - 1, waits, least, head, loads)))
        for i in range(head, N):
            if loads[i] is None and (here or waits):
                new = list(loads)
                new[i] = (OWN, False, True) if waits else (v, False, False)
                if on["check-younger"]:
                    for j in range(i + 1, N):
                        if new[j] and new[j][1]:
                            new[j] = None
                succ.append((f"load {i} reads {'the own store' if waits else v}", (here, v, left, waits, least, head, tuple(new))))
        if head < N and loads[head]:
            x = loads[head][0]
            if x < least:
                path = [f"load {head} commits {x}, older than what came before it"]
                while seen[s]:
                    s, what = seen[s]
                    path.append(what)
                return len(seen), path[::-1]
            succ.append((f"load {head} commits", (here, v, left, waits, x, head + 1, loads[:head] + (None,) + loads[head + 1:])))
        for what, n in succ:
            if n not in seen:
                seen[n] = (s, what)
                queue.append(n)
    return len(seen), None


if __name__ == "__main__":
    n, path = explore(sys.argv[1] if len(sys.argv) > 1 else None)
    print(f"{n} states", *(path or ["no fault"]), sep="\n  ")

"""Protocol model for two coherent D$s (docs/two-cores.md): every state of a small machine, then the same with each rule left out.

    python3 scripts/cohmodel/run.py          20 seconds on 4 CPUs
    python3 scripts/cohmodel/run.py --full   larger machines too: 15 minutes, some 10 GB of memory
    python3 scripts/cohmodel/run.py --show RULE   the events that lead to the fault without it

Fails if a fault is found with all rules, or none without one of them."""
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import loads  # noqa: E402

SOUND = ["", "--wbs 2", "--ways 2 --lines 3 --slots0 2 --ops1 0", "--without lr-exclusive", "--sq --ways 2 --lines 2", "--sq --ways 2 --lines 2 --wbs 2",
         "--own --ways 2 --lines 2", "--own --ways 2 --lines 2 --wbs 2"]
FULL = ["--sq --ways 2 --lines 3 --wbs 2", "--own --ways 2 --lines 3", "--sq --ways 2 --lines 3", "--slots0 2", "--slots0 2 --without lr-exclusive", "--lines 3 --safety --limit 100000000", "--words 2 --safety --limit 100000000",
        "--ways 2 --lines 3 --slots0 2 --wbs 2 --safety --limit 100000000"]
# Which machine shows it, if the smallest doesn't: two memory instructions in one core, two misses at a time, store queues
MACHINE = {"lr-pinned": "--slots0 2 --ops1 0", "miss-after-own-wb": "--ways 2 --lines 3 --slots0 2 --ops1 0",
           **dict.fromkeys(["own-given-up", "own-doesnt-wait"], "--own --ways 2 --lines 2"), "own-leaves-way": "--own --ways 1 --lines 2",
           "place-for-probe": "--sq --ways 2 --lines 3",
           **dict.fromkeys(["not-for-later", "for-the-head", "probes-in-order"], "--sq --ways 2 --lines 2")}


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        exe = f"{tmp}/model"
        subprocess.run(["g++", "-O2", "-std=c++17", "-Wall", "-o", exe, HERE / "model.cpp"], check=True)
        run = lambda args: subprocess.run([exe, *args.split()], capture_output=True, text=True).stdout.strip()   # noqa: E731
        rules = dict(ln.split("\t") for ln in run("--rules").splitlines())
        del rules["lr-exclusive"]
        if "--show" in sys.argv:
            r = sys.argv[-1]
            print(run(f"-v --without {r} {MACHINE.get(r, '')}") if r in rules else "\n  ".join(loads.explore(r)[1]))
            return 0
        bad = 0
        with ThreadPoolExecutor(4) as pool:
            sound = [(a, pool.submit(run, a)) for a in SOUND]
            broken = [(r, pool.submit(run, f"--without {r} {MACHINE.get(r, '')}")) for r in rules]
            for a, f in sound:
                bad += not f.result().startswith("no fault")
                print(f"all rules {a or '(smallest machine)'}: {f.result()}", flush=True)
            for r, f in broken:
                bad += not f.result().startswith("FAULT")
                print(f"without {r:22s} {f.result()}", flush=True)
        for r in (None, *loads.RULES):
            n, path = loads.explore(r)
            bad += (path is None) != (r is None)
            print(f"load queue, {'all rules' if r is None else 'without ' + r}: {n} states, {path[-1] if path else 'no fault'}")
        if "--full" in sys.argv:
            for a in FULL:                               # (one at a time: memory)
                o = run(a)
                bad += not o.startswith(("no fault", "stopped"))
                print(f"all rules {a}: {o}", flush=True)
    print("UNEXPECTED RESULTS: " + str(bad) if bad else "as expected")
    return bool(bad)


if __name__ == "__main__":
    sys.exit(main())

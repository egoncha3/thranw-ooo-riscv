"""Runs the width model over many configurations: sweep.py TRACE[,TRACE] [KEY=VALUE ...] < configs
One configuration per line: name: key=value ... ; prints IPC, and the gain over the first line."""
import os, subprocess, sys, re
from concurrent.futures import ThreadPoolExecutor
traces = sys.argv[1].split(","); common = sys.argv[2:]
cfg = [l.strip().split(":") for l in sys.stdin if ":" in l]
def one(a):
    t, c = a
    extra = ["mem=33"] if "membench" in t or "ubuntu" in t or t == "user" else []
    extra += ["l2=512"] if "ubuntu" in t or t == "user" else []
    o = subprocess.run(["build/widthmodel", f"build/widthmodel_traces/{t}.itr", *extra, *common, *c.split()], capture_output=True, text=True)
    m = re.search(r"cycles\s+(\d+) IPC ([\d.]+)", o.stdout)
    return (int(m[1]), float(m[2])) if m else None
with ThreadPoolExecutor(int(os.environ.get("JOBS", "4"))) as ex:
    res = list(ex.map(one, [(t, c) for _, c in cfg for t in traces]))
print(f"{'':34s}" + "".join(f"{t:>18s}" for t in traces))
k = len(traces)
for i, (n, _) in enumerate(cfg):
    row = res[i * k:i * k + k]
    print(f"{n:34s}" + "".join(f"{r[1]:9.3f} {100 * b[0] / r[0] - 100:+7.1f}%" if r and b else "       -          " for r, b in zip(row, res[:k])))

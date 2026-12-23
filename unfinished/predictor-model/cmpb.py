import json,sys
S="SCRATCH"; I="rv64imac_zba_zbb_zbs"
N={f"rv64im/lat0":["matmul","qsort","crc32","sieve"],f"{I}/lat0":["matmul","qsort","crc32","sieve"],f"{I}/branchbench/run":["lexer","interp","bsearch","tree","recurse","match","lz","calls"],f"{I}/membench/run":["triad","copy","stride","chase","update","histogram","scatter"]}
a0,b0=sys.argv[1:3]
for k,ns in N.items():
    a,b=[json.load(open(f"{S}/{d}/bench/{k}/result.json")) for d in (a0,b0)]
    print(f"{k:42s} cycles {a['cycles']} -> {b['cycles']} {100*(b['cycles']/a['cycles']-1):+.1f}%  mispredicts {a['mispredicts']} -> {b['mispredicts']}")
    print("   "+"  ".join(f"{n} {a['signature'][3*i]}->{b['signature'][3*i]} ({100*(b['signature'][3*i]/a['signature'][3*i]-1):+.1f}%)" for i,n in enumerate(ns)))

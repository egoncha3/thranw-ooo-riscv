"""Longest combinational paths of a synth_ecp5 JSON netlist, before placement:

    python3 fpga/synth.py --core inorder --jobs ecp5 --no-pnr
    python3 fpga/paths.py fpga/build/ecp5_inorder_netlist.json 20 [0,1,2: which paths to print] [-f: every step]

One module alone (say, rv64_fetch) is quicker: `synth.py --top rv64_fetch`; its inputs count as arriving at 0.
Good for comparing versions, not for MHz; unrelated changes move it by 3%, at times 7%:
compare several builds of each (say, with another size of some small table), and look at what is on the path.
Delays are rough (ns): LUT + average route 1.0, wide mux 0.4, carry 0.06/pair + 1 in, RAM read 1.2, DSP 3."""
import json,sys,time,re
from collections import defaultdict
d=json.load(open(sys.argv[1])); m=[x for x in d["modules"].values() if "top" in x["attributes"]][0]
name={}
for n,v in m["netnames"].items():
    for i,b in enumerate(v["bits"]):
        if isinstance(b,int):
            c=(bool(re.search(r"_(LUT4|PFUMX|L6MUX21|CCU2C|TRELLIS_FF|MULT18X18D|DO|DOB?\d*)(_|$)|^\$|_D[OI]_",n)), len(n))
            if b not in name or c<name[b][0]: name[b]=(c,f"{n}[{i}]")
SEQ_IN={"TRELLIS_FF":None}
drv={}; ends=[]
D={"LUT4":1.0,"PFUMX":.4,"L6MUX21":.4,"CCU2C":1.0,"TRELLIS_DPR16X4":1.2,"MULT18X18D":3.0,"ALU54B":2.0}
types=defaultdict(int)
for cn,c in m["cells"].items():
    t=c["type"]; types[t]+=1; dirs=c["port_directions"]; P=c["connections"]
    ins=[(p,b) for p,bs in P.items() if dirs[p]=="input" for b in bs if isinstance(b,int)]
    outs=[(p,b) for p,bs in P.items() if dirs[p]=="output" for b in bs if isinstance(b,int)]
    if t in("TRELLIS_FF","DP16KD"):
        for p,b in outs: drv[b]=(t,cn,[],0.6 if t=="TRELLIS_FF" else 5.0)
        ends+=[(b,cn,p) for p,b in ins if p not in("CLK","CLKA","CLKB")]
    elif t=="TRELLIS_DPR16X4":
        a=[b for p,b in ins if p=="RAD"]
        for p,b in outs: drv[b]=(t,cn,a,D[t])
        ends+=[(b,cn,p) for p,b in ins if p not in("RAD","WCK")]
    elif t=="CCU2C":
        for p,b in outs: drv[b]=(t,cn,[(x,(0.06 if p=="COUT" else .5) if q=="CIN" else 1.0) for q,x in ins],None)
    elif t in("MULT18X18D","ALU54B"):
        for p,b in outs: drv[b]=(t,cn,[x for q,x in ins if not q.startswith(("CLK","CE","RST"))],D[t])
    else:
        for p,b in outs: drv[b]=(t,cn,[x for _,x in ins],D.get(t,0.5))
arr={}; prev={}
def visit(root):
    st=[(root,0)]; on=set()
    while st:
        b,s=st.pop()
        if s==0:
            if b in arr: continue
            if b not in drv: arr[b]=0; continue
            if b in on: continue
            on.add(b); st.append((b,1))
            for x in drv[b][2]:
                x=x[0] if isinstance(x,tuple) else x
                if x not in arr and x not in on: st.append((x,0))
        else:
            t,cn,ins,dl=drv[b]; best=(0.0,None) 
            for x in ins:
                x,e=x if isinstance(x,tuple) else (x,dl)
                a=arr.get(x,0)+e
                if a>best[0]: best=(a,x)
            arr[b]=best[0] if ins else (dl or 0); prev[b]=best[1]
for b,_,_ in ends: visit(b)
grp={}
import re
def nm(b): return name.get(b,(0,"?"))[1]
for b,cn,p in ends:
    k=re.sub(r"\[\d+\]","",nm(b)) if 1 else cn
    if k not in grp or arr[b]>grp[k][0]: grp[k]=(arr[b],b,p)
top=sorted(grp.items(),key=lambda x:-x[1][0])
print("worst %.1f ns; endpoints groups:"%top[0][1][0])
for k,(a,b,p) in top[:int(sys.argv[2]) if len(sys.argv)>2 else 12]: print("  %6.1f %s (%s)"%(a,k,p))
def path(b):
    out=[]; 
    while b is not None: out.append((arr[b],nm(b),drv.get(b,("in",))[0])); b=prev.get(b)
    last=None; full="-f" in sys.argv
    for a,n,t in reversed(out):
        h=re.sub(r"\[\d+\]$","",n)
        if full or not n.startswith("$") or t in("MULT18X18D","in"): print("  %6.1f %-9s %s"%(a,t[:9],n)); last=h; continue
        if False and (h!=last and not re.search(r"_(LUT4|PFUMX|L6MUX21|CCU2C|TRELLIS|MULT18X18D)",n)) or t in("MULT18X18D","in"): print("  %6.1f %-9s %s"%(a,t[:9],n))
        last=h
for i in ([0] if len(sys.argv)<4 else map(int,sys.argv[3].split(","))):
    print("--- path to",top[i][0]); path(top[i][1][1])

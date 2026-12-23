"""Branch trace of a benchmark from the ISS: one 24-byte record per control-flow instruction,
plus a kind-9 marker at every read of mcycle (the measured regions)."""
import sys, struct
from pathlib import Path
R="/home/user/rv64/rv64-pipeline"
sys.path.insert(0,R+"/tests/common"); sys.path.insert(0,R+"/tests/bench")
import toolchain, iss
from test_bench import CFLAGS
src,isa,out=sys.argv[1:4]
W=Path(out).with_suffix(""); W.mkdir(exist_ok=True)
elf=W/"b.elf"
toolchain.run([toolchain.PREFIX+"gcc",f"-march={isa}_zicsr",*CFLAGS,R+"/bench/crt0.S",src,"-o",str(elf)])
m=iss.RV64(toolchain.elf_to_image(elf))
recs=bytearray(); orig=m._execute
def ex(inst,ln,raw):
    pc=m.pc; op=inst&0x7f
    r=orig(inst,ln,raw)
    if op in (0x63,0x6f,0x67):
        k={0x63:0,0x6f:1,0x67:2}[op]; nx=m.pc
        recs.extend(struct.pack("<QQBBBBI",pc,nx,k,ln,(inst>>7)&31 if k else 0,(inst>>15)&31,m.retired))
    elif op==0x73 and (inst>>20)==0xB00:
        recs.extend(struct.pack("<QQBBBBI",pc,m.pc,9,ln,0,0,m.retired))
    return r
m._execute=ex
res=m.run()
Path(out).write_bytes(recs)
print(out,res.halted_by,"instret",res.retired,"cfi",len(recs)//24, "sig",[res.signature[i+1] for i in range(0,len(res.signature)-2,3)])

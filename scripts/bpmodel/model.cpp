// Trace-driven model of rtl/rv64_bpu.sv, to try predictor designs before writing RTL:
//     g++ -O2 -o build/bpmodel scripts/bpmodel/model.cpp && build/bpmodel build/bb.tr KEY=VALUE ...
// Traces: trace.py. The RTL's settings: sets=128 bw=10 hl=10 mode=2 ras=4 delay=2 itt=1 itb=8 itl=12 ph=3 (check them against
// the RTL's mispredict counts before believing anything else). Prints all mispredicts, then per measured kernel, then by kind.
//
// Model of the intended hardware: 2-way BTB (two branches per block), one direction slot per way,
// tables indexed by block address only, one history bit per fetch group that holds a known branch.
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <vector>
#include <string>
#include <map>
#include <deque>
using namespace std; typedef uint64_t u64; typedef uint32_t u32;
#pragma pack(1)
struct R{u64 pc,nx;uint8_t k,ln,rd,rs1;u32 n;};
map<string,int> P; int p(const char*k,int d){return P.count(k)?P[k]:d;}
struct E{bool v=false;u64 blk=0;int off=0,kind=0;u64 tgt=0;};
static void sat(int8_t&c,bool t){if(t){if(c<3)c++;}else if(c>0)c--;}
int main(int c,char**v){for(int i=2;i<c;i++){char*e=strchr(v[i],'=');P[string(v[i],e-v[i])]=atoi(e+1);}
  FILE*f=fopen(v[1],"rb");vector<R> T;R r;while(fread(&r,sizeof r,1,f)==1)T.push_back(r);
  int sets=p("sets",64),bw=p("bw",9),hl=p("hl",9),mode=p("mode",2),ras_n=p("ras",4),delay=p("delay",2),itt=p("itt",0),ib=p("itb",6),itl=p("itl",8),ph=p("ph",0),hm=p("hm",1),init=p("init",1),bb=p("bb",bw),pt=p("path",0);
  vector<E> B(sets*2); vector<int> mru(sets,0);
  vector<int8_t> bi[2],g[2],ch[2]; for(int w=0;w<2;w++){bi[w].assign(1<<bb,1);g[w].assign(1<<bw,1);ch[w].assign(1<<bw,p("chi",1));}
  vector<pair<int,u64>> IT(1<<ib,{-1,0}); u32 h=0; u32 hmask=(1u<<hl)-1; vector<u64> ras; vector<long> per; long mp=0,cls[5]={0};
  struct U{long t;int w;u32 bx,gx;bool tk,al;}; deque<U> q; long grp=0; size_t i=0,N=T.size(); u64 pc=0x80000000;
  auto train=[&](U&u){int8_t&b=bi[u.w][u.bx],&gg=g[u.w][u.gx],&cc=ch[u.w][p("chh",0)?u.gx:(u.bx&((1<<bw)-1))]; bool pb=b>=2,pg=gg>=2; if(u.al&&init){b=u.tk?2:1; if(init==2)gg=2; else sat(gg,u.tk); return;} if(pb!=pg)sat(cc,pg==u.tk); sat(b,u.tk);sat(gg,u.tk);};
  while(i<N){ if(T[i].k==9){per.push_back(mp);i++;continue;}
    grp++; while(!q.empty()&&q.front().t+delay<=grp){train(q.front());q.pop_front();}
    u64 blk=pc>>3;int o0=(pc>>1)&3,set=blk%sets; u32 bx=blk&((1<<bb)-1),gx=(blk^(h&hmask)^(hl>bw?((h&hmask)>>bw):0))&((1<<bw)-1);
    // lookup
    int st=9,sw=-1;bool known=false; int koff=9; for(int o=o0;o<4;o++)for(int w=0;w<2;w++){E&x=B[set*2+w]; if(st!=9||!x.v||x.blk!=blk||x.off!=o)continue;
        if(x.kind==0){bool pb=bi[w][bx]>=2,pg=g[w][gx]>=2; bool pr=mode==0?pb:mode==1?pg:(ch[w][p("chh",0)?gx:(bx&((1<<bw)-1))]>=2?pg:pb); if(koff==9)koff=o; known=true; if(pr){st=o;sw=w;}} else {st=o;sw=w;}}
    u32 h0=h; bool ended=false; u64 cur=pc; bool stbr=sw>=0&&B[set*2+sw].kind==0; int stk=sw>=0?B[set*2+sw].kind:-1; u64 stt=sw>=0?B[set*2+sw].tgt:0;
    u32 hnext= (stbr)?((h0<<1)|1):known?(h0<<1):h0;
    while(i<N&&!ended){ if(T[i].k==9){if((T[i].pc>>3)==blk){per.push_back(mp);i++;continue;}break;}
      R&t=T[i]; if((t.pc>>3)!=blk||t.pc<cur)break; int off=(t.pc>>1)&3; if(off>st)break;
      bool tk=t.k?true:(t.nx!=t.pc+t.ln); bool link=(t.rd==1||t.rd==5),l1=(t.rs1==1||t.rs1==5); int kind=t.k==0?0:(t.k==2&&!link&&l1)?2:link?3:1;
      int way=-1; for(int w=0;w<2;w++){E&x=B[set*2+w]; if(x.v&&x.blk==blk&&x.off==off)way=w;}
      u64 pn=t.pc+t.ln; if(off==st){pn=stt; if(stk==2&&!ras.empty())pn=ras.back();}
      int ii=((t.pc>>3)^(h0&((1<<itl)-1))^((h0&((1<<itl)-1))>>ib))&((1<<ib)-1); int itg=((t.pc>>3)^(h0>>2))&255; bool ind=t.k==2&&kind!=2;
      if(itt&&ind&&off==st&&IT[ii].first==itg)pn=IT[ii].second;
      bool ok=pn==t.nx; if(!ok){mp++; if(getenv("PC")&&per.size()>=9&&per.size()<10) fprintf(stderr,"%lx k%d tk%d way%d st%d h%x\n",(long)t.pc,t.k,tk,way,st,h0&1023);cls[t.k==0?(way>=0?0:1):t.k==1?2:kind==2?3:4]++;}
      if(itt&&ind) IT[ii]={itg,t.nx};
      // training
      bool al=false; if(tk&&way<0){ way=0; if(B[set*2].v){ if(!B[set*2+1].v)way=1; else way=!mru[set]; } al=true; }
      if(tk){B[set*2+way]={true,blk,off,kind,t.nx};} if(way>=0)mru[set]=way;
      if(t.k==0&&way>=0){ q.push_back({grp,way,bx,gx,tk,al}); }
      if(kind==3){ras.push_back(t.pc+t.ln);if((int)ras.size()>ras_n)ras.erase(ras.begin());} else if(kind==2&&!ras.empty())ras.pop_back();
      cur=t.pc+t.ln;i++;
      if(!ok||tk){ // group ends here: history
        if(t.k==0) h=(h0<<1)|tk; else {h=(koff<off)?(h0<<1):h0; if(ph&&ind) h=(h0<<ph)|((t.nx>>(p("phs",2)))&((1<<ph)-1));}
        if(pt&&tk&&t.k==0) h^=((t.nx>>3)&1)<<1;
        pc=t.nx;ended=true;}
    }
    if(!ended){h=hnext; pc=(i<N)?(blk+1)<<3:0; if(i<N&&(T[i].pc>>3)>blk+1){u64 nb=T[i].pc>>3;grp+=nb-blk-1;
          // blocks in between: known branches there are possible only if they are on the path, so none
          pc=nb<<3;}}
  }
  printf("%6ld ",mp); for(size_t k=0;k+1<per.size();k+=2) printf("%5ld",per[k+1]-per[k]); printf(" | %ld %ld %ld %ld %ld\n",cls[0],cls[1],cls[2],cls[3],cls[4]);
}

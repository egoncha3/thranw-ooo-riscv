// Trace-driven model of the fetch-block predictor. Usage: m trace key=value...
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
typedef unsigned __int128 H;
static u32 fold(H h,int len,int w){ if(!len||!w)return 0; H m=(len>=128)?~(H)0:(((H)1<<len)-1); h&=m; u32 r=0; while(h){r^=(u32)(h&((1u<<w)-1)); h>>=w;} return r;}
struct Btb{bool v;u64 tag;int off,kind,ln;u64 tgt;int age;};
struct TE{bool v;u32 tag;int c;int u;};
struct Dir{ // direction predictor
  int type,bw,hl; vector<int8_t> bi,g,ch; int nt; vector<vector<TE>> t; vector<int> L; int tw,tb; int tick=0;
  int thr;
  Dir(){type=p("dir",0);bw=p("bw",8);hl=p("hl",8);int tw0=p("tbase",bw);
    bi.assign(1<<tw0,1);g.assign(1<<bw,1);ch.assign(1<<bw,1);tb=p("tb",7);tw=p("tw",8);nt=p("nt",3);thr=p("reset",18);
    int l[8]={p("l0",5),p("l1",12),p("l2",28),p("l3",60),p("l4",100)}; for(int i=0;i<nt;i++){L.push_back(l[i]);t.push_back(vector<TE>(1<<tb,TE{false,0,0,0}));}
  }
  struct S{int prov,alt;u32 ix[8],tg[8];bool pred,altp,pb,pg;u32 b,gx,cx;bool weak;};
  S look(u64 bpc,H h){S s;memset(&s,0,sizeof s);u32 a=(bpc>>1); int tbw=p_tb();
    if(type==0){u32 m=(1<<bw)-1; s.gx=(((bpc>>2)&m)^(((bpc>>1)&1)<<(bw-1))^fold(h,hl,hl<bw?hl:bw))&m; s.pred=g[s.gx]>=2;return s;}
    s.b=a&((1<<tbw)-1); s.pb=bi[s.b]>=2;
    if(type==1){u32 m=(1<<bw)-1;s.gx=(a^fold(h,hl,bw))&m;s.cx=a&m;s.pg=g[s.gx]>=2;s.pred=ch[s.cx]>=2?s.pg:s.pb;return s;}
    s.prov=s.alt=-1;u32 m=(1<<tb)-1;
    for(int i=0;i<nt;i++){s.ix[i]=(a^(a>>tb)^fold(h,L[i],tb))&m; s.tg[i]=(a^(a>>(tb-1))^fold(h,L[i],tw)^(fold(h,L[i],tw-1)<<1))&((1<<tw)-1);
      if(t[i][s.ix[i]].v&&t[i][s.ix[i]].tag==s.tg[i]){s.alt=s.prov;s.prov=i;}}
    s.altp=s.alt>=0?t[s.alt][s.ix[s.alt]].c>=0:s.pb;
    if(s.prov>=0){int c=t[s.prov][s.ix[s.prov]].c; s.weak=(c==0||c==-1)&&t[s.prov][s.ix[s.prov]].u==0; s.pred=(s.weak&&p_wk())?s.altp:c>=0;} else s.pred=s.pb;
    return s;}
  int p_tb(){static int x=p("tbase",bw);return x;} int p_wk(){static int x=p("weak",0);return x;}
  static void sat(int8_t&c,bool t){if(t){if(c<3)c++;}else if(c>0)c--;}
  void train(S&s,bool tk){
    if(type==0){sat(g[s.gx],tk);return;}
    if(type==1){if(s.pb!=s.pg)sat(ch[s.cx],s.pg==tk);sat(g[s.gx],tk);sat(bi[s.b],tk);return;}
    static int ub=(1<<p("ubits",1))-1, cm=(1<<(p("cbits",3)-1));
    bool wrong;
    if(s.prov>=0){TE&e=t[s.prov][s.ix[s.prov]]; bool pp=e.c>=0; if(tk){if(e.c<cm-1)e.c++;}else if(e.c>-cm)e.c--;
      if(pp!=s.altp){if(pp==tk){if(e.u<ub)e.u++;}else if(e.u>0)e.u--;} if(s.alt<0&&p_ab()) sat(bi[s.b],tk);} else sat(bi[s.b],tk);
    wrong=s.pred!=tk;
    if(wrong&&s.prov<nt-1){bool done=false; for(int i=s.prov+1;i<nt;i++){TE&e=t[i][s.ix[i]]; if(!e.v||e.u==0){e={true,s.tg[i],tk?0:-1,0};done=true;break;}}
      if(!done) for(int i=s.prov+1;i<nt;i++) t[i][s.ix[i]].u--; }
  }
  int p_ab(){static int x=p("altb",0);return x;}
};
int main(int c,char**v){for(int i=2;i<c;i++){char*e=strchr(v[i],'=');P[string(v[i],e-v[i])]=atoi(e+1);}
  FILE*f=fopen(v[1],"rb");vector<R> T;R r;while(fread(&r,sizeof r,1,f)==1)T.push_back(r);
  int bs=p("btb",64),ways=p("ways",1),sets=bs/ways,ras_n=p("ras",4),delay=p("delay",2),hall=p("hall",0),itt=p("itt",0),jd=p("jd",0),upnt=p("ph",0);
  vector<Btb> B(bs,Btb{false,0,0,0,0,0,0}); Dir D; vector<u64> ras; H h=0;
  int ib=p("itb",6); vector<pair<u32,u64>> IT(1<<ib,{~0u,0}); 
  int clk=0; long mp=0,mpk[16]={0},cls[8]={0},marks=0,tot=0; vector<long> per;
  struct U{int t;Dir::S s;bool tk;}; deque<U> q; long grp=0;
  size_t i=0,N=T.size(); u64 pc=0x80000000;
  while(i<N){ // one fetch group from pc
    if(T[i].k==9){ // marker: ends measuring region
      per.push_back(mp); i++; continue;}
    grp++; while(!q.empty()&&q.front().t+delay<=grp){D.train(q.front().s,q.front().tk);q.pop_front();}
    u64 blk=pc>>3; int o0=(pc>>1)&3; int set=blk%sets; Btb*e=0,*all[4]; int ne=0;
    // entries hitting in this block at or after the fetch offset, in order
    for(int w=0;w<ways;w++){Btb&x=B[set*ways+w]; if(x.v&&x.tag==blk&&x.off>=o0) all[ne++]=&x;}
    for(int a=0;a<ne;a++)for(int b=a+1;b<ne;b++)if(all[b]->off<all[a]->off)swap(all[a],all[b]);
    H h0=h; bool redirect=false,ended=false; int a=0; u64 cur=pc;
    map<int,Dir::S> sp; H hh=h; int stop=9; u64 ptgt=0; Btb*pe=0; bool didpop=false;
    for(a=0;a<ne;a++){Btb*x=all[a]; if(x->kind==0){Dir::S s=D.look((blk<<3)|(x->off<<1),hall?hh:h0); sp[x->off]=s; if(s.pred){stop=x->off;pe=x;ptgt=x->tgt;break;}}
      else {stop=x->off;pe=x;ptgt=x->tgt;break;} }
    // walk the actual instructions of this block
    while(i<N&&!ended){
      if(T[i].k==9||(T[i].pc>>3)!=blk||T[i].pc<cur){ // no more CFIs in this block on the correct path
        if(i<N&&T[i].k==9&&(T[i].pc>>3)==blk){per.push_back(mp);i++;continue;}
        break;}
      R&t=T[i]; int off=(t.pc>>1)&3; if(off>stop)break; bool tk=t.k?true:(t.nx!=t.pc+t.ln);
      Btb*x=0; for(int z=0;z<ne;z++)if(all[z]->off==off)x=all[z];
      bool link=(t.rd==1||t.rd==5),l1=(t.rs1==1||t.rs1==5); int kind=t.k==0?0:(t.k==2&&!link&&l1)?2:link?3:1;
      Dir::S s; bool have=sp.count(off); if(have)s=sp[off]; else if(t.k==0) s=D.look(t.pc,hall?h:h0);
      u64 pn=t.pc+t.ln; bool predt=false; bool ittp=false; u32 iti=0,itg=0;
      if(x&&off==stop){predt=true;pn=x->tgt; if(x->kind==2&&!ras.empty())pn=ras.back();
        if(itt&&t.k==2&&kind!=2){} }
      if(itt&&t.k==2&&kind!=2){iti=((t.pc>>1)^fold(h,p("itl",12),ib))&((1<<ib)-1);itg=((t.pc>>1)^fold(h,p("itl",12),7)*3)&511; if(predt&&IT[iti].first==itg){pn=IT[iti].second;}}
      bool ok=pn==t.nx; if(!ok&&jd&&t.k==1){cls[5]++;} 
      if(!ok){mp++; int cl=t.k==0?(x?0:1):t.k==1?2:kind==2?3:4; cls[cl]++;}
      // history
      if(t.k==0){ if(x||!ok||hall==2) h=(h<<1)|(H)tk; q.push_back({(int)grp,s,tk});} 
      else if(upnt&&t.k==2&&kind!=2) {h=(h<<2)|(H)((t.nx>>2)&3);}
      if(t.k==2&&kind!=2&&itt) IT[iti]={itg,t.nx};
      if(kind==3){ras.push_back(t.pc+t.ln);if((int)ras.size()>ras_n)ras.erase(ras.begin());} else if(kind==2&&!ras.empty())ras.pop_back();
      if(tk){Btb*w=0; for(int z=0;z<ways;z++){Btb&y=B[set*ways+z]; if(y.v&&y.tag==blk&&y.off==off)w=&y;}
        if(!w&&ways==1)w=&B[set]; if(!w){ w=&B[set*ways]; for(int z=0;z<ways;z++){Btb&y=B[set*ways+z]; if(!y.v){w=&y;break;} if(y.age<w->age)w=&y;} }
        *w=Btb{true,blk,off,kind,t.ln,t.nx,0}; w->age=++clk;}
      if(x)x->age=++clk;
      cur=t.pc+t.ln; i++;
      if(!ok||tk){pc=t.nx;ended=true;}
    }
    if(!ended) pc=(i<N)?(((blk+1)<<3)>T[i].pc&&T[i].k!=9?((T[i].pc>>3)<<3):(blk+1)<<3):0;
    if(!ended&&i<N&&(T[i].pc>>3)>blk+1){ // skip straight-line blocks quickly but count them for the delay
      u64 nb=T[i].pc>>3; grp+=nb-blk-1; pc=nb<<3; }
  }
  // measured regions are pairs of markers
  printf("%-8s total %6ld  ",v[1],mp); for(size_t k=0;k+1<per.size();k+=2) printf("%6ld",per[k+1]-per[k]);
  printf("  | dir %ld btbmiss-br %ld jal %ld ret %ld ind %ld\n",cls[0],cls[1],cls[2],cls[3],cls[4]);
}

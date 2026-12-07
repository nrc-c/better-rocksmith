// Simulated interfaces: every real channel j carries a sine at freq(j).
// Checks what the game receives: layout, block size, which channel, frequency, residual noise.
#include "rsanyinput.c"
#include <math.h>
#define CAP 96000
static double freq(int j) { return 300.0 + 250.0 * j; }
static float cap_[MAX_W][CAP]; static long capn; static UInt32 g_nbuf_seen, g_ch_seen[MAX_STREAMS], g_blk; static int bad_layout;
static OSStatus sink(AudioObjectID d,const AudioTimeStamp*n,const AudioBufferList*in,const AudioTimeStamp*t,AudioBufferList*o,const AudioTimeStamp*ot,void*cd){
  if (!g_nbuf_seen) { g_nbuf_seen = in->mNumberBuffers; for (UInt32 s=0;s<in->mNumberBuffers;s++) g_ch_seen[s]=in->mBuffers[s].mNumberChannels; g_blk = in->mBuffers[0].mDataByteSize/(4*in->mBuffers[0].mNumberChannels); }
  UInt32 nf = in->mBuffers[0].mDataByteSize/(4*in->mBuffers[0].mNumberChannels);
  if (nf != g_blk) bad_layout = 1;
  for (UInt32 i=0;i<nf && capn<CAP;i++,capn++){ UInt32 j=0; for(UInt32 s=0;s<in->mNumberBuffers;s++){ UInt32 C=in->mBuffers[s].mNumberChannels; const float*x=in->mBuffers[s].mData; for(UInt32 k=0;k<C;k++,j++) if(j<MAX_W) cap_[j][capn]=x[i*C+k]; } }
  return 0; }
static double fit(float *y, long n, double f, double *amp){ double ss=0,cc=0,sc=0,ys=0,yc=0; long a=4800,b=n-4800;
  for(long i=a;i<b;i++){double s=sin(2*M_PI*f*i/48000),c=cos(2*M_PI*f*i/48000);ss+=s*s;cc+=c*c;sc+=s*c;ys+=y[i]*s;yc+=y[i]*c;}
  double det=ss*cc-sc*sc,A=(ys*cc-yc*sc)/det,B=(yc*ss-ys*sc)/det,e=0,p=0;
  for(long i=a;i<b;i++){double m=A*sin(2*M_PI*f*i/48000)+B*cos(2*M_PI*f*i/48000);e+=(y[i]-m)*(y[i]-m);p+=m*m;}
  *amp=sqrt(A*A+B*B); return p>0?10*log10(e/p+1e-30):0; }
// which real channel does presented channel carry? -> best-fitting frequency
static int which(float *y,long n,int nreal){ int best=-1; double br=1e9,amp; for(int j=0;j<nreal;j++){ double r=fit(y,n,freq(j),&amp); if(amp>0.2 && r<br){br=r;best=j;} } return best; }
static int fails;
static void run(const char *name, UInt32 nbuf, const UInt32 *ch, double rate, int inch, int resampler,
                UInt32 exp_nbuf, const UInt32 *exp_ch, const int *exp_src, double max_res_db){
  cfg.input_channel = inch; cfg.resampler = resampler;
  rs_plan_layout(nbuf, ch);
  g_rs_convert = fabs(rate - 48000.0) > 0.5; g_rs_rate = rate;
  RSConv *c = rs_conv_new(1, sink, NULL);
  memset(cap_,0,sizeof cap_); capn=0; g_nbuf_seen=0; bad_layout=0;
  UInt32 total=0; for(UInt32 b=0;b<nbuf;b++) total+=ch[b];
  float *bufs[64]; for(UInt32 b=0;b<nbuf;b++) bufs[b]=calloc(128*ch[b],4);
  AudioBufferList *abl = calloc(1, sizeof(AudioBufferList)+64*sizeof(AudioBuffer)); abl->mNumberBuffers=nbuf;
  for(UInt32 b=0;b<nbuf;b++){abl->mBuffers[b].mNumberChannels=ch[b];abl->mBuffers[b].mDataByteSize=128*ch[b]*4;abl->mBuffers[b].mData=bufs[b];}
  AudioTimeStamp ts={0}; long n=0, guard=0;
  while(capn<CAP && guard++<100000){ for(int i=0;i<128;i++,n++){ int j=0; for(UInt32 b=0;b<nbuf;b++) for(UInt32 k=0;k<ch[b];k++,j++) bufs[b][i*ch[b]+k]=(float)(0.5*sin(2*M_PI*freq(j)*(double)n/rate)); } rs_ioproc(1,&ts,abl,&ts,NULL,&ts,c); }
  int ok = !bad_layout && g_nbuf_seen==exp_nbuf; char got[128]; int o=snprintf(got,sizeof got,"%u buf [",g_nbuf_seen);
  for(UInt32 s=0;s<g_nbuf_seen;s++){ o+=snprintf(got+o,sizeof got-o,"%s%u",s?",":"",g_ch_seen[s]); if(s<exp_nbuf && g_ch_seen[s]!=exp_ch[s]) ok=0; }
  snprintf(got+o,sizeof got-o,"] blk=%u",g_blk);
  UInt32 W=0; for(UInt32 s=0;s<exp_nbuf;s++) W+=exp_ch[s];
  double worst=-999; char srcs[128]; o=0;
  for(UInt32 j=0;j<W;j++){ int w=which(cap_[j],capn,total); double amp, r = w>=0?fit(cap_[j],capn,freq(w),&amp):0; if(r>worst)worst=r; o+=snprintf(srcs+o,sizeof srcs-o,"%d ",w+1); if(w!=exp_src[j]) ok=0; }
  if (worst > max_res_db) ok = 0;
  printf("%-4s %-46s -> %-18s real ch: %s ruido %.0f dB  %s\n", ok?"OK":"FAIL", name, got, srcs, worst, c->conv?"(Apple)":c->convert?"(Hermite)":"(direto)");
  if(!ok) fails++;
  rs_conv_free(c); for(UInt32 b=0;b<nbuf;b++) free(bufs[b]); free(abl);
}
int main(void){
  cfg.trace = 0;
  { UInt32 ch[]={2}, e[]={2}; int s[]={0,1};       run("Jieli: 1 bloco x2ch 44.1k, todos", 1,ch,44100,0,1, 1,e,s,-100); }
  { UInt32 ch[]={2}, e[]={1}; int s[]={1};         run("Jieli: 1 bloco x2ch 44.1k, InputChannel=2", 1,ch,44100,2,1, 1,e,s,-100); }
  { UInt32 ch[]={2,2}, e[]={2,2}; int s[]={0,1,2,3}; run("2 blocos x2ch 44.1k, todos", 2,ch,44100,0,1, 2,e,s,-100); }
  { UInt32 ch[]={2,2}, e[]={1}; int s[]={2};       run("2 blocos x2ch 44.1k, InputChannel=3", 2,ch,44100,3,1, 1,e,s,-100); }
  { UInt32 ch[]={1,1,1,1}, e[]={1}; int s[]={2};   run("4 blocos x1ch 96k, InputChannel=3", 4,ch,96000,3,1, 1,e,s,-100); }
  { UInt32 ch[]={1,1,1,1}, e[]={1,1,1,1}; int s[]={0,1,2,3}; run("4 blocos x1ch 88.2k, todos", 4,ch,88200,0,1, 4,e,s,-100); }
  { UInt32 ch[]={10}, e[]={1}; int s[]={8};        run("10ch 48k, InputChannel=9 (sem conversao)", 1,ch,48000,9,1, 1,e,s,-140); }
  { UInt32 ch[]={10}, e[]={1}; int s[]={8};        run("10ch 44.1k, InputChannel=9", 1,ch,44100,9,1, 1,e,s,-100); }
  { UInt32 ch[]={10}, e[]={8}; int s[]={0,1,2,3,4,5,6,7}; run("10ch 44.1k, todos (limite: 8 primeiros)", 1,ch,44100,0,1, 1,e,s,-100); }
  { UInt32 ch[]={2,2,2,2,2,2}, e[]={2,2,2,2}; int s[]={0,1,2,3,4,5,6,7}; run("6 blocos x2ch 48k, todos (limite)", 6,ch,48000,0,1, 4,e,s,-140); }
  { UInt32 ch[]={2,2,2,2,2,2}, e[]={1}; int s[]={10}; run("6 blocos x2ch 48k, InputChannel=11", 6,ch,48000,11,1, 1,e,s,-140); }
  { UInt32 ch[]={2}, e[]={1}; int s[]={0};         run("2ch 44.1k, InputChannel=5 (invalido->1)", 1,ch,44100,5,1, 1,e,s,-100); }
  { UInt32 ch[]={1}, e[]={1}; int s[]={0};         run("mic 1ch 48k, todos (nada a fazer)", 1,ch,48000,0,1, 1,e,s,-140); }
  { UInt32 ch[]={2,2}, e[]={2,2}; int s[]={0,1,2,3}; run("2 blocos x2ch 44.1k, Resampler=hermite", 2,ch,44100,0,0, 2,e,s,-25); }
  printf(fails ? "\n%d FALHA(S)\n" : "\nTodos os testes passaram\n", fails);
  return fails != 0;
}

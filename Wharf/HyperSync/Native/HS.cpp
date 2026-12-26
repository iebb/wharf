// Apple Silicon, single recording. Unpack just-in-time and never expand the vocabulary or whole model.
#include "HS.hpp"
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <fstream>
#include <unordered_map>
#include <cstdint>
namespace hs {
static void need(bool ok,const char* text){if(!ok)throw std::runtime_error(text);}
Mat::Mat(int rows,int cols,float fill):r(rows),c(cols){
    need(rows>=0&&cols>=0&&uint64_t(rows)*cols<=128ull*1024*1024,"shape outside memory limit");d.assign(size_t(rows)*cols,fill);
}
struct Bank::Impl {
    struct Entry {vector<int> dims;int precision;size_t pos;size_t rowbytes;int ncols;};
    std::unordered_map<string,Entry> index;
    std::function<bool()> cancelled;
    const unsigned char *p=nullptr;size_t length=0;
    ~Impl(){if(p)munmap((void*)p,length);}
    const Entry& at(const string& key)const{auto i=index.find(key);if(i==index.end())throw std::runtime_error("Missing tensor: "+key);return i->second;}
    void load(const Entry& e,int idx,float* dst)const{
        need(idx>=0&&idx<e.dims[0],"invalid row");const auto *src=p+e.pos+size_t(idx)*e.rowbytes;
        if(e.precision==32){memcpy(dst,src,e.rowbytes);return;}
        for(int col=0;col<e.ncols;col+=64){
            __fp16 h;memcpy(&h,src,2);float scale=float(h);src+=2;
            if(e.precision==8){const auto *q=reinterpret_cast<const int8_t*>(src);for(int i=0;i<64;i++)dst[col+i]=scale*q[i];src+=64;}
            else{for(int i=0;i<32;i++){int v=src[i];dst[col+2*i]=scale*(((v&15)^8)-8);dst[col+2*i+1]=scale*(((v>>4)^8)-8);}src+=32;}
        }
    }
};
Bank::Bank(const string& folder,std::function<bool()> cancel):impl(std::make_shared<Impl>()){
    impl->cancelled=std::move(cancel);check();
    std::ifstream idx(folder+"/tensors.idx");need(bool(idx),"missing weight table");
    string name;size_t cursor=0;
    while(idx>>name){
        Impl::Entry e;int rank=0;
        need(name.size()<256&&impl->index.size()<2048&&bool(idx>>e.precision>>e.pos>>rank)&&e.pos==cursor&&rank>=1&&rank<=6,"invalid index");
        need(e.precision==4||e.precision==8||e.precision==32,"unsupported format");
        int64_t width=1;for(int k=0;k<rank;k++){int d=0;need(bool(idx>>d)&&d>0&&d<2000000,"invalid tensor dimension");e.dims.push_back(d);if(k>0)width*=d;need(width<=32000000,"tensor width limit");}
        need(e.precision==32||width%64==0,"invalid quantization groups");e.ncols=int(width);e.rowbytes=e.precision==32?width*4:(width/64)*(e.precision*8+2);
        cursor+=e.rowbytes*e.dims[0];need(cursor<=3000000000ull&&impl->index.emplace(name,e).second,"invalid weight table");
    }
    need(idx.eof()&&cursor>0,"truncated weight table");int fd=open((folder+"/tensors.bin").c_str(),O_RDONLY|O_CLOEXEC|O_NOFOLLOW);need(fd>=0,"missing weight bank");
    struct stat st{};if(fstat(fd,&st)||!S_ISREG(st.st_mode)||st.st_size!=off_t(cursor)){close(fd);throw std::runtime_error("weight size mismatch");}
    void *base=mmap(nullptr,cursor,PROT_READ,MAP_PRIVATE,fd,0);close(fd);need(base!=MAP_FAILED,"cannot map weights");impl->length=cursor;impl->p=(unsigned char*)base;
}
void Bank::check()const{if(impl->cancelled&&impl->cancelled())throw std::runtime_error("cancelled");}
bool Bank::has(const string& key)const{return impl->index.count(key);}
vector<int> Bank::shape(const string& key)const{return impl->at(key).dims;}
Mat Bank::get(const string& key)const{
    check();const auto& e=impl->at(key);need(int64_t(e.dims[0])*e.ncols<=32000000,"tensor too large: use gather");Mat x(e.dims[0],e.ncols);
    if(e.precision==32)memcpy(x.d.data(),impl->p+e.pos,e.rowbytes*e.dims[0]);else for(int i=0;i<x.r;i++)impl->load(e,i,x[i]);return x;
}
Mat Bank::gather(const string& key,const vector<int>& indices)const{
    check();const auto& e=impl->at(key);need(indices.size()<1000000,"token count");Mat x((int)indices.size(),e.ncols);
    for(int i=0;i<x.r;i++)impl->load(e,indices[i],x[i]);return x;
}
float Bank::scalar(const string& key)const{auto a=get(key);need(a.d.size()==1,"scalar size");return a.d.front();}
Mat mm(const Mat& a,const Mat& b,bool t){
    need(a.c==(t?b.c:b.r)&&a.r>0&&a.c>0,"mm size");Mat y(a.r,t?b.r:b.c);
    cblas_sgemm(CblasRowMajor,CblasNoTrans,t?CblasTrans:CblasNoTrans,y.r,y.c,a.c,1,a.d.data(),a.c,b.d.data(),b.c,0,y.d.data(),y.c);return y;
}
Mat linear(const Mat& x,const Bank& w,const string& prefix){
    auto v=w.get(prefix+".weight");if(v.c!=x.c)throw std::runtime_error("linear shape "+prefix);
    auto y=mm(x,v,true);if(w.has(prefix+".bias")){auto bias=w.get(prefix+".bias");need(bias.d.size()==size_t(y.c),"linear bias");for(int i=0;i<y.r;i++)vDSP_vadd(y[i],1,bias.d.data(),1,y[i],1,y.c);}return y;
}
static Mat norm(const Mat& x,const Bank& w,const string& prefix,float eps,bool center){
    Mat y(x.r,x.c);auto a=w.get(prefix+".weight"),b=w.has(prefix+".bias")?w.get(prefix+".bias"):Mat(x.c,1);
    if(a.d.size()!=size_t(y.c)||b.d.size()!=size_t(y.c)) throw std::runtime_error("norm width "+prefix);
    for(int i=0;i<x.r;i++){
        float m=0,ss=0;if(center)vDSP_meanv(x[i],1,&m,x.c);
        float neg=-m;vDSP_vsadd(x[i],1,&neg,y[i],1,x.c);vDSP_svesq(y[i],1,&ss,x.c);
        const float scale=1.f/std::sqrt(ss/x.c+eps);for(int j=0;j<x.c;j++)y[i][j]=y[i][j]*scale*a.d[j]+b.d[j];
    }return y;
}
Mat layer(const Mat& x,const Bank& w,const string& p,float eps){return norm(x,w,p,eps,true);}
Mat rms(const Mat& x,const Bank& w,const string& p,float eps){return norm(x,w,p,eps,false);}
Mat cols(const Mat& x,int start,int count){need(start>=0&&count>=0&&start<=x.c-count,"cols");Mat y(x.r,count);for(int i=0;i<x.r;i++)memcpy(y[i],x[i]+start,count*4);return y;}
Mat rows(const Mat& x,int start,int count){need(start>=0&&count>=0&&start<=x.r-count,"rows");Mat y(count,x.c);if(count)memcpy(y.d.data(),x[start],y.d.size()*4);return y;}
Mat cat(const Mat& x,const Mat& y){need(x.r==y.r,"cat");Mat z(x.r,x.c+y.c);for(int i=0;i<x.r;i++){memcpy(z[i],x[i],4*x.c);memcpy(z[i]+x.c,y[i],4*y.c);}return z;}
void add(Mat& x,const Mat& y,float s){need(x.r==y.r&&x.c==y.c,"add");cblas_saxpy((int)x.d.size(),s,y.d.data(),1,x.d.data(),1);}
void gelu(Mat& x){for(auto& a:x.d)a*=0.5f*(1.f+std::erf(0.7071067811865475f*a));}
void silu(Mat& x){for(auto& a:x.d)a*=sigmoid(a);}
Mat attend(const Mat& q,const Mat& k,const Mat& v,int heads,float scale,const Mat* bias,const Bank* interrupt){
    need(q.c>0&&q.r>0&&k.r>0&&k.r==v.r&&k.c==v.c&&heads>0&&q.c%heads==0,"attention shapes");
    int dim=q.c/heads, kv=k.c/dim;need(kv>0&&heads%kv==0&&k.c%dim==0,"attention heads");
    if(bias)need(bias->c==k.r&&(bias->r==q.r||bias->r==heads*q.r),"attention bias");
    if(!scale)scale=1.f/std::sqrt(float(dim));Mat z(q.r,q.c),work(std::min(128,q.r),k.r);
    for(int h=0;h<heads;h++){for(int start=0;start<q.r;start+=work.r){
        if(interrupt)interrupt->check();
        int len=std::min(work.r,q.r-start),off=h/(heads/kv)*dim;
        cblas_sgemm(CblasRowMajor,CblasNoTrans,CblasTrans,len,k.r,dim,scale,q[start]+h*dim,q.c,k[0]+off,k.c,0,work[0],k.r);
        for(int i=0;i<len;i++){
            float* a=work[i]; if(bias){const float *b=(*bias)[start+i+((bias->r==q.r)?0:h*q.r)];vDSP_vadd(a,1,b,1,a,1,k.r);}
            float mx,sum;vDSP_maxv(a,1,&mx,k.r);mx=-mx;vDSP_vsadd(a,1,&mx,a,1,k.r);vvexpf(a,a,&k.r);vDSP_sve(a,1,&sum,k.r);float inv=1.f/sum;vDSP_vsmul(a,1,&inv,a,1,k.r);
        }
        cblas_sgemm(CblasRowMajor,CblasNoTrans,CblasNoTrans,len,dim,k.r,1,work[0],k.r,v[0]+off,v.c,0,z[start]+h*dim,z.c);
    }}
    return z;
}
Mat interpolate(const Mat& x,int frames){need(frames>0&&x.r>0,"interpolate");Mat z(frames,x.c);float sc=float(x.r)/frames;
    for(int i=0;i<frames;i++){float p=std::max(0.f,(i+0.5f)*sc-0.5f);int l=std::min(int(p),x.r-1),r=std::min(l+1,x.r-1);float t=p-l;for(int j=0;j<x.c;j++)z[i][j]=x[l][j]*(1-t)+x[r][j]*t;}return z;
}
}

#pragma once
// HyperSync for Apple platforms. Row-major, single recording.
#ifndef ACCELERATE_NEW_LAPACK
#define ACCELERATE_NEW_LAPACK
#endif
#include <Accelerate/Accelerate.h>
#include <vector>
#include <string>
#include <cmath>
#include <algorithm>
#include <stdexcept>
#include <cstring>
#include <memory>
#include <utility>
#include <functional>
namespace hs {
using std::vector; using std::string;
struct Mat {
 int r=0,c=0; vector<float> d;
 Mat()=default; Mat(int rows,int cols,float fill=0);
 float *operator[](int i){return d.data()+size_t(i)*c;}
 const float *operator[](int i)const{return d.data()+size_t(i)*c;}
 float &operator()(int i,int j){return (*this)[i][j];}
 float operator()(int i,int j)const{return (*this)[i][j];}
};
// Keys identical to model.state_dict. get loads one tensor and flattens all but axis 0 into columns. Scalars -> [1,1]; vectors -> [n,1].
struct Bank {
 struct Impl; std::shared_ptr<Impl> impl;
 explicit Bank(const string& folder, std::function<bool()> cancelled={});
 bool has(const string& key)const;
 Mat get(const string& key)const;
 vector<int> shape(const string& key)const;
 Mat gather(const string& key,const vector<int>& indices)const; // fetch only selected embedding rows
 float scalar(const string& key)const;
 void check()const; // throws if cancelled
};
Mat mm(const Mat &a,const Mat &b,bool transposeB=false); // A @ B, or A @ B^T
Mat linear(const Mat& x,const Bank& w,const string& prefix); // appends .weight and optional .bias
Mat layer(const Mat& x,const Bank& w,const string& prefix,float eps=1e-5f); // layernorm over c
Mat rms(const Mat& x,const Bank& w,const string& prefix,float eps=1e-6f);
Mat cols(const Mat& x,int start,int count);
Mat rows(const Mat& x,int start,int count);
Mat cat(const Mat& x,const Mat& y); // concatenate columns
void add(Mat& x,const Mat& y,float scale=1); // x += y * scale
void gelu(Mat& x); void silu(Mat& x); // in-place, exact gelu
inline float sigmoid(float x){return 1.f/(1.f+std::exp(-x));}
// packed heads [N,H*D], GQA broadcast if K has fewer heads. Additive bias either [Nq,Nk] shared or [H*Nq,Nk]. scale=0 means default 1/sqrt(D). Noncausal.
Mat attend(const Mat& q,const Mat& k,const Mat& v,int heads,float scale=0,const Mat* bias=nullptr,const Bank* interrupt=nullptr);
Mat interpolate(const Mat& x,int frames); // F.interpolate linear, align_corners=false
// Each function implements its own portion of the network. No Python/Core ML at runtime.
struct Spectrum {Mat mag,spatial,mel;}; // (T,513) (T,4*513) (128,M) M=T-1 or T per exact Whisper log mel
Spectrum spectrum(const Bank&,const Mat& stereo); // normalized 24k [samples,2]
struct Front {Mat mix,lead,vocal;}; // [T,128] [T,128] [T,1]
Front frontend(const Bank&,const Mat& mag,const Mat& spatial);
Front frontend(const Bank&,const Mat& mag,Mat& spatial); // consumes spatial
Mat acoustic(const Bank&,const Mat& mix,const Mat& lead); // [T,512]
Mat aut(const Bank&,const Mat& mel); // [A,1024]
struct TextInput {vector<int> tokens;vector<std::pair<int,int>> spans; vector<int> jamo,bytes,byteLens;}; // flattened row-major as in tok_helper, stride=vector.size()/spans.size()
Mat text(const Bank&,const TextInput&); // [N,512]
struct Scores {Mat m_on,m_sus,m_off,bnd_on_logit,bnd_off_logit,vocal_logit,vg_score,delta_on,delta_off,m_80ms,vocal_80_logit;};
Scores score(const Bank&,const Mat& h10,const Mat& h80,const Mat& vocal,const Mat& e); // fusion, domain, gx and heads. h80=aut(), h10=acoustic(), vocal=Front.vocal
}

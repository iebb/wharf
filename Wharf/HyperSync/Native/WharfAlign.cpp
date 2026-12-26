#include "WharfAlign.h"
#include "HS.hpp"
#include <array>
#include <TargetConditionals.h>
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST
#include <os/proc.h>
#endif

int32_t HSHasHeadroom(double seconds) {
    if (!(seconds >= 1 && seconds <= HS_MAX_SECONDS)) return 0;
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST
    // Conservative admission threshold, not a reservation or a device benchmark.
    // Allow for mapped layers, accelerators, decoder scratch and up to four
    // simultaneous 10 ms x 1024-unit score buffers as well as the stereo frontend.
    const size_t mib = 1024u * 1024u;
    const size_t needed = 448u * mib + static_cast<size_t>(seconds * 3 * mib);
    return os_proc_available_memory() >= needed;
#else
    return 1;
#endif
}

using namespace hs;
struct HSResult {std::array<Mat,12> output;};
HSResult *HSCompute(const HSInput *in,int32_t *error){
    if(!error)return nullptr;
    *error=1;
    if(!in||!in->folder||!in->left||!in->right||!in->tokens||!in->spanEnd||!in->jamo||!in->bytes||!in->byteLens)return nullptr;
    const int n=in->sampleCount,u=in->unitCount,l=in->tokenCount;
    // Keep frame counts and matrix allocations within the tested device limits.
    if(n<24000||n>24000*HS_MAX_SECONDS||u<1||u>1024||l<u||l>4096||in->spanEnd[u-1]!=l)return nullptr;
    if (!HSHasHeadroom(double(n) / 24000.0)) return nullptr;
    try{
        Bank w(in->folder,[&]{return in->cancelled&&in->cancelled();});
        TextInput ti; ti.tokens.assign(in->tokens,in->tokens+l);ti.bytes.assign(in->bytes,in->bytes+16*u);
        ti.jamo.assign(in->jamo,in->jamo+3*u);ti.byteLens.assign(in->byteLens,in->byteLens+u);
        for(int i=0,s=0;i<u;i++){int end=in->spanEnd[i];if(end<=s||end>l)return nullptr;ti.spans.emplace_back(s,end);s=end;}
        *error=2;Mat e=text(w,ti);
        *error=3;Spectrum spec;
        {Mat wave(n,2);for(int i=0;i<n;i++){wave[i][0]=in->left[i];wave[i][1]=in->right[i];}spec=spectrum(w,wave);}
        *error=4;Front front=frontend(w,spec.mag,spec.spatial);spec.mag={};spec.spatial={};
        *error=5;Mat h10=acoustic(w,front.mix,front.lead);front.mix={};front.lead={};
        *error=6;Mat h80=aut(w,spec.mel);spec.mel={};
        *error=7;Scores s=score(w,h10,h80,front.vocal,e);
        auto crf=[&](string k){return std::log1p(std::exp(w.scalar("crf3_"+k+"_raw")));};
        Mat cal(1,3);cal.d={std::clamp(crf("beta_nv"),.05f,6.f),std::clamp(crf("gamma_on"),.1f,3.5f),std::clamp(crf("gamma_off"),.1f,3.5f)};
        w.check();auto ret=new HSResult{{std::move(s.m_on),std::move(s.m_sus),std::move(s.m_off),std::move(s.bnd_on_logit),std::move(s.bnd_off_logit),std::move(s.vocal_logit),std::move(s.vg_score),std::move(s.delta_on),std::move(s.delta_off),std::move(s.m_80ms),std::move(s.vocal_80_logit),std::move(cal)}};
        *error=0;return ret;
    }catch(...){return nullptr;}
}
const float *HSData(const HSResult *result,int which,int32_t *count){if(!result||!count||which<0||which>=12)return nullptr;auto& data=result->output[which].d;*count=(int32_t)data.size();return data.data();}
void HSDiscard(HSResult *result,int which){if(result&&which>=0&&which<12)result->output[which]=Mat{};}
void HSRelease(HSResult *result){delete result;}

// Adapted from HyperAGILab/HyperSync, hypersync/{model,audio_frontend}.py.
// Copyright 2026 HyperSync Contributors. Apache-2.0 (weights licensed separately).
// Changes: C++17/Accelerate, FP32 inference for one unpadded v4 recording,
// tiled projections and attention, and only the released inference heads.
#include "HS.hpp"

namespace hs {
namespace {
constexpr int model = 512, heads = 10, headDim = 64, ctx = heads * headDim;
constexpr int yarnBase = 1875, audioRef = 1500, textRef = 320;
const string gx = "global_xattn_80ms.";

static void requireShape(const Mat& m, int r, int c, const string& name) {
    if (m.r != r || m.c != c) throw std::invalid_argument("HyperSync v4 shape: " + name);
}

template<class F>
static void tiles(const Bank& w, int length, F process, int step = 512) {
    for (int start = 0; start < length; ) {
        w.check();
        const int n = std::min(step, length - start);
        process(start, n);
        start += n;
    }
}

// Keep the weights resident across tiles, including flattened 1x1 convolutions.
struct TileLinear {
    Mat weight, bias;
    TileLinear(const Bank& w, const string& p, int out) : weight(w.get(p + ".weight")) {
        if (weight.r != out) throw std::invalid_argument("HyperSync v4 projection: " + p);
        if (w.has(p + ".bias")) {
            bias = w.get(p + ".bias");
            requireShape(bias, out, 1, p);
        }
    }
    Mat operator()(const Mat& x) const {
        Mat y = mm(x, weight, true);
        if (!bias.d.empty()) {
            for (int i = 0; i < y.r; ++i)
                vDSP_vadd(y[i], 1, bias.d.data(), 1, y[i], 1, y.c);
        }
        return y;
    }
};

static void residual(Mat& dst, int start, const Mat& update, float gate = 1.f) {
    requireShape(update, update.r, dst.c, "residual");
    vDSP_vsma(update.d.data(), 1, &gate, dst[start], 1, dst[start], 1, update.d.size());
}

// A slice of F.interpolate(..., size=T, mode='linear', align_corners=False).
// Both AuT and FiLM use the full song's coordinates, not a fixed 8x ratio.
static Mat upsampleRows(const Mat& x, int T, int start, int n) {
    Mat y(n, x.c);
    const float scale = float(x.r) / T;
    for (int i = 0; i < n; ++i) {
        const float pos = std::clamp((start + i + .5f) * scale - .5f, 0.f, float(x.r - 1));
        const int left = int(pos), right = std::min(left + 1, x.r - 1);
        const float t = pos - left;
        for (int c = 0; c < x.c; ++c)
            y(i,c) = (1.f - t) * x(left,c) + t * x(right,c);
    }
    return y;
}

static Mat depthwiseNorm(const Bank& w, const Mat& h, const string& p) {
    const Mat kernel = w.get(p + "0.weight"), bias = w.get(p + "0.bias");
    requireShape(kernel, model, 7, p + "0.weight");
    requireShape(bias, model, 1, p + "0.bias");
    Mat taps(7, model);
    for (int c = 0; c < model; ++c)
        for (int k = 0; k < 7; ++k) taps(k,c) = kernel(c,k);

    // PyTorch GroupNorm(8,512) reduces over time AND 64 channels per group.
    // Retain only the narrow convolution result across the two passes.
    constexpr int groups = 8, width = model / groups;
    double sum[groups] = {}, squares[groups] = {};
    Mat y(h.r, model);
    for (int t = 0; t < h.r; ++t) {
        if (t % 512 == 0) w.check();
        std::copy_n(bias.d.data(), model, y[t]);
        for (int k = 0; k < 7; ++k) {
            const int src = t + k - 3;
            if (src >= 0 && src < h.r)
                vDSP_vma(h[src], 1, taps[k], 1, y[t], 1, y[t], 1, model);
        }
        for (int c = 0; c < model; ++c) {
            const double v = y(t,c);
            sum[c / width] += v;
            squares[c / width] += v * v;
        }
    }
    Mat gain = w.get(p + "1.weight"), offset = w.get(p + "1.bias");
    requireShape(gain, model, 1, p + "1.weight");
    requireShape(offset, model, 1, p + "1.bias");
    const double count = double(h.r) * width;
    for (int g = 0; g < groups; ++g) {
        const double mean = sum[g] / count;
        const double variance = std::max(0., squares[g] / count - mean * mean);
        const float inv = float(1. / std::sqrt(variance + 1e-5));
        for (int c = g * width; c < (g + 1) * width; ++c) {
            gain.d[c] *= inv;
            offset.d[c] -= float(mean) * gain.d[c];
        }
    }
    for (int t = 0; t < h.r; ++t)
        vDSP_vma(y[t], 1, gain.d.data(), 1, offset.d.data(), 1, y[t], 1, model);
    return y;
}

static Mat fusion(const Bank& w, const Mat& h10, const Mat& h80) {
    Mat h(h10.r, model);
    {
        const TileLinear proj(w, "fusion.aut_proj", model), gate(w, "fusion.gate_proj.0", model);
        tiles(w, h.r, [&](int i, int n) {
            Mat a = layer(rows(h10, i, n), w, "fusion.in_norm_10ms");
            Mat s = proj(layer(upsampleRows(h80, h.r, i, n), w, "fusion.in_norm_aut"));
            Mat g = gate(cat(a, s));
            float* dst = h[i];
            for (size_t j = 0; j < a.d.size(); ++j)
                dst[j] = a.d[j] + sigmoid(g.d[j]) * s.d[j];
        });
    }
    for (int b = 0; b < 3; ++b) {
        const string p = "fusion.refine." + std::to_string(b) + ".";
        Mat norm = depthwiseNorm(w, h, p);
        const TileLinear expand(w, p + "2", 4 * model), reduce(w, p + "4", model);
        tiles(w, h.r, [&](int i, int n) {
            Mat y = expand(rows(norm, i, n));
            gelu(y);
            residual(h, i, reduce(y));
        });
    }
    const Mat domain = w.get("domain_emb.weight");
    requireShape(domain, 2, model, "domain_emb.weight");
    tiles(w, h.r, [&](int i, int n) {
        Mat y = layer(rows(h, i, n), w, "fusion.out_norm");
        // api.HyperSync.align uses exact_10ms (domain 0), even with LRC hints.
        for (int t = 0; t < n; ++t) vDSP_vadd(y[t], 1, domain[0], 1, h[i+t], 1, model);
    });
    return h;
}

// v4 enables YaRN on global self-attention and clamped LogN on all attention.
static float attentionScale(int keys, int ref, bool global = false) {
    double s = 1. / std::sqrt(double(headDim));
    if (global && keys > yarnBase) {
        const double m = 1. + .1 * std::log(double(keys) / yarnBase);
        s *= m * m;
    }
    if (keys > ref) s *= std::log(double(keys)) / std::log(double(ref));
    return float(s);
}

static void rotateQK(Mat& qkv) {
    requireShape(qkv, qkv.r, 3 * ctx, "global qkv");
    constexpr int half = headDim / 2;
    float freq[half];
    for (int j = 0; j < half; ++j) {
        float f = 1.f / std::pow(10000.f, float(j) / half);
        if (qkv.r > yarnBase) {
            const float wavelength = 6.283185307179586f / f;
            const float ramp = std::clamp((yarnBase / wavelength - 1.f) / 31.f, 0.f, 1.f);
            f = (1.f - ramp) * (f / (float(qkv.r) / yarnBase)) + ramp * f;
        }
        freq[j] = f;
    }
    // [T, 3, H, D]: rotate the two halves of each Q and K head, not V.
    for (int t = 0; t < qkv.r; ++t) {
        for (int j = 0; j < half; ++j) {
            const float theta = t * freq[j], c = std::cos(theta), s = std::sin(theta);
            for (int h = 0; h < 2 * heads; ++h) {
                float* z = qkv[t] + h * headDim + j;
                const float lo = z[0], hi = z[half];
                z[0] = lo * c - hi * s;
                z[half] = hi * c + lo * s;
            }
        }
    }
}

struct Progress {
    vector<float> audio, text, logVocal;
    Progress(const Mat& vocal, int A, int N) : audio(A), text(N), logVocal(A) {
        Mat pv10 = vocal;
        for (float& v : pv10.d) v = sigmoid(v);
        const Mat pv = interpolate(pv10, A);
        double cumulative = 0.;
        for (int t = 0; t < A; ++t) {
            cumulative += pv(t,0);  // unclamped until after the cumulative sum
            audio[t] = float(cumulative);
            logVocal[t] = std::clamp(std::log(std::max(pv(t,0), 1e-4f)), -9.2f, 0.f);
        }
        const float total = std::max(audio.back(), 1e-4f);
        for (float& x : audio) x = std::clamp(x / total, 0.f, 1.f);
        for (int j = 0; j < N; ++j) text[j] = (j + .5f) / N;
    }
};

struct RelativeBias {
    const vector<float>& query;
    const vector<float>& key;
    const vector<float>* logPrior;
    float weight[heads], sigma[heads];

    RelativeBias(const Progress& p, bool audioQueries, const Mat& gates)
        : query(audioQueries ? p.audio : p.text), key(audioQueries ? p.text : p.audio),
          logPrior(audioQueries ? nullptr : &p.logVocal) {
        requireShape(gates, heads, 1, "rpb_gate");
        for (int h = 0; h < heads; ++h) {
            weight[h] = -2.2f * std::tanh(gates(h,0));
            sigma[h] = float(.08 * std::pow(1.31, h));
        }
    }
    Mat tile(int start, int n) const {
        Mat bias(heads * n, int(key.size()));
        for (int h = 0; h < heads; ++h) {
            for (int i = 0; i < n; ++i) {
                float* row = bias[h * n + i];
                for (int j = 0; j < bias.c; ++j) {
                    const float diff = std::abs(query[start+i] - key[j]);
                    row[j] = weight[h] * std::min(diff / sigma[h], 4.f);
                    if (logPrior) row[j] += (*logPrior)[j];
                }
            }
        }
        return bias;
    }
};

// Tile only Q, always softmax over every key. Limit the temporary per-head
// bias to ~8 MiB across all heads (or one query for exceptionally long input).
static void attention(const Bank& w, Mat& q, const Mat& k, const Mat& v,
                      float scale, const RelativeBias* rpb = nullptr) {
    const int step = std::clamp((2 * 1024 * 1024 / heads) / k.r, 1, 512);
    tiles(w, q.r, [&](int i, int n) {
        Mat bias;
        if (rpb) bias = rpb->tile(i, n);
        Mat y = attend(rows(q, i, n), k, v, heads, scale, rpb ? &bias : nullptr);
        std::copy(y.d.begin(), y.d.end(), q[i]);
    }, step);
}

static void feedForward(const Bank& w, Mat& x, const string& norm,
                        const string& p, const string& gateName) {
    constexpr int hidden = 1792;
    const float gate = std::tanh(w.scalar(gateName));
    const TileLinear w12(w, p + ".w12", 2 * hidden), w3(w, p + ".w3", ctx);
    tiles(w, x.r, [&](int i, int n) {
        Mat ab = w12(rms(rows(x, i, n), w, norm));
        Mat a = cols(ab, 0, hidden);
        silu(a);
        for (int t = 0; t < n; ++t)
            vDSP_vmul(a[t], 1, ab[t] + hidden, 1, a[t], 1, hidden);
        residual(x, i, w3(a), gate);
    });
}

static void globalBlock(const Bank& w, Mat& a, const string& p) {
    {
        Mat packed = linear(rms(a, w, p + "norm1"), w, p + "qkv");
        rotateQK(packed);
        Mat q = cols(packed, 0, ctx), k = cols(packed, ctx, ctx), v = cols(packed, 2 * ctx, ctx);
        packed = Mat();
        attention(w, q, k, v, attentionScale(k.r, audioRef, true));
        add(a, linear(q, w, p + "out_proj"), std::tanh(w.scalar(p + "gate_sa")));
    }
    feedForward(w, a, p + "norm2", p + "ffn", p + "gate_ff");
}

static void crossUpdate(const Bank& w, Mat& dst, const Mat& src, const Progress& progress,
                        const string& p, bool audioQueries) {
    const string d = audioQueries ? "a" : "u", s = audioQueries ? "u" : "a";
    const string dir = d + "2" + s;
    {
        Mat q = linear(rms(dst, w, p + d + "_norm_q"), w, p + dir + "_q");
        Mat kv = linear(rms(src, w, p + s + "_norm_kv"), w, p + dir + "_kv");
        const RelativeBias bias(progress, audioQueries, w.get(p + "rpb_gate_" + dir));
        attention(w, q, cols(kv, 0, ctx), cols(kv, ctx, ctx),
                  attentionScale(src.r, audioQueries ? textRef : audioRef), &bias);
        add(dst, linear(q, w, p + dir + "_out"), std::tanh(w.scalar(p + "gate_" + dir)));
    }
    feedForward(w, dst, p + d + "_ff_norm", p + d + "_ff", p + "gate_" + d + "_ff");
}

static void normalize(Mat& x) {
    for (int i = 0; i < x.r; ++i) {
        float sq;
        vDSP_svesq(x[i], 1, &sq, x.c);
        const float inv = 1.f / std::max(std::sqrt(sq), 1e-12f);
        vDSP_vsmul(x[i], 1, &inv, x[i], 1, x.c);
    }
}

static Mat matching(const Bank& w, const Mat& audio, const Mat& text,
                    const string& ap, const string& tp, float scale) {
    Mat u = linear(text, w, tp);
    normalize(u);
    const TileLinear project(w, ap, model);
    Mat m(audio.r, text.r);
    tiles(w, audio.r, [&](int i, int n) {
        Mat a = project(rows(audio, i, n));
        normalize(a);
        Mat sim = mm(a, u, true);
        vDSP_vsmul(sim.d.data(), 1, &scale, m[i], 1, sim.d.size());
    });
    return m;
}

static Mat globalContext(const Bank& w, const Mat& h80, const Mat& vocal, const Mat& e,
                         Mat& h, Scores& out) {
    const Progress progress(vocal, h80.r, e.r);
    Mat a = rms(linear(h80, w, gx + "aut_to_ctx.0"), w, gx + "aut_to_ctx.1");
    Mat u = rms(linear(e, w, gx + "text_to_ctx.0"), w, gx + "text_to_ctx.1");
    for (int b = 0; b < 2; ++b)
        globalBlock(w, a, gx + "global_layers." + std::to_string(b) + ".");
    for (int b = 0; b < 3; ++b) {
        const string p = gx + "xattn_layers." + std::to_string(b) + ".";
        crossUpdate(w, a, u, progress, p, true);
        crossUpdate(w, u, a, progress, p, false);  // uses the already updated audio
    }
    const float scale = std::min(std::exp(w.scalar(gx + "logit_scale_80")), 50.f);
    out.m_80ms = matching(w, a, u, gx + "proj_a80", gx + "proj_u80", scale);
    out.vocal_80_logit = linear(a, w, gx + "vocal_80_head");

    const TileLinear film(w, gx + "film_100ms", 2 * model);
    tiles(w, h.r, [&](int i, int n) {
        Mat gb = film(upsampleRows(a, h.r, i, n));
        for (int t = 0; t < n; ++t)
            for (int c = 0; c < model; ++c)
                h(i+t,c) = h(i+t,c) * (1.f + gb(t,c)) + gb(t,model+c);
    });
    Mat refined = linear(u, w, gx + "text_refine_out");
    add(refined, e);
    return refined;
}

static Mat frameHead(const Bank& w, const Mat& h, const string& p) {
    const TileLinear fc(w, p + ".0", 128), out(w, p + ".2", 1);
    Mat logits(h.r, 1);
    tiles(w, h.r, [&](int i, int n) {
        Mat y = fc(rows(h, i, n));
        gelu(y);
        Mat z = out(y);
        std::copy_n(z.d.data(), n, logits[i]);
    });
    return logits;
}
} // namespace

Scores score(const Bank& w, const Mat& h10, const Mat& h80, const Mat& vocal, const Mat& e) {
    w.check();
    if (h10.r < 1 || h80.r < 1 || e.r < 1)
        throw std::invalid_argument("HyperSync scoring requires audio and lyric units");
    requireShape(h10, h10.r, model, "h10");
    requireShape(h80, h80.r, 1024, "h80");
    requireShape(vocal, h10.r, 1, "front vocal");
    requireShape(e, e.r, model, "text");
    if (!w.has(gx + "xattn_layers.0.rpb_gate_a2u"))
        throw std::invalid_argument("HyperSync scoring requires v4 progress-bias weights");

    Scores out;
    Mat h = fusion(w, h10, h80);
    Mat text = globalContext(w, h80, vocal, e, h, out);
    out.bnd_on_logit = frameHead(w, h, "bnd_on_head");
    out.bnd_off_logit = frameHead(w, h, "bnd_off_head");
    out.vocal_logit = frameHead(w, h, "refined_vocal_head");
    out.vg_score = frameHead(w, h, "vg_score_head");
    out.delta_on = frameHead(w, h, "subframe_on_head");
    out.delta_off = frameHead(w, h, "subframe_off_head");
    for (int i = 0; i < h.r; ++i) {
        out.vocal_logit(i,0) = .5f * (vocal(i,0) + out.vocal_logit(i,0));
        out.delta_on(i,0) = .5f * std::tanh(out.delta_on(i,0));
        out.delta_off(i,0) = .5f * std::tanh(out.delta_off(i,0));
    }
    const float scale = std::min(std::exp(w.scalar("logit_scale")), 50.f);
    out.m_on = matching(w, h, text, "audio_proj_on", "text_proj_on", scale);
    out.m_sus = matching(w, h, text, "audio_proj_sus", "text_proj_sus", scale);
    out.m_off = matching(w, h, text, "audio_proj_off", "text_proj_off", scale);
    return out;
}
} // namespace hs

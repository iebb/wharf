// SPDX-License-Identifier: Apache-2.0
// Adapted from HyperAGILab/HyperSync, hypersync/text_encoder.py
// Copyright 2026 HyperSync Contributors
// and Qwen3-ASR, modeling_qwen3_asr.py
// Copyright 2026 The Qwen team, Alibaba Group and the HuggingFace Inc. team. All rights reserved.
// Changes: C++17/Accelerate inference for one unpadded recording, with sparse
// embedding reads, blocked bidirectional attention and packed byte convolutions.
#include "HS.hpp"

namespace hs {
namespace {
constexpr int heads = 16, kvHeads = 8, headDim = 128, halfDim = headDim / 2;
constexpr int byteWidth = 16, byteDim = 256, jamoDim = 64, unitDim = 512;

// All three position grids are arange(L) here. Interleaved MRoPE [24,20,20]
// thus selects the same frequency at every index. rotate_half still pairs
// channels i and i+64, not consecutive channels.
Mat rotaryTable(int length) {
    float inv[halfDim];
    for (int i = 0; i < halfDim; ++i)
        inv[i] = 1.f / std::pow(1000000.f, float(i) / halfDim);
    Mat table(length, headDim);
    for (int t = 0; t < length; ++t) {
        for (int i = 0; i < halfDim; ++i) {
            float angle = t * inv[i];
            table(t, i) = std::cos(angle);
            table(t, i + halfDim) = std::sin(angle);
        }
    }
    return table;
}

Mat projectRotary(const Mat& x, const Bank& w, const string& prefix,
                  int count, const Mat& table) {
    Mat p = linear(x, w, prefix + "_proj");
    if (p.c != count * headDim) throw std::runtime_error("Unexpected text head width");
    // Q/K RMSNorm has one shared 128-channel weight, applied per head.
    p.r = x.r * count;
    p.c = headDim;
    p = rms(p, w, prefix + "_norm");
    p.r = x.r;
    p.c = count * headDim;
    for (int t = 0; t < x.r; ++t) {
        const float* cs = table[t];
        const float* sn = cs + halfDim;
        for (int h = 0; h < count; ++h) {
            float* v = p[t] + h * headDim;
            for (int i = 0; i < halfDim; ++i) {
                float a = v[i], b = v[i + halfDim];
                v[i] = a * cs[i] - b * sn[i];
                v[i + halfDim] = b * cs[i] + a * sn[i];
            }
        }
    }
    return p;
}

Mat selfAttention(const Mat& x, const Bank& w, const string& prefix, const Mat& table) {
    Mat q = projectRotary(x, w, prefix + ".q", heads, table);
    Mat k = projectRotary(x, w, prefix + ".k", kvHeads, table);
    Mat v = linear(x, w, prefix + ".v_proj");
    // Split only Q to bound scratch memory. Every query sees every key and
    // the shared attention primitive broadcasts each KV head to two Q heads.
    constexpr int block = 256;
    if (q.r <= block) return attend(q, k, v, heads);
    for (int i = 0; i < q.r; i += block) {
        w.check();
        Mat y = attend(rows(q, i, std::min(block, q.r - i)), k, v, heads);
        std::copy(y.d.begin(), y.d.end(), q[i]);
    }
    return q;
}

Mat tokenFeatures(const Bank& w, const vector<int>& ids) {
    Mat h = w.gather("text_encoder.embed_tokens.weight", ids);
    const Mat table = rotaryTable(h.r);
    for (int i = 0; i < 2; ++i) {
        w.check();
        const string p = "text_encoder.layers." + std::to_string(i);
        {
            Mat attn = selfAttention(rms(h, w, p + ".input_layernorm"), w,
                                     p + ".self_attn", table);
            add(h, linear(attn, w, p + ".self_attn.o_proj"));
        }
        Mat x = rms(h, w, p + ".post_attention_layernorm");
        Mat gate = linear(x, w, p + ".mlp.gate_proj");
        silu(gate);
        {
            Mat up = linear(x, w, p + ".mlp.up_proj");
            vDSP_vmul(gate.d.data(), 1, up.d.data(), 1, gate.d.data(), 1, gate.d.size());
        }
        add(h, linear(gate, w, p + ".mlp.down_proj"));
    }
    return linear(rms(h, w, "text_encoder.norm"), w, "text_encoder.branch1_proj");
}

// Pool into a zero-initialized row. Empty spans stay zero.
void meanRows(const Mat& x, int start, int count, float* dst) {
    if (count <= 0) return;
    std::copy_n(x[start], x.c, dst);
    if (count == 1) return;
    for (int i = 1; i < count; ++i)
        vDSP_vadd(dst, 1, x[start + i], 1, dst, 1, x.c);
    float divisor = float(count);
    vDSP_vsdiv(dst, 1, &divisor, dst, 1, x.c);
}

// Conv1d(kernel=3,padding=1) with independent sequence boundaries. Unfold
// in [in_channel, tap] order to match PyTorch's flattened [out,in,3] weights.
struct Conv3 {
    Mat weight, bias;
    Conv3(const Bank& w, const string& prefix)
        : weight(w.get(prefix + ".weight")), bias(w.get(prefix + ".bias")) {}

    Mat operator()(const Mat& x, const vector<int>& ends) const {
        Mat windows(x.r, 3 * x.c);
        vector<float> zero(x.c);
        int begin = 0;
        for (int end : ends) {
            for (int t = begin; t < end; ++t) {
                const float* left = t == begin ? zero.data() : x[t - 1];
                const float* mid = x[t];
                const float* right = t + 1 == end ? zero.data() : x[t + 1];
                float* row = windows[t];
                for (int c = 0; c < x.c; ++c) {
                    row[3*c] = left[c];
                    row[3*c+1] = mid[c];
                    row[3*c+2] = right[c];
                }
            }
            begin = end;
        }
        Mat y = mm(windows, weight, true);
        for (int t = 0; t < y.r; ++t)
            vDSP_vadd(y[t], 1, bias.d.data(), 1, y[t], 1, y.c);
        return y;
    }
};

void byteFeatures(Mat& sub, const Bank& w, const TextInput& in) {
    const Mat emb = w.get("text_encoder.byte_emb.weight");
    const Conv3 first(w, "text_encoder.byte_conv.0"), second(w, "text_encoder.byte_conv.2");
    constexpr int batch = 64;
    for (int base = 0; base < sub.r; base += batch) {
        w.check();
        int n = std::min(batch, sub.r - base);
        vector<int> ends(n);
        int total = 0;
        for (int i = 0; i < n; ++i) {
            // Pooling masks only AFTER both convolutions. Keep two real input
            // slots past the valid bytes (the full receptive field), including
            // their padding embeddings, but never cross the 16-byte boundary.
            total += std::min(byteWidth, in.byteLens[base + i] + 2);
            ends[i] = total;
        }
        Mat x(total, byteDim);
        int pos = 0;
        for (int i = 0; i < n; ++i) {
            const int* ids = in.bytes.data() + size_t(base + i) * byteWidth;
            while (pos < ends[i]) {
                int id = *ids++;
                if (id < 0 || id >= emb.r) throw std::invalid_argument("Invalid text byte ID");
                std::copy_n(emb[id], byteDim, x[pos++]);
            }
        }
        x = first(x, ends);
        gelu(x);
        x = second(x, ends);
        gelu(x);
        for (int i = 0; i < n; ++i)
            meanRows(x, i ? ends[i - 1] : 0, in.byteLens[base + i], sub[base + i]);
    }
}

Mat subFeatures(const Bank& w, const TextInput& in) {
    Mat sub(int(in.spans.size()), byteDim + 3 * jamoDim);
    byteFeatures(sub, w, in);
    const char* names[] = {"cho", "jung", "jong"};
    for (int j = 0; j < 3; ++j) {
        Mat emb = w.get(string("text_encoder.jamo_") + names[j] + ".weight");
        for (int i = 0; i < sub.r; ++i) {
            int id = in.jamo[3*i + j];
            if (id < 0 || id >= emb.r) throw std::invalid_argument("Invalid Jamo ID");
            std::copy_n(emb[id], jamoDim, sub[i] + byteDim + j * jamoDim);
        }
    }
    return linear(sub, w, "text_encoder.sub_proj");
}

// GroupNorm(8,512) on [1,512,N]: one population variance across all units
// and 64 adjacent channels, then separate affine parameters per channel.
void groupNorm(Mat& x, const Bank& w, const string& prefix) {
    const Mat scale = w.get(prefix + ".weight"), bias = w.get(prefix + ".bias");
    constexpr int width = unitDim / 8;
    const double count = double(x.r) * width;
    for (int start = 0; start < unitDim; start += width) {
        double sum = 0, squares = 0;
        for (int i = 0; i < x.r; ++i) {
            for (int c = start; c < start + width; ++c) {
                double v = x(i, c);
                sum += v;
                squares += v * v;
            }
        }
        double mean = sum / count;
        float inv = 1.f / std::sqrt(float(std::max(0., squares / count - mean * mean)) + 1e-5f);
        for (int i = 0; i < x.r; ++i)
            for (int c = start; c < start + width; ++c)
                x(i, c) = (x(i, c) - float(mean)) * inv * scale.d[c] + bias.d[c];
    }
}
} // namespace

Mat text(const Bank& w, const TextInput& in) {
    w.check();
    const size_t n = in.spans.size();
    if (!n) return Mat(0, unitDim);
    if (in.tokens.empty() || in.tokens.size() > 8192 || in.bytes.size() != byteWidth * n ||
        in.byteLens.size() != n || in.jamo.size() != 3 * n)
        throw std::invalid_argument("Invalid text encoder input dimensions");
    for (size_t i = 0; i < n; ++i) {
        auto [s, e] = in.spans[i];
        if (s < 0 || e < s || size_t(e) > in.tokens.size() ||
            in.byteLens[i] < 0 || in.byteLens[i] > byteWidth)
            throw std::invalid_argument("Invalid token span or byte length");
    }

    Mat units(int(n), unitDim);
    {
        Mat tokens = tokenFeatures(w, in.tokens);
        for (int i = 0; i < units.r; ++i) {
            auto [s, e] = in.spans[i];
            meanRows(tokens, s, e - s, units[i]);
        }
    }
    add(units, subFeatures(w, in));
    Mat ctx = Conv3(w, "text_encoder.unit_ctx.0")(units, {units.r});
    groupNorm(ctx, w, "text_encoder.unit_ctx.1");
    gelu(ctx);
    ctx = Conv3(w, "text_encoder.unit_ctx.3")(ctx, {units.r});
    groupNorm(ctx, w, "text_encoder.unit_ctx.4");
    add(units, ctx);
    return layer(units, w, "text_encoder.final_norm");
}
} // namespace hs

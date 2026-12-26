// Adapted from Qwen3ASRAudioEncoder (qwen_asr/core/transformers_backend/modeling_qwen3_asr.py)
// Copyright 2026 The Qwen team, Alibaba Group and the HuggingFace Inc. team. All rights reserved.
// HyperSync integration: HyperAGILab/HyperSync, hypersync/model.py (encode_aut_batched).
// Licensed under Apache-2.0: https://www.apache.org/licenses/LICENSE-2.0
// Changes: single-recording C++/Accelerate inference, tiled channels-last CNN,
// recording-wide CPU SDPA attention, and layer-at-a-time checkpoint access.
#include "HS.hpp"

namespace hs {
namespace {
constexpr int kBins = 128, kChannels = 480, kDim = 1024;
constexpr int kChunk = 2 * 50;                         // Mel frames
constexpr int kSteps = (kChunk + 7) / 8;              // 13 outputs per complete chunk
constexpr int kSegment = kSteps * (800 / kChunk);     // 104 outputs per attention window
constexpr int kTile = 4 * kSegment;

// Keep each large weight resident across tiles rather than fetching it per window.
struct Affine {
    Mat weight, bias;

    Affine(const Bank& w, const string& name, int in, int out)
        : weight(w.get(name + ".weight")), bias(w.get(name + ".bias")) {
        if (weight.c != in || weight.r != out || bias.r != out || bias.c != 1)
            throw std::runtime_error("Unexpected AuT tensor shape: " + name);
    }

    Mat operator()(const Mat& x) const {
        Mat y = mm(x, weight, true);
        for (int i = 0; i < y.r; ++i)
            vDSP_vadd(y[i], 1, bias.d.data(), 1, y[i], 1, y.c);
        return y;
    }
};

// Repack PyTorch [out,in,df,dt] to [out,df,dt,in] once for contiguous patches.
static Affine kernel(const Bank& w, const string& name, int channels) {
    Affine conv(w, name, channels * 9, kChannels);
    if (channels > 1) {
        vector<float> row(channels * 9);
        for (int o = 0; o < kChannels; ++o) {
            for (int c = 0; c < channels; ++c)
                for (int p = 0; p < 9; ++p)
                    row[p * channels + c] = conv.weight(o, c * 9 + p);
            std::copy(row.begin(), row.end(), conv.weight[o]);
        }
    }
    return conv;
}

// [F*T,C] -> [ceil(F/2)*ceil(T/2),480]. Dense 3x3 stride 2, pad 1, groups 1.
static Mat downsample(const Bank& w, const Mat& x, int freq, int time, const Affine& conv) {
    constexpr int tileSites = 400;
    const int outT = (time + 1) / 2;
    Mat y(((freq + 1) / 2) * outT, kChannels);
    for (int first = 0; first < y.r; first += tileSites) {
        w.check();
        Mat patches(std::min(tileSites, y.r - first), 9 * x.c); // zero border
        for (int i = 0; i < patches.r; ++i) {
            const int f0 = 2 * ((first + i) / outT) - 1;
            const int t0 = 2 * ((first + i) % outT) - 1;
            const int begin = std::max(0, t0), end = std::min(time, t0 + 3);
            for (int df = 0; df < 3; ++df) {
                if (f0 + df < 0 || f0 + df >= freq) continue;
                std::copy_n(x[(f0 + df) * time + begin], (end - begin) * x.c,
                            patches[i] + (df * 3 + begin - t0) * x.c);
            }
        }
        Mat block = conv(patches);
        gelu(block);
        std::copy(block.d.begin(), block.d.end(), y[first]);
    }
    return y;
}

// Nonpersistent SinusoidsPositionEmbedding: sine half followed by cosine half.
// Only the first 13 positions of the 1500-entry table are ever addressed.
static Mat positions() {
    constexpr int half = kDim / 2;
    const float step = static_cast<float>(std::log(10000.0) / (half - 1));
    Mat p(kSteps, kDim);
    for (int j = 0; j < half; ++j) {
        const float rate = std::exp(-step * j);
        for (int t = 0; t < kSteps; ++t) {
            p(t, j) = std::sin(t * rate);
            p(t, half + j) = std::cos(t * rate);
        }
    }
    return p;
}

static Mat embed(const Bank& w, const Mat& mel) {
    const auto c1 = kernel(w, "aut_encoder.conv2d1", 1);
    const auto c2 = kernel(w, "aut_encoder.conv2d2", kChannels);
    const auto c3 = kernel(w, "aut_encoder.conv2d3", kChannels);
    const Mat proj = w.get("aut_encoder.conv_out.weight"); // bias-free
    constexpr int outFreq = kBins / 8;
    if (proj.r != kDim || proj.c != kChannels * outFreq)
        throw std::runtime_error("Unexpected AuT conv_out shape");
    const Mat pos = positions();

    // pad_sequence uses the longest chunk, not a fixed width for a short recording.
    // For a partial tail after a full chunk the zeros must pass through all three
    // biased convolutions before the output mask removes the extra steps.
    const int width = std::min(mel.c, kChunk);
    const int paddedSteps = (width + 7) / 8;
    const int total = (mel.c / kChunk) * kSteps + (mel.c % kChunk + 7) / 8;
    Mat hidden(total, kDim);
    constexpr int projectionTile = 16 * kSteps;
    for (int base = 0; base < total; base += projectionTile) {
        Mat packed(std::min(projectionTile, total - base), proj.c);
        for (int i = 0; i < packed.r; i += kSteps) {
            const int start = (base + i) / kSteps * kChunk;
            const int count = std::min(kChunk, mel.c - start);
            Mat x(kBins * width, 1);
            for (int f = 0; f < kBins; ++f)
                std::copy_n(mel[f] + start, count, x[f * width]);
            x = downsample(w, x, kBins, width, c1);
            x = downsample(w, x, kBins / 2, (width + 1) / 2, c2);
            x = downsample(w, x, kBins / 4, (width + 3) / 4, c3);

            // PyTorch permute(0,3,1,2).view(B,T,C*F); project only retained rows.
            for (int t = 0; t < (count + 7) / 8; ++t)
                for (int f = 0; f < outFreq; ++f) {
                    const float* src = x[f * paddedSteps + t];
                    float* dst = packed[i + t] + f;
                    for (int c = 0; c < kChannels; ++c) dst[c * outFreq] = src[c];
                }
        }
        const Mat y = mm(packed, proj, true);
        for (int i = 0; i < y.r; ++i)
            vDSP_vadd(y[i], 1, pos[i % kSteps], 1, hidden[base + i], 1, kDim);
    }
    return hidden;
}

// The reference CPU SDPA backend does not consume the FlashAttention cu_seqlens.
// Work across the entire recording; attend() tiles rows, not context.
static void encoderLayer(const Bank& w, Mat& hidden, const string& name) {
    const string attn = name + ".self_attn.";
    const Affine q(w, attn + "q_proj", kDim, kDim), k(w, attn + "k_proj", kDim, kDim);
    const Affine v(w, attn + "v_proj", kDim, kDim), out(w, attn + "out_proj", kDim, kDim);
    const Affine fc1(w, name + ".fc1", kDim, 4096), fc2(w, name + ".fc2", 4096, kDim);
    {
        const Mat h = layer(hidden, w, name + ".self_attn_layer_norm");
        const Mat ctx = attend(q(h), k(h), v(h), 16, 0, nullptr, &w);
        w.check();
        add(hidden, out(ctx));
    }
    for (int i = 0; i < hidden.r; i += kTile) {
        w.check();
        Mat x = rows(hidden, i, std::min(kTile, hidden.r - i));
        Mat ff = fc1(layer(x, w, name + ".final_layer_norm"));
        gelu(ff);
        add(x, fc2(ff));
        std::copy(x.d.begin(), x.d.end(), hidden[i]);
    }
}
} // namespace

Mat aut(const Bank& w, const Mat& mel) {
    if (mel.r != kBins || mel.c <= 0)
        throw std::invalid_argument("AuT requires a nonempty [128,M] log-mel matrix");
    w.check();
    Mat hidden = embed(w, mel);
    for (int i = 0; i < 24; ++i) {
        w.check();
        encoderLayer(w, hidden, "aut_encoder.layers." + std::to_string(i));
    }
    const Affine proj1(w, "aut_encoder.proj1", kDim, kDim);
    const Affine proj2(w, "aut_encoder.proj2", kDim, kDim);
    for (int i = 0; i < hidden.r; i += kTile) {
        w.check();
        const int n = std::min(kTile, hidden.r - i);
        Mat x = proj1(layer(rows(hidden, i, n), w, "aut_encoder.ln_post"));
        gelu(x);
        Mat y = proj2(x);
        std::copy(y.d.begin(), y.d.end(), hidden[i]);
    }
    return hidden;
}
} // namespace hs

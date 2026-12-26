// Adapted from HyperSync/hypersync/audio_frontend.py (Acoustic10msBranch,
// ConvNeXt2DBlock and ConvNeXt1DBlock). Copyright 2026 HyperSync Contributors.
// Apache-2.0; see HyperSync/LICENSE. Model weights are licensed separately.
// Changes: single-recording C++17/Accelerate inference, channels-last storage,
// tiled convolutions and recomputation for recording-wide GroupNorm statistics.
#include "HS.hpp"

namespace hs {
namespace {

constexpr int kFrames = 128;   // central frames per frequency-encoder tile
constexpr int kRows = 1024;    // maximum patch / pointwise expansion rows
constexpr int kDim = 512;

Mat tensor(const Bank& bank, const string& name, int rows, int cols = 1) {
    const string key = "acoustic_10ms." + name;
    Mat m = bank.get(key);
    if (m.r != rows || m.c != cols)
        throw std::runtime_error("Unexpected tensor shape: " + key);
    return m;
}

// Input rows are [time tap, frequency tap, channel]. Repack the much smaller
// weights once, rather than transposing the activations for every convolution.
struct Projection {
    Mat weight, bias;

    Projection(const Bank& bank, const string& name, int in, int out, int kf = 1, int kt = 1)
        : weight(tensor(bank, name + ".weight", out, in * kf * kt)),
          bias(tensor(bank, name + ".bias", out)) {
        if (kf * kt == 1) return;
        Mat packed(out, weight.c);
        for (int o = 0; o < out; ++o)
            for (int t = 0; t < kt; ++t)
                for (int f = 0; f < kf; ++f)
                    for (int c = 0; c < in; ++c)
                        packed(o, (t * kf + f) * in + c) = weight(o, (c * kf + f) * kt + t);
        weight = std::move(packed);
    }

    void apply(const float* x, int n, float* y) const {
        const int in = weight.c, out = weight.r;
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, n, out, in,
                    1.f, x, in, weight.d.data(), in, 0.f, y, out);
        for (int i = 0; i < n; ++i, y += out)
            for (int c = 0; c < out; ++c) y[c] += bias.d[c];
    }
};

// One group spans C/8 adjacent channels and ALL spatial positions of the
// recording. Accumulate per-channel moments in double, then pool by group.
struct GroupNorm {
    Mat gain, shift;
    vector<double> sum, square;
    size_t positions = 0;

    GroupNorm(const Bank& bank, const string& name, int channels)
        : gain(tensor(bank, name + ".weight", channels)),
          shift(tensor(bank, name + ".bias", channels)), sum(channels), square(channels) {}

    void collect(const Mat& x, int start, int n) {
        for (int i = start; i < start + n; ++i) {
            const float* row = x[i];
            for (int c = 0; c < x.c; ++c) {
                const double v = row[c];
                sum[c] += v;
                square[c] += v * v;
            }
        }
        positions += n;
    }

    void finish() {
        const int width = gain.r / 8;
        const double count = double(positions) * width;
        for (int first = 0; first < gain.r; first += width) {
            double s = 0, ss = 0;
            for (int c = first; c < first + width; ++c) {
                s += sum[c];
                ss += square[c];
            }
            const double mean = s / count;
            const double variance = std::max(0.0, ss / count - mean * mean);
            const float inv = float(1.0 / std::sqrt(variance + 1e-5));
            for (int c = first; c < first + width; ++c) {
                gain.d[c] *= inv;
                shift.d[c] -= gain.d[c] * float(mean);
            }
        }
    }

    void apply(Mat& x, int n) const {
        for (int i = 0; i < n; ++i) {
            float* row = x[i];
            for (int c = 0; c < x.c; ++c) row[c] = row[c] * gain.d[c] + shift.d[c];
        }
    }
};

// [frames * bins, channels], with bins=1 for ConvNeXt1DBlock.
struct Block {
    int kf, kt;
    Mat taps, bias;
    GroupNorm norm;
    Projection pw1, pw2;

    Block(const Bank& bank, const string& name, int channels, int freq, int time)
        : kf(freq), kt(time), taps(kf * kt, channels),
          bias(tensor(bank, name + ".dw.bias", channels)),
          norm(bank, name + ".norm", channels),
          pw1(bank, name + ".pw1", channels, 3 * channels),
          pw2(bank, name + ".pw2", 3 * channels, channels) {
        Mat w = tensor(bank, name + ".dw.weight", channels, kf * kt);
        for (int c = 0; c < channels; ++c)
            for (int i = 0; i < kf * kt; ++i) taps(i, c) = w(c, i);
    }

    Mat depthwise(const Mat& x, int bins, int dilation = 1) const {
        Mat y(x.r, x.c);
        const int frames = x.r / bins;
        for (int t = 0; t < frames; ++t) {
            for (int f = 0; f < bins; ++f) {
                float* dst = y[t * bins + f];
                for (int a = 0; a < kf; ++a) {
                    const int fi = f + a - kf / 2;
                    if (fi < 0 || fi >= bins) continue;
                    for (int b = 0; b < kt; ++b) {
                        const int ti = t + (b - kt / 2) * dilation;
                        if (ti < 0 || ti >= frames) continue;
                        const float* src = x[ti * bins + fi];
                        const float* tap = taps[a * kt + b];
                        for (int c = 0; c < x.c; ++c) dst[c] += src[c] * tap[c];
                    }
                }
                for (int c = 0; c < x.c; ++c) dst[c] += bias.d[c];
            }
        }
        return y;
    }

    void residual(const Bank& bank, Mat& x, Mat& dw) const {
        norm.apply(dw, dw.r);
        const int chunk = std::min(kRows, x.r);
        Mat expanded(chunk, 3 * x.c), update(chunk, x.c);
        for (int i = 0; i < x.r; i += chunk) {
            bank.check();
            const int n = std::min(chunk, x.r - i);
            if (n < chunk) {
                expanded.r = n;
                expanded.d.resize(size_t(n) * expanded.c);
            }
            pw1.apply(dw[i], n, expanded[0]);
            gelu(expanded);
            pw2.apply(expanded[0], n, update[0]);
            vDSP_vadd(x[i], 1, update[0], 1, x[i], 1, size_t(n) * x.c);
        }
    }
};

Mat stackMels(const Mat& mix, const Mat& lead, int start, int frames) {
    Mat x(frames * 128, 4);
    for (int i = 0; i < frames; ++i) {
        const int t = start + i;
        for (int f = 0; f < 128; ++f) {
            float* dst = x[i * 128 + f];
            dst[0] = mix(t, f);
            dst[1] = lead(t, f);
            // Delta uses the preceding recording frame, even at a tile edge.
            if (t > 0) {
                dst[2] = dst[0] - mix(t - 1, f);
                dst[3] = dst[1] - lead(t - 1, f);
            }
        }
    }
    return x;
}

// Conv2d(3x3, stride=(2,1), padding=1). All frequency counts are even,
// so only bin zero needs a frequency pad. Gather three adjacent bins at once.
Mat downFrequency(const Mat& x, int bins, const Projection& conv) {
    const int frames = x.r / bins, outBins = bins / 2;
    Mat y(frames * outBins, conv.weight.r);
    Mat patches(std::min(kRows, y.r), 9 * x.c);
    for (int start = 0; start < y.r; start += patches.r) {
        const int n = std::min(patches.r, y.r - start);
        for (int i = 0; i < n; ++i) {
            const int t = (start + i) / outBins, f = (start + i) % outBins;
            for (int k = 0; k < 3; ++k) {
                const int ti = t + k - 1;
                float* dst = patches[i] + k * 3 * x.c;
                if (ti < 0 || ti >= frames) {
                    std::fill_n(dst, 3 * x.c, 0.f);
                } else if (f == 0) {
                    std::fill_n(dst, x.c, 0.f);
                    std::copy_n(x[ti * bins], 2 * x.c, dst + x.c);
                } else {
                    std::copy_n(x[ti * bins + 2 * f - 1], 3 * x.c, dst);
                }
            }
        }
        conv.apply(patches[0], n, y[start]);
    }
    return y;
}

Mat frequencyEncoder(const Bank& bank, const Mat& mix, const Mat& lead) {
    const int frames = mix.r;
    const Projection stem(bank, "stem.0", 4, 64, 3, 3);
    GroupNorm stemNorm(bank, "stem.1", 64);
    Block enc1(bank, "enc2d_1", 64, 5, 5);
    const Projection down2(bank, "down_f2", 64, 128, 3, 3);
    Block enc2(bank, "enc2d_2", 128, 5, 5);
    const Projection down3(bank, "down_f3", 128, 192, 3, 3);
    Block enc3(bank, "enc2d_3", 192, 3, 5);
    // PyTorch .view(B, -1, T) uses c*16+f. Repack to our f*192+c.
    const Projection collapse(bank, "freq_collapse.0", 192, kDim, 16);
    Mat sequence((frames + 3) / 4 * 4, kDim);

    // Each sweep stops at the next unresolved norm. Replay the prefix using
    // frozen global statistics instead of retaining a full [T,64,64] map.
    // A stride convolution adds one frame of context and each DW adds two.
    constexpr int halo = 3 * (1 + 2);
    GroupNorm* passes[] = {&stemNorm, &enc1.norm, &enc2.norm, &enc3.norm, nullptr};
    for (GroupNorm* target : passes) {
        for (int t = 0; t < frames; t += kFrames) {
            bank.check();
            const int n = std::min(kFrames, frames - t);
            const int first = std::max(0, t - halo);
            const int length = std::min(frames, t + n + halo) - first;
            const int skip = t - first;
            Mat x = downFrequency(stackMels(mix, lead, first, length), 128, stem);
            if (target == &stemNorm) {
                stemNorm.collect(x, skip * 64, n * 64);
                continue;
            }
            stemNorm.apply(x, x.r);
            gelu(x);

            auto encode = [&](Block& block, int bins) {
                Mat dw = block.depthwise(x, bins);
                if (target == &block.norm) {
                    block.norm.collect(dw, skip * bins, n * bins);
                    return false;
                }
                block.residual(bank, x, dw);
                return true;
            };
            if (!encode(enc1, 64)) continue;
            x = downFrequency(x, 64, down2);
            if (!encode(enc2, 32)) continue;
            x = downFrequency(x, 32, down3);
            if (!encode(enc3, 16)) continue;
            collapse.apply(x[skip * 16], n, sequence[t]);
        }
        if (target) target->finish();
    }

    // The right padding belongs to the temporal UNet only. Exclude it from
    // freq_collapse GroupNorm, leaving its zero values unchanged by GELU.
    GroupNorm norm(bank, "freq_collapse.1", kDim);
    norm.collect(sequence, 0, frames);
    norm.finish();
    norm.apply(sequence, frames);
    gelu(sequence);
    return sequence;
}

void temporalBlock(const Bank& bank, Mat& x, int valid, const string& name,
                   int dilation, int kernel = 7) {
    bank.check();
    Block block(bank, name, kDim, 1, kernel);
    Mat dw = block.depthwise(x, 1, dilation);
    // Padding participates in the norm; the frame mask is applied only after
    // the residual addition, including after downsample and skip projections.
    block.norm.collect(dw, 0, dw.r);
    block.norm.finish();
    block.residual(bank, x, dw);
    std::fill(x.d.begin() + size_t(valid) * x.c, x.d.end(), 0.f);
}

Mat downTime(const Bank& bank, const Mat& x, const string& name) {
    const Projection conv(bank, name, kDim, kDim, 1, 4);
    Mat y(x.r / 2, kDim);
    Mat patches(std::min(kRows, y.r), 4 * kDim);
    for (int t = 0; t < y.r; t += patches.r) {
        bank.check();
        const int n = std::min(patches.r, y.r - t);
        for (int i = 0; i < n; ++i) {
            for (int k = 0; k < 4; ++k) {
                const int ti = 2 * (t + i) + k - 1;
                float* dst = patches[i] + k * kDim;
                if (ti < 0 || ti >= x.r) std::fill_n(dst, kDim, 0.f);
                else std::copy_n(x[ti], kDim, dst);
            }
        }
        conv.apply(patches[0], n, y[t]);
    }
    return y;
}

// Fuse [upsampled, skip] back into the consumed skip buffer, without a
// recording-length concatenation or a second full-size output allocation.
void fuse(const Bank& bank, const Mat& low, Mat& skip, const string& name) {
    const Projection conv(bank, name, 2 * kDim, kDim);
    const Mat up = interpolate(low, skip.r);
    Mat joined(std::min(kRows, skip.r), 2 * kDim);
    for (int t = 0; t < skip.r; t += joined.r) {
        bank.check();
        const int n = std::min(joined.r, skip.r - t);
        for (int i = 0; i < n; ++i) {
            std::copy_n(up[t + i], kDim, joined[i]);
            std::copy_n(skip[t + i], kDim, joined[i] + kDim);
        }
        conv.apply(joined[0], n, skip[t]);
    }
}

} // namespace

Mat acoustic(const Bank& bank, const Mat& mix, const Mat& lead) {
    if (mix.r <= 0 || mix.c != 128 || lead.r != mix.r || lead.c != 128)
        throw std::invalid_argument("acoustic: expected matching nonempty [T,128] mel inputs");
    bank.check();
    // encode_audio supplies an all-true frame_mask for one unpadded recording.
    // After the internal pad-to-four, m2 and m4 are m1[::2] and m1[::4].
    const int t = mix.r, t2 = (t + 1) / 2, t4 = (t + 3) / 4;
    Mat s1 = frequencyEncoder(bank, mix, lead);
    temporalBlock(bank, s1, t, "t_enc1.0", 1);
    temporalBlock(bank, s1, t, "t_enc1.1", 2);
    {
        Mat s2 = downTime(bank, s1, "t_down1");
        temporalBlock(bank, s2, t2, "t_enc2.0", 1);
        temporalBlock(bank, s2, t2, "t_enc2.1", 2);
        {
            Mat h = downTime(bank, s2, "t_down2");
            temporalBlock(bank, h, t4, "t_mid.0", 1);
            temporalBlock(bank, h, t4, "t_mid.1", 2);
            temporalBlock(bank, h, t4, "t_mid.2", 4);
            fuse(bank, h, s2, "t_fuse2");
        }
        temporalBlock(bank, s2, t2, "t_dec2", 1);
        fuse(bank, s2, s1, "t_fuse1");
    }
    temporalBlock(bank, s1, t, "t_dec1.0", 1, 5);
    temporalBlock(bank, s1, t, "t_dec1.1", 1, 5);
    s1.r = t;
    s1.d.resize(size_t(t) * kDim);
    return layer(s1, bank, "acoustic_10ms.out_norm");
}

} // namespace hs

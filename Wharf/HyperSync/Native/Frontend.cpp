// Adapted from https://github.com/HyperAGILab/HyperSync, hypersync/audio_frontend.py
// (SubbandVocalMaskFrontend, SubbandTFRoPEBlock and ConvNeXt1DBlock).
// Copyright 2026 HyperSync Contributors. Apache-2.0; weights licensed separately.
// Changes: C++17/Accelerate FP32 inference for one unmasked v4 clip, starting
// after STFT. Channels last, tiled convolutions and sliding attention windows.
#include "HS.hpp"

namespace hs {
namespace {
const string root = "subband_frontend.";
constexpr int bands = 24, dim = 128, packed = bands * dim, bins = 513;
constexpr int timeDim = 512, window = 128, heads = 4, halfHead = dim / heads / 2;
constexpr int widths[bands] = {4, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14,
                              16, 18, 20, 22, 24, 28, 32, 38, 44, 52, 60, 71};

Mat tensor(const Bank& w, const string& key, int r, int c = 1) {
    Mat m = w.get(key);
    if (m.r != r || m.c != c) throw std::runtime_error("Unexpected shape: " + key);
    return m;
}

// Retain the large linear/pointwise weights across tiles, not across blocks.
struct Projection {
    Mat weight, bias;
    Projection(const Bank& w, const string& name, int in, int out)
        : weight(tensor(w, name + ".weight", out, in)), bias(tensor(w, name + ".bias", out)) {}

    // Same row-major SGEMM as mm(x, weight, true), also accepts a contiguous
    // span inside BandFrames so time_in doesn't duplicate its input tiles.
    void apply(const float* src, int n, float* dst) const {
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, n, weight.r, weight.c,
                    1.f, src, weight.c, weight[0], weight.c, 0.f, dst, weight.r);
        for (int i = 0; i < n; ++i)
            for (int c = 0; c < weight.r; ++c) dst[i * weight.r + c] += bias.d[c];
    }

    Mat operator()(const Mat& x) const {
        if (x.c != weight.c) throw std::runtime_error("Unexpected frontend projection width");
        Mat y(x.r, weight.r);
        apply(x[0], x.r, y[0]);
        return y;
    }
};

// The skip connection through the global temporal core needs one FP32 row
// per frame. Reuse the consumed [T,2052] spatial buffer as its prefix, and
// allocate only the missing rows. The split is aligned to all flat tile reads
// and writes below (64, 128, 512); convolution halos read individual rows.
constexpr int block = 512, spatialDim = 4 * bins;
struct BandFrames {
    int r, split;
    static constexpr int c = packed;
    vector<float> prefix;
    Mat tail;
    float* operator[](int i) {
        return i < split ? prefix.data() + size_t(i) * packed : tail[i - split];
    }
    const float* operator[](int i) const {
        return i < split ? prefix.data() + size_t(i) * packed : tail[i - split];
    }
};

// A tile of [frames * bands, dim] and one of [frames, packed] share storage order.
template<class Frames>
void residual(Frames& x, int first, const Mat& tile, float scale = 1.f) {
    float* dst = x[first];
    for (size_t i = 0; i < tile.d.size(); ++i) dst[i] += scale * tile.d[i];
}

BandFrames encodeBands(const Bank& w, const Mat& mag, const Mat& spatial, Mat* consume) {
    const int split = consume ? int(spatial.d.size() / packed / block) * block : 0;
    BandFrames x{mag.r, split, {}, Mat(mag.r - split, packed)};
    if (consume) {
        x.prefix.swap(consume->d);
        *consume = Mat{};
    }
    const float* cuesBase = consume ? x.prefix.data() : spatial.d.data();
    // Expand backwards: writing frame t at t*3072 never clobbers a lower
    // frame's unread spatial cues. Only the first few tiles overlap themselves.
    for (int first = (mag.r - 1) / 1024 * 1024; first >= 0; first -= 1024) {
        const int n = std::min(1024, mag.r - first);
        const float* src = cuesBase + size_t(first) * spatialDim;
        vector<float> saved;
        if (first < split && size_t(first) * packed < size_t(first + n) * spatialDim) {
            saved.assign(src, src + size_t(n) * spatialDim);
            src = saved.data();
        }
        int start = 0;
        for (int b = 0; b < bands; ++b) {
            w.check();
            const int width = widths[b];
            const string id = std::to_string(b), p = root + "band_in." + id;
            Mat logMag(n, width), cues(n, 4 * width);
            for (int i = 0; i < n; ++i) {
                for (int j = 0; j < width; ++j)
                    logMag(i,j) = std::log1p(mag(first + i, start + j));
                for (int k = 0; k < 4; ++k)
                    std::copy_n(src + i * spatialDim + k * bins + start, width, cues[i] + k * width);
            }
            Mat y = linear(layer(logMag, w, p + ".0"), w, p + ".1");
            gelu(y);
            add(y, linear(cues, w, root + "stereo_band_in." + id));
            if (y.c != dim) throw std::runtime_error("Unexpected band width: " + p);
            for (int i = 0; i < n; ++i) std::copy_n(y[i], dim, x[first + i] + b * dim);
            start += width;
        }
    }
    if (!split) vector<float>().swap(x.prefix);
    return x;
}

// freq_conv has [band,time] kernel [3,5]; the six time_blocks have [1,7].
// Both do depthwise cross-correlation, global GroupNorm(8), then pointwise
// GELU MLP and a residual. Recompute the cheap depthwise tile after collecting
// statistics so we don't need another full-song [T,24,128] activation.
template<class Frames>
void convResidual(const Bank& w, Frames& x, const string& p, int bandCount, int dilation) {
    const bool freq = bandCount == bands;
    const int channels = x.c / bandCount, kBand = freq ? 3 : 1, kTime = freq ? 5 : 7;
    const int tile = freq ? 128 : block;
    const string dw = p + (freq ? "0" : "dw"), norm = p + (freq ? "1" : "norm");
    const Mat kernel = tensor(w, dw + ".weight", channels, kBand * kTime);
    const Mat bias = tensor(w, dw + ".bias", channels);
    Mat taps(kBand * kTime, channels);
    for (int j = 0; j < taps.r; ++j)
        for (int c = 0; c < channels; ++c) taps(j,c) = kernel(c,j);

    auto depthwise = [&](int first) {
        w.check();
        const int n = std::min(tile, x.r - first);
        Mat y(n * bandCount, channels);
        for (int i = 0; i < n; ++i) {
            for (int b = 0; b < bandCount; ++b) {
                float* dst = y[i * bandCount + b];
                for (int j = 0; j < kBand; ++j) {
                    const int f = b + j - kBand / 2;
                    if (f < 0 || f >= bandCount) continue;
                    for (int k = 0; k < kTime; ++k) {
                        const int t = first + i + (k - kTime / 2) * dilation;
                        if (t < 0 || t >= x.r) continue; // implicit zero padding
                        const float* src = x[t] + f * channels;
                        const float* tap = taps[j * kTime + k];
                        for (int c = 0; c < channels; ++c) dst[c] += src[c] * tap[c];
                    }
                }
                for (int c = 0; c < channels; ++c) dst[c] += bias.d[c];
            }
        }
        return y;
    };

    constexpr int groups = 8;
    const int groupSize = channels / groups;
    double sum[groups] = {}, square[groups] = {};
    for (int first = 0; first < x.r; first += tile) {
        Mat y = depthwise(first);
        for (int i = 0; i < y.r; ++i) {
            for (int g = 0; g < groups; ++g) {
                const float* src = y[i] + g * groupSize;
                double s = 0, ss = 0;
                for (int j = 0; j < groupSize; ++j) {
                    const double v = src[j];
                    s += v;
                    ss += v * v;
                }
                sum[g] += s;
                square[g] += ss;
            }
        }
    }
    Mat scale = tensor(w, norm + ".weight", channels), offset = tensor(w, norm + ".bias", channels);
    const double count = double(x.r) * bandCount * groupSize;
    for (int g = 0; g < groups; ++g) {
        const double mean = sum[g] / count;
        const double variance = std::max(0.0, square[g] / count - mean * mean);
        const float inv = float(1.0 / std::sqrt(variance + 1e-5));
        for (int c = g * groupSize; c < (g + 1) * groupSize; ++c) {
            scale.d[c] *= inv;
            offset.d[c] -= float(mean) * scale.d[c];
        }
    }

    const int hidden = channels * (freq ? 2 : 3);
    Projection pw1(w, p + (freq ? "2" : "pw1"), channels, hidden);
    Projection pw2(w, p + (freq ? "4" : "pw2"), hidden, channels);
    Mat pending;
    int previous = 0;
    for (int first = 0; first < x.r; first += tile) {
        Mat y = depthwise(first);
        // Delay writeback one tile: the left halo needs up to 3*32 original frames.
        if (pending.r) residual(x, previous, pending);
        for (int i = 0; i < y.r; ++i)
            for (int c = 0; c < channels; ++c) y(i,c) = y(i,c) * scale.d[c] + offset.d[c];
        Mat h = pw1(y);
        gelu(h);
        pending = pw2(h);
        previous = first;
    }
    residual(x, previous, pending);
}

// These are nonpersistent buffers upstream. Both axes use plain split-half
// RoPE, with positions restarting at zero for every attention sequence.
struct Positions {
    float cosine[window][halfHead], sine[window][halfHead], fade[window];
    Positions() {
        for (int j = 0; j < halfHead; ++j) {
            const float inv = 1.f / std::pow(10000.f, float(j) / halfHead);
            for (int i = 0; i < window; ++i) {
                cosine[i][j] = std::cos(i * inv);
                sine[i][j] = std::sin(i * inv);
            }
        }
        for (int i = 0; i < window; ++i) {
            const float f = std::sin(3.14159265358979323846f * (i + 0.5f) / window);
            fade[i] = f * f;
        }
    }
};

struct Sequence {
    const Positions& pos;
    Mat q, k, v;
    Sequence(const Positions& pos, int length) : pos(pos), q(length, dim), k(length, dim), v(length, dim) {}

    void load(int i, const float* qkv) {
        for (int h = 0; h < heads; ++h) {
            for (int j = 0; j < halfHead; ++j) {
                const int a = h * 2 * halfHead + j, b = a + halfHead;
                const float co = pos.cosine[i][j], si = pos.sine[i][j];
                q(i,a) = qkv[a] * co - qkv[b] * si;
                q(i,b) = qkv[b] * co + qkv[a] * si;
                k(i,a) = qkv[dim + a] * co - qkv[dim + b] * si;
                k(i,b) = qkv[dim + b] * co + qkv[dim + a] * si;
            }
        }
        std::copy_n(qkv + 2 * dim, dim, v[i]);
    }
};

Mat projectBands(const Bank& w, const BandFrames& x, int first, int n, const string& norm, const Mat& weight) {
    Mat tile(n * bands, dim);
    std::copy_n(x[first], tile.d.size(), tile.d.data());
    return mm(layer(tile, w, norm), weight, true);
}

void frequencyAttention(const Bank& w, BandFrames& x, const string& p, const Positions& pos) {
    const Mat qkv = tensor(w, p + "f_qkv.weight", 3 * dim, dim);
    const Mat out = tensor(w, p + "f_out.weight", dim, dim);
    const float gate = std::tanh(w.scalar(p + "f_gate"));
    Sequence seq(pos, bands);
    for (int first = 0; first < x.r; first += 64) {
        w.check();
        const int n = std::min(64, x.r - first);
        Mat z = projectBands(w, x, first, n, p + "f_norm", qkv);
        Mat y(n * bands, dim);
        for (int i = 0; i < n; ++i) {
            for (int b = 0; b < bands; ++b) seq.load(b, z[i * bands + b]);
            Mat a = attend(seq.q, seq.k, seq.v, heads);
            std::copy(a.d.begin(), a.d.end(), y[i * bands]);
        }
        residual(x, first, mm(y, out, true), gate);
    }
}

void temporalAttention(const Bank& w, BandFrames& x, const string& p, const Positions& pos) {
    const Mat qkv = tensor(w, p + "t_qkv.weight", 3 * dim, dim);
    const Mat out = tensor(w, p + "t_out.weight", dim, dim);
    const float gate = std::tanh(w.scalar(p + "t_gate"));
    // v4's default is overlap_window=True. T<=128 instead uses one window,
    // with zero padding AFTER t_norm for T<16 (the QKV projection has no bias).
    const bool overlap = x.r > window;
    const int retained = std::min(window, x.r), length = std::max(16, retained);
    const int left = overlap ? window / 2 : 0, hop = length - left;
    Sequence seq(pos, length);
    Mat prevQKV, prevOut;
    // For overlap, windows start at -64, 0, ..., (ceil(T/64)-1)*64. Save
    // each hop's unrotated QKV to use it in both windows with different RoPE.
    for (int first = 0; first < x.r + left; first += hop) {
        w.check();
        Mat nextQKV;
        if (first < x.r)
            nextQKV = projectBands(w, x, first, std::min(hop, x.r - first), p + "t_norm", qkv);
        Mat y(retained * bands, dim);
        for (int b = 0; b < bands; ++b) {
            // Leave any short-clip padding in seq at zero; include it in SDPA.
            for (int i = 0; i < retained; ++i) {
                const int t = std::clamp(first - left + i, 0, x.r - 1); // replicate edges
                const float* src = t < first ? prevQKV[(t - first + hop) * bands + b]
                                             : nextQKV[(t - first) * bands + b];
                seq.load(i, src);
            }
            Mat a = attend(seq.q, seq.k, seq.v, heads);
            for (int i = 0; i < retained; ++i) std::copy_n(a[i], dim, y[i * bands + b]);
        }
        Mat projected = mm(y, out, true);
        if (!overlap) {
            residual(x, 0, projected, gate);
            return;
        }
        if (first > 0) {
            for (int i = 0; i < hop && first - hop + i < x.r; ++i) {
                const float* a = prevOut[(hop + i) * bands];
                const float* b = projected[i * bands];
                float* dst = x[first - hop + i];
                for (int j = 0; j < packed; ++j)
                    dst[j] += gate * (a[j] * pos.fade[hop + i] + b[j] * pos.fade[i]);
            }
        }
        prevQKV = std::move(nextQKV);
        prevOut = std::move(projected);
    }
}

void feedForward(const Bank& w, BandFrames& x, const string& p) {
    const Mat w12 = tensor(w, p + "ff_w12.weight", 4 * dim, dim);
    const Mat w3 = tensor(w, p + "ff_w3.weight", dim, 2 * dim);
    const float gate = std::tanh(w.scalar(p + "ff_gate"));
    for (int first = 0; first < x.r; first += 64) {
        w.check();
        const int n = std::min(64, x.r - first);
        Mat pair = projectBands(w, x, first, n, p + "ff_norm", w12);
        Mat h = cols(pair, 0, 2 * dim);
        silu(h);
        for (int i = 0; i < h.r; ++i)
            for (int j = 0; j < h.c; ++j) h(i,j) *= pair(i,j + h.c);
        residual(x, first, mm(h, w3, true), gate);
    }
}

Mat temporalCore(const Bank& w, const BandFrames& x) {
    Mat time(x.r, timeDim);
    {
        Projection input(w, root + "time_in", packed, timeDim);
        for (int first = 0; first < x.r; first += block) {
            w.check();
            input.apply(x[first], std::min(block, x.r - first), time[first]);
        }
    }
    for (int i = 0; i < 6; ++i)
        convResidual(w, time, root + "time_blocks." + std::to_string(i) + ".", 1, 1 << i);
    return time;
}

void logMel(const float* mag, int n, const Mat& fb, float* dst) {
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, n, fb.c, bins,
                1.f, mag, bins, fb[0], fb.c, 0.f, dst, fb.c);
    for (int i = 0; i < n * fb.c; ++i) dst[i] = std::log(std::max(dst[i], 1e-5f));
}

Front decode(const Bank& w, const Mat& mag, const Mat& fb, BandFrames& x, const Mat& time) {
    Projection toBands(w, root + "time_to_bands", timeDim, packed);
    Front result{Mat{}, Mat(x.r, 128), Mat(x.r, 1)};
    for (int first = 0; first < x.r; first += block) {
        w.check();
        const int n = std::min(block, x.r - first);
        Mat t = rows(time, first, n), y = toBands(t);
        const float* skip = x[first];
        for (size_t i = 0; i < y.d.size(); ++i) y.d[i] += skip[i];
        if (first + n == x.split) vector<float>().swap(x.prefix);
        if (first + n == x.r) x.tail = Mat{};

        Mat m = rows(mag, first, n);
        int start = 0;
        for (int b = 0; b < bands; ++b) {
            w.check();
            const string p = root + "band_out." + std::to_string(b);
            Mat logits = linear(layer(cols(y, b * dim, dim), w, p + ".0"), w, p + ".1");
            if (logits.c != widths[b]) throw std::runtime_error("Unexpected mask width: " + p);
            for (int i = 0; i < n; ++i)
                for (int j = 0; j < widths[b]; ++j) m(i,start + j) *= sigmoid(logits(i,j));
            start += widths[b];
        }
        logMel(m[0], n, fb, result.lead[first]);
        Mat h = linear(layer(t, w, root + "vocal_head.0"), w, root + "vocal_head.1");
        gelu(h);
        Mat vocal = linear(h, w, root + "vocal_head.3"); // raw logit, not probability
        if (vocal.c != 1) throw std::runtime_error("Unexpected vocal head width");
        std::copy(vocal.d.begin(), vocal.d.end(), result.vocal[first]);
    }
    return result;
}

Front runFrontend(const Bank& w, const Mat& mag, const Mat& spatial, Mat* consume) {
    w.check();
    if (mag.r <= 0 || mag.c != bins || spatial.r != mag.r || spatial.c != 4 * bins ||
        mag.d.size() != size_t(mag.r) * bins || spatial.d.size() != size_t(mag.r) * 4 * bins)
        throw std::invalid_argument("frontend expects [T,513] magnitude and [T,4*513] spatial cues");
    // mel_fb is nonpersistent in PyTorch. Export the frontend's [513,128]
    // Slaney filterbank alongside the state dict, not the Whisper filters.
    const Mat fb = tensor(w, root + "mel_fb", bins, 128);
    Front result;
    {
        BandFrames x = encodeBands(w, mag, spatial, consume);
        convResidual(w, x, root + "freq_conv.", bands, 1);
        const Positions pos;
        for (int i = 0; i < 2; ++i) {
            const string p = root + "tf_rope_blocks." + std::to_string(i) + ".";
            frequencyAttention(w, x, p, pos);
            temporalAttention(w, x, p, pos);
            feedForward(w, x, p);
        }
        Mat time = temporalCore(w, x);
        result = decode(w, mag, fb, x, time);
    }
    // The mixture does not need the skip connection or temporal features.
    w.check();
    result.mix = Mat(mag.r, 128);
    for (int first = 0; first < mag.r; first += block) {
        w.check();
        logMel(mag[first], std::min(block, mag.r - first), fb, result.mix[first]);
    }
    return result;
}
} // namespace

Front frontend(const Bank& w, const Mat& mag, const Mat& spatial) {
    return runFrontend(w, mag, spatial, nullptr);
}

// Production path: the caller hands off its disposable spatial cues. Keep
// the const overload for callers that need the original spectrum afterwards.
Front frontend(const Bank& w, const Mat& mag, Mat& spatial) {
    return runFrontend(w, mag, spatial, &spatial);
}
} // namespace hs

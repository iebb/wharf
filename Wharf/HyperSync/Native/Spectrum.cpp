// Adapted from HyperSync/hypersync/{audio_frontend.py,model.py} (Apache-2.0).
// Copyright 2026 HyperSync Contributors. Changes: single-recording C++17 port
// with Accelerate FFTs, blocked sinc resampling and tiled Whisper projection.
#include "HS.hpp"

namespace hs {
namespace {

Mat buffer(const Bank& w, const char* key, int rows, int cols = 1) {
    Mat x = w.get(key);
    if (x.r != rows || x.c != cols) throw std::runtime_error(string("Bad shape: ") + key);
    return x;
}

// torch.stft(center=True, pad_mode="reflect"): endpoints aren't repeated.
void windowed(const Mat& audio, int channel, int center, const Mat& hann, float* dst) {
    const int start = center - hann.r / 2;
    if (start >= 0 && start <= audio.r - hann.r) {
        vDSP_vmul(audio[start] + channel, audio.c, hann[0], 1, dst, 1, hann.r);
        return;
    }
    for (int j = 0; j < hann.r; ++j) {
        int i = std::abs(start + j);
        if (i >= audio.r) i = (audio.r - 1) - (i - (audio.r - 1));
        dst[j] = audio(i, channel) * hann(j, 0);
    }
}

template<int N> struct Bins {
    alignas(64) float re[N], im[N];
};

// Complex-to-complex forward DFT with zero imaginary input: same unscaled
// convention as torch.stft, no vDSP real-FFT doubling or packed Nyquist.
template<int N> class ForwardFFT {
    vDSP_DFT_Setup plan = vDSP_DFT_zop_CreateSetup(nullptr, N, vDSP_DFT_FORWARD);
    alignas(64) float zeros[N] = {};
public:
    ForwardFFT() {
        if (!plan) throw std::runtime_error("Unable to create spectrum DFT");
    }
    ForwardFFT(const ForwardFFT&) = delete;
    ForwardFFT& operator=(const ForwardFFT&) = delete;
    ~ForwardFFT() { vDSP_DFT_DestroySetup(plan); }
    void operator()(const float* samples, Bins<N>& out) const {
        vDSP_DFT_Execute(plan, samples, zeros, out.re, out.im);
    }
};

float magnitude(float re, float im) { return std::sqrt(re * re + im * im); }

void stereoFeatures(const Bins<1024>& l, const Bins<1024>& r, float* mag, float* spatial) {
    constexpr int F = 513;
    for (int k = 0; k < F; ++k) {
        const float a = l.re[k], b = l.im[k], c = r.re[k], d = r.im[k];
        const float mid = magnitude(0.5f * (a + c), 0.5f * (b + d));
        mag[k] = mid;
        if (a == c && b == d) continue; // Leave all four cues exactly zero on mono.
        const float side = magnitude(0.5f * (a - c), 0.5f * (b - d));
        const float left = magnitude(a, b), right = magnitude(c, d);
        const float den = left * right + 1e-6f;
        const float uRe = (a * c + b * d) / den, uIm = (b * c - a * d) / den;
        spatial[k] = std::log1p(side / (mid + 1e-4f));
        spatial[F + k] = std::tanh(0.5f * std::log((left * left + 1e-6f) / (right * right + 1e-6f)));
        spatial[2 * F + k] = std::clamp(1.f - uRe, 0.f, 2.f) * (side / (mid + side + 1e-5f));
        spatial[3 * F + k] = std::clamp(uIm, -1.f, 1.f);
    }
}

// torchaudio Resample(24000,16000): zero pad by width=10 on the left,
// stride-3 cross-correlation with two 23-tap phases, then interleave and trim.
Mat resampleMid(const Bank& w, const Mat& stereo) {
    const Mat kernel = buffer(w, "resampler_24_to_16.kernel", 2, 23);
    const int samples = int((2LL * stereo.r + 2) / 3);
    Mat mono(samples, 1);
    constexpr int block = 1024;
    float input[3 * block + 20], filtered[block];
    for (int first = 0; first < samples; first += 2 * block) {
        w.check();
        const int count = std::min(2 * block, samples - first);
        const int start = 3 * (first / 2) - 10;
        for (int j = 0; j < 3 * ((count + 1) / 2) + 20; ++j) {
            const int i = start + j;
            input[j] = i < 0 || i >= stereo.r ? 0.f : 0.5f * (stereo(i, 0) + stereo(i, 1));
        }
        for (int p = 0; p < 2; ++p) {
            const int n = (count + 1 - p) / 2;
            if (!n) continue;
            vDSP_desamp(input, 3, kernel[p], filtered, n, 23);
            for (int j = 0; j < n; ++j) mono(first + 2 * j + p, 0) = filtered[j];
        }
    }
    return mono;
}

// 400 isn't a standard vDSP DFT length. Split x[5n+j] into five supported
// 80-point transforms and combine just the 201 nonnegative frequency bins.
struct WhisperFFT {
    ForwardFFT<80> fft;
    Bins<201> twiddle[5];
    WhisperFFT() {
        constexpr double tau = 6.2831853071795864769;
        for (int j = 1; j < 5; ++j) {
            for (int k = 0; k <= 200; ++k) {
                const double angle = -tau * j * k / 400;
                twiddle[j].re[k] = float(std::cos(angle));
                twiddle[j].im[k] = float(std::sin(angle));
            }
        }
    }
    void power(const float* frame, float* dst) const {
        alignas(64) float part[80];
        Bins<80> phases[5];
        for (int j = 0; j < 5; ++j) {
            for (int n = 0; n < 80; ++n) part[n] = frame[5 * n + j];
            fft(part, phases[j]);
        }
        for (int k = 0; k <= 200; ++k) {
            const int f = k % 80;
            float re = phases[0].re[f], im = phases[0].im[f];
            for (int j = 1; j < 5; ++j) {
                const float a = phases[j].re[f], b = phases[j].im[f];
                const float c = twiddle[j].re[k], d = twiddle[j].im[k];
                re += a * c - b * d;
                im += a * d + b * c;
            }
            const float mag = magnitude(re, im);
            dst[k] = mag * mag;
        }
    }
};

Mat whisperMel(const Bank& w, const Mat& mono) {
    const Mat hann = buffer(w, "whisper_mel.window", 400);
    const Mat fb = buffer(w, "whisper_mel.mel_fb", 201, 128);
    Mat mel(128, mono.r / 160); // Whisper drops the last centered frame.
    WhisperFFT fft;
    float frame[400];
    float peak = -10.f;
    constexpr int block = 256;
    for (int first = 0; first < mel.c; first += block) {
        w.check();
        Mat power(std::min(block, mel.c - first), 201);
        for (int t = 0; t < power.r; ++t) {
            windowed(mono, 0, (first + t) * 160, hann, frame);
            fft.power(frame, power[t]);
        }
        const Mat projected = mm(power, fb);
        for (int m = 0; m < mel.r; ++m) {
            for (int t = 0; t < projected.r; ++t) {
                const float x = std::log10(std::max(projected(t, m), 1e-10f));
                peak = std::max(peak, x);
                mel(m, first + t) = x;
            }
        }
    }
    // The dynamic floor uses the recording-wide peak, not each tile's peak.
    for (float& x : mel.d) x = (std::max(x, peak - 8.f) + 4.f) * 0.25f;
    return mel;
}

} // namespace

Spectrum spectrum(const Bank& w, const Mat& stereo) {
    if (stereo.c != 2 || stereo.r <= 512)
        throw std::invalid_argument("Spectrum needs >512 stereo samples for centered reflect padding");
    w.check();
    Spectrum out;
    out.mel = whisperMel(w, resampleMid(w, stereo));
    const Mat hann = buffer(w, "subband_frontend.window", 1024);
    const int frames = stereo.r / 240 + 1;
    out.mag = Mat(frames, 513);
    out.spatial = Mat(frames, 4 * 513);
    ForwardFFT<1024> fft;
    alignas(64) float frame[1024];
    Bins<1024> left, right;
    for (int t = 0; t < frames; ++t) {
        if (t % 128 == 0) w.check();
        windowed(stereo, 0, t * 240, hann, frame);
        fft(frame, left);
        windowed(stereo, 1, t * 240, hann, frame);
        fft(frame, right);
        stereoFeatures(left, right, out.mag[t], out.spatial[t]);
    }
    return out;
}

} // namespace hs

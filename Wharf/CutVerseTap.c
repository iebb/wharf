#include "CutVerseTap.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// Single audio writer. An atomic word binds all three levels to one media
// timestamp, so the reader can't mistake a wrapped slot for a different beat.
enum { history = 2048 };
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "audio callback requires lock-free 64-bit stores");
typedef struct {
    atomic_ullong slots[history];
    atomic_bool active;
    int channels, sampleBytes;
    bool planar;
    double sampleRate;
    float bass, top;
    struct { float low, mid; } filter[2];
    int64_t tick;
    int samples;
    float sums[3];
} Meter;

static void initialize(MTAudioProcessingTapRef tap, void *info, void **storage) {
    *storage = info;
}

static void finalize(MTAudioProcessingTapRef tap) {
    free(MTAudioProcessingTapGetStorage(tap));
}

static void reset(Meter *m) {
    m->tick = -1;
    m->samples = 0;
    memset(m->filter, 0, sizeof(m->filter));
    memset(m->sums, 0, sizeof(m->sums));
}

static void prepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *f) {
    Meter *m = MTAudioProcessingTapGetStorage(tap);
    reset(m);
    m->channels = 0;
    if (f->mFormatID != kAudioFormatLinearPCM || !(f->mSampleRate >= 8000 && f->mSampleRate <= 192000) ||
        f->mChannelsPerFrame < 1 || f->mChannelsPerFrame > 2 ||
        (f->mFormatFlags & kAudioFormatFlagIsBigEndian)) return;
    if ((f->mFormatFlags & kAudioFormatFlagIsFloat) && f->mBitsPerChannel == 32) m->sampleBytes = 4;
    else if ((f->mFormatFlags & kAudioFormatFlagIsSignedInteger) && f->mBitsPerChannel == 16) m->sampleBytes = 2;
    else return;
    m->planar = f->mFormatFlags & kAudioFormatFlagIsNonInterleaved;
    if (f->mBytesPerFrame != m->sampleBytes * (m->planar ? 1 : f->mChannelsPerFrame)) return;
    m->sampleRate = f->mSampleRate;
    m->bass = 1 - exp(-2 * M_PI * 160 / m->sampleRate);
    m->top = 1 - exp(-2 * M_PI * 3000 / m->sampleRate);
    m->channels = f->mChannelsPerFrame;
}

static void publish(Meter *m) {
    // Match CutVerseBands' square-root compression of band RMS.
    unsigned long long packed = ((unsigned long long)m->tick + 1) << 24;
    for (int band = 0; band < 3; band++) {
        float rms = sqrtf(m->sums[band] / m->samples);
        packed |= (unsigned long long)(255 * fminf(1, sqrtf(rms))) << (8 * band);
        m->sums[band] = 0;
    }
    atomic_store_explicit(&m->slots[m->tick % history], packed, memory_order_relaxed);
    m->samples = 0;
}

static void process(MTAudioProcessingTapRef tap, CMItemCount requested, MTAudioProcessingTapFlags flags,
                    AudioBufferList *buffers, CMItemCount *frames, MTAudioProcessingTapFlags *outFlags) {
    // Pass AVPlayer's buffers, count and discontinuity/end flags straight through.
    // No allocation, locks, dispatch, Swift or I/O on the render thread.
    CMTimeRange range;
    if (MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, outFlags, &range, frames) != noErr) {
        *frames = 0;
        *outFlags = 0;
        return;
    }
    Meter *m = MTAudioProcessingTapGetStorage(tap);
    if (!atomic_load_explicit(&m->active, memory_order_relaxed)) {
        if (m->samples) reset(m);
        return;
    }
    if (*outFlags & kMTAudioProcessingTapFlag_StartOfStream) reset(m);
    if (!m->channels || *frames <= 0 || !CMTIME_IS_NUMERIC(range.start)) return;
    const int stride = m->planar ? 1 : m->channels;
    if (buffers->mNumberBuffers != (m->planar ? m->channels : 1)) return;
    for (int i = 0; i < buffers->mNumberBuffers; i++) {
        const AudioBuffer *b = &buffers->mBuffers[i];
        if (!b->mData || b->mNumberChannels != stride || *frames > b->mDataByteSize / (stride * m->sampleBytes)) return;
    }
    double start = 100.0 * range.start.value / range.start.timescale;
    double step = 100.0 / m->sampleRate;
    if (CMTIME_IS_NUMERIC(range.duration) && range.duration.value > 0)
        step = 100.0 * range.duration.value / range.duration.timescale / *frames;
    if (!(start >= -100 && start + step * *frames < (1ULL << 40) - 1)) return;
    for (CMItemCount i = 0; i < *frames; i++) {
        const int64_t tick = (int64_t)floor(start + i * step);
        if (tick < 0) continue;
        if (m->tick != tick) {
            if (m->samples) publish(m);
            m->tick = tick;
        }
        // Sum power per channel to preserve anti-phase stereo.
        for (int c = 0; c < m->channels; c++) {
            const void *data = buffers->mBuffers[m->planar ? c : 0].mData;
            CMItemCount j = i * stride + (m->planar ? 0 : c);
            float v = m->sampleBytes == 4 ? ((const float *)data)[j] : ((const int16_t *)data)[j] / 32768.f;
            if (!isfinite(v)) v = 0;
            float low = m->filter[c].low += m->bass * (v - m->filter[c].low);
            float mid = m->filter[c].mid += m->top * (v - m->filter[c].mid);
            m->sums[0] += low * low;
            m->sums[1] += (mid - low) * (mid - low);
            m->sums[2] += (v - mid) * (v - mid);
            m->samples++;
        }
    }
}

MTAudioProcessingTapRef WharfEnergyTapCreate(void) {
    Meter *m = calloc(1, sizeof(*m));
    if (!m) return NULL;
    atomic_init(&m->active, false);
    for (int i = 0; i < history; i++) atomic_init(&m->slots[i], 0);
    MTAudioProcessingTapCallbacks callbacks = {0};
    callbacks.clientInfo = m;
    callbacks.init = initialize;
    callbacks.finalize = finalize;
    callbacks.prepare = prepare;
    callbacks.process = process;
    MTAudioProcessingTapRef tap = NULL;
    OSStatus status = MTAudioProcessingTapCreate(NULL, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap);
    if (status != noErr) { free(m); return NULL; }
    return tap;
}

void WharfEnergySetActive(MTAudioProcessingTapRef tap, bool active) {
    Meter *m = MTAudioProcessingTapGetStorage(tap);
    atomic_store_explicit(&m->active, active, memory_order_relaxed);
}

int WharfEnergyCopy(MTAudioProcessingTapRef tap, int64_t tick, int64_t *firstTick, uint8_t *bytes, int capacity) {
    if (tick < 0 || tick >= (1LL << 40) || capacity <= 50 || capacity > history) return 0;
    Meter *m = MTAudioProcessingTapGetStorage(tap);
    // Keep at most half a second of decode-ahead. Discard any history before
    // a missing tick (seek, start or underrun), never fill gaps with silence.
    int64_t end = tick + 50;
    int64_t start = end > capacity ? end - capacity : 0;
    int count = 0;
    for (int64_t i = start; i < end; i++) {
        unsigned long long value = atomic_load_explicit(&m->slots[i % history], memory_order_relaxed);
        if ((value >> 24) != (unsigned long long)i + 1) {
            if (i >= tick) break;
            count = 0;
            continue;
        }
        if (!count) *firstTick = i;
        for (int j = 0; j < 3; j++) bytes[3 * count + j] = value >> (8 * j);
        count++;
    }
    return count;
}

#include "ThresholdAudioDSP.h"
#include <mach/mach_time.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2,
               "Audio IO requires lock-free atomic counters and gain");

struct ThresholdAudioDSP {
    _Atomic uint32_t gainBits;
    _Atomic uint64_t callbacks;
    _Atomic uint64_t underruns;
    _Atomic uint64_t discontinuities;
    _Atomic uint64_t latencyNanoseconds;
    uint32_t channels;
    double nanosecondsPerTick;
    // Only the serial HAL IO thread accesses these fields after initialization.
    float gain;
    double nextSampleTime;
    bool hasNextSampleTime;
};

static uint32_t floatBits(float value) {
    uint32_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

ThresholdAudioDSP *ThresholdAudioDSPCreate(uint32_t channels, float gain) {
    ThresholdAudioDSP *dsp = calloc(1, sizeof(*dsp));
    if (dsp == NULL) return NULL;
    mach_timebase_info_data_t timebase = { 1, 1 };
    mach_timebase_info(&timebase);
    dsp->nanosecondsPerTick = (double)timebase.numer / timebase.denom;
    dsp->channels = channels;
    dsp->gain = gain;
    atomic_init(&dsp->gainBits, floatBits(gain));
    atomic_init(&dsp->callbacks, 0);
    atomic_init(&dsp->underruns, 0);
    atomic_init(&dsp->discontinuities, 0);
    atomic_init(&dsp->latencyNanoseconds, 0);
    return dsp;
}

void ThresholdAudioDSPDestroy(ThresholdAudioDSP *dsp) {
    free(dsp);
}

void ThresholdAudioDSPSetGain(ThresholdAudioDSP *dsp, float gain) {
    atomic_store_explicit(&dsp->gainBits, floatBits(gain), memory_order_relaxed);
}

ThresholdAudioMetrics ThresholdAudioDSPGetMetrics(const ThresholdAudioDSP *dsp) {
    return (ThresholdAudioMetrics) {
        .callbacks = atomic_load_explicit(&dsp->callbacks, memory_order_relaxed),
        .underruns = atomic_load_explicit(&dsp->underruns, memory_order_relaxed),
        .discontinuities = atomic_load_explicit(&dsp->discontinuities, memory_order_relaxed),
        .latencyNanoseconds = atomic_load_explicit(&dsp->latencyNanoseconds, memory_order_relaxed)
    };
}

// Accept interleaved, planar, or grouped channels in their HAL stream order.
static uint32_t framesIn(const AudioBufferList *list, uint32_t expectedChannels) {
    uint32_t channels = 0;
    uint32_t frames = 0;
    for (uint32_t i = 0; i < list->mNumberBuffers; i++) {
        const AudioBuffer *buffer = &list->mBuffers[i];
        if (!buffer->mData || !buffer->mNumberChannels ||
            buffer->mNumberChannels > expectedChannels - channels) return 0;
        channels += buffer->mNumberChannels;
        const uint32_t stride = buffer->mNumberChannels * sizeof(float);
        const uint32_t count = buffer->mDataByteSize / stride;
        if (buffer->mDataByteSize % stride || (i && frames != count)) return 0;
        frames = count;
    }
    return channels == expectedChannels ? frames : 0;
}

OSStatus ThresholdAudioRender(AudioObjectID device, const AudioTimeStamp *now,
                             const AudioBufferList *input, const AudioTimeStamp *inputTime,
                             AudioBufferList *output, const AudioTimeStamp *outputTime,
                             void *clientData) {
    ThresholdAudioDSP *dsp = clientData;
    if (!dsp) return noErr;
    atomic_fetch_add_explicit(&dsp->callbacks, 1, memory_order_relaxed);

    const uint32_t frames = framesIn(output, dsp->channels);
    if (!frames || framesIn(input, dsp->channels) != frames) {
        // HAL supplies zeroed output buffers. Leave this cycle silent.
        atomic_fetch_add_explicit(&dsp->underruns, 1, memory_order_relaxed);
        dsp->hasNextSampleTime = false;
        return noErr;
    }

    if (outputTime->mFlags & kAudioTimeStampSampleTimeValid) {
        if (dsp->hasNextSampleTime && outputTime->mSampleTime != dsp->nextSampleTime) {
            atomic_fetch_add_explicit(&dsp->discontinuities, 1, memory_order_relaxed);
        }
        dsp->nextSampleTime = outputTime->mSampleTime + frames;
        dsp->hasNextSampleTime = true;
    } else {
        dsp->hasNextSampleTime = false;
    }
    if ((inputTime->mFlags & outputTime->mFlags & kAudioTimeStampHostTimeValid) &&
        outputTime->mHostTime >= inputTime->mHostTime) {
        const uint64_t ticks = outputTime->mHostTime - inputTime->mHostTime;
        atomic_store_explicit(&dsp->latencyNanoseconds,
                              (uint64_t)(ticks * dsp->nanosecondsPerTick), memory_order_relaxed);
    }

    uint32_t bits = atomic_load_explicit(&dsp->gainBits, memory_order_relaxed);
    float target;
    memcpy(&target, &bits, sizeof(target));
    // Mute takes effect on the next callback. Ramp changes in level and unmute.
    if (target == 0) {
        dsp->gain = 0;
        return noErr;
    }
    const float start = dsp->gain;
    const uint32_t rampFrames = frames < 128 ? frames : 128;
    const float step = (target - start) / (float)rampFrames;
    if (start == target && input->mNumberBuffers == 1 && output->mNumberBuffers == 1) {
        const float *source = input->mBuffers[0].mData;
        float *destination = output->mBuffers[0].mData;
        const uint32_t samples = output->mBuffers[0].mDataByteSize / sizeof(float);
        for (uint32_t i = 0; i < samples; i++) destination[i] = source[i] * target;
        return noErr;
    }
    uint32_t inputIndex = 0;
    uint32_t inputChannel = 0;
    for (uint32_t i = 0; i < output->mNumberBuffers; i++) {
        const AudioBuffer *out = &output->mBuffers[i];
        float *destination = out->mData;
        for (uint32_t channel = 0; channel < out->mNumberChannels; channel++) {
            const AudioBuffer *in = &input->mBuffers[inputIndex];
            const float *source = in->mData;
            for (uint32_t frame = 0; frame < frames; frame++) {
                const float gain = frame < rampFrames ? start + step * (float)(frame + 1) : target;
                destination[frame * out->mNumberChannels + channel] =
                    source[frame * in->mNumberChannels + inputChannel] * gain;
            }
            if (++inputChannel == in->mNumberChannels) {
                inputIndex++;
                inputChannel = 0;
            }
        }
    }
    dsp->gain = target;
    return noErr;
}

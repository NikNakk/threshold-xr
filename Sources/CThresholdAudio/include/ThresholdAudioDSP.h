#ifndef THRESHOLD_AUDIO_DSP_H
#define THRESHOLD_AUDIO_DSP_H

#include <CoreAudio/AudioHardware.h>
#include <stdint.h>

typedef struct ThresholdAudioDSP ThresholdAudioDSP;

typedef struct {
    uint64_t callbacks;
    uint64_t underruns;
    uint64_t discontinuities;
    uint64_t latencyNanoseconds;
} ThresholdAudioMetrics;

ThresholdAudioDSP * _Nullable ThresholdAudioDSPCreate(uint32_t channels, float gain);
void ThresholdAudioDSPDestroy(ThresholdAudioDSP * _Nonnull dsp);
void ThresholdAudioDSPSetGain(ThresholdAudioDSP * _Nonnull dsp, float gain);
ThresholdAudioMetrics ThresholdAudioDSPGetMetrics(const ThresholdAudioDSP * _Nonnull dsp);

OSStatus ThresholdAudioRender(AudioObjectID device, const AudioTimeStamp * _Nonnull now,
                             const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull inputTime,
                             AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime,
                             void * _Nullable clientData);

#endif

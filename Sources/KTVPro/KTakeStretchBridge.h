#ifndef KTAKE_STRETCH_BRIDGE_H
#define KTAKE_STRETCH_BRIDGE_H

#include <stdint.h>
#include "../../ThirdParty/ktake-pro-dsp/KTakeProDSPBridge.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef void* KTakeStretchHandle;

/// Creates a real-time polyphonic Signalsmith Stretch processor.
/// cheaper: 0 = presetDefault (highest quality), 1 = presetCheaper (lower CPU)
/// splitComputation: 1 = spread FFT workload evenly across audio callbacks
KTakeStretchHandle ktake_stretch_create(int channels, float sampleRate, int cheaper, int splitComputation);

void ktake_stretch_destroy(KTakeStretchHandle handle);

void ktake_stretch_reset(KTakeStretchHandle handle);

/// Thread-safe update of transposition in semitones (e.g. -6.0 .. +6.0).
void ktake_stretch_set_semitones(KTakeStretchHandle handle, float semitones);

/// Returns total algorithmic latency in samples (inputLatency + outputLatency).
int ktake_stretch_total_latency(KTakeStretchHandle handle);

/// Processes planar float audio in real time. Supports in-place (out == in) safely via internal scratch.
/// For mono, pass inR = NULL, outR = NULL.
void ktake_stretch_process_planar(
    KTakeStretchHandle handle,
    const float* inL,
    const float* inR,
    float* outL,
    float* outR,
    int frames
);

/// Processes interleaved float stereo/mono audio in-place or out-of-place.
void ktake_stretch_process_interleaved(
    KTakeStretchHandle handle,
    const float* input,
    float* output,
    int frames,
    int channels
);

/// Exact duration-preserving offline polyphonic pitch shift (seek + process + flush, <1 cent error).
/// For mono, set channels = 1 and pass inR = NULL, outR = NULL.
void ktake_stretch_shift_offline(
    const float* inL,
    const float* inR,
    float* outL,
    float* outR,
    int frames,
    int channels,
    float sampleRate,
    float semitones
);

/// Continuous, time-varying, formant-preserving mono vocal pitch correction.
/// `semitoneCurve` provides target pitch shifts in semitones spaced every `hopFrames` samples.
/// Output is sample-aligned with `input` and maintains exact duration with zero block-boundary clicks.
void ktake_stretch_tune_curve_mono(
    const float* input,
    float* output,
    int frames,
    float sampleRate,
    const float* semitoneCurve,
    int curveLength,
    int hopFrames,
    int preserveFormants
);

#ifdef __cplusplus
}
#endif

#endif // KTAKE_STRETCH_BRIDGE_H

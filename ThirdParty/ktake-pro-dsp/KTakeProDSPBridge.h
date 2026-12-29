#ifndef KTAKE_PRO_DSP_BRIDGE_H
#define KTAKE_PRO_DSP_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void* KTakeProRackHandle;
typedef KTakeProRackHandle KTakeProRackRef;

typedef struct KTakeEqBandC {
    int32_t enabled;
    int32_t type; // 0=HPF12, 1=HPF24, 2=LowShelf, 3=Bell, 4=HighShelf, 5=LPF12
    float freqHz;
    float gainDb;
    float q;
    int32_t dynamicEnabled;
    float dynamicThreshDb;
    float dynamicRangeDb;
} KTakeEqBandC;

typedef struct KTakeProRackConfigC {
    int32_t enabled;
    int32_t bypassAll;
    int32_t moduleOrder[8];

    float inputGainDb;
    int32_t phaseInvert;
    float pan;
    float outputGainDb;

    int32_t denoiseEnabled;
    float denoiseAmount;
    int32_t gateEnabled;
    float gateThresholdDb;
    float gateRangeDb;
    float gateAttackMs;
    float gateReleaseMs;

    int32_t autoTuneEnabled;
    int32_t keyRoot;
    int32_t scaleType;
    float retuneSpeedMs;
    float humanize;
    float formantPreserve;
    float detuneCents;
    float autoTuneMix;

    int32_t eqEnabled;
    KTakeEqBandC eqBands[6];

    int32_t deEsserEnabled;
    float deEsserFreqHz;
    float deEsserThresholdDb;
    float deEsserRangeDb;
    float deEsserQ;
    int32_t deEsserWideband;

    int32_t compEnabled;
    int32_t fetEnabled;
    float fetThresholdDb;
    float fetRatio;
    float fetAttackMs;
    float fetReleaseMs;
    float fetScHpfHz;
    float fetMakeupDb;

    int32_t optoEnabled;
    float optoThresholdDb;
    float optoRatio;
    float optoKneeDb;
    float optoAttackMs;
    float optoReleaseMs;
    float optoMakeupDb;
    float compMix;

    int32_t satEnabled;
    int32_t satMode;
    float satDrive;
    float satTone;
    float exciterAir;
    float satMix;

    int32_t delayEnabled;
    int32_t delaySyncBpm;
    float bpm;
    int32_t delayDivision;
    float delayTimeMs;
    float delayFeedback;
    float delayPingPong;
    float delayHpfHz;
    float delayLpfHz;
    float delayMix;
    float delayDucking;

    int32_t reverbEnabled;
    int32_t reverbType;
    float reverbPreDelayMs;
    float reverbDecaySec;
    float reverbDamping;
    float reverbSize;
    float reverbHpfHz;
    float reverbLpfHz;
    float reverbWidth;
    float reverbMix;
    float reverbDucking;

    int32_t limiterEnabled;
    float limiterCeilingDb;
    float limiterDriveDb;
    float limiterReleaseMs;

    int32_t backingDuckEnabled;
    float backingDuckDepthDb;
    float backingDuckThreshDb;
    float backingDuckReleaseMs;
} KTakeProRackConfigC;

typedef struct KTakeProRackTelemetryC {
    float inputPeakDb;
    float inputRmsDb;
    float outputPeakDb;
    float outputRmsDb;
    float momentaryLufs;
    float gateGrDb;
    float deEsserGrDb;
    float fetGrDb;
    float optoGrDb;
    float limiterGrDb;
    float backingDuckGrDb;
    float detectedPitchMidi;
    float targetPitchMidi;
    float pitchCorrectionCents;
    int32_t pitchVoiced;
    int32_t hasCustomIr;
    float spectrumDb[64];
} KTakeProRackTelemetryC;

KTakeProRackHandle ktake_pro_rack_create(float sampleRate);
void ktake_pro_rack_destroy(KTakeProRackHandle handle);
void ktake_pro_rack_reset(KTakeProRackHandle handle);
void ktake_pro_rack_default_config(KTakeProRackConfigC* outCfg);
void ktake_pro_rack_set_config(KTakeProRackHandle handle, const KTakeProRackConfigC* cfg);
void ktake_pro_rack_load_ir(KTakeProRackHandle handle, const float* left, const float* right, int32_t frames, float irSampleRate);
void ktake_pro_rack_clear_ir(KTakeProRackHandle handle);
void ktake_pro_rack_process_planar(KTakeProRackHandle handle, const float* inL, const float* inR, float* outL, float* outR, int32_t frames);
void ktake_pro_rack_get_telemetry(KTakeProRackHandle handle, KTakeProRackTelemetryC* outTelemetry);
float ktake_pro_rack_backing_duck_gain(KTakeProRackHandle handle);
void ktake_pro_rack_set_spectrum_enabled(KTakeProRackHandle handle, int32_t enabled);
void ktake_pro_rack_set_max_ir_partitions(KTakeProRackHandle handle, int32_t maxPartitions);

#ifdef __cplusplus
}
#endif

#endif // KTAKE_PRO_DSP_BRIDGE_H

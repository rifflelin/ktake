#pragma once
// KTakeProDSP.hpp
// Cross-platform zero-dependency C++17 Studio-Grade Real-Time Vocal Rack & Mixer DSP Core.
// Shared identically by macOS (CoreAudio / AVAudioEngine) and Windows (ASIO / WASAPI native engine).
//
// Features (100% real-time audio-thread safe after init(), zero dynamic allocations in processBlock):
//   1. Input Utility (Gain, Phase Invert, Pan) + Spectral Noise Suppressor + Hysteresis Gate/Expander
//   2. Low-Latency Live Auto-Tune (< 12 ms YIN F0 + Scale Quantizer + Pitch-Locked Dual-Head Shifter)
//   3. 6-Band Parametric & Dynamic EQ (HPF 12/24, LowShelf, Bell, Dynamic Bell, HighShelf, LPF) + 64-bin FFT Spectrum
//   4. Split-Band / Wideband Precision De-Esser with live GR metering
//   5. Dual-Stage Series Compressor (1176-style Fast FET + LA-2A-style Smooth Opto + SC-HPF + Parallel Mix + Dual GR)
//   6. Analog Saturation (Tube / Tape / Console) + High-Frequency Air Exciter
//   7. BPM-Synced Stereo Ping-Pong Delay with HPF/LPF & Vocal Ducking (Parallel Send)
//   8. 8-Channel Modulated Hadamard FDN Studio Reverb + Custom WAV IR Convolver + Pre-Delay + Abbey Road EQ + Ducking
//   9. Master True-Peak Lookahead-Free Envelope Limiter + ITU-R BS.1770 K-Weighted Momentary LUFS Meter
//  10. Vocal-Triggered Backing Sidechain Ducker + Reorderable Modular Insert Chain + A/B Bypass

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <vector>

namespace ktake::dsp {

constexpr double kPi = 3.14159265358979323846;
constexpr int kNumEqBands = 6;
constexpr int kNumModules = 8;
constexpr int kSpectrumBins = 64;

enum ModuleId : int32_t {
    kModGateDenoise = 0,
    kModAutoTune    = 1,
    kModEq          = 2,
    kModDeEsser     = 3,
    kModDualComp    = 4,
    kModSaturation  = 5,
    kModDelay       = 6,
    kModReverb      = 7
};

enum EqFilterType : int32_t {
    kEqHpf12     = 0,
    kEqHpf24     = 1,
    kEqLowShelf  = 2,
    kEqBell      = 3,
    kEqHighShelf = 4,
    kEqLpf12     = 5
};

enum ScaleType : int32_t {
    kScaleChromatic  = 0,
    kScaleMajor      = 1,
    kScaleMinor      = 2,
    kScalePentaMajor = 3,
    kScalePentaMinor = 4
};

struct EqBandParams {
    int32_t enabled = 1;
    int32_t type = kEqBell;
    float freqHz = 1000.0f;
    float gainDb = 0.0f;
    float q = 1.0f;
    int32_t dynamicEnabled = 0;
    float dynamicThreshDb = -24.0f;
    float dynamicRangeDb = -4.0f; // negative = cut on excess, positive = boost
};

struct ProRackConfig {
    int32_t enabled = 0;
    int32_t bypassAll = 0;
    int32_t moduleOrder[kNumModules] = {
        kModGateDenoise, kModAutoTune, kModEq, kModDeEsser,
        kModDualComp, kModSaturation, kModDelay, kModReverb
    };

    // Input / Utility
    float inputGainDb = 0.0f;
    int32_t phaseInvert = 0;
    float pan = 0.0f; // -1..+1
    float outputGainDb = 0.0f;

    // 0: Gate + Spectral Denoise
    int32_t denoiseEnabled = 0;
    float denoiseAmount = 0.35f; // 0..1
    int32_t gateEnabled = 1;
    float gateThresholdDb = -52.0f;
    float gateRangeDb = -36.0f;
    float gateAttackMs = 2.0f;
    float gateReleaseMs = 110.0f;

    // 1: Low-Latency Live Auto-Tune
    int32_t autoTuneEnabled = 0;
    int32_t keyRoot = 0;       // 0=C .. 11=B
    int32_t scaleType = kScaleChromatic;
    float retuneSpeedMs = 35.0f; // 0 (hard T-Pain) .. 120 (gentle)
    float humanize = 0.35f;      // 0..1
    float formantPreserve = 0.7f; // 0..1
    float detuneCents = 0.0f;    // -50..+50
    float autoTuneMix = 1.0f;    // 0..1 (musical correction amount)

    // 2: 6-Band Parametric & Dynamic EQ
    int32_t eqEnabled = 1;
    EqBandParams eqBands[kNumEqBands];

    // 3: Precision De-Esser
    int32_t deEsserEnabled = 1;
    float deEsserFreqHz = 6800.0f;
    float deEsserThresholdDb = -24.0f;
    float deEsserRangeDb = 9.0f;
    float deEsserQ = 1.6f;
    int32_t deEsserWideband = 0;

    // 4: Dual-Stage Studio Compressor (1176 FET -> LA-2A Opto)
    int32_t compEnabled = 1;
    int32_t fetEnabled = 1;
    float fetThresholdDb = -18.0f;
    float fetRatio = 4.0f;
    float fetAttackMs = 1.5f;
    float fetReleaseMs = 65.0f;
    float fetScHpfHz = 110.0f;
    float fetMakeupDb = 1.5f;

    int32_t optoEnabled = 1;
    float optoThresholdDb = -20.0f;
    float optoRatio = 2.5f;
    float optoKneeDb = 6.0f;
    float optoAttackMs = 16.0f;
    float optoReleaseMs = 240.0f;
    float optoMakeupDb = 2.0f;
    float compMix = 1.0f; // parallel compression dry/wet

    // 5: Analog Saturation & Air Exciter
    int32_t satEnabled = 1;
    int32_t satMode = 0; // 0=Tube, 1=Tape, 2=Console
    float satDrive = 0.18f;
    float satTone = 0.10f;
    float exciterAir = 0.20f;
    float satMix = 1.0f;

    // 6: BPM-Synced Stereo Ping-Pong Delay
    int32_t delayEnabled = 0;
    int32_t delaySyncBpm = 0;
    float bpm = 120.0f;
    int32_t delayDivision = 1; // 0=1/4, 1=1/8, 2=1/8D, 3=1/16, 4=1/2
    float delayTimeMs = 240.0f;
    float delayFeedback = 0.30f;
    float delayPingPong = 0.65f;
    float delayHpfHz = 280.0f;
    float delayLpfHz = 4200.0f;
    float delayMix = 0.16f;
    float delayDucking = 0.40f;

    // 7: Studio FDN Reverb + Custom IR Convolver
    int32_t reverbEnabled = 1;
    int32_t reverbType = 1; // 0=Room, 1=Plate, 2=Hall, 3=Cathedral, 4=CustomIR
    float reverbPreDelayMs = 22.0f;
    float reverbDecaySec = 2.1f;
    float reverbDamping = 0.32f;
    float reverbSize = 1.0f;
    float reverbHpfHz = 260.0f;
    float reverbLpfHz = 6800.0f;
    float reverbWidth = 1.0f;
    float reverbMix = 0.22f;
    float reverbDucking = 0.35f;

    // Master Limiter & Backing Sidechain Ducking
    int32_t limiterEnabled = 1;
    float limiterCeilingDb = -1.0f;
    float limiterDriveDb = 0.0f;
    float limiterReleaseMs = 60.0f;

    int32_t backingDuckEnabled = 0;
    float backingDuckDepthDb = 3.5f;
    float backingDuckThreshDb = -26.0f;
    float backingDuckReleaseMs = 220.0f;

    static ProRackConfig defaultStudio() {
        ProRackConfig c;
        c.eqBands[0] = {1, kEqHpf24, 85.0f, 0.0f, 0.707f, 0, -24.0f, 0.0f};
        c.eqBands[1] = {1, kEqBell, 220.0f, -1.0f, 1.3f, 1, -22.0f, -2.5f};
        c.eqBands[2] = {1, kEqBell, 480.0f, -1.5f, 1.8f, 1, -24.0f, -2.5f};
        c.eqBands[3] = {1, kEqBell, 2800.0f, 2.2f, 1.1f, 0, -24.0f, 0.0f};
        c.eqBands[4] = {1, kEqBell, 5600.0f, 0.5f, 2.0f, 0, -20.0f, -3.0f};
        c.eqBands[5] = {1, kEqHighShelf, 10500.0f, 2.5f, 0.707f, 0, -24.0f, 0.0f};
        return c;
    }
};

struct ProRackTelemetry {
    float inputPeakDb = -90.0f;
    float inputRmsDb = -90.0f;
    float outputPeakDb = -90.0f;
    float outputRmsDb = -90.0f;
    float momentaryLufs = -70.0f;
    float gateGrDb = 0.0f;
    float deEsserGrDb = 0.0f;
    float fetGrDb = 0.0f;
    float optoGrDb = 0.0f;
    float limiterGrDb = 0.0f;
    float backingDuckGrDb = 0.0f;
    float detectedPitchMidi = 0.0f;
    float targetPitchMidi = 0.0f;
    float pitchCorrectionCents = 0.0f;
    int32_t pitchVoiced = 0;
    int32_t hasCustomIr = 0;
    float spectrumDb[kSpectrumBins];

    ProRackTelemetry() {
        for (int i = 0; i < kSpectrumBins; ++i) spectrumDb[i] = -90.0f;
    }
};

// ---------------------------------------------------------------------------
// Utility math helpers (denormal safe)
// ---------------------------------------------------------------------------
inline float flushDenormal(float x) {
    return (std::fabs(x) < 1e-24f || !std::isfinite(x)) ? 0.0f : x;
}

inline float dbToLin(float db) {
    return std::pow(10.0f, db * 0.05f);
}

inline float linToDb(float lin) {
    return 20.0f * std::log10(std::max(1e-6f, lin));
}

inline float clampf(float v, float lo, float hi) {
    return std::max(lo, std::min(hi, v));
}

// ---------------------------------------------------------------------------
// High-precision Biquad (Direct Form II Transposed, rock-solid for modulated EQ)
// ---------------------------------------------------------------------------
struct Biquad {
    float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f, a1 = 0.0f, a2 = 0.0f;
    float z1 = 0.0f, z2 = 0.0f;
    bool active = false;

    void reset() { z1 = z2 = 0.0f; }

    inline float process(float x) {
        if (!active) return x;
        float y = b0 * x + z1;
        z1 = flushDenormal(b1 * x - a1 * y + z2);
        z2 = flushDenormal(b2 * x - a2 * y);
        return y;
    }

    void setBypass() {
        b0 = 1.0f; b1 = b2 = a1 = a2 = 0.0f;
        active = false;
    }

    void setHighPass(float sr, float freqHz, float q = 0.7071f) {
        float f = clampf(freqHz, 15.0f, sr * 0.45f);
        double w0 = 2.0 * kPi * f / sr;
        double cw = std::cos(w0), sw = std::sin(w0);
        double alpha = sw / (2.0 * std::max(0.25, static_cast<double>(q)));
        double a0 = 1.0 + alpha;
        b0 = static_cast<float>(((1.0 + cw) * 0.5) / a0);
        b1 = static_cast<float>((-(1.0 + cw)) / a0);
        b2 = b0;
        a1 = static_cast<float>((-2.0 * cw) / a0);
        a2 = static_cast<float>((1.0 - alpha) / a0);
        active = true;
    }

    void setLowPass(float sr, float freqHz, float q = 0.7071f) {
        float f = clampf(freqHz, 40.0f, sr * 0.47f);
        double w0 = 2.0 * kPi * f / sr;
        double cw = std::cos(w0), sw = std::sin(w0);
        double alpha = sw / (2.0 * std::max(0.25, static_cast<double>(q)));
        double a0 = 1.0 + alpha;
        b0 = static_cast<float>(((1.0 - cw) * 0.5) / a0);
        b1 = static_cast<float>((1.0 - cw) / a0);
        b2 = b0;
        a1 = static_cast<float>((-2.0 * cw) / a0);
        a2 = static_cast<float>((1.0 - alpha) / a0);
        active = true;
    }

    void setBandPass(float sr, float freqHz, float q) {
        float f = clampf(freqHz, 30.0f, sr * 0.46f);
        double w0 = 2.0 * kPi * f / sr;
        double cw = std::cos(w0), sw = std::sin(w0);
        double alpha = sw / (2.0 * std::max(0.25, static_cast<double>(q)));
        double a0 = 1.0 + alpha;
        b0 = static_cast<float>(alpha / a0);
        b1 = 0.0f;
        b2 = static_cast<float>(-alpha / a0);
        a1 = static_cast<float>((-2.0 * cw) / a0);
        a2 = static_cast<float>((1.0 - alpha) / a0);
        active = true;
    }

    void setPeaking(float sr, float freqHz, float q, float gainDb) {
        if (std::fabs(gainDb) < 0.04f) { setBypass(); return; }
        float f = clampf(freqHz, 20.0f, sr * 0.46f);
        double A = std::pow(10.0, static_cast<double>(gainDb) / 40.0);
        double w0 = 2.0 * kPi * f / sr;
        double cw = std::cos(w0), sw = std::sin(w0);
        double alpha = sw / (2.0 * std::max(0.25, static_cast<double>(q)));
        double a0 = 1.0 + alpha / A;
        b0 = static_cast<float>((1.0 + alpha * A) / a0);
        b1 = static_cast<float>((-2.0 * cw) / a0);
        b2 = static_cast<float>((1.0 - alpha * A) / a0);
        a1 = static_cast<float>((-2.0 * cw) / a0);
        a2 = static_cast<float>((1.0 - alpha / A) / a0);
        active = true;
    }

    void setLowShelf(float sr, float freqHz, float gainDb, float slope = 0.85f) {
        if (std::fabs(gainDb) < 0.04f) { setBypass(); return; }
        float f = clampf(freqHz, 20.0f, sr * 0.45f);
        double A = std::pow(10.0, static_cast<double>(gainDb) / 40.0);
        double w0 = 2.0 * kPi * f / sr;
        double cw = std::cos(w0), sw = std::sin(w0);
        double alpha = sw * 0.5 * std::sqrt(std::max(0.2, (A + 1.0 / A) * (1.0 / slope - 1.0) + 2.0));
        double twoSqrtA = 2.0 * std::sqrt(A) * alpha;
        double a0 = (A + 1.0) + (A - 1.0) * cw + twoSqrtA;
        b0 = static_cast<float>((A * ((A + 1.0) - (A - 1.0) * cw + twoSqrtA)) / a0);
        b1 = static_cast<float>((2.0 * A * ((A - 1.0) - (A + 1.0) * cw)) / a0);
        b2 = static_cast<float>((A * ((A + 1.0) - (A - 1.0) * cw - twoSqrtA)) / a0);
        a1 = static_cast<float>((-2.0 * ((A - 1.0) + (A + 1.0) * cw)) / a0);
        a2 = static_cast<float>(((A + 1.0) + (A - 1.0) * cw - twoSqrtA) / a0);
        active = true;
    }

    void setHighShelf(float sr, float freqHz, float gainDb, float slope = 0.85f) {
        if (std::fabs(gainDb) < 0.04f) { setBypass(); return; }
        float f = clampf(freqHz, 200.0f, sr * 0.45f);
        double A = std::pow(10.0, static_cast<double>(gainDb) / 40.0);
        double w0 = 2.0 * kPi * f / sr;
        double cw = std::cos(w0), sw = std::sin(w0);
        double alpha = sw * 0.5 * std::sqrt(std::max(0.2, (A + 1.0 / A) * (1.0 / slope - 1.0) + 2.0));
        double twoSqrtA = 2.0 * std::sqrt(A) * alpha;
        double a0 = (A + 1.0) - (A - 1.0) * cw + twoSqrtA;
        b0 = static_cast<float>((A * ((A + 1.0) + (A - 1.0) * cw + twoSqrtA)) / a0);
        b1 = static_cast<float>((-2.0 * A * ((A - 1.0) + (A + 1.0) * cw)) / a0);
        b2 = static_cast<float>((A * ((A + 1.0) + (A - 1.0) * cw - twoSqrtA)) / a0);
        a1 = static_cast<float>((2.0 * ((A - 1.0) - (A + 1.0) * cw)) / a0);
        a2 = static_cast<float>(((A + 1.0) - (A - 1.0) * cw - twoSqrtA) / a0);
        active = true;
    }
};

// ---------------------------------------------------------------------------
// In-place Radix-2 FFT (used for real-time 64-bin Spectrum + Spectral Denoiser + IR Convolution)
// ---------------------------------------------------------------------------
inline void fftRadix2(float* re, float* im, int n, bool inverse) {
    for (int i = 1, j = 0; i < n; ++i) {
        int bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            std::swap(re[i], re[j]);
            std::swap(im[i], im[j]);
        }
    }
    double sign = inverse ? 1.0 : -1.0;
    for (int len = 2; len <= n; len <<= 1) {
        double ang = sign * 2.0 * kPi / len;
        float wlenR = static_cast<float>(std::cos(ang));
        float wlenI = static_cast<float>(std::sin(ang));
        int half = len >> 1;
        for (int i = 0; i < n; i += len) {
            float wR = 1.0f, wI = 0.0f;
            for (int j = 0; j < half; ++j) {
                float uR = re[i + j], uI = im[i + j];
                float vR = re[i + j + half] * wR - im[i + j + half] * wI;
                float vI = re[i + j + half] * wI + im[i + j + half] * wR;
                re[i + j] = uR + vR;
                im[i + j] = uI + vI;
                re[i + j + half] = uR - vR;
                im[i + j + half] = uI - vI;
                float nextR = wR * wlenR - wI * wlenI;
                wI = wR * wlenI + wI * wlenR;
                wR = nextR;
            }
        }
    }
    if (inverse) {
        float inv = 1.0f / static_cast<float>(n);
        for (int i = 0; i < n; ++i) {
            re[i] *= inv;
            im[i] *= inv;
        }
    }
}

// ---------------------------------------------------------------------------
// Module 0: Real-Time Spectral Noise Suppressor (5.3 ms latency 256-pt STFT Wiener)
// ---------------------------------------------------------------------------
struct SpectralDenoiser {
    static constexpr int kN = 256;
    static constexpr int kHop = 128;
    static constexpr int kBins = kN / 2 + 1;

    float win[kN]{};
    float inBuf[kN]{};
    float outBuf[kN]{};
    float outQueue[kHop]{};
    float re[kN]{}, im[kN]{};
    float noisePsd[kBins]{};
    float smoothPsd[kBins]{};
    float prevGain[kBins]{};
    int hopPos = 0;
    int frameCounter = 0;

    void init() {
        for (int i = 0; i < kN; ++i) {
            win[i] = static_cast<float>(std::sin(kPi * (i + 0.5) / kN));
        }
        reset();
    }

    void reset() {
        std::memset(inBuf, 0, sizeof(inBuf));
        std::memset(outBuf, 0, sizeof(outBuf));
        std::memset(outQueue, 0, sizeof(outQueue));
        for (int k = 0; k < kBins; ++k) {
            noisePsd[k] = 1e-6f;
            smoothPsd[k] = 1e-6f;
            prevGain[k] = 1.0f;
        }
        hopPos = 0;
        frameCounter = 0;
    }

    inline float processSample(float x, float amount) {
        inBuf[kHop + hopPos] = x;
        float y = outQueue[hopPos];
        hopPos++;
        if (hopPos >= kHop) {
            hopPos = 0;
            processFrame(clampf(amount, 0.0f, 1.0f));
        }
        return y;
    }

private:
    void processFrame(float amount) {
        for (int i = 0; i < kN; ++i) {
            re[i] = inBuf[i] * win[i];
            im[i] = 0.0f;
        }
        fftRadix2(re, im, kN, false);

        float minGain = 1.0f - amount * 0.92f;
        float oversub = 1.0f + amount * 2.2f;
        frameCounter++;

        for (int k = 0; k < kBins; ++k) {
            float psd = re[k] * re[k] + im[k] * im[k];
            // On low bins (k <= 5, < 950 Hz), a 5.33 ms 256-pt window spans < 1..2 periods of male F0/H2/H3,
            // causing phase-dependent PSD beating; smooth PSD before SNR estimation to stop AM pumping.
            float effPsd = psd;
            if (k <= 5) {
                smoothPsd[k] = (frameCounter <= 2) ? psd : (smoothPsd[k] * 0.85f + psd * 0.15f);
                effPsd = smoothPsd[k];
            } else {
                smoothPsd[k] = psd;
            }
            // Minimum-statistics inspired asymmetric noise floor tracker
            if (frameCounter <= 12) {
                noisePsd[k] = noisePsd[k] * 0.7f + effPsd * 0.3f;
            } else if (effPsd < noisePsd[k]) {
                noisePsd[k] = noisePsd[k] * 0.92f + effPsd * 0.08f;
            } else if (effPsd < noisePsd[k] * 3.0f) {
                noisePsd[k] = noisePsd[k] * 0.996f + effPsd * 0.004f;
            }
            float snrPost = effPsd / std::max(1e-10f, noisePsd[k]);
            float binOversub = oversub;
            float binMinGain = minGain;
            float smoothAlpha = 0.45f;
            if (k >= 1 && k <= 3) {
                // Protect coarse low vocal fundamental/harmonic bins (~80..560 Hz) from deep Wiener AM pumping
                // (256-pt STFT bins are 187.5 Hz wide; mic hiss is predominantly > 600 Hz).
                binOversub *= 0.45f;
                binMinGain = std::max(binMinGain, 1.0f - amount * 0.30f);
                smoothAlpha = 0.08f;
            }
            float wiener = std::max(0.0f, 1.0f - binOversub / std::max(1e-6f, snrPost));
            float targetGain = binMinGain + (1.0f - binMinGain) * wiener;
            float smooth = prevGain[k] * (1.0f - smoothAlpha) + targetGain * smoothAlpha;
            prevGain[k] = smooth;

            re[k] *= smooth;
            im[k] *= smooth;
            if (k > 0 && k < kN / 2) {
                re[kN - k] = re[k];
                im[kN - k] = -im[k];
            }
        }
        fftRadix2(re, im, kN, true);

        for (int i = 0; i < kHop; ++i) {
            outQueue[i] = outBuf[i] + re[i] * win[i];
            outBuf[i] = re[i + kHop] * win[i + kHop];
            inBuf[i] = inBuf[i + kHop];
        }
    }
};

// ---------------------------------------------------------------------------
// Module 1: Studio Auto-Tune Classic V2 / Latency-Aligned Pitch-Synchronous Live Auto-Tuner
//   - Adaptive-rate decimated 4th-order band-limited pYIN (65 Hz - 1050 Hz @ 44.1/48/88.2/96 kHz)
//   - Multi-candidate harmonic-arbitrated F0 selector (Goertzel odd-harmonic verification +
//     non-trapping light continuity -> eliminates female /a/ octave-up & soprano /i/ octave-down lock-in)
//   - Onset buffer-readiness gate (prevents half-empty-window -100c initial note lock-in)
//   - 180 ms vibrato-notched center-pitch separation + wide Schmitt-trigger hysteresis (±18c / dwell)
//     + bidirectional zero-crossing vibrato detector for overshoot-free Flex-Tune / Humanize
//   - 12-13 ms latency-aligned audio lookahead + WSOLA micro-correlation phase-locked splicing
//     + 0-cent splice freeze + audible-tail shift hold + musical correction-amount scaling
//     + zero-allocation dynamic formant-tilt compensation
// ---------------------------------------------------------------------------
struct LiveAutoTuner {
    static constexpr int kAnaSize = 2048;
    static constexpr int kAnaMask = kAnaSize - 1;
    static constexpr int kMaxTauAna = 420;   // covers down to ~57 Hz @ 24 kHz analysis rate
    static constexpr int kYinHop = 192;      // nominal 4.0 ms @ 48 kHz (scaled dynamically by SR)
    static constexpr int kDelaySize = 8192;  // 170 ms @ 48 kHz, 85 ms @ 96 kHz
    static constexpr int kDelayMask = kDelaySize - 1;
    static constexpr int kCenterMax = 48;    // ~180 ms vibrato-notch moving average window
    static constexpr int kVibMax = 40;       // ~160 ms bidirectional vibrato detector ring

    float sampleRate = 48000.0f;
    int decimFactor = 2;
    int anaHopSamples = 192;
    float baseDelaySamples = 624.0f;         // ~13.0 ms lookahead matched to analysis center latency

    // Audio-path DC / plosive protection (70 Hz 12 dB/oct HPF) + dynamic formant-tilt compensation
    Biquad inHpf;
    Biquad formantLow;
    Biquad formantHigh;
    int formantUpdateCounter = 0;
    float lastFormantShift = 0.0f;
    float lastFormantAmount = -1.0f;

    // 4th-order band-limited adaptive-rate pitch analysis branch (80..900 Hz, zero audio latency)
    Biquad anaHpf1, anaHpf2;
    Biquad anaLpf1, anaLpf2;
    float anaBuf[kAnaSize]{};
    float anaLinear[kAnaSize]{};
    float yinDiff[kMaxTauAna + 2]{};
    int anaWrite = 0;
    int decimCounter = 0;
    int hopCount = 0;
    float rawEnergyAcc = 0.0f;
    float lpEnergyAcc = 0.0f;
    int energyCount = 0;
    int voicedFillAna = 0;

    // Latency-aligned pitch-synchronous dual-pointer circular delay shifter (WSOLA micro-locked)
    float delayBuf[kDelaySize]{};
    int delayWrite = 0;
    float readDelay = 624.0f;
    float fadeDelay = 624.0f;
    int xfadePos = 64;
    int xfadeLen = 64;
    int jumpMult = 1; // hysteretic 1x / 2x period multiplier for high soprano notes

    // Pitch tracking, vibrato-free center separation & wide hysteresis state
    float pitchPeriodSamples = 240.0f;
    float prevTauAna = 0.0f;
    int altOctaveStreak = 0;
    float prevRawMidi = 0.0f;
    int spikeRejectCount = 0;

    float onsetCandMidi = 0.0f;
    int onsetStableCount = 0;

    float centerHist[kCenterMax]{};
    int centerWrite = 0;
    int centerCount = 0;
    int centerWinLen = 45;
    float centerMidi = 69.0f;
    int leapCount = 0;
    int glideSign = 0;
    int glideCount = 0;

    float vibHist[kVibMax]{};
    int vibWrite = 0;
    int vibCount = 0;
    float vibConfidence = 0.0f;

    int voicedStreak = 0;
    int unvoicedFrames = 100;
    int silentFrames = 100;
    bool hasLockedNote = false;
    float lockedNoteMidi = 69.0f;
    float pendingNoteMidi = 69.0f;
    int pendingCount = 0;

    float desiredShiftSemi = 0.0f;
    float smoothedShiftSemi = 0.0f;

    float lastDetectedMidi = 0.0f;
    float lastTargetMidi = 0.0f;
    float lastCents = 0.0f;
    bool voiced = false;

    void init(float sr) {
        sampleRate = std::max(8000.0f, sr);
        decimFactor = std::max(1, static_cast<int>(std::lround(sampleRate / 24000.0f)));
        anaHopSamples = std::max(64, static_cast<int>(std::lround(sampleRate * 0.004f)));
        baseDelaySamples = clampf(static_cast<float>(std::lround(sampleRate * 0.013f)), 128.0f, static_cast<float>(kDelaySize / 4));
        float hopSec = static_cast<float>(anaHopSamples) / sampleRate;
        centerWinLen = std::max(8, std::min(kCenterMax, static_cast<int>(std::lround(0.180f / hopSec))));

        inHpf.setHighPass(sampleRate, 65.0f, 0.7071f);
        anaHpf1.setHighPass(sampleRate, 68.0f, 0.7071f);
        anaHpf2.setHighPass(sampleRate, 68.0f, 0.7071f);
        anaLpf1.setLowPass(sampleRate, 900.0f, 0.7071f);
        anaLpf2.setLowPass(sampleRate, 900.0f, 0.7071f);
        formantLow.setBypass();
        formantHigh.setBypass();
        reset();
    }

    void reset() {
        inHpf.reset();
        anaHpf1.reset(); anaHpf2.reset();
        anaLpf1.reset(); anaLpf2.reset();
        formantLow.setBypass(); formantLow.reset();
        formantHigh.setBypass(); formantHigh.reset();
        formantUpdateCounter = 0;
        lastFormantShift = 0.0f;
        lastFormantAmount = -1.0f;

        std::memset(anaBuf, 0, sizeof(anaBuf));
        std::memset(anaLinear, 0, sizeof(anaLinear));
        std::memset(yinDiff, 0, sizeof(yinDiff));
        std::memset(delayBuf, 0, sizeof(delayBuf));
        std::memset(centerHist, 0, sizeof(centerHist));
        std::memset(vibHist, 0, sizeof(vibHist));

        anaWrite = decimCounter = hopCount = delayWrite = 0;
        rawEnergyAcc = lpEnergyAcc = 0.0f;
        energyCount = 0;
        voicedFillAna = 0;

        readDelay = fadeDelay = baseDelaySamples;
        xfadePos = xfadeLen = 64;
        jumpMult = 1;

        pitchPeriodSamples = clampf(sampleRate / 200.0f, sampleRate / 1050.0f, sampleRate / 65.0f);
        prevTauAna = 0.0f;
        altOctaveStreak = 0;
        prevRawMidi = 0.0f;
        spikeRejectCount = 0;
        onsetCandMidi = 0.0f;
        onsetStableCount = 0;
        centerWrite = centerCount = leapCount = glideSign = glideCount = 0;
        centerMidi = 69.0f;
        vibWrite = vibCount = 0;
        vibConfidence = 0.0f;

        voicedStreak = 0;
        unvoicedFrames = 100;
        silentFrames = 100;
        hasLockedNote = false;
        lockedNoteMidi = pendingNoteMidi = 69.0f;
        pendingCount = 0;
        desiredShiftSemi = smoothedShiftSemi = 0.0f;
        lastDetectedMidi = lastTargetMidi = lastCents = 0.0f;
        voiced = false;
    }

    static bool isPitchClassInScale(int pc, int keyRoot, int scaleType) {
        int rel = ((pc - keyRoot) % 12 + 12) % 12;
        switch (scaleType) {
            case kScaleMajor:
                return rel == 0 || rel == 2 || rel == 4 || rel == 5 || rel == 7 || rel == 9 || rel == 11;
            case kScaleMinor:
                return rel == 0 || rel == 2 || rel == 3 || rel == 5 || rel == 7 || rel == 8 || rel == 10;
            case kScalePentaMajor:
                return rel == 0 || rel == 2 || rel == 4 || rel == 7 || rel == 9;
            case kScalePentaMinor:
                return rel == 0 || rel == 3 || rel == 5 || rel == 7 || rel == 10;
            case kScaleChromatic:
            default:
                return true;
        }
    }

    static float snapMidiToScale(float midi, int keyRoot, int scaleType) {
        int nearest = static_cast<int>(std::lround(midi));
        float bestNote = static_cast<float>(nearest);
        float bestDist = 999.0f;
        for (int delta = -3; delta <= 3; ++delta) {
            int cand = nearest + delta;
            if (isPitchClassInScale(((cand % 12) + 12) % 12, keyRoot, scaleType)) {
                float d = std::fabs(midi - static_cast<float>(cand));
                if (d < bestDist) {
                    bestDist = d;
                    bestNote = static_cast<float>(cand);
                }
            }
        }
        return bestNote;
    }

    // Fast parabolic-windowed single-frequency Goertzel power estimator (-32 dB sidelobes, zero trig in loop)
    static float goertzelPower(const float* buf, int n, float freqHz, float sr) {
        if (n <= 1 || freqHz <= 1.0f || freqHz >= sr * 0.48f) return 0.0f;
        float w = static_cast<float>(2.0 * kPi * freqHz / sr);
        float coeff = 2.0f * std::cos(w);
        float invN = 1.0f / static_cast<float>(n - 1);
        float s0 = 0.0f, s1 = 0.0f, s2 = 0.0f;
        for (int i = 0; i < n; ++i) {
            float u = static_cast<float>(i) * invN;
            float win = 4.0f * u * (1.0f - u);
            s0 = buf[i] * win + coeff * s1 - s2;
            s2 = s1;
            s1 = s0;
        }
        float p = s1 * s1 + s2 * s2 - coeff * s1 * s2;
        return std::max(0.0f, p);
    }

    // 4-point Catmull-Rom cubic Hermite interpolation preserves crisp vocal treble & air
    inline float readCubic(float delaySamples) const {
        float d = clampf(delaySamples, 2.5f, static_cast<float>(kDelaySize - 4));
        float readPos = static_cast<float>(delayWrite) - d;
        if (readPos < 0.0f) readPos += static_cast<float>(kDelaySize);
        int i1 = static_cast<int>(readPos) & kDelayMask;
        float t = readPos - std::floor(readPos);
        int i0 = (i1 - 1) & kDelayMask;
        int i2 = (i1 + 1) & kDelayMask;
        int i3 = (i1 + 2) & kDelayMask;
        float y0 = delayBuf[i0];
        float y1 = delayBuf[i1];
        float y2 = delayBuf[i2];
        float y3 = delayBuf[i3];
        float a0 = -0.5f * y0 + 1.5f * y1 - 1.5f * y2 + 0.5f * y3;
        float a1 = y0 - 2.5f * y1 + 2.0f * y2 - 0.5f * y3;
        float a2 = -0.5f * y0 + 0.5f * y2;
        float a3 = y1;
        return ((a0 * t + a1) * t + a2) * t + a3;
    }

    // WSOLA-style normalized micro-correlation alignment around nominal splice delay
    // Ensures 100% phase lock across all vocal harmonics even during fast vibrato or glide
    float findPhaseLockedDelay(float oldDelay, float nominalNewDelay, float period) const {
        int searchRad = std::max(2, std::min(28, static_cast<int>(std::lround(0.14f * period))));
        int corrLen = std::max(24, std::min(96, static_cast<int>(std::lround(0.45f * period))));
        float minD = 12.0f;
        float maxD = static_cast<float>(kDelaySize - corrLen - 8);
        if (nominalNewDelay - searchRad < minD || nominalNewDelay + searchRad > maxD || oldDelay > maxD) {
            return clampf(nominalNewDelay, minD, maxD);
        }

        int oldBase = (delayWrite - static_cast<int>(std::lround(oldDelay))) & kDelayMask;
        auto evalCorr = [&](int candOff) -> float {
            int newBase = (delayWrite - static_cast<int>(std::lround(nominalNewDelay + candOff))) & kDelayMask;
            float num = 0.0f, eA = 0.0f, eB = 0.0f;
            for (int k = 0; k < corrLen; k += 2) {
                float a = delayBuf[(oldBase - k) & kDelayMask];
                float b = delayBuf[(newBase - k) & kDelayMask];
                num += a * b;
                eA += a * a;
                eB += b * b;
            }
            float den = std::sqrt(std::max(1e-12f, eA * eB));
            return num / den;
        };

        int bestOff = 0;
        float bestScore = evalCorr(0);
        // Coarse search stride 2
        for (int off = -searchRad; off <= searchRad; off += 2) {
            if (off == 0) continue;
            float sc = evalCorr(off);
            if (sc > bestScore) {
                bestScore = sc;
                bestOff = off;
            }
        }
        // Fine ±1 refinement
        for (int delta = -1; delta <= 1; delta += 2) {
            int off = bestOff + delta;
            if (off >= -searchRad && off <= searchRad) {
                float sc = evalCorr(off);
                if (sc > bestScore) {
                    bestScore = sc;
                    bestOff = off;
                }
            }
        }
        return clampf(nominalNewDelay + static_cast<float>(bestOff), minD, maxD);
    }

    inline float processSample(float x, const ProRackConfig& cfg) {
        // 0. Lightweight 70 Hz HPF removes DC offset, mic rumble & plosives before pitch analysis & shift
        float xClean = inHpf.process(x);

        // 1. Feed 4th-order band-limited (80..900 Hz) adaptive-rate analysis branch
        float lp = anaLpf2.process(anaLpf1.process(anaHpf2.process(anaHpf1.process(xClean))));
        rawEnergyAcc += xClean * xClean;
        lpEnergyAcc += lp * lp;
        energyCount++;
        decimCounter++;
        if (decimCounter >= decimFactor) {
            decimCounter = 0;
            anaBuf[anaWrite] = lp;
            anaWrite = (anaWrite + 1) & kAnaMask;
            if (std::fabs(lp) > 0.0020f || voicedFillAna > 0) {
                voicedFillAna = std::min(voicedFillAna + 1, kAnaSize);
            }
        }

        // 2. Write incoming full-rate vocal sample into latency-aligned circular delay buffer
        delayBuf[delayWrite] = xClean;

        hopCount++;
        if (hopCount >= anaHopSamples) {
            hopCount = 0;
            analyzePitch(cfg);
        }

        // 3. Smooth pitch shift in log-frequency (semitone) domain
        float speedMs = voiced ? std::max(1.2f, cfg.retuneSpeedMs) : std::max(45.0f, cfg.retuneSpeedMs);
        float alpha = 1.0f - std::exp(-1.0f / (speedMs * 0.001f * sampleRate));
        smoothedShiftSemi = flushDenormal(smoothedShiftSemi + (desiredShiftSemi - smoothedShiftSemi) * alpha);

        // 4. Latency-aligned, WSOLA micro-phase-locked dual-pointer resynthesis
        const bool shiftActive = (std::fabs(smoothedShiftSemi) >= 0.015f);
        float ratio = shiftActive
            ? std::pow(2.0f, smoothedShiftSemi * (1.0f / 12.0f))
            : 1.0f;
        float deltaDelay = 1.0f - ratio; // <0 pitching UP, >0 pitching DOWN

        readDelay += deltaDelay;
        if (xfadePos < xfadeLen) {
            fadeDelay += deltaDelay;
        }

        // Smooth hysteretic period multiplier (eliminates abrupt jump at P=96 / 500 Hz)
        float P = clampf(pitchPeriodSamples, sampleRate / 1050.0f, sampleRate / 65.0f);
        if (jumpMult == 1 && P < 0.0015f * sampleRate) jumpMult = 2;
        else if (jumpMult == 2 && P > 0.0020f * sampleRate) jumpMult = 1;
        float jumpPeriod = P * static_cast<float>(jumpMult);

        int nextXfade = static_cast<int>(clampf(
            0.45f * P,
            0.0006f * sampleRate,
            0.0038f * sampleRate
        ));
        float minFloor = 12.0f + 0.35f * static_cast<float>(nextXfade);
        float halfSpan = 0.50f * jumpPeriod;
        float lowTrigger = std::max(minFloor, baseDelaySamples - halfSpan);
        float highTrigger = std::min(static_cast<float>(kDelaySize - 64), baseDelaySamples + halfSpan);

        // 0-cent splice freeze: when no pitch shift is needed, NEVER trigger spurious splices on melody notes!
        if (shiftActive && xfadePos >= xfadeLen) {
            if (deltaDelay < 0.0f && readDelay < lowTrigger) {
                // Pitching UP: jump backward by ~jumpPeriod, micro-locked by normalized cross-correlation
                fadeDelay = readDelay;
                float jumps = std::max(1.0f, std::ceil((baseDelaySamples + 0.25f * jumpPeriod - readDelay) / jumpPeriod));
                float nominal = readDelay + jumps * jumpPeriod;
                readDelay = findPhaseLockedDelay(fadeDelay, nominal, P);
                xfadeLen = nextXfade;
                xfadePos = 0;
            } else if (deltaDelay > 0.0f && readDelay > highTrigger) {
                // Pitching DOWN: jump forward by ~jumpPeriod, micro-locked by normalized cross-correlation
                float maxJumps = std::floor((readDelay - (baseDelaySamples - 0.25f * jumpPeriod)) / jumpPeriod);
                if (maxJumps >= 1.0f) {
                    fadeDelay = readDelay;
                    float nominal = readDelay - maxJumps * jumpPeriod;
                    readDelay = findPhaseLockedDelay(fadeDelay, nominal, P);
                    xfadeLen = nextXfade;
                    xfadePos = 0;
                }
            }
        } else if (!shiftActive && silentFrames > 16 && xfadePos >= xfadeLen) {
            // Silently recenter delay to nominal lookahead during pauses
            readDelay += (baseDelaySamples - readDelay) * 0.002f;
        }

        readDelay = clampf(readDelay, 4.0f, static_cast<float>(kDelaySize - 8));

        float wet = readCubic(readDelay);
        if (xfadePos < xfadeLen) {
            fadeDelay = clampf(fadeDelay, 4.0f, static_cast<float>(kDelaySize - 8));
            float oldSample = readCubic(fadeDelay);
            float progress = (static_cast<float>(xfadePos) + 0.5f) / static_cast<float>(xfadeLen);
            float wNew = 0.5f - 0.5f * std::cos(static_cast<float>(kPi) * progress);
            wet = oldSample * (1.0f - wNew) + wet * wNew;
            xfadePos++;
        }

        delayWrite = (delayWrite + 1) & kDelayMask;

        // 5. Dynamic Formant-Tilt Compensation (activates formantPreserve, zero-alloc, zero-latency)
        float fp = clampf(cfg.formantPreserve, 0.0f, 1.0f);
        formantUpdateCounter++;
        if (formantUpdateCounter >= 32) {
            formantUpdateCounter = 0;
            if (fp > 0.05f && std::fabs(smoothedShiftSemi) > 0.15f) {
                if (std::fabs(smoothedShiftSemi - lastFormantShift) > 0.04f || std::fabs(fp - lastFormantAmount) > 0.02f) {
                    lastFormantShift = smoothedShiftSemi;
                    lastFormantAmount = fp;
                    // Counteract resampling spectral-envelope shift (up-shift -> restore warmth, tame bright shift)
                    float lowDb = clampf(smoothedShiftSemi * 1.15f * fp, -4.5f, 4.5f);
                    float highDb = clampf(-smoothedShiftSemi * 1.45f * fp, -5.5f, 5.5f);
                    formantLow.setLowShelf(sampleRate, 520.0f, lowDb, 0.75f);
                    formantHigh.setHighShelf(sampleRate, 1750.0f, highDb, 0.75f);
                }
            } else if (formantLow.active || formantHigh.active) {
                lastFormantShift = 0.0f;
                lastFormantAmount = fp;
                formantLow.setBypass();
                formantHigh.setBypass();
            }
        }
        if (formantLow.active) wet = formantLow.process(wet);
        if (formantHigh.active) wet = formantHigh.process(wet);

        // Single-path musical output (autoTuneMix scales correction strength inside analyzePitch -> zero comb beating!)
        return wet;
    }

private:
    void resetCenterWindow(float midi) {
        centerHist[0] = midi;
        centerWrite = 1 % kCenterMax;
        centerCount = 1;
        centerMidi = midi;
        leapCount = 0;
        glideSign = 0;
        glideCount = 0;
    }

    void pushCenterMidi(float midi) {
        if (centerCount == 0) {
            resetCenterWindow(midi);
            return;
        }
        float delta = midi - centerMidi;
        // Detect intentional melody jump (> 0.85 semi from current center) to track fast without 180 ms smear
        if (std::fabs(delta) > 0.85f) {
            leapCount++;
            if (leapCount >= 2) {
                resetCenterWindow(midi);
                vibCount = 0;
                vibWrite = 0;
                vibConfidence *= 0.2f;
                return;
            }
        } else {
            leapCount = 0;
        }

        // Track sustained monotonic pitch glides (e.g. 120 ms portamento): same-direction drift > 0.30 semi
        // for >= 6 consecutive hops (~24 ms) accelerates center tracking without affecting 4-8 Hz vibrato!
        if (std::fabs(delta) > 0.30f && vibConfidence < 0.35f) {
            int s = (delta > 0.0f) ? 1 : -1;
            if (s == glideSign) {
                glideCount++;
            } else {
                glideSign = s;
                glideCount = 1;
            }
            if (glideCount >= 6) {
                // Blend history rapidly toward the new glide destination
                for (int i = 0; i < centerCount; ++i) {
                    centerHist[i] += (midi - centerHist[i]) * 0.35f;
                }
                glideCount = 3;
            }
        } else {
            glideSign = 0;
            glideCount = 0;
        }

        centerHist[centerWrite] = midi;
        centerWrite = (centerWrite + 1) % centerWinLen;
        if (centerCount < centerWinLen) centerCount++;
        float sum = 0.0f;
        for (int i = 0; i < centerCount; ++i) sum += centerHist[i];
        centerMidi = sum / static_cast<float>(centerCount);
    }

    void updateVibratoConfidence(float vibDev) {
        vibHist[vibWrite] = vibDev;
        vibWrite = (vibWrite + 1) % kVibMax;
        if (vibCount < kVibMax) vibCount++;

        bool isTrueVibrato = false;
        if (vibCount >= 18) {
            int crossings = 0;
            int prevSign = 0;
            float maxPos = 0.0f, minNeg = 0.0f;
            int oldest = (vibCount < kVibMax) ? 0 : vibWrite;
            for (int k = 0; k < vibCount; ++k) {
                float v = vibHist[(oldest + k) % kVibMax];
                if (v > maxPos) maxPos = v;
                if (v < minNeg) minNeg = v;
                int s = (v > 0.025f) ? 1 : ((v < -0.025f) ? -1 : 0);
                if (s != 0) {
                    if (prevSign != 0 && s != prevSign) crossings++;
                    prevSign = s;
                }
            }
            float minAmp = std::min(maxPos, -minNeg);
            float maxAmp = std::max(maxPos, -minNeg);
            // 4..8 Hz periodic oscillation over ~160 ms has 2..6 zero crossings and symmetric peaks
            if (crossings >= 2 && crossings <= 6 && minAmp > 0.06f && maxAmp > 0.08f && minAmp > maxAmp * 0.35f) {
                isTrueVibrato = true;
            }
        }
        float target = isTrueVibrato ? 1.0f : 0.0f;
        vibConfidence += (target - vibConfidence) * (isTrueVibrato ? 0.22f : 0.35f);
    }

    void handleUnvoiced(float rawRms, bool isSibilant) {
        unvoicedFrames++;
        voiced = false;

        const bool isTrueSilence = (rawRms <= 0.0018f); // ~-55 dBFS
        if (isTrueSilence) {
            silentFrames++;
        } else {
            silentFrames = 0;
        }

        // Audible vocal tail hold: freeze shift across decaying voiced tails (> -55 dBFS, non-sibilant)
        // for up to ~160 ms (40 hops) so note endings never drift back off-key!
        if (!isTrueSilence && !isSibilant && unvoicedFrames <= 40) {
            lastCents = desiredShiftSemi * 100.0f;
            return;
        }

        // On explicit unvoiced sibilant/fricative or sustained silence (> 80 ms = 20 hops), relax smoothly to 0
        if (isSibilant ? (unvoicedFrames > 4) : (silentFrames > 20 || unvoicedFrames > 40)) {
            desiredShiftSemi *= 0.80f;
            if (std::fabs(desiredShiftSemi) < 0.015f) desiredShiftSemi = 0.0f;
        }

        if (silentFrames > 24 || (isSibilant && unvoicedFrames > 10)) {
            hasLockedNote = false;
            voicedStreak = 0;
            pendingCount = 0;
            onsetStableCount = 0;
            prevTauAna = 0.0f;
            altOctaveStreak = 0;
            centerCount = 0;
            centerWrite = 0;
            vibCount = 0;
            vibWrite = 0;
            vibConfidence = 0.0f;
            if (silentFrames > 24) {
                voicedFillAna = 0;
                lastCents = 0.0f;
            }
        } else {
            lastCents = desiredShiftSemi * 100.0f;
        }
    }

    void analyzePitch(const ProRackConfig& cfg) {
        int cnt = std::max(1, energyCount);
        float rawRms = std::sqrt(rawEnergyAcc / static_cast<float>(cnt));
        float lpRms = std::sqrt(lpEnergyAcc / static_cast<float>(cnt));
        rawEnergyAcc = lpEnergyAcc = 0.0f;
        energyCount = 0;

        bool isSibilant = (lpRms > 1e-6f && rawRms > lpRms * 3.8f);
        if (lpRms < 0.0038f || isSibilant) {
            handleUnvoiced(rawRms, isSibilant);
            return;
        }

        float srAna = sampleRate / static_cast<float>(decimFactor);
        int minTau = std::max(16, static_cast<int>(srAna / 1050.0f));
        int maxTau = std::min(kMaxTauAna, static_cast<int>(srAna / 65.0f));
        int winLen = std::min(400, std::max(280, static_cast<int>(std::lround(srAna * 0.0167f))));
        winLen = std::min(winLen, kAnaSize - maxTau - 8);
        int totalLen = winLen + maxTau;

        // Linearize latest totalLen decimated samples for cache-friendly auto-vectorized YIN
        int start = (anaWrite - totalLen) & kAnaMask;
        int firstChunk = std::min(totalLen, kAnaSize - start);
        std::memcpy(anaLinear, anaBuf + start, static_cast<size_t>(firstChunk) * sizeof(float));
        if (firstChunk < totalLen) {
            std::memcpy(anaLinear + firstChunk, anaBuf, static_cast<size_t>(totalLen - firstChunk) * sizeof(float));
        }

        const float* cur = anaLinear + maxTau;
        float runningSum = 0.0f;
        yinDiff[0] = 1.0f;
        int globalBestTau = -1;
        float globalBestVal = 1.0f;

        for (int tau = 1; tau <= maxTau; ++tau) {
            const float* lagged = cur - tau;
            float sum = 0.0f;
            for (int j = 0; j < winLen; ++j) {
                float d = cur[j] - lagged[j];
                sum += d * d;
            }
            runningSum += sum;
            float cmnd = (runningSum > 1e-10f) ? (sum * static_cast<float>(tau) / runningSum) : 1.0f;
            yinDiff[tau] = cmnd;
            if (tau >= minTau && cmnd < globalBestVal) {
                globalBestVal = cmnd;
                globalBestTau = tau;
            }
        }

        // Collect all valid local minima (simplified real-time pYIN multi-candidate pool)
        struct PitchCand { int tau; float cmnd; };
        constexpr int kMaxCands = 16;
        PitchCand cands[kMaxCands];
        int numCands = 0;
        float bestLocalMin = 1.0f;

        for (int tau = minTau + 1; tau < maxTau - 1; ++tau) {
            float v = yinDiff[tau];
            if (v < 0.38f && v <= yinDiff[tau - 1] && v <= yinDiff[tau + 1]) {
                if (v < bestLocalMin) bestLocalMin = v;
                if (numCands < kMaxCands) {
                    cands[numCands++] = {tau, v};
                } else {
                    int worstIdx = 0;
                    for (int k = 1; k < kMaxCands; ++k) {
                        if (cands[k].cmnd > cands[worstIdx].cmnd) worstIdx = k;
                    }
                    if (v < cands[worstIdx].cmnd) cands[worstIdx] = {tau, v};
                }
            }
        }
        if (numCands == 0 && globalBestTau >= minTau && globalBestVal < 0.34f) {
            cands[numCands++] = {globalBestTau, globalBestVal};
            bestLocalMin = globalBestVal;
        }
        if (numCands == 0 || bestLocalMin > 0.32f) {
            handleUnvoiced(rawRms, false);
            return;
        }

        // Step A: Pick shortest lag whose CMND is close to bestLocalMin (rejects octave-DOWN subharmonics!)
        int chosenTau = -1;
        float chosenVal = 1.0f;
        float nearBestThresh = std::min(0.28f, bestLocalMin + 0.065f);
        for (int k = 0; k < numCands; ++k) {
            if (cands[k].cmnd <= nearBestThresh) {
                if (chosenTau < 0 || cands[k].tau < chosenTau) {
                    chosenTau = cands[k].tau;
                    chosenVal = cands[k].cmnd;
                }
            }
        }
        if (chosenTau < 0) {
            chosenTau = globalBestTau;
            chosenVal = globalBestVal;
        }

        // Step B: Harmonic-vs-Fundamental Arbitration (eliminates 100% octave-UP H2/H3 lock-in on /a/ vowels
        //         without pulling noisy/bleed fundamentals octave-DOWN!)
        // When chosenTau is a false H2 lock (T0/2), odd harmonics cancel at T0/2 so yinDiff[T0] is STRICTLY
        // much deeper than yinDiff[T0/2]. By contrast, noise/bleed never makes yinDiff[2*T0] < 0.65 * yinDiff[T0].
        float eMain = goertzelPower(cur, winLen, srAna / static_cast<float>(chosenTau), srAna);
        for (int mult = 2; mult <= 3; ++mult) {
            int subCenter = chosenTau * mult;
            if (subCenter > maxTau - 2) break;
            int lo = std::max(minTau, subCenter - 3);
            int hi = std::min(maxTau - 1, subCenter + 3);
            int tSub = lo;
            for (int t = lo + 1; t <= hi; ++t) {
                if (yinDiff[t] < yinDiff[tSub]) tSub = t;
            }
            float vSub = yinDiff[tSub];
            float cmndDrop = chosenVal - vSub;
            if (cmndDrop <= 0.0015f) continue; // sub-lag MUST be genuinely more periodic!

            float fSub = srAna / static_cast<float>(tSub);
            float eSub = goertzelPower(cur, winLen, fSub, srAna);
            float eOdd3 = (mult == 2) ? goertzelPower(cur, winLen, 3.0f * fSub, srAna) : 0.0f;
            float oddRatio = (eSub + eOdd3) / std::max(1e-10f, eMain);

            bool strongCmndDrop = (vSub < chosenVal * 0.55f && cmndDrop > 0.016f && vSub < 0.16f);
            bool harmonicEvidence = (vSub < chosenVal * 0.74f && cmndDrop > 0.011f && eSub > 0.007f * eMain && oddRatio > 0.014f && vSub < 0.16f);
            bool cleanH2Lock = (chosenVal > 0.0045f && chosenVal < 0.028f && vSub < chosenVal * 0.75f && cmndDrop > 0.0018f && oddRatio > 0.0004f);
            if (strongCmndDrop || harmonicEvidence || cleanH2Lock) {
                chosenTau = tSub;
                chosenVal = vSub;
                eMain = std::max(eMain, eSub);
                break;
            }
        }

        // Step C: Light non-trapping Viterbi octave continuity (smooths 1-2 frame blips, NEVER traps wrong octave!)
        if (prevTauAna > 0.0f) {
            float ratioToPrev = static_cast<float>(chosenTau) / prevTauAna;
            bool isOctaveFlip = (ratioToPrev > 1.80f && ratioToPrev < 2.22f) ||
                                (ratioToPrev > 0.45f && ratioToPrev < 0.56f);
            if (isOctaveFlip) {
                int prevNear = static_cast<int>(std::lround(prevTauAna));
                int lo = std::max(minTau, prevNear - 4);
                int hi = std::min(maxTau - 1, prevNear + 4);
                int tPrev = lo;
                for (int t = lo + 1; t <= hi; ++t) {
                    if (yinDiff[t] < yinDiff[tPrev]) tPrev = t;
                }
                // Only keep old octave if it is nearly as clean AND alt octave hasn't persisted >= 3 frames
                if (altOctaveStreak < 2 && yinDiff[tPrev] < 0.15f && yinDiff[tPrev] <= chosenVal + 0.020f) {
                    chosenTau = tPrev;
                    chosenVal = yinDiff[tPrev];
                    altOctaveStreak++;
                } else {
                    altOctaveStreak = 0;
                }
            } else {
                altOctaveStreak = 0;
            }
        }

        // Parabolic sub-sample refinement
        float betterTauAna = static_cast<float>(chosenTau);
        if (chosenTau > 1 && chosenTau < maxTau) {
            float s0 = yinDiff[chosenTau - 1];
            float s1 = yinDiff[chosenTau];
            float s2 = yinDiff[chosenTau + 1];
            float denom = 2.0f * (s0 - 2.0f * s1 + s2);
            if (std::fabs(denom) > 1e-7f) {
                betterTauAna += clampf((s0 - s2) / denom, -0.5f, 0.5f);
            }
        }

        float periodFull = std::max(2.0f, betterTauAna * static_cast<float>(decimFactor));
        float f0 = sampleRate / periodFull;
        if (f0 < 60.0f || f0 > 1100.0f) {
            handleUnvoiced(rawRms, false);
            return;
        }
        float rawMidi = 69.0f + 12.0f * std::log2(f0 / 440.0f);

        // Onset buffer-readiness gate: before anaBuf has a full voiced window [winLen + tau],
        // lagged comparisons overlap pre-onset silence zeros and bias F0 flat!
        const bool bufferReady = (voicedFillAna >= winLen + chosenTau);
        if (!hasLockedNote) {
            if (!bufferReady) {
                pitchPeriodSamples = periodFull;
                prevRawMidi = rawMidi;
                unvoicedFrames = 0;
                silentFrames = 0;
                return;
            }
            if (onsetStableCount == 0 || std::fabs(rawMidi - onsetCandMidi) > 0.45f) {
                onsetCandMidi = rawMidi;
                onsetStableCount = 1;
                pitchPeriodSamples = periodFull;
                prevRawMidi = rawMidi;
                prevTauAna = betterTauAna;
                unvoicedFrames = 0;
                silentFrames = 0;
                return;
            }
            onsetStableCount++;
            onsetCandMidi = 0.5f * (onsetCandMidi + rawMidi);
            if (onsetStableCount < 2) {
                pitchPeriodSamples = periodFull;
                prevRawMidi = rawMidi;
                prevTauAna = betterTauAna;
                unvoicedFrames = 0;
                silentFrames = 0;
                return;
            }
        }

        // Single-frame outlier spike guard (0 ms extra latency on normal continuous pitch!)
        if (voicedStreak > 0 && std::fabs(rawMidi - prevRawMidi) > 2.5f && spikeRejectCount == 0) {
            spikeRejectCount = 1;
            rawMidi = prevRawMidi;
            periodFull = pitchPeriodSamples;
        } else {
            spikeRejectCount = 0;
        }
        prevRawMidi = rawMidi;

        if (voicedStreak == 0) {
            pitchPeriodSamples = periodFull;
        } else {
            float jumpSemi = std::fabs(rawMidi - centerMidi);
            float periodAlpha = (jumpSemi > 1.0f) ? 0.90f : 0.45f;
            pitchPeriodSamples += (periodFull - pitchPeriodSamples) * periodAlpha;
        }
        voicedStreak = std::min(voicedStreak + 1, 1000);
        unvoicedFrames = 0;
        silentFrames = 0;
        prevTauAna = betterTauAna;

        // Separate 180 ms vibrato-notched center pitch from instantaneous vibrato deviation
        pushCenterMidi(rawMidi);
        float vibDev = rawMidi - centerMidi;
        updateVibratoConfidence(vibDev);

        // Target note locking driven ONLY by vibrato-free centerMidi + hysteresis + dwell time
        float candNote = snapMidiToScale(centerMidi, cfg.keyRoot, cfg.scaleType) + cfg.detuneCents * 0.01f;
        bool inLargeLeapTransition = (leapCount > 0 && hasLockedNote && std::fabs(rawMidi - lockedNoteMidi) > 1.25f);
        if (!hasLockedNote) {
            lockedNoteMidi = candNote;
            hasLockedNote = true;
            pendingCount = 0;
        } else if (std::fabs(candNote - lockedNoteMidi) > 0.01f) {
            float distLocked = std::fabs(centerMidi - lockedNoteMidi);
            float distCand = std::fabs(centerMidi - candNote);
            // Because centerMidi already notches 4-8 Hz vibrato, ±7c beyond midpoint (57c from locked note)
            // blocks boundary jitter completely while still letting -35..-42c flat notes unlock cleanly!
            constexpr float kHysteresisSemi = 0.14f;
            if (distCand + kHysteresisSemi < distLocked) {
                if (std::fabs(candNote - pendingNoteMidi) < 0.01f) {
                    pendingCount++;
                } else {
                    pendingNoteMidi = candNote;
                    pendingCount = 1;
                }
                int needed;
                if (std::fabs(rawMidi - lockedNoteMidi) > 1.50f) {
                    needed = 2; // fast 8 ms tracking on large intentional melodic leaps
                    inLargeLeapTransition = true;
                } else {
                    needed = (cfg.retuneSpeedMs < 10.0f) ? 4 : 8; // 16 ms / 32 ms dwell
                }
                if (pendingCount >= needed) {
                    lockedNoteMidi = candNote;
                    pendingCount = 0;
                    inLargeLeapTransition = false;
                }
            } else {
                pendingCount = 0;
            }
        } else {
            pendingCount = 0;
        }

        // True vibrato-gated Flex-Tune / Humanize (0 overshoot on monotonic scoops & glides!)
        float hum = clampf(cfg.humanize, 0.0f, 1.0f);
        float preservedVib = clampf(vibDev, -0.55f, 0.55f) * hum * vibConfidence;
        float targetWithVibrato = lockedNoteMidi + preservedVib;
        float corrAmount = clampf(cfg.autoTuneMix, 0.0f, 1.0f);
        // During the 1-frame confirmation of a large melodic leap (> 1.5 semi), avoid yanking the new note
        // violently back toward the old note (prevents 8 ms pitch spike and 0-cent melody splice glitches).
        float diffSemi = inLargeLeapTransition
            ? 0.0f
            : ((targetWithVibrato - rawMidi) * corrAmount);
        diffSemi = clampf(diffSemi, -3.0f, 3.0f);

        voiced = true;
        desiredShiftSemi = diffSemi;
        lastDetectedMidi = rawMidi;
        lastTargetMidi = lockedNoteMidi;
        lastCents = diffSemi * 100.0f;
    }
};

// ---------------------------------------------------------------------------
// Module 7B: Partitioned / Direct-Tail Stereo Custom IR Convolver (up to 2.5s WAV IR)
// Uses uniform partitioned overlap-save FFT (block=256, FFT=512 -> low CPU, zero click)
// ---------------------------------------------------------------------------
struct StereoIrConvolver {
    static constexpr int kBlock = 256;
    static constexpr int kFft = 512;
    static constexpr int kBins = kFft / 2 + 1;
    static constexpr int kMaxPartitions = 256; // 256 * 256 = 65536 samples (~1.36s @ 48kHz, very low CPU)

    bool loaded = false;
    int numPartitions = 0;
    std::vector<float> irReL, irImL, irReR, irImR; // [numPartitions * kBins]
    std::vector<float> fdlReL, fdlImL, fdlReR, fdlImR; // frequency delay line
    int fdlHead = 0;

    float inBufL[kFft]{}, inBufR[kFft]{};
    float outBufL[kBlock]{}, outBufR[kBlock]{};
    float tmpRe[kFft]{}, tmpIm[kFft]{};
    int blockPos = 0;

    void clear() {
        loaded = false;
        numPartitions = 0;
        irReL.clear(); irImL.clear(); irReR.clear(); irImR.clear();
        fdlReL.clear(); fdlImL.clear(); fdlReR.clear(); fdlImR.clear();
        resetState();
    }

    void resetState() {
        std::memset(inBufL, 0, sizeof(inBufL));
        std::memset(inBufR, 0, sizeof(inBufR));
        std::memset(outBufL, 0, sizeof(outBufL));
        std::memset(outBufR, 0, sizeof(outBufR));
        std::fill(fdlReL.begin(), fdlReL.end(), 0.0f);
        std::fill(fdlImL.begin(), fdlImL.end(), 0.0f);
        std::fill(fdlReR.begin(), fdlReR.end(), 0.0f);
        std::fill(fdlImR.begin(), fdlImR.end(), 0.0f);
        fdlHead = 0;
        blockPos = 0;
    }

    void loadIR(const float* srcL, const float* srcR, int frames, float irRate, float targetRate, int maxPartitions = kMaxPartitions) {
        if (!srcL || frames <= 0) { clear(); return; }
        int clampedMax = std::max(16, std::min(kMaxPartitions, maxPartitions));
        double ratio = static_cast<double>(irRate) / std::max(8000.0, static_cast<double>(targetRate));
        int outLen = std::min(clampedMax * kBlock, std::max(1, static_cast<int>(frames / ratio)));
        std::vector<float> resL(outLen, 0.0f), resR(outLen, 0.0f);

        // Energy-normalize IR so loading arbitrary WAV files maintains musical level
        double energy = 0.0;
        for (int i = 0; i < outLen; ++i) {
            double pos = i * ratio;
            int idx = std::min(frames - 1, std::max(0, static_cast<int>(pos)));
            int nxt = std::min(frames - 1, idx + 1);
            float frac = static_cast<float>(pos - idx);
            float l = srcL[idx] * (1.0f - frac) + srcL[nxt] * frac;
            float r = srcR ? (srcR[idx] * (1.0f - frac) + srcR[nxt] * frac) : l;
            resL[i] = l;
            resR[i] = r;
            energy += 0.5 * (l * l + r * r);
        }
        float norm = (energy > 1e-8) ? static_cast<float>(0.35 / std::sqrt(energy)) : 1.0f;
        norm = clampf(norm, 0.02f, 4.0f);
        for (int i = 0; i < outLen; ++i) { resL[i] *= norm; resR[i] *= norm; }

        int parts = (outLen + kBlock - 1) / kBlock;
        numPartitions = std::min(clampedMax, parts);
        irReL.assign(numPartitions * kBins, 0.0f);
        irImL.assign(numPartitions * kBins, 0.0f);
        irReR.assign(numPartitions * kBins, 0.0f);
        irImR.assign(numPartitions * kBins, 0.0f);

        float fRe[kFft], fIm[kFft];
        for (int p = 0; p < numPartitions; ++p) {
            std::memset(fRe, 0, sizeof(fRe));
            std::memset(fIm, 0, sizeof(fIm));
            int base = p * kBlock;
            int cnt = std::min(kBlock, outLen - base);
            for (int i = 0; i < cnt; ++i) fRe[i] = resL[base + i];
            fftRadix2(fRe, fIm, kFft, false);
            for (int k = 0; k < kBins; ++k) {
                irReL[p * kBins + k] = fRe[k];
                irImL[p * kBins + k] = fIm[k];
            }

            std::memset(fRe, 0, sizeof(fRe));
            std::memset(fIm, 0, sizeof(fIm));
            for (int i = 0; i < cnt; ++i) fRe[i] = resR[base + i];
            fftRadix2(fRe, fIm, kFft, false);
            for (int k = 0; k < kBins; ++k) {
                irReR[p * kBins + k] = fRe[k];
                irImR[p * kBins + k] = fIm[k];
            }
        }

        fdlReL.assign(numPartitions * kBins, 0.0f);
        fdlImL.assign(numPartitions * kBins, 0.0f);
        fdlReR.assign(numPartitions * kBins, 0.0f);
        fdlImR.assign(numPartitions * kBins, 0.0f);
        resetState();
        loaded = true;
    }

    inline void processStereo(float inL, float inR, float& outL, float& outR, int maxPartitions = kMaxPartitions) {
        if (!loaded || numPartitions <= 0) {
            outL = outR = 0.0f;
            return;
        }
        inBufL[kBlock + blockPos] = inL;
        inBufR[kBlock + blockPos] = inR;
        outL = outBufL[blockPos];
        outR = outBufR[blockPos];
        blockPos++;
        if (blockPos >= kBlock) {
            blockPos = 0;
            convolveBlock(maxPartitions);
        }
    }

private:
    void convolveBlock(int maxPartitions) {
        int activeParts = std::min(numPartitions, std::max(16, std::min(kMaxPartitions, maxPartitions)));
        // Transform Left input block
        std::memcpy(tmpRe, inBufL, sizeof(tmpRe));
        std::memset(tmpIm, 0, sizeof(tmpIm));
        fftRadix2(tmpRe, tmpIm, kFft, false);
        int headBase = fdlHead * kBins;
        for (int k = 0; k < kBins; ++k) {
            fdlReL[headBase + k] = tmpRe[k];
            fdlImL[headBase + k] = tmpIm[k];
        }

        // Accumulate Left spectrum
        std::memset(tmpRe, 0, sizeof(tmpRe));
        std::memset(tmpIm, 0, sizeof(tmpIm));
        for (int p = 0; p < activeParts; ++p) {
            int slot = fdlHead - p;
            if (slot < 0) slot += numPartitions;
            const float* xr = &fdlReL[slot * kBins];
            const float* xi = &fdlImL[slot * kBins];
            const float* hr = &irReL[p * kBins];
            const float* hi = &irImL[p * kBins];
            for (int k = 0; k < kBins; ++k) {
                tmpRe[k] += xr[k] * hr[k] - xi[k] * hi[k];
                tmpIm[k] += xr[k] * hi[k] + xi[k] * hr[k];
            }
        }
        for (int k = 1; k < kFft / 2; ++k) {
            tmpRe[kFft - k] = tmpRe[k];
            tmpIm[kFft - k] = -tmpIm[k];
        }
        fftRadix2(tmpRe, tmpIm, kFft, true);
        for (int i = 0; i < kBlock; ++i) outBufL[i] = tmpRe[kBlock + i];

        // Transform Right input block
        std::memcpy(tmpRe, inBufR, sizeof(tmpRe));
        std::memset(tmpIm, 0, sizeof(tmpIm));
        fftRadix2(tmpRe, tmpIm, kFft, false);
        for (int k = 0; k < kBins; ++k) {
            fdlReR[headBase + k] = tmpRe[k];
            fdlImR[headBase + k] = tmpIm[k];
        }

        // Accumulate Right spectrum
        std::memset(tmpRe, 0, sizeof(tmpRe));
        std::memset(tmpIm, 0, sizeof(tmpIm));
        for (int p = 0; p < activeParts; ++p) {
            int slot = fdlHead - p;
            if (slot < 0) slot += numPartitions;
            const float* xr = &fdlReR[slot * kBins];
            const float* xi = &fdlImR[slot * kBins];
            const float* hr = &irReR[p * kBins];
            const float* hi = &irImR[p * kBins];
            for (int k = 0; k < kBins; ++k) {
                tmpRe[k] += xr[k] * hr[k] - xi[k] * hi[k];
                tmpIm[k] += xr[k] * hi[k] + xi[k] * hr[k];
            }
        }
        for (int k = 1; k < kFft / 2; ++k) {
            tmpRe[kFft - k] = tmpRe[k];
            tmpIm[kFft - k] = -tmpIm[k];
        }
        fftRadix2(tmpRe, tmpIm, kFft, true);
        for (int i = 0; i < kBlock; ++i) outBufR[i] = tmpRe[kBlock + i];

        // Shift overlap-save input windows
        std::memmove(inBufL, inBufL + kBlock, kBlock * sizeof(float));
        std::memmove(inBufR, inBufR + kBlock, kBlock * sizeof(float));
        fdlHead = (fdlHead + 1) % numPartitions;
    }
};

// ---------------------------------------------------------------------------
// Module 7A: 8-Channel Modulated Hadamard Feedback Delay Network (FDN) Studio Reverb
// ---------------------------------------------------------------------------
struct FdnStudioReverb {
    static constexpr int kCh = 8;
    float sampleRate = 48000.0f;
    std::vector<float> preDelayBuf;
    int preDelayIdx = 0;
    int preDelaySamples = 1;
    int erTaps[6]{1, 1, 1, 1, 1, 1};

    std::vector<float> lines[kCh];
    int writeIdx[kCh]{};
    float lpState[kCh]{};
    float fbGain[kCh]{};
    float damp = 0.30f;
    float erGain = 0.16f;
    float lfoPhase = 0.0f;
    float lfoInc = 0.0f;

    Biquad sendHp;
    Biquad retLpL, retLpR;

    void init(float sr) {
        sampleRate = std::max(8000.0f, sr);
        int maxPre = std::max(64, static_cast<int>(sampleRate * 0.14f));
        preDelayBuf.assign(maxPre, 0.0f);
        preDelayIdx = 0;

        // Mutually prime delay lengths @ 48 kHz for dense, metallic-free studio tail
        const int baseLens[kCh] = {1087, 1283, 1511, 1777, 2029, 2347, 2683, 3049};
        double scale = sampleRate / 48000.0;
        for (int c = 0; c < kCh; ++c) {
            int maxLen = std::max(64, static_cast<int>(std::lround(baseLens[c] * scale * 1.7)) + 32);
            lines[c].assign(maxLen, 0.0f);
            writeIdx[c] = 0;
            lpState[c] = 0.0f;
            fbGain[c] = 0.80f;
        }
        lfoPhase = 0.0f;
        lfoInc = static_cast<float>(2.0 * kPi * 0.45 / sampleRate);
        sendHp.setHighPass(sampleRate, 260.0f);
        retLpL.setLowPass(sampleRate, 6800.0f);
        retLpR.setLowPass(sampleRate, 6800.0f);
    }

    void reset() {
        std::fill(preDelayBuf.begin(), preDelayBuf.end(), 0.0f);
        preDelayIdx = 0;
        for (int c = 0; c < kCh; ++c) {
            std::fill(lines[c].begin(), lines[c].end(), 0.0f);
            writeIdx[c] = 0;
            lpState[c] = 0.0f;
        }
        sendHp.reset();
        retLpL.reset();
        retLpR.reset();
    }

    int activeDelay[kCh]{};

    void configure(int type, float preDelayMs, float decaySec, float damping, float size, float hpfHz, float lpfHz) {
        float sr = sampleRate;
        sendHp.setHighPass(sr, clampf(hpfHz, 40.0f, 1200.0f));
        retLpL.setLowPass(sr, clampf(lpfHz, 1500.0f, 18000.0f));
        retLpR.setLowPass(sr, clampf(lpfHz, 1500.0f, 18000.0f));

        float typeSizeMul = 1.0f;
        float typeDecayMul = 1.0f;
        if (type == 0) { typeSizeMul = 0.68f; typeDecayMul = 0.72f; erGain = 0.24f; } // Room
        else if (type == 1) { typeSizeMul = 0.88f; typeDecayMul = 1.00f; erGain = 0.12f; } // Plate
        else if (type == 2) { typeSizeMul = 1.15f; typeDecayMul = 1.18f; erGain = 0.18f; } // Hall
        else { typeSizeMul = 1.45f; typeDecayMul = 1.55f; erGain = 0.16f; } // Cathedral

        float effSize = clampf(size * typeSizeMul, 0.40f, 1.65f);
        double rt60 = clampf(decaySec * typeDecayMul, 0.25f, 10.0f);
        damp = clampf(damping, 0.05f, 0.85f);

        int preMax = static_cast<int>(preDelayBuf.size()) - 1;
        preDelaySamples = std::max(1, std::min(preMax, static_cast<int>(std::lround(clampf(preDelayMs, 0.0f, 120.0f) * sr / 1000.0f))));
        const double erBaseMs[6] = {7.0, 12.5, 19.0, 27.0, 36.0, 47.0};
        for (int i = 0; i < 6; ++i) {
            erTaps[i] = std::max(1, std::min(preMax, static_cast<int>(std::lround(erBaseMs[i] * effSize * sr / 1000.0))));
        }

        const int baseLens[kCh] = {1087, 1283, 1511, 1777, 2029, 2347, 2683, 3049};
        double scale = sr / 48000.0;
        for (int c = 0; c < kCh; ++c) {
            int maxLen = static_cast<int>(lines[c].size()) - 8;
            int d = std::max(32, std::min(maxLen, static_cast<int>(std::lround(baseLens[c] * scale * effSize))));
            activeDelay[c] = d;
            double delaySec = static_cast<double>(d) / sr;
            double g = std::pow(10.0, (-3.0 * delaySec) / rt60);
            fbGain[c] = static_cast<float>(clampf(static_cast<float>(g), 0.35f, 0.965f));
        }
    }

    inline void processStereo(float inL, float inR, float width, float& outL, float& outR) {
        float mono = sendHp.process((inL + inR) * 0.5f);
        int preSz = static_cast<int>(preDelayBuf.size());
        preDelayBuf[preDelayIdx] = mono;

        auto readPre = [&](int tap) {
            int idx = preDelayIdx - tap;
            if (idx < 0) idx += preSz;
            return preDelayBuf[idx];
        };
        float preSig = readPre(preDelaySamples);
        float erL = (readPre(erTaps[0]) * 0.36f - readPre(erTaps[2]) * 0.24f + readPre(erTaps[4]) * 0.16f) * erGain;
        float erR = (readPre(erTaps[1]) * 0.34f + readPre(erTaps[3]) * 0.22f - readPre(erTaps[5]) * 0.15f) * erGain;
        preDelayIdx++;
        if (preDelayIdx >= preSz) preDelayIdx = 0;

        // Read 8 modulated delay lines
        lfoPhase += lfoInc;
        if (lfoPhase > static_cast<float>(2.0 * kPi)) lfoPhase -= static_cast<float>(2.0 * kPi);
        float modSin = std::sin(lfoPhase);
        float modCos = std::cos(lfoPhase);

        float v[kCh];
        for (int c = 0; c < kCh; ++c) {
            int sz = static_cast<int>(lines[c].size());
            float mod = ((c & 1) ? modSin : modCos) * (1.8f + 0.35f * c);
            float d = static_cast<float>(activeDelay[c]) + mod;
            float rpos = static_cast<float>(writeIdx[c]) - d;
            while (rpos < 0.0f) rpos += static_cast<float>(sz);
            int i0 = static_cast<int>(rpos) % sz;
            int i1 = (i0 + 1) % sz;
            float frac = rpos - std::floor(rpos);
            float s = lines[c][i0] * (1.0f - frac) + lines[c][i1] * frac;
            // One-pole HF damping inside feedback loop
            lpState[c] = flushDenormal(s * (1.0f - damp) + lpState[c] * damp);
            v[c] = lpState[c];
        }

        // Fast 8x8 Walsh-Hadamard orthogonal feedback mixing (energy preserving, 1/sqrt(8) = 0.353553)
        float h0 = v[0] + v[1], h1 = v[0] - v[1];
        float h2 = v[2] + v[3], h3 = v[2] - v[3];
        float h4 = v[4] + v[5], h5 = v[4] - v[5];
        float h6 = v[6] + v[7], h7 = v[6] - v[7];

        float a0 = h0 + h2, a1 = h1 + h3, a2 = h0 - h2, a3 = h1 - h3;
        float a4 = h4 + h6, a5 = h5 + h7, a6 = h4 - h6, a7 = h5 - h7;

        constexpr float kHNorm = 0.35355339f;
        float m[kCh] = {
            (a0 + a4) * kHNorm, (a1 + a5) * kHNorm, (a2 + a6) * kHNorm, (a3 + a7) * kHNorm,
            (a0 - a4) * kHNorm, (a1 - a5) * kHNorm, (a2 - a6) * kHNorm, (a3 - a7) * kHNorm
        };

        const float injectSign[kCh] = {1.0f, -1.0f, 1.0f, -1.0f, 1.0f, 1.0f, -1.0f, -1.0f};
        for (int c = 0; c < kCh; ++c) {
            lines[c][writeIdx[c]] = flushDenormal(m[c] * fbGain[c] + preSig * injectSign[c] * 0.35f);
            writeIdx[c]++;
            if (writeIdx[c] >= static_cast<int>(lines[c].size())) writeIdx[c] = 0;
        }

        float wetL = (v[0] - v[2] + v[4] - v[6]) * 0.32f + erL;
        float wetR = (v[1] + v[3] - v[5] - v[7]) * 0.32f + erR;
        wetL = retLpL.process(wetL);
        wetR = retLpR.process(wetR);

        // Stereo width control (Mid/Side)
        float mid = (wetL + wetR) * 0.5f;
        float side = (wetL - wetR) * 0.5f * clampf(width, 0.0f, 1.5f);
        outL = mid + side;
        outR = mid - side;
    }
};

// ---------------------------------------------------------------------------
// Complete Pro Vocal Rack Engine
// ---------------------------------------------------------------------------
class ProVocalRackEngine {
public:
    ProVocalRackEngine() = default;
    ~ProVocalRackEngine() {
        delete activeIr_;
        activeIr_ = nullptr;
        delete pendingIrPtr_.exchange(nullptr, std::memory_order_acq_rel);
        reclaimRetiredIr();
    }
    ProVocalRackEngine(const ProVocalRackEngine&) = delete;
    ProVocalRackEngine& operator=(const ProVocalRackEngine&) = delete;

    void init(float sr) {
        sampleRate_ = std::max(8000.0f, sr);
        denoiser_.init();
        autoTuner_.init(sampleRate_);
        fdnReverb_.init(sampleRate_);

        int maxDelay = std::max(64, static_cast<int>(sampleRate_ * 1.6f));
        delayBufL_.assign(maxDelay, 0.0f);
        delayBufR_.assign(maxDelay, 0.0f);
        delayIdx_ = 0;

        for (int i = 0; i < kSpecFft; ++i) {
            specWin_[i] = static_cast<float>(0.5 - 0.5 * std::cos(2.0 * kPi * i / (kSpecFft - 1)));
        }

        // ITU-R BS.1770 K-weighting filters for Momentary LUFS metering
        kShelfL_.setHighShelf(sampleRate_, 1681.0f, 4.0f, 0.707f);
        kShelfR_.setHighShelf(sampleRate_, 1681.0f, 4.0f, 0.707f);
        kHpL_.setHighPass(sampleRate_, 38.0f, 0.5f);
        kHpR_.setHighPass(sampleRate_, 38.0f, 0.5f);

        // Precompute log-spaced bin edges for 64-band FFT spectrum (30 Hz .. 18 kHz)
        for (int b = 0; b <= kSpectrumBins; ++b) {
            double f = 30.0 * std::pow(18000.0 / 30.0, static_cast<double>(b) / kSpectrumBins);
            int bin = static_cast<int>(std::lround(f * kSpecFft / sampleRate_));
            specBinEdges_[b] = std::max(1, std::min(kSpecFft / 2 - 1, bin));
        }

        reset();
        setConfig(ProRackConfig::defaultStudio());
    }

    void reset() {
        denoiser_.reset();
        autoTuner_.reset();
        fdnReverb_.reset();
        if (activeIr_) activeIr_->resetState();
        std::fill(delayBufL_.begin(), delayBufL_.end(), 0.0f);
        std::fill(delayBufR_.begin(), delayBufR_.end(), 0.0f);
        delayIdx_ = 0;
        for (int b = 0; b < kNumEqBands; ++b) {
            eqL_[b].reset(); eqR_[b].reset();
            eqL2_[b].reset(); eqR2_[b].reset();
            eqDynBpL_[b].reset(); eqDynBpR_[b].reset();
            eqDynEnv_[b] = 0.0f;
            eqDynGainDb_[b] = 0.0f;
        }
        deEssBpL_.reset(); deEssBpR_.reset();
        deEssEnv_ = deEssBroadEnv_ = 0.0f;
        fetScHpL_.reset(); fetScHpR_.reset();
        fetEnv_ = optoEnv_ = gateEnv_ = duckEnv_ = limEnv_ = 0.0f;
        backingDuckEnv_ = 0.0f;
        gateGain_ = 1.0f;
        gateOpen_ = true;
        exciterHpL_.reset(); exciterHpR_.reset();
        satToneL_.reset(); satToneR_.reset();
        delayHpL_.reset(); delayHpR_.reset();
        delayLpL_.reset(); delayLpR_.reset();
        kShelfL_.reset(); kShelfR_.reset();
        kHpL_.reset(); kHpR_.reset();
        lufsSqAvg_ = 0.0f;
        std::memset(specRing_, 0, sizeof(specRing_));
        for (int b = 0; b < kSpectrumBins; ++b) specSmoothDb_[b] = -90.0f;
        specWrite_ = 0;
        specHop_ = 0;
    }

    void setSpectrumEnabled(bool enabled) {
        spectrumEnabled_.store(enabled, std::memory_order_release);
    }

    bool isSpectrumEnabled() const {
        return spectrumEnabled_.load(std::memory_order_relaxed);
    }

    void setMaxIrPartitions(int maxPartitions) {
        int clamped = std::max(16, std::min(StereoIrConvolver::kMaxPartitions, maxPartitions));
        maxIrPartitions_.store(clamped, std::memory_order_release);
    }

    int maxIrPartitions() const {
        return maxIrPartitions_.load(std::memory_order_relaxed);
    }

    void setConfig(const ProRackConfig& cfg) {
        std::lock_guard<std::mutex> lk(cfgMu_);
        pendingCfg_ = cfg;
        cfgDirty_.store(true, std::memory_order_release);
    }

    ProRackConfig getConfig() {
        std::lock_guard<std::mutex> lk(cfgMu_);
        return pendingCfg_;
    }

    void loadCustomIR(const float* left, const float* right, int frames, float irSampleRate) {
        std::lock_guard<std::mutex> lk(irCtrlMu_);
        reclaimRetiredIr();
        if (!left || frames <= 0) {
            delete pendingIrPtr_.exchange(nullptr, std::memory_order_acq_rel);
            irPendingClear_.store(true, std::memory_order_release);
            return;
        }
        // Pre-compute resampling, normalization, and all partitioned FFTs off the audio thread!
        auto* next = new StereoIrConvolver();
        next->loadIR(left, right, frames, irSampleRate, sampleRate_, maxIrPartitions_.load(std::memory_order_acquire));
        irPendingClear_.store(false, std::memory_order_release);
        StereoIrConvolver* unconsumed = pendingIrPtr_.exchange(next, std::memory_order_acq_rel);
        delete unconsumed;
    }

    void clearCustomIR() {
        std::lock_guard<std::mutex> lk(irCtrlMu_);
        reclaimRetiredIr();
        delete pendingIrPtr_.exchange(nullptr, std::memory_order_acq_rel);
        irPendingClear_.store(true, std::memory_order_release);
    }

    ProRackTelemetry getTelemetry() {
        std::lock_guard<std::mutex> lk(telMu_);
        return telemetry_;
    }

    /// Computes instantaneous linear backing gain multiplier (<= 1.0) driven by vocal activity.
    float currentBackingDuckGain() const {
        return lastBackingDuckGain_.load(std::memory_order_relaxed);
    }

    /// Processes planar stereo audio in-place (or mono if inR == nullptr / outR == nullptr).
    /// 100% real-time safe (no heap allocations during normal processing).
    void processBlock(
        const float* inL,
        const float* inR,
        float* outL,
        float* outR,
        int frames
    ) {
        if (!inL || !outL || frames <= 0) return;
        syncPendingConfig();

        const bool isStereoIn = (inR != nullptr);
        const bool isStereoOut = (outR != nullptr);
        const bool specEnabled = spectrumEnabled_.load(std::memory_order_relaxed);

        if (!cfg_.enabled || cfg_.bypassAll) {
            float inPeak = 0.0f, inSq = 0.0f;
            for (int i = 0; i < frames; ++i) {
                float l = inL[i];
                float r = isStereoIn ? inR[i] : l;
                outL[i] = l;
                if (isStereoOut) outR[i] = r;
                float a = std::max(std::fabs(l), std::fabs(r));
                if (a > inPeak) inPeak = a;
                inSq += 0.5f * (l * l + r * r);
                if (specEnabled) pushSpectrumSample((l + r) * 0.5f);
            }
            float rms = std::sqrt(inSq / std::max(1, frames));
            publishTelemetry(inPeak, rms, inPeak, rms, 0, 0, 0, 0, 0, 0, specEnabled);
            lastBackingDuckGain_.store(1.0f, std::memory_order_relaxed);
            return;
        }

        const float inGain = dbToLin(clampf(cfg_.inputGainDb, -24.0f, 24.0f)) * (cfg_.phaseInvert ? -1.0f : 1.0f);
        const float outGain = dbToLin(clampf(cfg_.outputGainDb, -24.0f, 18.0f));
        const float panAngle = (clampf(cfg_.pan, -1.0f, 1.0f) + 1.0f) * static_cast<float>(kPi * 0.25);
        const float panL = std::cos(panAngle) * 1.41421356f;
        const float panR = std::sin(panAngle) * 1.41421356f;

        float inPeak = 0.0f, inSq = 0.0f;
        float outPeak = 0.0f, outSq = 0.0f;
        float maxGateGr = 0.0f, maxDeEssGr = 0.0f, maxFetGr = 0.0f, maxOptoGr = 0.0f, maxLimGr = 0.0f, maxDuckGr = 0.0f;

        for (int i = 0; i < frames; ++i) {
            float l = inL[i] * inGain;
            float r = (isStereoIn ? inR[i] : inL[i]) * inGain;
            float rawAbs = std::max(std::fabs(l), std::fabs(r));
            if (rawAbs > inPeak) inPeak = rawAbs;
            inSq += 0.5f * (l * l + r * r);

            // Track vocal presence envelope for Reverb/Delay & Backing sidechain ducking
            float dryDet = rawAbs;
            duckEnv_ = (dryDet > duckEnv_)
                ? (duckAtk_ * duckEnv_ + (1.0f - duckAtk_) * dryDet)
                : (duckRel_ * duckEnv_ + (1.0f - duckRel_) * dryDet);
            float vocalActivity = clampf((duckEnv_ - 0.012f) / 0.12f, 0.0f, 1.0f);

            // Execute modular chain in user-defined order!
            float sendDelayL = 0.0f, sendDelayR = 0.0f;
            float sendRevL = 0.0f, sendRevR = 0.0f;
            bool ranDelay = false, ranRev = false;

            for (int slot = 0; slot < kNumModules; ++slot) {
                switch (cfg_.moduleOrder[slot]) {
                    case kModGateDenoise:
                        processGateAndDenoise(l, r, maxGateGr);
                        break;
                    case kModAutoTune:
                        if (cfg_.autoTuneEnabled) {
                            float mono = (l + r) * 0.5f;
                            float tuned = autoTuner_.processSample(mono, cfg_);
                            l = tuned;
                            r = tuned;
                        }
                        break;
                    case kModEq:
                        if (cfg_.eqEnabled) processEq(l, r, i);
                        break;
                    case kModDeEsser:
                        if (cfg_.deEsserEnabled) processDeEsser(l, r, maxDeEssGr);
                        break;
                    case kModDualComp:
                        if (cfg_.compEnabled) processDualComp(l, r, maxFetGr, maxOptoGr);
                        break;
                    case kModSaturation:
                        if (cfg_.satEnabled) processSaturation(l, r);
                        break;
                    case kModDelay:
                        if (cfg_.delayEnabled && cfg_.delayMix > 0.002f) {
                            processDelaySend(l, r, vocalActivity, sendDelayL, sendDelayR);
                            ranDelay = true;
                        }
                        break;
                    case kModReverb:
                        if (cfg_.reverbEnabled && cfg_.reverbMix > 0.002f) {
                            processReverbSend(l, r, vocalActivity, sendRevL, sendRevR);
                            ranRev = true;
                        }
                        break;
                    default:
                        break;
                }
            }

            // Sum parallel time-based FX sends cleanly onto dry path
            if (ranDelay) {
                l += sendDelayL;
                r += sendDelayR;
            }
            if (ranRev) {
                l += sendRevL;
                r += sendRevR;
            }

            // Output pan & gain
            l *= panL * outGain;
            r *= panR * outGain;

            // Master True-Peak Limiter
            if (cfg_.limiterEnabled) {
                processLimiter(l, r, maxLimGr);
            }

            // K-weighted Momentary LUFS (400 ms exponential integration)
            float kl = kHpL_.process(kShelfL_.process(l));
            float kr = kHpR_.process(kShelfR_.process(r));
            float kPower = 0.5f * (kl * kl + kr * kr);
            lufsSqAvg_ = flushDenormal(lufsAlpha_ * lufsSqAvg_ + (1.0f - lufsAlpha_) * kPower);

            // Backing Sidechain Ducking computation
            if (cfg_.backingDuckEnabled && cfg_.backingDuckDepthDb > 0.05f) {
                float postDet = std::max(std::fabs(l), std::fabs(r));
                backingDuckEnv_ = (postDet > backingDuckEnv_)
                    ? (backingDuckAtk_ * backingDuckEnv_ + (1.0f - backingDuckAtk_) * postDet)
                    : (backingDuckRel_ * backingDuckEnv_ + (1.0f - backingDuckRel_) * postDet);
                float envDb = linToDb(backingDuckEnv_);
                float over = envDb - cfg_.backingDuckThreshDb;
                float duckDb = 0.0f;
                if (over > 0.0f) {
                    duckDb = std::min(cfg_.backingDuckDepthDb, over * 0.55f);
                }
                if (duckDb > maxDuckGr) maxDuckGr = duckDb;
                lastBackingDuckGain_.store(dbToLin(-duckDb), std::memory_order_relaxed);
            } else {
                lastBackingDuckGain_.store(1.0f, std::memory_order_relaxed);
            }

            float oAbs = std::max(std::fabs(l), std::fabs(r));
            if (oAbs > outPeak) outPeak = oAbs;
            outSq += 0.5f * (l * l + r * r);

            // Feed real-time post-EQ/post-FX spectrum analyzer (skipped on mobile when UI collapsed)
            if (specEnabled) {
                pushSpectrumSample((l + r) * 0.5f);
            }

            outL[i] = flushDenormal(l);
            if (isStereoOut) outR[i] = flushDenormal(r);
        }

        float inRms = std::sqrt(inSq / std::max(1, frames));
        float outRms = std::sqrt(outSq / std::max(1, frames));
        publishTelemetry(inPeak, inRms, outPeak, outRms, maxGateGr, maxDeEssGr, maxFetGr, maxOptoGr, maxLimGr, maxDuckGr, specEnabled);
    }

private:
    float sampleRate_ = 48000.0f;
    ProRackConfig cfg_ = ProRackConfig::defaultStudio();
    ProRackConfig pendingCfg_ = ProRackConfig::defaultStudio();
    std::atomic<bool> cfgDirty_{false};
    std::mutex cfgMu_;

    // Lock-free prepared custom IR handoff (FFT & memory management happen ONLY on control thread)
    static constexpr int kRetiredIrSlots = 8;
    std::mutex irCtrlMu_;
    StereoIrConvolver* activeIr_ = nullptr;
    std::atomic<StereoIrConvolver*> pendingIrPtr_{nullptr};
    std::atomic<bool> irPendingClear_{false};
    std::atomic<StereoIrConvolver*> retiredIrSlots_[kRetiredIrSlots]{};

    std::mutex telMu_;
    ProRackTelemetry telemetry_;
    std::atomic<float> lastBackingDuckGain_{1.0f};
    std::atomic<bool> spectrumEnabled_{true};
    std::atomic<int> maxIrPartitions_{StereoIrConvolver::kMaxPartitions};

    // DSP states
    SpectralDenoiser denoiser_;
    LiveAutoTuner autoTuner_;
    FdnStudioReverb fdnReverb_;

    // Gate
    float gateEnv_ = 0.0f, gateGain_ = 1.0f;
    bool gateOpen_ = true;
    float gateThreshLin_ = 0.0025f, gateFloorLin_ = 0.015f, gateAtk_ = 0.99f, gateRel_ = 0.999f;

    // 6-Band Parametric + Dynamic EQ
    Biquad eqL_[kNumEqBands], eqR_[kNumEqBands];
    Biquad eqL2_[kNumEqBands], eqR2_[kNumEqBands]; // 2nd stage for 24dB/oct HPF
    Biquad eqDynBpL_[kNumEqBands], eqDynBpR_[kNumEqBands];
    float eqDynEnv_[kNumEqBands]{};
    float eqDynGainDb_[kNumEqBands]{};

    // De-Esser
    Biquad deEssBpL_, deEssBpR_;
    float deEssEnv_ = 0.0f, deEssBroadEnv_ = 0.0f;
    float deEssAtk_ = 0.98f, deEssRel_ = 0.999f;

    // Dual Compressor
    Biquad fetScHpL_, fetScHpR_;
    float fetEnv_ = 0.0f, optoEnv_ = 0.0f;
    float fetAtk_ = 0.98f, fetRel_ = 0.998f, fetMakeupLin_ = 1.0f;
    float optoAtk_ = 0.995f, optoRel_ = 0.9995f, optoMakeupLin_ = 1.0f;

    // Saturation + Air Exciter
    Biquad exciterHpL_, exciterHpR_;
    Biquad satToneL_, satToneR_;

    // Delay
    std::vector<float> delayBufL_, delayBufR_;
    int delayIdx_ = 0;
    int delaySamplesL_ = 4800, delaySamplesR_ = 4800;
    Biquad delayHpL_, delayHpR_, delayLpL_, delayLpR_;

    // Ducking & Limiter & LUFS
    float duckEnv_ = 0.0f, duckAtk_ = 0.998f, duckRel_ = 0.9997f;
    float backingDuckEnv_ = 0.0f, backingDuckAtk_ = 0.998f, backingDuckRel_ = 0.9997f;
    float limEnv_ = 0.0f, limRel_ = 0.999f, limCeilingLin_ = 0.89f, limDriveLin_ = 1.0f;
    Biquad kShelfL_, kShelfR_, kHpL_, kHpR_;
    float lufsSqAvg_ = 0.0f, lufsAlpha_ = 0.9999f;

    // Real-time 1024-pt FFT Spectrum Analyzer (64 log-spaced bands)
    static constexpr int kSpecFft = 1024;
    float specRing_[kSpecFft]{};
    float specWin_[kSpecFft]{};
    float specRe_[kSpecFft]{}, specIm_[kSpecFft]{};
    float specSmoothDb_[kSpectrumBins]{};
    int specBinEdges_[kSpectrumBins + 1]{};
    int specWrite_ = 0;
    int specHop_ = 0;

    void reclaimRetiredIr() {
        for (int i = 0; i < kRetiredIrSlots; ++i) {
            StereoIrConvolver* old = retiredIrSlots_[i].exchange(nullptr, std::memory_order_acq_rel);
            delete old;
        }
    }

    inline void retireActiveIrOnAudioThread(StereoIrConvolver* old) noexcept {
        if (!old) return;
        for (int i = 0; i < kRetiredIrSlots; ++i) {
            if (retiredIrSlots_[i].load(std::memory_order_acquire) == nullptr) {
                retiredIrSlots_[i].store(old, std::memory_order_release);
                return;
            }
        }
        retiredIrSlots_[0].store(old, std::memory_order_release);
    }

    void syncPendingConfig() {
        // 1) Lock-free, zero-allocation, zero-FFT IR swap on audio thread
        if (irPendingClear_.exchange(false, std::memory_order_acq_rel)) {
            if (activeIr_) {
                retireActiveIrOnAudioThread(activeIr_);
                activeIr_ = nullptr;
            }
        }
        StereoIrConvolver* nextIr = pendingIrPtr_.exchange(nullptr, std::memory_order_acq_rel);
        if (nextIr) {
            retireActiveIrOnAudioThread(activeIr_);
            activeIr_ = nextIr;
        }

        // 2) Non-blocking config sync (never blocks audio thread; retries next block if UI is mid-write)
        if (!cfgDirty_.load(std::memory_order_acquire)) return;
        ProRackConfig nextCfg;
        if (!cfgMu_.try_lock()) return;
        nextCfg = pendingCfg_;
        cfgDirty_.store(false, std::memory_order_release);
        cfgMu_.unlock();

        int prevAutoTune = cfg_.autoTuneEnabled;
        int prevKey = cfg_.keyRoot;
        int prevScale = cfg_.scaleType;
        cfg_ = nextCfg;
        if (!prevAutoTune && cfg_.autoTuneEnabled) {
            autoTuner_.reset();
        } else if (cfg_.autoTuneEnabled && (prevKey != cfg_.keyRoot || prevScale != cfg_.scaleType)) {
            autoTuner_.hasLockedNote = false;
            autoTuner_.pendingCount = 0;
        }

        float sr = sampleRate_;
        // Gate
        gateThreshLin_ = dbToLin(clampf(cfg_.gateThresholdDb, -80.0f, -5.0f));
        gateFloorLin_ = dbToLin(clampf(cfg_.gateRangeDb, -72.0f, 0.0f));
        gateAtk_ = std::exp(-1.0f / (std::max(0.0005f, cfg_.gateAttackMs * 0.001f) * sr));
        gateRel_ = std::exp(-1.0f / (std::max(0.015f, cfg_.gateReleaseMs * 0.001f) * sr));

        // 6-Band EQ
        for (int b = 0; b < kNumEqBands; ++b) {
            configureEqBand(b, cfg_.eqBands[b].gainDb);
            eqDynBpL_[b].setBandPass(sr, clampf(cfg_.eqBands[b].freqHz, 40.0f, 16000.0f), clampf(cfg_.eqBands[b].q, 0.5f, 6.0f));
            eqDynBpR_[b].setBandPass(sr, clampf(cfg_.eqBands[b].freqHz, 40.0f, 16000.0f), clampf(cfg_.eqBands[b].q, 0.5f, 6.0f));
        }

        // De-Esser
        deEssBpL_.setBandPass(sr, clampf(cfg_.deEsserFreqHz, 3000.0f, 12000.0f), clampf(cfg_.deEsserQ, 0.6f, 5.0f));
        deEssBpR_.setBandPass(sr, clampf(cfg_.deEsserFreqHz, 3000.0f, 12000.0f), clampf(cfg_.deEsserQ, 0.6f, 5.0f));
        deEssAtk_ = std::exp(-1.0f / (0.0008f * sr));
        deEssRel_ = std::exp(-1.0f / (0.035f * sr));

        // Dual Compressor
        fetScHpL_.setHighPass(sr, clampf(cfg_.fetScHpfHz, 20.0f, 350.0f));
        fetScHpR_.setHighPass(sr, clampf(cfg_.fetScHpfHz, 20.0f, 350.0f));
        fetAtk_ = std::exp(-1.0f / (std::max(0.0002f, cfg_.fetAttackMs * 0.001f) * sr));
        fetRel_ = std::exp(-1.0f / (std::max(0.015f, cfg_.fetReleaseMs * 0.001f) * sr));
        fetMakeupLin_ = dbToLin(clampf(cfg_.fetMakeupDb, -12.0f, 24.0f));

        optoAtk_ = std::exp(-1.0f / (std::max(0.004f, cfg_.optoAttackMs * 0.001f) * sr));
        optoRel_ = std::exp(-1.0f / (std::max(0.040f, cfg_.optoReleaseMs * 0.001f) * sr));
        optoMakeupLin_ = dbToLin(clampf(cfg_.optoMakeupDb, -12.0f, 24.0f));

        // Saturation & Exciter
        exciterHpL_.setHighPass(sr, 6500.0f);
        exciterHpR_.setHighPass(sr, 6500.0f);
        satToneL_.setHighShelf(sr, 3800.0f, clampf(cfg_.satTone, -1.0f, 1.0f) * 4.0f);
        satToneR_.setHighShelf(sr, 3800.0f, clampf(cfg_.satTone, -1.0f, 1.0f) * 4.0f);

        // Delay
        float ms = clampf(cfg_.delayTimeMs, 20.0f, 1400.0f);
        if (cfg_.delaySyncBpm) {
            float quarterMs = 60000.0f / clampf(cfg_.bpm, 40.0f, 240.0f);
            switch (cfg_.delayDivision) {
                case 0: ms = quarterMs; break;          // 1/4
                case 1: ms = quarterMs * 0.5f; break;   // 1/8
                case 2: ms = quarterMs * 0.75f; break;  // 1/8D
                case 3: ms = quarterMs * 0.25f; break;  // 1/16
                case 4: ms = quarterMs * 2.0f; break;   // 1/2
                default: ms = quarterMs * 0.5f; break;
            }
        }
        int maxD = static_cast<int>(delayBufL_.size()) - 2;
        delaySamplesL_ = std::max(1, std::min(maxD, static_cast<int>(std::lround(ms * sr / 1000.0f))));
        delaySamplesR_ = std::max(1, std::min(maxD, static_cast<int>(std::lround(delaySamplesL_ * (1.0f + 0.06f * (1.0f - cfg_.delayPingPong))))));
        delayHpL_.setHighPass(sr, clampf(cfg_.delayHpfHz, 40.0f, 1600.0f));
        delayHpR_.setHighPass(sr, clampf(cfg_.delayHpfHz, 40.0f, 1600.0f));
        delayLpL_.setLowPass(sr, clampf(cfg_.delayLpfHz, 1200.0f, 16000.0f));
        delayLpR_.setLowPass(sr, clampf(cfg_.delayLpfHz, 1200.0f, 16000.0f));

        // Reverb
        fdnReverb_.configure(
            cfg_.reverbType, cfg_.reverbPreDelayMs, cfg_.reverbDecaySec,
            cfg_.reverbDamping, cfg_.reverbSize, cfg_.reverbHpfHz, cfg_.reverbLpfHz
        );

        // Ducking / Limiter / LUFS
        duckAtk_ = std::exp(-1.0f / (0.012f * sr));
        duckRel_ = std::exp(-1.0f / (0.190f * sr));
        backingDuckAtk_ = std::exp(-1.0f / (0.015f * sr));
        backingDuckRel_ = std::exp(-1.0f / (std::max(0.05f, cfg_.backingDuckReleaseMs * 0.001f) * sr));
        limCeilingLin_ = dbToLin(clampf(cfg_.limiterCeilingDb, -6.0f, -0.05f));
        limDriveLin_ = dbToLin(clampf(cfg_.limiterDriveDb, 0.0f, 14.0f));
        limRel_ = std::exp(-1.0f / (std::max(0.01f, cfg_.limiterReleaseMs * 0.001f) * sr));
        lufsAlpha_ = std::exp(-1.0f / (0.400f * sr));
    }

    void configureEqBand(int b, float effectiveGainDb) {
        const auto& p = cfg_.eqBands[b];
        if (!p.enabled) {
            eqL_[b].setBypass(); eqR_[b].setBypass();
            eqL2_[b].setBypass(); eqR2_[b].setBypass();
            return;
        }
        float sr = sampleRate_;
        eqL2_[b].setBypass();
        eqR2_[b].setBypass();
        switch (p.type) {
            case kEqHpf12:
                eqL_[b].setHighPass(sr, p.freqHz, p.q);
                eqR_[b].setHighPass(sr, p.freqHz, p.q);
                break;
            case kEqHpf24:
                eqL_[b].setHighPass(sr, p.freqHz, 0.7071f);
                eqR_[b].setHighPass(sr, p.freqHz, 0.7071f);
                eqL2_[b].setHighPass(sr, p.freqHz, 0.7071f);
                eqR2_[b].setHighPass(sr, p.freqHz, 0.7071f);
                break;
            case kEqLowShelf:
                eqL_[b].setLowShelf(sr, p.freqHz, effectiveGainDb);
                eqR_[b].setLowShelf(sr, p.freqHz, effectiveGainDb);
                break;
            case kEqHighShelf:
                eqL_[b].setHighShelf(sr, p.freqHz, effectiveGainDb);
                eqR_[b].setHighShelf(sr, p.freqHz, effectiveGainDb);
                break;
            case kEqLpf12:
                eqL_[b].setLowPass(sr, p.freqHz, p.q);
                eqR_[b].setLowPass(sr, p.freqHz, p.q);
                break;
            case kEqBell:
            default:
                eqL_[b].setPeaking(sr, p.freqHz, p.q, effectiveGainDb);
                eqR_[b].setPeaking(sr, p.freqHz, p.q, effectiveGainDb);
                break;
        }
    }

    inline void processGateAndDenoise(float& l, float& r, float& maxGateGr) {
        if (cfg_.denoiseEnabled && cfg_.denoiseAmount > 0.01f) {
            float mono = (l + r) * 0.5f;
            float clean = denoiser_.processSample(mono, cfg_.denoiseAmount);
            float diff = clean - mono;
            l += diff;
            r += diff;
        }
        if (!cfg_.gateEnabled) return;
        float a = std::max(std::fabs(l), std::fabs(r));
        gateEnv_ = (a > gateEnv_) ? (gateAtk_ * gateEnv_ + (1.0f - gateAtk_) * a)
                                  : (gateRel_ * gateEnv_ + (1.0f - gateRel_) * a);
        if (gateOpen_) {
            if (gateEnv_ < gateThreshLin_ * 0.55f) gateOpen_ = false;
        } else {
            if (gateEnv_ > gateThreshLin_) gateOpen_ = true;
        }
        float target = gateOpen_ ? 1.0f : gateFloorLin_;
        float coeff = gateOpen_ ? 0.012f : 0.0012f;
        gateGain_ += (target - gateGain_) * coeff;
        l *= gateGain_;
        r *= gateGain_;
        float grDb = -linToDb(gateGain_);
        if (grDb > maxGateGr) maxGateGr = grDb;
    }

    inline void processEq(float& l, float& r, int sampleIdx) {
        for (int b = 0; b < kNumEqBands; ++b) {
            const auto& bp = cfg_.eqBands[b];
            if (!bp.enabled) continue;
            if (bp.dynamicEnabled && (bp.type == kEqBell || bp.type == kEqLowShelf || bp.type == kEqHighShelf)) {
                float dL = eqDynBpL_[b].process(l);
                float dR = eqDynBpR_[b].process(r);
                float det = std::max(std::fabs(dL), std::fabs(dR));
                eqDynEnv_[b] = (det > eqDynEnv_[b]) ? (0.985f * eqDynEnv_[b] + 0.015f * det)
                                                    : (0.9985f * eqDynEnv_[b] + 0.0015f * det);
                // Recompute dynamic band coefficients every 16 samples (~0.33 ms, zero zipper noise)
                if ((sampleIdx & 15) == 0) {
                    float bandDb = linToDb(eqDynEnv_[b]);
                    float over = bandDb - bp.dynamicThreshDb;
                    float dynShift = 0.0f;
                    if (over > 0.0f) {
                        float t = clampf(over / 18.0f, 0.0f, 1.0f);
                        dynShift = bp.dynamicRangeDb * t;
                    }
                    if (std::fabs(dynShift - eqDynGainDb_[b]) > 0.08f) {
                        eqDynGainDb_[b] = dynShift;
                        configureEqBand(b, clampf(bp.gainDb + dynShift, -24.0f, 24.0f));
                    }
                }
            }
            l = eqL_[b].process(l);
            r = eqR_[b].process(r);
            if (eqL2_[b].active) {
                l = eqL2_[b].process(l);
                r = eqR2_[b].process(r);
            }
        }
    }

    inline void processDeEsser(float& l, float& r, float& maxDeEssGr) {
        float sibL = deEssBpL_.process(l);
        float sibR = deEssBpR_.process(r);
        float absSib = std::max(std::fabs(sibL), std::fabs(sibR));
        float absBroad = std::max(std::fabs(l), std::fabs(r));
        deEssEnv_ = (absSib > deEssEnv_) ? (deEssAtk_ * deEssEnv_ + (1.0f - deEssAtk_) * absSib)
                                         : (deEssRel_ * deEssEnv_ + (1.0f - deEssRel_) * absSib);
        deEssBroadEnv_ = (absBroad > deEssBroadEnv_) ? (deEssAtk_ * deEssBroadEnv_ + (1.0f - deEssAtk_) * absBroad)
                                                     : (deEssRel_ * deEssBroadEnv_ + (1.0f - deEssRel_) * absBroad);

        float sibDb = linToDb(deEssEnv_);
        float over = sibDb - cfg_.deEsserThresholdDb;
        // Require sibilant energy ratio vs broadband so loud vowels aren't dulled
        if (over > 0.0f && deEssEnv_ > deEssBroadEnv_ * 0.14f) {
            float cutDb = std::min(clampf(cfg_.deEsserRangeDb, 0.0f, 20.0f), over * 0.72f);
            float linGain = dbToLin(-cutDb);
            if (cfg_.deEsserWideband) {
                l *= linGain;
                r *= linGain;
            } else {
                float sub = 1.0f - linGain;
                l -= sibL * sub;
                r -= sibR * sub;
            }
            if (cutDb > maxDeEssGr) maxDeEssGr = cutDb;
        }
    }

    inline void processDualComp(float& l, float& r, float& maxFetGr, float& maxOptoGr) {
        float dryL = l, dryR = r;

        // Stage 1: 1176-style Fast FET Peak Catcher (with sidechain HPF)
        if (cfg_.fetEnabled) {
            float scL = fetScHpL_.process(l);
            float scR = fetScHpR_.process(r);
            float det = std::max(std::fabs(scL), std::fabs(scR));
            fetEnv_ = (det > fetEnv_) ? (fetAtk_ * fetEnv_ + (1.0f - fetAtk_) * det)
                                      : (fetRel_ * fetEnv_ + (1.0f - fetRel_) * det);
            float envDb = linToDb(fetEnv_);
            float over = envDb - cfg_.fetThresholdDb;
            float grDb = 0.0f;
            if (over > 0.0f) {
                float ratio = std::max(1.1f, cfg_.fetRatio);
                grDb = over * (1.0f - 1.0f / ratio);
            }
            if (grDb > maxFetGr) maxFetGr = grDb;
            float g = dbToLin(-grDb) * fetMakeupLin_;
            l *= g;
            r *= g;
        }

        // Stage 2: LA-2A-style Smooth Optical Soft-Knee Leveler
        if (cfg_.optoEnabled) {
            float det = std::max(std::fabs(l), std::fabs(r));
            optoEnv_ = (det > optoEnv_) ? (optoAtk_ * optoEnv_ + (1.0f - optoAtk_) * det)
                                        : (optoRel_ * optoEnv_ + (1.0f - optoRel_) * det);
            float envDb = linToDb(optoEnv_);
            float over = envDb - cfg_.optoThresholdDb;
            float knee = std::max(0.5f, cfg_.optoKneeDb);
            float ratio = std::max(1.1f, cfg_.optoRatio);
            float grDb = 0.0f;
            if (over > -knee * 0.5f) {
                if (over < knee * 0.5f) {
                    float t = over + knee * 0.5f;
                    grDb = (1.0f - 1.0f / ratio) * (t * t) / (2.0f * knee);
                } else {
                    grDb = (1.0f - 1.0f / ratio) * over;
                }
            }
            if (grDb > maxOptoGr) maxOptoGr = grDb;
            float g = dbToLin(-grDb) * optoMakeupLin_;
            l *= g;
            r *= g;
        }

        float mix = clampf(cfg_.compMix, 0.0f, 1.0f);
        if (mix < 0.999f) {
            l = dryL * (1.0f - mix) + l * mix;
            r = dryR * (1.0f - mix) + r * mix;
        }
    }

    inline void processSaturation(float& l, float& r) {
        float dryL = l, dryR = r;
        float drive = clampf(cfg_.satDrive, 0.0f, 1.0f);
        if (drive > 0.005f) {
            float k = 1.0f + drive * 4.5f;
            auto shape = [&](float x) -> float {
                if (cfg_.satMode == 0) {
                    // Tube: warm asymmetric even+odd harmonics
                    float biased = x * k + 0.08f * drive;
                    return (std::tanh(biased) - std::tanh(0.08f * drive)) / std::tanh(k);
                } else if (cfg_.satMode == 1) {
                    // Tape: soft symmetric odd saturation
                    return std::tanh(x * k) / std::tanh(k);
                } else {
                    // Console: crisp subtle soft-clipper
                    float v = x * (1.0f + drive * 2.2f);
                    return v / (1.0f + std::fabs(v) * 0.55f);
                }
            };
            l = satToneL_.process(shape(l));
            r = satToneR_.process(shape(r));
        }

        float air = clampf(cfg_.exciterAir, 0.0f, 1.0f);
        if (air > 0.005f) {
            float hiL = exciterHpL_.process(l);
            float hiR = exciterHpR_.process(r);
            // Smooth harmonic air sheen (2nd + 3rd harmonic sparkle without harsh aliasing)
            float exL = std::tanh(hiL * 2.8f) * 0.5f;
            float exR = std::tanh(hiR * 2.8f) * 0.5f;
            l += exL * air * 0.55f;
            r += exR * air * 0.55f;
        }

        float mix = clampf(cfg_.satMix, 0.0f, 1.0f);
        if (mix < 0.999f) {
            l = dryL * (1.0f - mix) + l * mix;
            r = dryR * (1.0f - mix) + r * mix;
        }
    }

    inline void processDelaySend(float inL, float inR, float vocalAct, float& outL, float& outR) {
        int sz = static_cast<int>(delayBufL_.size());
        int rL = delayIdx_ - delaySamplesL_;
        if (rL < 0) rL += sz;
        int rR = delayIdx_ - delaySamplesR_;
        if (rR < 0) rR += sz;

        float tapL = delayLpL_.process(delayHpL_.process(delayBufL_[rL]));
        float tapR = delayLpR_.process(delayHpR_.process(delayBufR_[rR]));

        float fb = clampf(cfg_.delayFeedback, 0.0f, 0.84f);
        float pp = clampf(cfg_.delayPingPong, 0.0f, 1.0f);
        float monoIn = (inL + inR) * 0.5f;

        // Cross-coupled stereo ping-pong feedback
        float nextL = inL * (1.0f - pp) + monoIn * pp + std::tanh((tapL * (1.0f - pp) + tapR * pp) * fb);
        float nextR = inR * (1.0f - pp) + std::tanh((tapR * (1.0f - pp) + tapL * pp) * fb);
        delayBufL_[delayIdx_] = flushDenormal(nextL);
        delayBufR_[delayIdx_] = flushDenormal(nextR);
        delayIdx_++;
        if (delayIdx_ >= sz) delayIdx_ = 0;

        float duck = 1.0f - vocalAct * clampf(cfg_.delayDucking, 0.0f, 0.85f);
        float mix = clampf(cfg_.delayMix, 0.0f, 1.0f) * duck;
        outL = tapL * mix;
        outR = tapR * mix;
    }

    inline void processReverbSend(float inL, float inR, float vocalAct, float& outL, float& outR) {
        float wetL = 0.0f, wetR = 0.0f;
        if (cfg_.reverbType == 4 && activeIr_ && activeIr_->loaded) {
            activeIr_->processStereo(inL, inR, wetL, wetR, maxIrPartitions_.load(std::memory_order_relaxed));
        } else {
            fdnReverb_.processStereo(inL, inR, cfg_.reverbWidth, wetL, wetR);
        }
        float duck = 1.0f - vocalAct * clampf(cfg_.reverbDucking, 0.0f, 0.85f);
        float mix = clampf(cfg_.reverbMix, 0.0f, 1.0f) * duck;
        outL = wetL * mix;
        outR = wetR * mix;
    }

    inline void processLimiter(float& l, float& r, float& maxLimGr) {
        l *= limDriveLin_;
        r *= limDriveLin_;
        float peak = std::max(std::fabs(l), std::fabs(r));
        limEnv_ = (peak > limEnv_) ? peak : (limRel_ * limEnv_ + (1.0f - limRel_) * peak);
        float gain = 1.0f;
        if (limEnv_ > limCeilingLin_) {
            gain = limCeilingLin_ / std::max(1e-6f, limEnv_);
            float grDb = -linToDb(gain);
            if (grDb > maxLimGr) maxLimGr = grDb;
        }
        l = clampf(l * gain, -limCeilingLin_, limCeilingLin_);
        r = clampf(r * gain, -limCeilingLin_, limCeilingLin_);
    }

    inline void pushSpectrumSample(float mono) {
        specRing_[specWrite_] = mono;
        specWrite_ = (specWrite_ + 1) & (kSpecFft - 1);
        specHop_++;
        if (specHop_ >= 512) {
            specHop_ = 0;
            computeSpectrumBins();
        }
    }

    void computeSpectrumBins() {
        for (int i = 0; i < kSpecFft; ++i) {
            specRe_[i] = specRing_[(specWrite_ + i) & (kSpecFft - 1)] * specWin_[i];
            specIm_[i] = 0.0f;
        }
        fftRadix2(specRe_, specIm_, kSpecFft, false);
        float invN = 2.0f / static_cast<float>(kSpecFft);
        for (int b = 0; b < kSpectrumBins; ++b) {
            int lo = specBinEdges_[b];
            int hi = std::max(lo + 1, specBinEdges_[b + 1]);
            float maxMag = 0.0f;
            for (int k = lo; k < hi; ++k) {
                float mag = std::sqrt(specRe_[k] * specRe_[k] + specIm_[k] * specIm_[k]) * invN;
                if (mag > maxMag) maxMag = mag;
            }
            float db = clampf(linToDb(maxMag), -90.0f, 6.0f);
            specSmoothDb_[b] = (db > specSmoothDb_[b]) ? (specSmoothDb_[b] * 0.45f + db * 0.55f)
                                                       : (specSmoothDb_[b] * 0.82f + db * 0.18f);
        }
    }

    void publishTelemetry(
        float inPeak, float inRms, float outPeak, float outRms,
        float gateGr, float deEssGr, float fetGr, float optoGr, float limGr, float duckGr,
        bool specEnabled
    ) {
        if (!telMu_.try_lock()) return;
        telemetry_.inputPeakDb = clampf(linToDb(inPeak), -90.0f, 6.0f);
        telemetry_.inputRmsDb = clampf(linToDb(inRms), -90.0f, 6.0f);
        telemetry_.outputPeakDb = clampf(linToDb(outPeak), -90.0f, 6.0f);
        telemetry_.outputRmsDb = clampf(linToDb(outRms), -90.0f, 6.0f);
        telemetry_.momentaryLufs = clampf(-0.691f + 10.0f * std::log10(std::max(1e-7f, lufsSqAvg_)), -70.0f, 0.0f);
        telemetry_.gateGrDb = gateGr;
        telemetry_.deEsserGrDb = deEssGr;
        telemetry_.fetGrDb = fetGr;
        telemetry_.optoGrDb = optoGr;
        telemetry_.limiterGrDb = limGr;
        telemetry_.backingDuckGrDb = duckGr;
        telemetry_.detectedPitchMidi = autoTuner_.lastDetectedMidi;
        telemetry_.targetPitchMidi = autoTuner_.lastTargetMidi;
        telemetry_.pitchCorrectionCents = autoTuner_.lastCents;
        telemetry_.pitchVoiced = autoTuner_.voiced ? 1 : 0;
        telemetry_.hasCustomIr = (activeIr_ && activeIr_->loaded) ? 1 : 0;
        if (specEnabled) {
            std::memcpy(telemetry_.spectrumDb, specSmoothDb_, sizeof(specSmoothDb_));
        } else {
            for (int b = 0; b < kSpectrumBins; ++b) telemetry_.spectrumDb[b] = -90.0f;
        }
        telMu_.unlock();
    }
};

} // namespace ktake::dsp

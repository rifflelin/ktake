#include "KTakeStretchBridge.h"
#include "signalsmith-stretch.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <vector>

namespace {

struct StretchInstance {
    signalsmith::stretch::SignalsmithStretch<float> stretch;
    int channels = 2;
    float sampleRate = 44100.0f;
    std::atomic<float> targetSemitones{0.0f};
    float appliedSemitones = 0.0f;
    bool wasActive = false;

    // Scratch buffers for safe in-place processing and de-interleaving
    std::vector<float> tmpInL;
    std::vector<float> tmpInR;
    std::vector<float> tmpOutL;
    std::vector<float> tmpOutR;

    void ensureScratch(int frames) {
        if (static_cast<int>(tmpInL.size()) < frames) {
            tmpInL.resize(frames);
            tmpOutL.resize(frames);
            if (channels >= 2) {
                tmpInR.resize(frames);
                tmpOutR.resize(frames);
            }
        }
    }

    void syncPitchIfNeeded() {
        const float target = targetSemitones.load(std::memory_order_relaxed);
        if (std::fabs(target - appliedSemitones) > 1e-4f) {
            appliedSemitones = target;
            // Apply 8 kHz tonality limit so cymbals & percussion keep crisp timbre
            const float tonalityLimit = std::min(0.45f, 8000.0f / std::max(8000.0f, sampleRate));
            stretch.setTransposeSemitones(target, tonalityLimit);
        }
    }
};

} // namespace

extern "C" {

KTakeStretchHandle ktake_stretch_create(int channels, float sampleRate, int cheaper, int splitComputation) {
    auto* inst = new StretchInstance();
    inst->channels = std::max(1, std::min(2, channels));
    inst->sampleRate = std::max(8000.0f, sampleRate);
    if (cheaper) {
        inst->stretch.presetCheaper(inst->channels, inst->sampleRate, splitComputation != 0);
    } else {
        inst->stretch.presetDefault(inst->channels, inst->sampleRate, splitComputation != 0);
    }
    inst->stretch.setTransposeSemitones(0.0f, std::min(0.45f, 8000.0f / inst->sampleRate));
    inst->ensureScratch(4096);
    return static_cast<KTakeStretchHandle>(inst);
}

void ktake_stretch_destroy(KTakeStretchHandle handle) {
    delete static_cast<StretchInstance*>(handle);
}

void ktake_stretch_reset(KTakeStretchHandle handle) {
    if (!handle) return;
    auto* inst = static_cast<StretchInstance*>(handle);
    inst->stretch.reset();
    inst->wasActive = false;
}

void ktake_stretch_set_semitones(KTakeStretchHandle handle, float semitones) {
    if (!handle) return;
    auto* inst = static_cast<StretchInstance*>(handle);
    const float clamped = std::max(-12.0f, std::min(12.0f, semitones));
    inst->targetSemitones.store(clamped, std::memory_order_relaxed);
}

int ktake_stretch_total_latency(KTakeStretchHandle handle) {
    if (!handle) return 0;
    auto* inst = static_cast<StretchInstance*>(handle);
    return inst->stretch.inputLatency() + inst->stretch.outputLatency();
}

void ktake_stretch_process_planar(
    KTakeStretchHandle handle,
    const float* inL,
    const float* inR,
    float* outL,
    float* outR,
    int frames
) {
    if (!handle || !inL || !outL || frames <= 0) return;
    auto* inst = static_cast<StretchInstance*>(handle);
    const float target = inst->targetSemitones.load(std::memory_order_relaxed);

    if (std::fabs(target) < 0.005f) {
        if (inst->wasActive) {
            inst->stretch.reset();
            inst->appliedSemitones = 0.0f;
            inst->wasActive = false;
        }
        if (outL != inL) std::memcpy(outL, inL, sizeof(float) * static_cast<size_t>(frames));
        if (inst->channels >= 2 && inR && outR && outR != inR) {
            std::memcpy(outR, inR, sizeof(float) * static_cast<size_t>(frames));
        }
        return;
    }

    inst->syncPitchIfNeeded();
    inst->wasActive = true;
    inst->ensureScratch(frames);

    const float* srcL = inL;
    const float* srcR = (inst->channels >= 2 && inR) ? inR : inL;
    // Signalsmith Stretch requires input != output buffers; copy to scratch if aliased.
    if (outL == inL) {
        std::memcpy(inst->tmpInL.data(), inL, sizeof(float) * static_cast<size_t>(frames));
        srcL = inst->tmpInL.data();
    }
    if (inst->channels >= 2 && outR && outR == srcR) {
        std::memcpy(inst->tmpInR.data(), srcR, sizeof(float) * static_cast<size_t>(frames));
        srcR = inst->tmpInR.data();
    }

    if (inst->channels == 1) {
        const float* inPtrs[1] = {srcL};
        float* outPtrs[1] = {outL};
        inst->stretch.process(inPtrs, frames, outPtrs, frames);
    } else {
        const float* inPtrs[2] = {srcL, srcR};
        float* outPtrs[2] = {outL, outR ? outR : inst->tmpOutR.data()};
        inst->stretch.process(inPtrs, frames, outPtrs, frames);
    }
}

void ktake_stretch_process_interleaved(
    KTakeStretchHandle handle,
    const float* input,
    float* output,
    int frames,
    int channels
) {
    if (!handle || !input || !output || frames <= 0 || channels <= 0) return;
    auto* inst = static_cast<StretchInstance*>(handle);
    const float target = inst->targetSemitones.load(std::memory_order_relaxed);

    if (std::fabs(target) < 0.005f) {
        if (inst->wasActive) {
            inst->stretch.reset();
            inst->appliedSemitones = 0.0f;
            inst->wasActive = false;
        }
        if (output != input) {
            std::memcpy(output, input, sizeof(float) * static_cast<size_t>(frames) * static_cast<size_t>(channels));
        }
        return;
    }

    if (channels == 1) {
        ktake_stretch_process_planar(handle, input, nullptr, output, nullptr, frames);
        return;
    }

    inst->syncPitchIfNeeded();
    inst->wasActive = true;
    inst->ensureScratch(frames);
    float* iL = inst->tmpInL.data();
    float* iR = inst->tmpInR.data();
    float* oL = inst->tmpOutL.data();
    float* oR = inst->tmpOutR.data();
    for (int i = 0; i < frames; ++i) {
        iL[i] = input[i * channels];
        iR[i] = input[i * channels + 1];
    }
    const float* inPtrs[2] = {iL, iR};
    float* outPtrs[2] = {oL, oR};
    inst->stretch.process(inPtrs, frames, outPtrs, frames);
    for (int i = 0; i < frames; ++i) {
        output[i * channels] = oL[i];
        output[i * channels + 1] = oR[i];
        for (int c = 2; c < channels; ++c) {
            output[i * channels + c] = input[i * channels + c];
        }
    }
}

void ktake_stretch_shift_offline(
    const float* inL,
    const float* inR,
    float* outL,
    float* outR,
    int frames,
    int channels,
    float sampleRate,
    float semitones
) {
    if (!inL || !outL || frames <= 0) return;
    const int ch = std::max(1, std::min(2, channels));
    const float sr = std::max(8000.0f, sampleRate);
    if (std::fabs(semitones) < 0.005f || frames < 128) {
        if (outL != inL) std::memcpy(outL, inL, sizeof(float) * static_cast<size_t>(frames));
        if (ch >= 2 && inR && outR && outR != inR) {
            std::memcpy(outR, inR, sizeof(float) * static_cast<size_t>(frames));
        }
        return;
    }

    signalsmith::stretch::SignalsmithStretch<float> stretch;
    stretch.presetDefault(ch, sr, false);
    stretch.setTransposeSemitones(semitones, std::min(0.45f, 8000.0f / sr));

    const int inLat = stretch.inputLatency();
    const int outLat = stretch.outputLatency();

    // Seek first `inLat` samples so processing starts aligned with frame 0
    const int seekLen = std::min(inLat, frames);
    if (ch == 1) {
        const float* sp[1] = {inL};
        stretch.seek(sp, seekLen, 1.0);
    } else {
        const float* sp[2] = {inL, inR ? inR : inL};
        stretch.seek(sp, seekLen, 1.0);
    }

    // Feed remaining input samples + (inLat + outLat) zero tail; discard first outLat output samples
    const int blockSize = 4096;
    std::vector<float> blkInL(blockSize, 0.0f), blkInR(ch >= 2 ? blockSize : 1, 0.0f);
    std::vector<float> blkOutL(blockSize, 0.0f), blkOutR(ch >= 2 ? blockSize : 1, 0.0f);

    int readPos = seekLen;
    int skipOut = outLat;
    int writePos = 0;

    while (writePos < frames) {
        const int need = (frames - writePos) + skipOut;
        const int blk = std::min(blockSize, need);

        const int avail = std::max(0, std::min(blk, frames - readPos));
        if (avail > 0) {
            std::memcpy(blkInL.data(), inL + readPos, sizeof(float) * static_cast<size_t>(avail));
            if (ch >= 2) {
                std::memcpy(blkInR.data(), (inR ? inR : inL) + readPos, sizeof(float) * static_cast<size_t>(avail));
            }
        }
        if (avail < blk) {
            std::memset(blkInL.data() + avail, 0, sizeof(float) * static_cast<size_t>(blk - avail));
            if (ch >= 2) {
                std::memset(blkInR.data() + avail, 0, sizeof(float) * static_cast<size_t>(blk - avail));
            }
        }
        readPos += avail;

        if (ch == 1) {
            const float* ip[1] = {blkInL.data()};
            float* op[1] = {blkOutL.data()};
            stretch.process(ip, blk, op, blk);
        } else {
            const float* ip[2] = {blkInL.data(), blkInR.data()};
            float* op[2] = {blkOutL.data(), blkOutR.data()};
            stretch.process(ip, blk, op, blk);
        }

        const int drop = std::min(skipOut, blk);
        skipOut -= drop;
        const int copyCount = std::min(blk - drop, frames - writePos);
        if (copyCount > 0) {
            std::memcpy(outL + writePos, blkOutL.data() + drop, sizeof(float) * static_cast<size_t>(copyCount));
            if (ch >= 2 && outR) {
                std::memcpy(outR + writePos, blkOutR.data() + drop, sizeof(float) * static_cast<size_t>(copyCount));
            }
            writePos += copyCount;
        }
    }
}

void ktake_stretch_tune_curve_mono(
    const float* input,
    float* output,
    int frames,
    float sampleRate,
    const float* semitoneCurve,
    int curveLength,
    int hopFrames,
    int preserveFormants
) {
    if (!input || !output || frames <= 0) return;
    if (!semitoneCurve || curveLength <= 0 || hopFrames <= 0 || frames < 128) {
        if (output != input) {
            std::memcpy(output, input, sizeof(float) * static_cast<size_t>(frames));
        }
        return;
    }

    float maxAbsSemi = 0.0f;
    for (int i = 0; i < curveLength; ++i) {
        maxAbsSemi = std::max(maxAbsSemi, std::fabs(semitoneCurve[i]));
    }
    if (maxAbsSemi < 0.005f) {
        if (output != input) {
            std::memcpy(output, input, sizeof(float) * static_cast<size_t>(frames));
        }
        return;
    }

    std::vector<float> safeInput;
    const float* src = input;
    if (output == input) {
        safeInput.assign(input, input + frames);
        src = safeInput.data();
    }

    const float sr = std::max(8000.0f, sampleRate);
    const float tonalityLimit = std::min(0.45f, 8000.0f / sr);
    const int blockSamples = std::max(256, static_cast<int>(std::lround(sr * 0.085f)));
    const int intervalSamples = std::max(64, static_cast<int>(std::lround(sr * 0.018f)));

    signalsmith::stretch::SignalsmithStretch<float> stretch;
    stretch.configure(1, blockSamples, intervalSamples, false);
    if (preserveFormants != 0) {
        stretch.setFormantFactor(1.0f, true);
    }

    auto sampleCurve = [&](int sampleIndex) -> float {
        if (sampleIndex <= 0) return std::max(-12.0f, std::min(12.0f, semitoneCurve[0]));
        const float pos = static_cast<float>(sampleIndex) / static_cast<float>(hopFrames);
        const int idx = static_cast<int>(pos);
        if (idx >= curveLength - 1) return std::max(-12.0f, std::min(12.0f, semitoneCurve[curveLength - 1]));
        const float frac = pos - static_cast<float>(idx);
        const float val = semitoneCurve[idx] + frac * (semitoneCurve[idx + 1] - semitoneCurve[idx]);
        return std::max(-12.0f, std::min(12.0f, val));
    };

    const int inLat = stretch.inputLatency();
    const int outLat = stretch.outputLatency();

    stretch.setTransposeSemitones(sampleCurve(0), tonalityLimit);
    const int seekLen = std::min(inLat, frames);
    {
        const float* sp[1] = {src};
        stretch.seek(sp, seekLen, 1.0);
    }

    const int stepSize = std::max(64, std::min(256, std::min(hopFrames, std::max(64, intervalSamples / 2))));
    std::vector<float> blkIn(static_cast<size_t>(stepSize), 0.0f);
    std::vector<float> blkOut(static_cast<size_t>(stepSize), 0.0f);

    int readPos = seekLen;
    int feedCursor = seekLen;
    int skipOut = outLat;
    int writePos = 0;

    while (writePos < frames) {
        const int need = (frames - writePos) + skipOut;
        const int blk = std::min(stepSize, need);

        const int centerSample = std::max(0, std::min(frames - 1, feedCursor - inLat + blk / 2));
        stretch.setTransposeSemitones(sampleCurve(centerSample), tonalityLimit);

        const int avail = std::max(0, std::min(blk, frames - readPos));
        if (avail > 0) {
            std::memcpy(blkIn.data(), src + readPos, sizeof(float) * static_cast<size_t>(avail));
        }
        if (avail < blk) {
            std::memset(blkIn.data() + avail, 0, sizeof(float) * static_cast<size_t>(blk - avail));
        }
        readPos += avail;
        feedCursor += blk;

        const float* ip[1] = {blkIn.data()};
        float* op[1] = {blkOut.data()};
        stretch.process(ip, blk, op, blk);

        const int drop = std::min(skipOut, blk);
        skipOut -= drop;
        const int copyCount = std::min(blk - drop, frames - writePos);
        if (copyCount > 0) {
            std::memcpy(output + writePos, blkOut.data() + drop, sizeof(float) * static_cast<size_t>(copyCount));
            writePos += copyCount;
        }
    }
}

} // extern "C"

#include "KTakeProDSPBridge.h"
#include "KTakeProDSP.hpp"

#include <cstring>

using namespace ktake::dsp;

static_assert(sizeof(KTakeEqBandC) == sizeof(EqBandParams), "EqBand layout mismatch");
static_assert(sizeof(KTakeProRackConfigC) == sizeof(ProRackConfig), "ProRackConfig layout mismatch");
static_assert(sizeof(KTakeProRackTelemetryC) == sizeof(ProRackTelemetry), "ProRackTelemetry layout mismatch");

extern "C" {

KTakeProRackHandle ktake_pro_rack_create(float sampleRate) {
    auto* engine = new ProVocalRackEngine();
    engine->init(sampleRate > 0.0f ? sampleRate : 48000.0f);
    return static_cast<KTakeProRackHandle>(engine);
}

void ktake_pro_rack_destroy(KTakeProRackHandle handle) {
    if (!handle) return;
    delete static_cast<ProVocalRackEngine*>(handle);
}

void ktake_pro_rack_reset(KTakeProRackHandle handle) {
    if (!handle) return;
    static_cast<ProVocalRackEngine*>(handle)->reset();
}

void ktake_pro_rack_default_config(KTakeProRackConfigC* outCfg) {
    if (!outCfg) return;
    ProRackConfig def = ProRackConfig::defaultStudio();
    std::memcpy(outCfg, &def, sizeof(KTakeProRackConfigC));
}

void ktake_pro_rack_set_config(KTakeProRackHandle handle, const KTakeProRackConfigC* cfg) {
    if (!handle || !cfg) return;
    ProRackConfig cppCfg;
    std::memcpy(&cppCfg, cfg, sizeof(ProRackConfig));
    static_cast<ProVocalRackEngine*>(handle)->setConfig(cppCfg);
}

void ktake_pro_rack_load_ir(
    KTakeProRackHandle handle,
    const float* left,
    const float* right,
    int32_t frames,
    float irSampleRate
) {
    if (!handle) return;
    static_cast<ProVocalRackEngine*>(handle)->loadCustomIR(left, right, frames, irSampleRate);
}

void ktake_pro_rack_clear_ir(KTakeProRackHandle handle) {
    if (!handle) return;
    static_cast<ProVocalRackEngine*>(handle)->clearCustomIR();
}

void ktake_pro_rack_process_planar(
    KTakeProRackHandle handle,
    const float* inL,
    const float* inR,
    float* outL,
    float* outR,
    int32_t frames
) {
    if (!handle) return;
    static_cast<ProVocalRackEngine*>(handle)->processBlock(inL, inR, outL, outR, frames);
}

void ktake_pro_rack_get_telemetry(KTakeProRackHandle handle, KTakeProRackTelemetryC* outTelemetry) {
    if (!handle || !outTelemetry) return;
    ProRackTelemetry t = static_cast<ProVocalRackEngine*>(handle)->getTelemetry();
    std::memcpy(outTelemetry, &t, sizeof(KTakeProRackTelemetryC));
}

float ktake_pro_rack_backing_duck_gain(KTakeProRackHandle handle) {
    if (!handle) return 1.0f;
    return static_cast<ProVocalRackEngine*>(handle)->currentBackingDuckGain();
}

void ktake_pro_rack_set_spectrum_enabled(KTakeProRackHandle handle, int32_t enabled) {
    if (!handle) return;
    static_cast<ProVocalRackEngine*>(handle)->setSpectrumEnabled(enabled != 0);
}

void ktake_pro_rack_set_max_ir_partitions(KTakeProRackHandle handle, int32_t maxPartitions) {
    if (!handle) return;
    static_cast<ProVocalRackEngine*>(handle)->setMaxIrPartitions(static_cast<int>(maxPartitions));
}

} // extern "C"

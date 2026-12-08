#include "VoiceLive.h"

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <memory>
#include <vector>

namespace {

using Stream = std::unique_ptr<LMFemaleVoice, decltype(&LMDestroyFemaleVoice)>;

void CheckPitch(int rate, float frequency) {
    const size_t frames = rate * 2;
    std::vector<int16_t> original(frames);
    for (size_t i = 0; i < frames; ++i) {
        const float phase = 6.2831853f * frequency * float(i) / rate;
        original[i] = int16_t(4200 * std::sin(phase) + 1900 * std::sin(phase * 2) + 1000 * std::sin(phase * 3));
    }
    auto continuous = original;
    auto divided = original;
    Stream whole(LMCreateFemaleVoice(), LMDestroyFemaleVoice);
    Stream split(LMCreateFemaleVoice(), LMDestroyFemaleVoice);
    assert(LMProcessFemaleVoice(whole.get(), continuous.data(), frames, rate, 1));
    for (size_t start = 0; start < frames; start += 137) {
        assert(LMProcessFemaleVoice(split.get(), divided.data() + start, std::min<size_t>(137, frames - start), rate, 1));
    }
    assert(continuous == divided);

    int positiveCrossings = 0;
    for (size_t i = rate; i < frames; ++i) positiveCrossings += continuous[i - 1] < 0 && continuous[i] >= 0;
    assert(positiveCrossings > 170 && positiveCrossings < 220);
    assert(*std::max_element(continuous.begin() + rate, continuous.end()) > 1500);

    LMResetFemaleVoice(split.get());
    divided = original;
    assert(LMProcessFemaleVoice(split.get(), divided.data(), frames, rate, 1));
    assert(continuous == divided);
    std::printf("Sample rate %d: %.0f Hz input, %d Hz output, continuous across block boundaries.\n", rate, frequency, positiveCrossings);
}

void CheckVoicedLeakage() {
    constexpr int rate = 48000;
    constexpr double twoPi = 6.283185307179586;
    constexpr double sourcePitch = 120;
    constexpr double sourceHarmonic = 8 * sourcePitch;
    std::vector<int16_t> voice(rate * 3);
    for (size_t i = 0; i < voice.size(); ++i) {
        const double phase = twoPi * sourcePitch * i / rate;
        voice[i] = int16_t(4300 * std::sin(phase) + 2000 * std::sin(2 * phase) +
                           1300 * std::sin(5 * phase) + 2400 * std::sin(8 * phase));
    }
    Stream stream(LMCreateFemaleVoice(), LMDestroyFemaleVoice);
    assert(LMProcessFemaleVoice(stream.get(), voice.data(), voice.size(), rate, 1));

    double inPhase = 0, quadrature = 0, power = 0, weight = 0;
    const size_t count = voice.size() - rate;
    for (size_t i = 0; i < count; ++i) {
        const double window = 0.5 - 0.5 * std::cos(twoPi * i / (count - 1));
        const double phase = twoPi * sourceHarmonic * i / rate;
        const double sample = voice[i + rate];
        inPhase += window * sample * std::cos(phase);
        quadrature += window * sample * std::sin(phase);
        power += window * sample * sample;
        weight += window;
    }
    const double dryAmplitude = 2 * std::hypot(inPhase, quadrature) / weight;
    const double rms = std::sqrt(power / weight);
    assert(rms > 500 && dryAmplitude < 0.05 * rms);
    std::printf("Voiced input: residual 960 Hz source harmonic is %.2f dB below output RMS.\n",
                20 * std::log10(dryAmplitude / rms));
}

void CheckConsonant() {
    constexpr int rate = 48000;
    constexpr int delay = rate * 36 / 1000 + rate / 100;
    constexpr int start = rate / 5;
    constexpr int length = rate / 25;
    std::vector<int16_t> original(rate / 2);
    for (int i = 0; i < start; ++i) {
        original[i] = int16_t(3600 * std::sin(6.283185307 * 120 * i / rate));
    }
    uint32_t noise = 713;
    for (int i = start; i < start + length; ++i) {
        noise = noise * 1664525u + 1013904223u;
        const double phase = 6.283185307 * 6400 * (i - start) / rate;
        original[i] = int16_t(1500 * (0.6 + 0.4 * (noise >> 24) / 255.0) * std::sin(phase));
    }

    auto shifted = original;
    Stream voice(LMCreateFemaleVoice(), LMDestroyFemaleVoice);
    assert(LMProcessFemaleVoice(voice.get(), shifted.data(), shifted.size(), rate, 1));
    double power = 0;
    double retained = 0;
    for (int i = start; i < start + length; ++i) {
        power += double(original[i]) * original[i];
        retained += double(original[i]) * shifted[i + delay];
    }
    assert(retained / power > 0.45);
    std::printf("6.4 kHz consonant: %.0f%% of the aligned input component retained.\n", 100 * retained / power);
}

} // namespace

int main() {
    CheckPitch(8000, 115);
    CheckPitch(8999, 115);
    CheckPitch(16000, 135);
    CheckPitch(44100, 185);
    CheckPitch(48000, 120);
    CheckVoicedLeakage();
    CheckConsonant();
    Stream stereo(LMCreateFemaleVoice(), LMDestroyFemaleVoice);
    std::vector<int16_t> silence(48000, 0);
    assert(LMProcessFemaleVoice(stereo.get(), silence.data(), silence.size() / 2, 48000, 2));
    assert(std::all_of(silence.begin(), silence.end(), [](int16_t sample) { return sample == 0; }));
}

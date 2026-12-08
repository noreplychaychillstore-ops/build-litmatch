#include "VoiceLive.h"

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>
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

} // namespace

int main() {
    CheckPitch(8000, 115);
    CheckPitch(8999, 115);
    CheckPitch(16000, 135);
    CheckPitch(44100, 185);
    CheckPitch(48000, 120);
    Stream stereo(LMCreateFemaleVoice(), LMDestroyFemaleVoice);
    std::vector<int16_t> silence(48000, 0);
    assert(LMProcessFemaleVoice(stereo.get(), silence.data(), silence.size() / 2, 48000, 2));
    assert(std::all_of(silence.begin(), silence.end(), [](int16_t sample) { return sample == 0; }));
}

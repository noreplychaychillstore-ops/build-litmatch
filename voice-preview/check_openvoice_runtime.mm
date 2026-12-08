#import "VoiceNeural.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <vector>

int main() {
    @autoreleasepool {
        constexpr int rate = 48000;
        // Cross a model-window join and finish partway through a spectrogram hop.
        std::vector<int16_t> mic(rate * 3 + 97);
        for (size_t i = 0; i < mic.size(); ++i) {
            const double t = double(i) / rate;
            const double carrier = 2 * M_PI * (150 * t + 1.8 * t * t);
            mic[i] = int16_t(7000 * (0.75 * std::sin(carrier) + 0.25 * std::sin(2 * carrier)));
        }
        NSError *error = nil;
        NSData *voice = LMRenderReferencePCM(mic.data(), mic.size(), rate, &error);
        const size_t expectedFrames = (mic.size() * LMNeuralVoiceRate + rate - 1) / rate;
        if (!voice || voice.length != expectedFrames * sizeof(int16_t)) {
            NSLog(@"OpenVoice produced the wrong PCM duration: %@ (%lu bytes)", error, (unsigned long)voice.length);
            return 1;
        }
        auto *samples = static_cast<const int16_t *>(voice.bytes);
        int peak = 0;
        for (size_t i = 0; i < voice.length / 2; ++i) peak = std::max(peak, std::abs(int(samples[i])));
        if (peak < 100 || peak > 32200) return 2;
        std::vector<int16_t> silence(513);
        NSData *quiet = LMRenderReferencePCM(silence.data(), silence.size(), LMNeuralVoiceRate, &error);
        if (!quiet || quiet.length != silence.size() * sizeof(int16_t)) return 3;
        auto *quietPCM = static_cast<const int16_t *>(quiet.bytes);
        if (std::any_of(quietPCM, quietPCM + silence.size(), [](int16_t sample) { return sample != 0; })) return 4;
        printf("OpenVoice runtime: embedded assets compiled and rendered %lu mono samples at 22.05 kHz (peak %d)\n",
               (unsigned long)(voice.length / 2), peak);
    }
}

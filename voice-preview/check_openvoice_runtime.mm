#import "VoiceNeural.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <vector>

int main() {
    @autoreleasepool {
        constexpr int rate = 48000;
        std::vector<int16_t> mic(rate * 3);
        for (size_t i = 0; i < mic.size(); ++i) {
            const double t = double(i) / rate;
            const double carrier = 2 * M_PI * (150 * t + 1.8 * t * t);
            mic[i] = int16_t(7000 * (0.75 * std::sin(carrier) + 0.25 * std::sin(2 * carrier)));
        }
        NSError *error = nil;
        NSData *voice = LMRenderReferencePCM(mic.data(), mic.size(), rate, &error);
        if (!voice || voice.length / 2 < 3 * LMNeuralVoiceRate - 512 || voice.length / 2 > 3 * LMNeuralVoiceRate) {
            NSLog(@"OpenVoice test failed to render three seconds of PCM: %@ (%lu bytes)", error, (unsigned long)voice.length);
            return 1;
        }
        auto *samples = static_cast<const int16_t *>(voice.bytes);
        int peak = 0;
        for (size_t i = 0; i < voice.length / 2; ++i) peak = std::max(peak, std::abs(int(samples[i])));
        if (peak < 100 || peak > 32200) return 2;
        printf("OpenVoice runtime: embedded assets compiled and rendered %lu mono samples at 22.05 kHz (peak %d)\n",
               (unsigned long)(voice.length / 2), peak);
    }
}

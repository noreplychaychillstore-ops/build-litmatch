#pragma once

#include <algorithm>
#include <cmath>

class LMVoiceClarity {
public:
    void reset(int sampleRate) {
        const float crossover = std::min(3000.0f, sampleRate * 0.25f);
        smoothing = 1.0f - std::exp(-6.2831853f * crossover / sampleRate);
        lowDifference = 0.0f;
    }

    float mix(float original, float converted) {
        // Keep the upper band from the original speech, where many consonants are loudest.
        const float difference = original - converted;
        lowDifference += smoothing * (difference - lowDifference);
        return converted + 0.85f * (difference - lowDifference);
    }

private:
    float smoothing = 0.0f;
    float lowDifference = 0.0f;
};

#pragma once

#include <algorithm>
#include <cmath>

class LMVoiceClarity {
public:
    void reset(int sampleRate) {
        envelopeStep = 1.0f - std::exp(-1.0f / (sampleRate * 0.004f));
        blendStep = 1.0f - std::exp(-1.0f / (sampleRate * 0.003f));
        const float low = 2.0f * std::sin(3.14159265f * 2100.0f / sampleRate);
        const float high = 2.0f * std::sin(3.14159265f * 3600.0f / sampleRate);
        startRatio = low * low;
        ratioSpan = high * high - startRatio;
        previous = energy = edgeEnergy = blend = 0.0f;
    }

    float mix(float original, float converted) {
        // Track short high-frequency attacks in the latency-aligned input.
        const float edge = original - previous;
        previous = original;
        energy += envelopeStep * (original * original - energy);
        edgeEnergy += envelopeStep * (edge * edge - edgeEnergy);
        const float ratio = edgeEnergy / std::max(energy, 0.000001f);
        const float consonant = std::max(0.0f, std::min(1.0f, (ratio - startRatio) / ratioSpan));
        blend += blendStep * (consonant - blend);
        return converted + blend * (original - converted);
    }

private:
    float envelopeStep = 0.0f;
    float blendStep = 0.0f;
    float startRatio = 0.0f;
    float ratioSpan = 1.0f;
    float previous = 0.0f;
    float energy = 0.0f;
    float edgeEnergy = 0.0f;
    float blend = 0.0f;
};

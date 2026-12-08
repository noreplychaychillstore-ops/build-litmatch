#pragma once

#include <algorithm>
#include <cmath>
#include <vector>

namespace lm { namespace voice {

constexpr int FFTSize = 1024, Hop = 256, Bins = FFTSize / 2 + 1;
constexpr int InputFrames = 220, EmbeddingFrames = 430;
constexpr int ContextFrames = 32, FadeFrames = 12;
constexpr int OutputFrames = InputFrames - 2 * ContextFrames;
constexpr float NoiseScale = 0.4f; // The exported model multiplies this input by 0.3.
constexpr float SilenceRMS = 0.0001f;

struct Window {
    int inputStart;
    int outputCount;
};

inline Window WindowAt(int start, int frames) {
    if (frames <= InputFrames) return {0, frames};
    if (frames - start <= InputFrames - ContextFrames) return {frames - InputFrames, frames - start};
    return {std::max(0, start - ContextFrames), OutputFrames};
}

inline std::vector<float> FrameRMS(const std::vector<float> &pcm) {
    const int samples = int(pcm.size());
    std::vector<float> rms((samples + Hop - 1) / Hop);
    for (int frame = 0; frame < int(rms.size()); ++frame) {
        const int start = frame * Hop;
        const int end = std::min(samples, start + Hop);
        float power = 0;
        for (int i = start; i < end; ++i) power += pcm[i] * pcm[i];
        rms[frame] = std::sqrt(power / (end - start));
    }
    return rms;
}

inline int EnrollmentStart(const std::vector<float> &rms, float peakRMS) {
    const int frames = int(rms.size());
    if (frames <= EmbeddingFrames) return 0;
    // Cap each frame's contribution so one loud syllable cannot dominate the selection.
    const float cap = peakRMS * 0.2f;
    float score = 0;
    for (int i = 0; i < EmbeddingFrames; ++i) score += std::min(rms[i], cap);
    float bestScore = score;
    int best = 0;
    for (int i = EmbeddingFrames; i < frames; ++i) {
        score += std::min(rms[i], cap) - std::min(rms[i - EmbeddingFrames], cap);
        if (score > bestScore) {
            bestScore = score;
            best = i - EmbeddingFrames + 1;
        }
    }
    return best;
}

inline std::vector<float> QuietGains(const std::vector<float> &rms, float peakRMS) {
    const float threshold = std::max(0.0002f, std::min(0.004f, peakRMS * 0.02f));
    std::vector<float> gains(rms.size());
    for (int i = 0; i < int(rms.size()); ++i) {
        // Keep the starts and tails of syllables as well as their louder centers.
        const auto first = rms.begin() + std::max(0, i - 2);
        const auto last = rms.begin() + std::min(int(rms.size()), i + 3);
        const float level = *std::max_element(first, last);
        const float mix = std::max(0.0f, std::min(1.0f, (level / threshold - 0.25f) / 0.75f));
        gains[i] = 0.1f + 0.9f * mix * mix * (3 - 2 * mix);
    }
    return gains;
}

inline float Fade(int sample) {
    const float mix = float(sample) / (FadeFrames * Hop - 1);
    return mix * mix * (3 - 2 * mix);
}

} } // namespace lm::voice

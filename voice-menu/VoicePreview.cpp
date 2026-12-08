#include "VoicePreview.h"
#include "signalsmith-stretch.h"

#include <algorithm>
#include <cmath>
#include <vector>

namespace {

float EstimateFundamental(const std::vector<float> &input, int sampleRate) {
    const int stride = sampleRate / 6000;
    const int rate = sampleRate / stride;
    const int window = rate * 45 / 1000;
    const int minPeriod = rate / 350;
    const int maxPeriod = rate / 75;
    std::vector<float> downsampled(input.size() / stride);
    for (size_t i = 0; i < downsampled.size(); ++i) {
        for (int j = 0; j < stride; ++j) downsampled[i] += input[i * stride + j];
        downsampled[i] /= stride;
    }

    std::vector<float> correlations(maxPeriod + 2);
    std::vector<float> estimates;
    for (size_t offset = 0; offset + window + maxPeriod + 1 < downsampled.size(); offset += rate / 12) {
        const float *segment = downsampled.data() + offset;
        float energy = 0;
        for (int i = 0; i < window; ++i) energy += segment[i] * segment[i];
        if (energy < window * 0.000025f) continue;

        for (int lag = minPeriod - 1; lag <= maxPeriod + 1; ++lag) {
            float dot = 0, lagEnergy = 0;
            for (int i = 0; i < window; ++i) {
                dot += segment[i] * segment[i + lag];
                lagEnergy += segment[i + lag] * segment[i + lag];
            }
            correlations[lag] = dot / std::sqrt(energy * lagEnergy + 1e-12f);
        }

        const float peak = *std::max_element(correlations.begin() + minPeriod,
                                             correlations.begin() + maxPeriod + 1);
        const float threshold = std::max(0.72f, peak * 0.90f);
        for (int lag = minPeriod; lag <= maxPeriod; ++lag) {
            if (correlations[lag] >= threshold && correlations[lag] > correlations[lag - 1] &&
                correlations[lag] >= correlations[lag + 1]) {
                estimates.push_back(float(rate) / lag);
                break;
            }
        }
    }
    if (estimates.empty()) return 0;
    auto middle = estimates.begin() + estimates.size() / 2;
    std::nth_element(estimates.begin(), middle, estimates.end());
    return *middle;
}

} // namespace

int LMRenderVoicePreview(int16_t *samples, size_t frames, int rate, int voice) {
    if (!samples || !frames || rate < 8000 || rate > 48000 || frames > size_t(rate) * 10 ||
        voice < 0 || voice > 2) return 0;
    if (voice == 0) return 1;

    std::vector<float> input(frames);
    std::transform(samples, samples + frames, input.begin(), [](int16_t s) { return s / 32768.0f; });
    const float fundamental = EstimateFundamental(input, rate);
    const bool bright = voice == 2;
    const float target = bright ? 197.0f : 118.0f;
    const float requested = fundamental > 0 ? 12.0f * std::log2(target / fundamental) : (bright ? 4.5f : -2.0f);
    const float pitch = bright ? std::min(7.0f, std::max(0.8f, requested))
                               : std::max(-5.0f, std::min(-0.8f, requested));

    signalsmith::stretch::SignalsmithStretch<float> stretch(0);
    stretch.presetDefault(1, rate);
    stretch.setTransposeSemitones(pitch, 4500.0f / rate);
    stretch.setFormantSemitones(pitch * 0.48f, true);
    stretch.setFormantBase(fundamental / rate);

    // exact() needs enough audio for its analysis window, even for a short recording.
    input.resize(std::max(input.size(), size_t(std::ceil(stretch.outputSeekLength(1)))));
    std::vector<float> output(input.size());
    const float *inputChannels[] = {input.data()};
    float *outputChannels[] = {output.data()};
    if (!stretch.exact(inputChannels, int(input.size()), outputChannels, int(output.size()))) return 0;

    float peak = 0;
    for (size_t i = 0; i < frames; ++i) {
        if (!std::isfinite(output[i])) return 0;
        peak = std::max(peak, std::abs(output[i]));
    }
    const float gain = 0.98f / std::max(peak, 0.98f);
    for (size_t i = 0; i < frames; ++i) {
        samples[i] = int16_t(std::lround(output[i] * gain * 32767.0f));
    }
    return 1;
}

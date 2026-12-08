#include "VoicePreview.h"
#include "signalsmith-stretch.h"

#include <algorithm>
#include <cmath>
#include <vector>

namespace {

struct PitchTrack {
    int hop;
    float fundamental = 0;
    std::vector<float> voiced;

    float mixAt(size_t sample) const {
        const size_t index = sample / hop;
        if (index >= voiced.size() - 1) return 0;
        const float t = float(sample % hop) / hop;
        const float blend = t * t * (3 - 2 * t);
        return voiced[index] + (voiced[index + 1] - voiced[index]) * blend;
    }
};

PitchTrack AnalyzePitch(const std::vector<float> &input, int sampleRate) {
    const int stride = sampleRate / 6000;
    const int rate = sampleRate / stride;
    const int window = rate * 32 / 1000;
    const int minPeriod = rate / 350;
    const int maxPeriod = rate / 68;
    const int hop = sampleRate / 100;
    PitchTrack track{hop, 0, std::vector<float>((input.size() + hop - 1) / hop + 1)};
    std::vector<float> downsampled(input.size() / stride);
    for (size_t i = 0; i < downsampled.size(); ++i) {
        for (int j = 0; j < stride; ++j) downsampled[i] += input[i * stride + j];
        downsampled[i] /= stride;
    }

    const size_t halfSpan = (window + maxPeriod + 1) / 2;
    std::vector<float> correlations(maxPeriod + 2);
    std::vector<float> estimates;
    for (size_t frame = 0; frame < track.voiced.size(); ++frame) {
        const size_t center = frame * hop / stride;
        if (center < halfSpan || center - halfSpan + window + maxPeriod + 1 >= downsampled.size()) continue;
        const float *segment = downsampled.data() + center - halfSpan;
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
        const float threshold = std::max(0.70f, peak * 0.90f);
        for (int lag = minPeriod; lag <= maxPeriod; ++lag) {
            if (correlations[lag] >= threshold && correlations[lag] > correlations[lag - 1] &&
                correlations[lag] >= correlations[lag + 1]) {
                track.voiced[frame] = 1;
                estimates.push_back(float(rate) / lag);
                break;
            }
        }
    }
    if (estimates.empty()) return track;

    // Suppress isolated switches so the blend stays steady through a syllable.
    auto stable = track.voiced;
    for (size_t i = 1; i + 1 < stable.size(); ++i) {
        if (track.voiced[i - 1] == track.voiced[i + 1]) stable[i] = track.voiced[i - 1];
    }
    track.voiced.swap(stable);
    auto middle = estimates.begin() + estimates.size() / 2;
    std::nth_element(estimates.begin(), middle, estimates.end());
    track.fundamental = *middle;
    return track;
}

} // namespace

int LMRenderVoicePreview(int16_t *samples, size_t frames, int rate, int voice) {
    if (!samples || !frames || rate < 8000 || rate > 48000 || frames > size_t(rate) * 10 ||
        voice < 0 || voice > 2) return 0;
    if (voice == 0) return 1;

    std::vector<float> input(frames);
    std::transform(samples, samples + frames, input.begin(), [](int16_t s) { return s / 32768.0f; });
    const PitchTrack track = AnalyzePitch(input, rate);
    if (track.fundamental == 0) return 1;
    const bool bright = voice == 2;
    const float target = bright ? 188.0f : 122.0f;
    const float requested = 12.0f * std::log2(target / track.fundamental);
    const float pitch = bright ? std::min(5.5f, std::max(0.6f, requested))
                               : std::max(-4.0f, std::min(-0.6f, requested));

    signalsmith::stretch::SignalsmithStretch<float> stretch(0);
    stretch.configure(1, rate * 54 / 1000, rate * 10 / 1000);
    stretch.setTransposeSemitones(pitch, 3800.0f / rate);
    stretch.setFormantSemitones(pitch * 0.46f, true);
    stretch.setFormantBase(track.fundamental / rate);

    // exact() needs enough audio for its analysis window, even for a short recording.
    input.resize(std::max(input.size(), size_t(std::ceil(stretch.outputSeekLength(1)))));
    std::vector<float> output(input.size());
    const float *inputChannels[] = {input.data()};
    float *outputChannels[] = {output.data()};
    if (!stretch.exact(inputChannels, int(input.size()), outputChannels, int(output.size()))) return 0;

    // Blend only where the signal has a voiced fundamental. Breaths and
    // voiceless consonants keep their original waveforms and timing.
    float peak = 1;
    for (size_t i = 0; i < frames; ++i) {
        if (!std::isfinite(output[i])) return 0;
        const float wet = track.mixAt(i);
        output[i] = input[i] + wet * (output[i] - input[i]);
        peak = std::max(peak, std::abs(output[i]));
    }
    const float scale = 32768.0f / peak;
    for (size_t i = 0; i < frames; ++i) {
        samples[i] = int16_t(std::min(32767L, std::lround(output[i] * scale)));
    }
    return 1;
}

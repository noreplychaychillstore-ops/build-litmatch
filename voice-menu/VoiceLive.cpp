#include "VoiceLive.h"
#include "VoiceClarity.h"
#include "signalsmith-stretch.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <memory>
#include <vector>

namespace {

constexpr int PitchHistory = 512;
constexpr int MaxBlockFrames = 480;
constexpr float FemalePitchHz = 195.0f;

float Clamp(float value, float low, float high) {
    return std::max(low, std::min(high, value));
}

struct PitchTracker {
    std::array<float, PitchHistory> samples{};
    int write = 0;
    int count = 0;
    int stride = 1;
    int groupCount = 0;
    float groupSum = 0;

    void push(float sample) {
        groupSum += sample;
        if (++groupCount != stride) return;
        samples[write] = groupSum / stride;
        write = (write + 1) % PitchHistory;
        count = std::min(count + 1, PitchHistory);
        groupCount = 0;
        groupSum = 0;
    }

    float estimate(int sampleRate) const {
        const float rate = float(sampleRate) / stride;
        const int window = int(rate * 0.028f);
        const int first = int(rate / 330);
        const int last = int(rate / 68);
        if (count < window + last + 2) return 0;

        std::array<float, PitchHistory> input;
        const int used = window + last + 2;
        for (int i = 0; i < used; ++i) input[i] = samples[(write - used + i + PitchHistory) % PitchHistory];
        const float *recent = input.data() + used - window;
        float sum = 0, squares = 0;
        for (int i = 0; i < window; ++i) {
            sum += recent[i];
            squares += recent[i] * recent[i];
        }
        const float energy = squares - sum * sum / window;
        if (energy < window * 0.000025f) return 0;

        std::array<float, PitchHistory> correlation{};
        float peak = 0;
        for (int lag = first - 1; lag <= last + 1; ++lag) {
            float lagSum = 0, lagSquares = 0, dot = 0;
            for (int i = 0; i < window; ++i) {
                const float value = recent[i - lag];
                lagSum += value;
                lagSquares += value * value;
                dot += value * recent[i];
            }
            const float lagEnergy = std::max(0.0f, lagSquares - lagSum * lagSum / window);
            correlation[lag] = (dot - sum * lagSum / window) / std::sqrt(energy * lagEnergy + 1e-12f);
            peak = std::max(peak, correlation[lag]);
        }
        const float threshold = std::max(0.72f, peak * 0.91f);
        for (int lag = first; lag <= last; ++lag) {
            const float left = correlation[lag - 1], middle = correlation[lag], right = correlation[lag + 1];
            if (middle >= threshold && middle > left && middle >= right) {
                const float interpolated = lag + 0.5f * (left - right) / (left - 2 * middle + right);
                return rate / interpolated;
            }
        }
        return 0;
    }
};

} // namespace

struct LMFemaleVoice {
    signalsmith::stretch::SignalsmithStretch<float> stretch{0};
    std::array<std::array<float, MaxBlockFrames>, 2> input{};
    std::array<std::array<float, MaxBlockFrames>, 2> output{};
    std::vector<std::array<float, 2>> dryDelay;
    std::array<LMVoiceClarity, 2> clarity;
    PitchTracker tracker;
    int rate = 0;
    int channels = 0;
    int blockFrames = 0;
    int position = 0;
    size_t dryPosition = 0;
    bool resetPending = false;
    float speakerPitch = 0;
    float currentPitch = 0;
    float shift = 5.0f;

    void configure(int sampleRate, int channelCount) {
        const int frames = sampleRate / 100;
        if (sampleRate != rate || channelCount != channels) {
            stretch.configure(channelCount, sampleRate * 36 / 1000, frames);
        } else {
            stretch.reset();
        }
        rate = sampleRate;
        channels = channelCount;
        blockFrames = frames;
        position = 0;
        // The returned block adds one block of delay to the shifter's analysis and synthesis.
        dryDelay.assign(stretch.inputLatency() + stretch.outputLatency() + blockFrames, {});
        dryPosition = 0;
        for (auto &channel : clarity) channel.reset(rate);
        tracker = PitchTracker{};
        tracker.stride = std::max(1, (rate + 3000) / 6000);
        output = {};
        speakerPitch = 0;
        currentPitch = 0;
        shift = 5.0f;
        resetPending = false;
    }

    void renderBlock() {
        const float fundamental = tracker.estimate(rate);
        if (fundamental > 0) {
            currentPitch = currentPitch > 0 ? currentPitch + 0.3f * (fundamental - currentPitch) : fundamental;
            // Follow the speaker's baseline slowly so the shift preserves syllable contours.
            speakerPitch = speakerPitch > 0 ? speakerPitch + 0.045f * (fundamental - speakerPitch) : fundamental;
        }
        const float target = speakerPitch > 0 ? Clamp(12.0f * std::log2(FemalePitchHz / speakerPitch), 0, 9.5f) : 5.0f;
        shift += 0.18f * (target - shift);
        stretch.setTransposeSemitones(shift, 3600.0f / rate);
        stretch.setFormantSemitones(std::min(3.4f, shift * 0.49f), true);
        stretch.setFormantBase(currentPitch / rate);
        const float *in[] = {input[0].data(), input[1].data()};
        float *out[] = {output[0].data(), output[1].data()};
        stretch.process(in, blockFrames, out, blockFrames);
    }
};

LMFemaleVoice *LMCreateFemaleVoice(void) {
    try {
        auto voice = std::make_unique<LMFemaleVoice>();
        voice->configure(48000, 1);
        return voice.release();
    } catch (...) {
        return nullptr;
    }
}

void LMDestroyFemaleVoice(LMFemaleVoice *voice) { delete voice; }

void LMResetFemaleVoice(LMFemaleVoice *voice) {
    if (voice) voice->resetPending = true;
}

bool LMProcessFemaleVoice(LMFemaleVoice *voice, int16_t *pcm, size_t frames, int rate, int channels) {
    if (!voice || !pcm || !frames || rate < 8000 || rate > 48000 || channels < 1 || channels > 2) return false;
    try {
        if (voice->resetPending || rate != voice->rate || channels != voice->channels) voice->configure(rate, channels);
        for (size_t frame = 0; frame < frames; ++frame) {
            const size_t offset = frame * channels;
            const int index = voice->position;
            voice->tracker.push((pcm[offset] + pcm[offset + channels - 1]) / 65536.0f);
            auto &dry = voice->dryDelay[voice->dryPosition];
            for (int channel = 0; channel < channels; ++channel) {
                const float original = dry[channel];
                dry[channel] = pcm[offset + channel] / 32768.0f;
                voice->input[channel][index] = dry[channel];
                const float shifted = voice->output[channel][index];
                const float sample = std::isfinite(shifted) ? voice->clarity[channel].mix(original, shifted) : original;
                pcm[offset + channel] = int16_t(Clamp(sample * 32768.0f, -32768, 32767));
            }
            if (++voice->dryPosition == voice->dryDelay.size()) voice->dryPosition = 0;
            if (++voice->position == voice->blockFrames) {
                voice->renderBlock();
                voice->position = 0;
            }
        }
    } catch (...) {
        voice->rate = 0;
        voice->resetPending = true;
        return false;
    }
    return true;
}

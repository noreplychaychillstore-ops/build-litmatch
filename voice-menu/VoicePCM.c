#include "VoicePCM.h"
#include <math.h>
#include <string.h>

static float sample_at(const float *ring, unsigned head, float delay) {
    unsigned offset = (unsigned)delay;
    float fraction = delay - offset;
    unsigned first = (head - offset) & (LMVoiceRingSize - 1);
    unsigned second = (first - 1) & (LMVoiceRingSize - 1);
    float p0 = ring[(first + 1) & (LMVoiceRingSize - 1)];
    float p1 = ring[first], p2 = ring[second];
    float p3 = ring[(second - 1) & (LMVoiceRingSize - 1)];
    return p1 + 0.5f * fraction * (p2 - p0 + fraction *
        (2.0f*p0 - 5.0f*p1 + 4.0f*p2 - p3 + fraction *
        (3.0f*(p1 - p2) + p3 - p0)));
}

float LMVoicePitchRatio(int mode) {
    static const float ratios[] = {1.0f, 0.92f, 1.23f};
    return mode >= LMVoiceOriginal && mode <= LMVoiceFemale ? ratios[mode] : 1.0f;
}

static void ProcessDistortion(LMVoiceDSP *s, int16_t *pcm, size_t frames, int rate, int channels) {
    const float bassStep = 1.0f - expf(-6.2831853f * 220.0f / rate);
    const float presenceStep = 1.0f - expf(-6.2831853f * 2200.0f / rate);
    const float drive = 48.0f;
    const float quantizationStep = 2048.0f;

    for (size_t frame = 0; frame < frames; ++frame) {
        for (int channel = 0; channel < channels; ++channel) {
            size_t index = frame * (size_t)channels + (size_t)channel;
            float input = pcm[index];
            s->bass[channel] += bassStep * (input - s->bass[channel]);
            s->presence[channel] += presenceStep * (input - s->presence[channel]);
            float high = input - s->presence[channel];
            float boosted = drive * (input + 1.75f * s->bass[channel] + 1.25f * high);
            float clipped = fminf(32767.0f, fmaxf(-32768.0f, boosted));
            float crushed = quantizationStep * roundf(clipped / quantizationStep);
            pcm[index] = (int16_t)fminf(32767.0f, crushed);
        }
    }
}

void LMProcessVoice(LMVoiceDSP *s, int16_t *pcm, size_t frames,
                    int rate, int channels, int mode) {
    if (!s || !pcm || rate < 8000 || rate > 48000 || channels < 1 || channels > 2 ||
        mode < LMVoiceOriginal || mode > LMVoiceDistortion) return;
    if (s->mode != mode || s->rate != rate || s->channels != channels) {
        memset(s, 0, sizeof *s);
        s->rate = rate;
        s->channels = channels;
        s->mode = mode;
    }
    if (mode == LMVoiceOriginal) return;
    if (mode == LMVoiceDistortion) {
        ProcessDistortion(s, pcm, frames, rate, channels);
        return;
    }

    const float ratio = LMVoicePitchRatio(mode);
    const float span = rate * 0.033f;
    const float step = (1.0f - ratio) / span;
    const float smoothing = 1.0f - expf(-6.2831853f * 480.0f / rate);
    const float bassGain = mode == LMVoiceFemale ? 0.82f : 1.13f;
    const float trebleGain = mode == LMVoiceFemale ? 1.04f : 0.97f;

    for (size_t frame = 0; frame < frames; ++frame) {
        const float a = s->phase;
        const float b = a < 0.5f ? a + 0.5f : a - 0.5f;
        const float w = 0.5f - 0.5f * cosf(6.2831853f * a);
        for (int channel = 0; channel < channels; ++channel) {
            size_t index = frame * (size_t)channels + (size_t)channel;
            float *ring = s->ring[channel];
            ring[s->write] = pcm[index];
            float x = w * sample_at(ring, s->write, 2 + a * span)
                    + (1.0f - w) * sample_at(ring, s->write, 2 + b * span);
            s->bass[channel] += smoothing * (x - s->bass[channel]);
            float y = bassGain * s->bass[channel] + trebleGain * (x - s->bass[channel]);
            pcm[index] = (int16_t)fminf(32767.0f, fmaxf(-32768.0f, y));
        }
        s->write = (s->write + 1) & (LMVoiceRingSize - 1);
        s->phase += step;
        if (s->phase >= 1.0f) s->phase -= 1.0f;
        if (s->phase < 0.0f) s->phase += 1.0f;
    }
}

// Offline listening effect. The outbound RTC callbacks never use this renderer.
void LMRenderRadioPreview(int16_t *pcm, size_t frames, int rate) {
    if (!pcm || rate < 8000 || rate > 48000) return;
    const float bassStep = 1.0f - expf(-6.2831853f * 300.0f / rate);
    const float bandStep = 1.0f - expf(-6.2831853f * 2900.0f / rate);
    float bass = 0, band = 0;
    for (size_t i = 0; i < frames; ++i) {
        float in = pcm[i] / 32768.0f;
        bass += bassStep * (in - bass);
        band += bandStep * (in - bass - band);
        float drive = 2.5f * band;
        pcm[i] = (int16_t)(7200.0f * drive / (1.0f + fabsf(drive)));
    }
}

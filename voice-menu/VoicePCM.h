#pragma once

#include <stddef.h>
#include <stdint.h>

enum { LMVoiceRingSize = 4096, LMVoiceDistortionPeak = 24576 };

typedef enum {
    LMVoiceOriginal,
    LMVoiceMale,
    LMVoiceFemale,
    LMVoiceDistortion,
} LMVoiceMode;

typedef struct {
    float ring[2][LMVoiceRingSize];
    float bass[2];
    float presence[2];
    float subBass[2];
    float bassTone[2];
    float phase;
    unsigned write;
    int mode, rate, channels;
} LMVoiceDSP;

float LMVoicePitchRatio(int mode);
void LMProcessVoice(LMVoiceDSP *state, int16_t *pcm, size_t frames,
                    int rate, int channels, int mode);

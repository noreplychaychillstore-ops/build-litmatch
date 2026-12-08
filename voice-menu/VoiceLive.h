#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LMFemaleVoice LMFemaleVoice;

LMFemaleVoice *LMCreateFemaleVoice(void);
void LMDestroyFemaleVoice(LMFemaleVoice *voice);
void LMResetFemaleVoice(LMFemaleVoice *voice);
bool LMProcessFemaleVoice(LMFemaleVoice *voice, int16_t *pcm, size_t frames, int rate, int channels);

#ifdef __cplusplus
}
#endif

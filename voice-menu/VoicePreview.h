#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Convert a complete mono recording in place, preserving its duration.
int LMRenderVoicePreview(int16_t *samples, size_t frames, int rate, int voice);

#ifdef __cplusplus
}
#endif

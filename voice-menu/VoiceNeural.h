#import <Foundation/Foundation.h>

enum { LMNeuralVoiceRate = 22050 };

#ifdef __cplusplus
extern "C" {
#endif

// Mono signed PCM. The returned samples use LMNeuralVoiceRate.
NSData *LMRenderReferencePCM(const int16_t *input, size_t frames, int inputRate, NSError **error);

#ifdef __cplusplus
}
#endif

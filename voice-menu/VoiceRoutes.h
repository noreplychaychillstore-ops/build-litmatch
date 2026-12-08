#import <Foundation/Foundation.h>

void LMInstallVoiceHooks(void);
void LMSelectVoice(NSUInteger voice);
NSString *LMActiveVoiceRoute(void);
void LMBeginVoiceCheck(void);
NSData *LMEndVoiceCheck(void);
NSData *LMVoiceCheckWAV(const int16_t *pcm, size_t frames, int rate);

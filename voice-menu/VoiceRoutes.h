#import <Foundation/Foundation.h>

extern NSNotificationName const LMVoiceRouteActivatedNotification;

void LMInstallVoiceHooks(void);
void LMSelectVoice(NSUInteger voice);
NSString *LMActiveVoiceRoute(void);
BOOL LMVoiceDistortionAvailable(void);
BOOL LMVoiceDistortionActive(void);
BOOL LMHasLiveVoiceFrames(void);
BOOL LMBeginVoiceCheck(void);
BOOL LMCancelEmptyVoiceCheck(void);
NSData *LMEndVoiceCheck(void);
NSData *LMVoiceCheckWAV(const int16_t *pcm, size_t frames, int rate);

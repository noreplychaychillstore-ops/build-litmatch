#import <Foundation/Foundation.h>

void LMInstallVoiceHooks(void);
void LMSelectVoice(NSUInteger voice);
NSString *LMActiveVoiceRoute(void);
void LMBeginVoiceCheck(void);
NSString *LMVoiceCheckSource(void);
NSData *LMEndVoiceCheck(void);

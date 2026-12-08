#import <Foundation/Foundation.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#import "VoiceRoutes.h"
#include "VoicePCM.h"

@interface AgoraRtcEngineKit : NSObject
@property(nonatomic, strong) id agoraAudioFrameDelegate;
@property(nonatomic) double pitch;
@property(nonatomic) NSInteger state;
@property(nonatomic) NSUInteger pitchChanges;
@end

@implementation AgoraRtcEngineKit
- (int)joinChannelByToken:(NSString *)token channelId:(NSString *)channel info:(NSString *)info
                      uid:(NSUInteger)uid joinSuccess:(void (^)(NSString *, NSUInteger, NSInteger))complete {
    self.state = 3;
    return 0;
}
- (int)leaveChannel:(void (^)(id))complete {
    self.state = 1;
    return 0;
}
- (int)setClientRole:(NSInteger)role { return 0; }
- (int)muteLocalAudioStream:(bool)muted { return 0; }
- (BOOL)setAudioDataFrame:(id)delegate {
    self.agoraAudioFrameDelegate = delegate;
    return YES;
}
- (NSInteger)getConnectionState { return self.state; }
- (int)setLocalVoicePitch:(double)pitch {
    self.pitch = pitch;
    self.pitchChanges++;
    return 0;
}
@end

@interface MockTRTCEffectManager : NSObject
@property(nonatomic) NSInteger voiceChangerType;
@end
@implementation MockTRTCEffectManager
@end

@interface TRTCCloud : NSObject
@property(nonatomic, strong) id audioFrameDelegate;
@property(nonatomic, strong) MockTRTCEffectManager *manager;
@end

@implementation TRTCCloud
- (void)startLocalAudio:(NSInteger)quality {}
- (void)stopLocalAudio {}
- (void)muteLocalAudio:(bool)muted { self.manager.voiceChangerType = 0; }
- (id)getAudioEffectManager { return self.manager; }
@end

static void RunMainQueue(void) {
    __block BOOL running = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ running = NO; });
    while (running) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

int main(void) {
    @autoreleasepool {
        LMInstallVoiceHooks();
        LMSelectVoice(2);
        AgoraRtcEngineKit *agora = [AgoraRtcEngineKit new];
        // Use an existing SDK observer to verify the native route leaves it installed.
        id hostObserver = [NSObject new];
        agora.agoraAudioFrameDelegate = hostObserver;
        [agora joinChannelByToken:@"" channelId:@"mock" info:@"" uid:1 joinSuccess:nil];
        RunMainQueue();
        NSCAssert(fabs(agora.pitch - 1.23) < 0.0001, @"Agora did not apply the Nữ pitch on join");
        NSCAssert([LMActiveVoiceRoute() isEqualToString:@"Agora"], @"Agora route was not tracked");
        NSCAssert(agora.agoraAudioFrameDelegate == hostObserver, @"Agora host observer was replaced");
        NSUInteger changes = agora.pitchChanges;
        [agora setClientRole:1];
        [agora muteLocalAudioStream:NO];
        RunMainQueue();
        NSCAssert(agora.pitchChanges == changes + 2, @"Agora did not reapply on role change and unmute");
        LMSelectVoice(0);
        NSCAssert(agora.pitch == 1.0, @"Agora original pitch was not restored");
        [agora leaveChannel:nil];
        RunMainQueue();
        NSCAssert(!LMActiveVoiceRoute(), @"Agora route survived leave");

        TRTCCloud *trtc = [TRTCCloud new];
        trtc.manager = [MockTRTCEffectManager new];
        LMSelectVoice(2);
        [trtc startLocalAudio:1];
        RunMainQueue();
        NSCAssert(trtc.manager.voiceChangerType == 2, @"TRTC did not select its SDK girl preset");
        NSCAssert([LMActiveVoiceRoute() isEqualToString:@"Tencent TRTC"], @"TRTC route was not tracked");
        LMSelectVoice(1);
        NSCAssert(trtc.manager.voiceChangerType == 3, @"TRTC did not update to the SDK man preset");
        [trtc muteLocalAudio:NO];
        RunMainQueue();
        NSCAssert(trtc.manager.voiceChangerType == 3, @"TRTC did not reapply on unmute");
        [trtc stopLocalAudio];
        RunMainQueue();
        NSCAssert(trtc.manager.voiceChangerType == 0 && !LMActiveVoiceRoute(), @"TRTC did not reset on mic stop");

        int16_t pcm[480];
        for (int i = 0; i < 480; ++i) pcm[i] = i % 24 < 12 ? INT16_MAX : INT16_MIN;
        LMRenderRadioPreview(pcm, 480, 48000);
        int peak = 0;
        for (int i = 0; i < 480; ++i) peak = MAX(peak, abs((int)pcm[i]));
        NSCAssert(peak > 0 && peak <= 7200, @"Local radio preview exceeded its peak limit");
        puts("Live voice: Agora join, role and mute; TRTC mic start and stop; local preview peak verified");
    }
}

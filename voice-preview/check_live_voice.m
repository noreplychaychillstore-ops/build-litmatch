#import <Foundation/Foundation.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
- (int)setClientRole:(NSInteger)role options:(id)options { return 0; }
- (int)enableLocalAudio:(bool)enabled { return 0; }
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

@interface AgoraAudioParam : NSObject
@property(nonatomic) NSInteger sampleRate, channel, mode, samplesPerCall;
@end
@implementation AgoraAudioParam
@end

@interface TRTCAudioFrameDelegateFormat : NSObject
@property(nonatomic) NSInteger sampleRate, mode;
@property(nonatomic) int channels, samplesPerCall;
@end
@implementation TRTCAudioFrameDelegateFormat
@end

@interface TRTCAudioFrame : NSObject
@property(nonatomic, strong) NSData *data;
@property(nonatomic) NSInteger sampleRate;
@property(nonatomic) int channels;
@end
@implementation TRTCAudioFrame
@end

@protocol MockAudioObserver <NSObject>
- (AgoraAudioParam *)getRecordAudioParams;
- (BOOL)onRecordAudioFrame:(id)frame;
- (void)onLocalProcessedAudioFrame:(id)frame;
@end

@interface MockAgoraFrame : NSObject
@property(nonatomic) void *buffer;
@property(nonatomic) NSInteger samplesPerChannel, channels, bytesPerSample, samplesPerSec;
@end
@implementation MockAgoraFrame
@end

@interface MockAgoraHostObserver : NSObject
@property(nonatomic, strong) AgoraAudioParam *params;
@property(nonatomic) NSUInteger recordCalls;
@end
@implementation MockAgoraHostObserver
- (AgoraAudioParam *)getRecordAudioParams { return self.params; }
- (BOOL)onRecordAudioFrame:(id)frame {
    self.recordCalls++;
    return YES;
}
@end

@interface TRTCCloud : NSObject
@property(nonatomic, strong) id audioFrameDelegate;
@property(nonatomic, strong) MockTRTCEffectManager *manager;
@property(nonatomic) BOOL micStarted;
@property(nonatomic) NSUInteger formatAttempts;
@end

@implementation TRTCCloud
- (void)startLocalAudio:(NSInteger)quality { self.micStarted = YES; }
- (void)stopLocalAudio {
    self.micStarted = NO;
    _audioFrameDelegate = nil;
}
- (void)muteLocalAudio:(bool)muted { self.manager.voiceChangerType = 0; }
- (id)getAudioEffectManager { return self.manager; }
- (int)setLocalProcessedAudioFrameDelegateFormat:(TRTCAudioFrameDelegateFormat *)format {
    self.formatAttempts++;
    return self.micStarted && self.audioFrameDelegate && format.mode == 0 && format.channels == 1 ? 0 : -1;
}
@end

static void RunMainQueue(void) {
    __block BOOL running = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ running = NO; });
    while (running) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

int main(void) {
    @autoreleasepool {
        LMInstallVoiceHooks();
        LMSelectVoice(LMVoiceMale);
        AgoraRtcEngineKit *agora = [AgoraRtcEngineKit new];
        MockAgoraHostObserver *hostObserver = [MockAgoraHostObserver new];
        hostObserver.params = [AgoraAudioParam new];
        hostObserver.params.sampleRate = 16000;
        hostObserver.params.channel = 1;
        hostObserver.params.samplesPerCall = 160;
        hostObserver.params.mode = 0;
        agora.agoraAudioFrameDelegate = hostObserver;
        [agora joinChannelByToken:@"" channelId:@"mock" info:@"" uid:1 joinSuccess:nil];
        RunMainQueue();
        NSCAssert(fabs(agora.pitch - 0.92) < 0.0001, @"Agora did not apply the Nam pitch on join");
        NSCAssert([LMActiveVoiceRoute() isEqualToString:@"Agora"], @"Agora route was not tracked");
        NSCAssert(!LMHasLiveVoiceFrames() && !LMBeginVoiceCheck(),
                  @"Check Voice selected the Agora connection before receiving a mic frame");
        id<MockAudioObserver> proxy = agora.agoraAudioFrameDelegate;
        AgoraAudioParam *params = [proxy getRecordAudioParams];
        NSCAssert(params.sampleRate == 16000 && params.samplesPerCall == 160 && params.mode == 2 &&
                  hostObserver.params.mode == 0, @"Agora proxy did not preserve the host recording format");
        NSUInteger changes = agora.pitchChanges;
        [agora setClientRole:1];
        [agora setClientRole:1 options:nil];
        [agora enableLocalAudio:YES];
        [agora muteLocalAudioStream:NO];
        RunMainQueue();
        NSCAssert(agora.pitchChanges == changes + 4, @"Agora did not reapply on role and mic state changes");
        LMSelectVoice(LMVoiceFemale);
        NSCAssert(agora.pitch == 1.0, @"Agora did not disable native pitch before the local Nữ processor");
        LMSelectVoice(LMVoiceDistortion);
        NSCAssert(agora.pitch == 1.0 && LMVoiceDistortionAvailable() && !LMVoiceDistortionActive(),
                  @"Agora did not prepare Phá while waiting for mic frames");
        int16_t hostPCM[160];
        for (int i = 0; i < 160; i++) hostPCM[i] = i % 16 < 8 ? 1024 : -1024;
        MockAgoraFrame *hostFrame = [MockAgoraFrame new];
        hostFrame.buffer = hostPCM;
        hostFrame.samplesPerChannel = 160;
        hostFrame.channels = 1;
        hostFrame.bytesPerSample = 2;
        hostFrame.samplesPerSec = 16000;
        [proxy onRecordAudioFrame:hostFrame];
        NSCAssert(hostObserver.recordCalls == 1 && LMVoiceDistortionActive(), @"Agora did not forward and process the mic frame");
        NSCAssert(LMHasLiveVoiceFrames() && LMBeginVoiceCheck(), @"Check Voice did not select the active Agora mic");
        NSCAssert(LMCancelEmptyVoiceCheck() && !LMEndVoiceCheck(),
                  @"Check Voice did not release the live capture when no further frames arrived");
        [agora muteLocalAudioStream:YES];
        [proxy onRecordAudioFrame:hostFrame];
        NSCAssert(!LMVoiceDistortionActive(), @"Agora reported an outgoing frame while muted");
        NSCAssert(!LMHasLiveVoiceFrames() && !LMBeginVoiceCheck(),
                  @"Check Voice selected muted Agora mic frames");
        [agora leaveChannel:nil];
        RunMainQueue();
        NSCAssert(!LMActiveVoiceRoute(), @"Agora route survived leave");

        int16_t original[480], expected[480], agoraPCM[480];
        for (int i = 0; i < 480; ++i) original[i] = i % 48 < 24 ? 1024 : -1024;
        memcpy(expected, original, sizeof original);
        memcpy(agoraPCM, original, sizeof original);
        LMVoiceDSP dsp = {0};
        LMProcessVoice(&dsp, expected, 480, 48000, 1, LMVoiceDistortion);
        NSCAssert(memcmp(expected, original, sizeof original), @"Phá did not change the test PCM");
        for (size_t i = 0; i < sizeof expected / sizeof expected[0]; ++i) {
            NSCAssert(abs((int)expected[i]) <= LMVoiceDistortionPeak, @"Phá exceeded its peak ceiling");
        }

        agora = [AgoraRtcEngineKit new];
        [agora joinChannelByToken:@"" channelId:@"mock" info:@"" uid:1 joinSuccess:nil];
        RunMainQueue();
        NSCAssert(LMVoiceDistortionAvailable(), @"Agora did not install a writable observer");
        MockAgoraFrame *frame = [MockAgoraFrame new];
        frame.buffer = agoraPCM;
        frame.samplesPerChannel = 480;
        frame.channels = 1;
        frame.bytesPerSample = 2;
        frame.samplesPerSec = 48000;
        id<MockAudioObserver> agoraObserver = agora.agoraAudioFrameDelegate;
        LMSelectVoice(LMVoiceFemale);
        [agoraObserver onRecordAudioFrame:frame];
        NSCAssert(memcmp(agoraPCM, original, sizeof original), @"Agora did not write locally processed Nữ PCM");
        memcpy(agoraPCM, original, sizeof original);
        LMSelectVoice(LMVoiceDistortion);
        [agoraObserver onRecordAudioFrame:frame];
        NSCAssert(!memcmp(agoraPCM, expected, sizeof expected), @"Agora did not apply Phá to the mic frame");
        [agora leaveChannel:nil];
        RunMainQueue();

        TRTCCloud *trtc = [TRTCCloud new];
        trtc.manager = [MockTRTCEffectManager new];
        LMSelectVoice(LMVoiceMale);
        [trtc startLocalAudio:1];
        RunMainQueue();
        NSCAssert(trtc.formatAttempts == 2, @"TRTC did not retry the writable format after starting capture");
        NSCAssert(trtc.manager.voiceChangerType == 3, @"TRTC did not select its SDK man preset");
        NSCAssert([LMActiveVoiceRoute() isEqualToString:@"Tencent TRTC"], @"TRTC route was not tracked");
        NSCAssert(!LMHasLiveVoiceFrames() && !LMBeginVoiceCheck(),
                  @"Check Voice selected the TRTC connection before receiving a mic frame");
        LMSelectVoice(1);
        NSCAssert(trtc.manager.voiceChangerType == 3, @"TRTC did not update to the SDK man preset");
        [trtc muteLocalAudio:NO];
        RunMainQueue();
        NSCAssert(trtc.manager.voiceChangerType == 3, @"TRTC did not reapply on unmute");
        LMSelectVoice(LMVoiceDistortion);
        NSCAssert(trtc.manager.voiceChangerType == 0 && LMVoiceDistortionAvailable() && !LMVoiceDistortionActive(),
                  @"TRTC did not restore its SDK preset or enable Phá");
        TRTCAudioFrame *trtcFrame = [TRTCAudioFrame new];
        NSData *dry = [NSData dataWithBytes:original length:sizeof original];
        trtcFrame.data = dry;
        trtcFrame.sampleRate = 48000;
        trtcFrame.channels = 1;
        id<MockAudioObserver> trtcObserver = trtc.audioFrameDelegate;
        LMSelectVoice(LMVoiceFemale);
        NSCAssert(trtc.manager.voiceChangerType == 0, @"TRTC did not disable its native preset for the local Nữ processor");
        [trtcObserver onLocalProcessedAudioFrame:trtcFrame];
        NSCAssert(![trtcFrame.data isEqualToData:dry], @"TRTC did not write locally processed Nữ PCM");
        trtcFrame.data = dry;
        LMSelectVoice(LMVoiceDistortion);
        NSCAssert(LMHasLiveVoiceFrames() && LMBeginVoiceCheck(), @"Check Voice did not select the active TRTC mic");
        [trtcObserver onLocalProcessedAudioFrame:trtcFrame];
        NSCAssert(!LMCancelEmptyVoiceCheck(), @"Check Voice discarded a recording with captured mic frames");
        NSData *preview = LMEndVoiceCheck();
        NSCAssert([trtcFrame.data isEqualToData:[NSData dataWithBytes:expected length:sizeof expected]],
                  @"TRTC did not apply Phá to the mic frame");
        NSCAssert([preview isEqualToData:LMVoiceCheckWAV(expected, 480, 48000)],
                  @"Check Voice did not capture the processed Phá frame");
        NSCAssert(LMVoiceDistortionActive(), @"TRTC did not report processing its outgoing mic frame");
        LMSelectVoice(LMVoiceOriginal);
        trtcFrame.data = dry;
        [trtcObserver onLocalProcessedAudioFrame:trtcFrame];
        NSCAssert([trtcFrame.data isEqualToData:dry], @"TRTC did not return to the original mic signal");
        LMSelectVoice(LMVoiceMale);
        [trtc stopLocalAudio];
        RunMainQueue();
        NSCAssert(trtc.manager.voiceChangerType == 0 && !LMActiveVoiceRoute(), @"TRTC did not reset on mic stop");
        LMSelectVoice(LMVoiceDistortion);
        [trtc startLocalAudio:1];
        RunMainQueue();
        NSCAssert(trtc.formatAttempts == 4 && LMVoiceDistortionAvailable(), @"TRTC did not restore writable frames on mic restart");
        [trtc stopLocalAudio];
        RunMainQueue();

        puts("Live voice: Agora and TRTC route transitions, Phá, and Check Voice mic selection verified");
    }
}

#import "VoiceRoutes.h"
#include "VoicePCM.h"
#include "VoiceLive.h"
#import <objc/runtime.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <string.h>
#include <time.h>

// Objective-C encodings verified in the Litmatch 7.79.2 frameworks.
@protocol LMAgoraEngine <NSObject>
- (BOOL)setAudioDataFrame:(id)observer;
- (id)agoraAudioFrameDelegate;
- (int)setLocalVoicePitch:(double)pitch;
- (NSInteger)getConnectionState;
@end

@protocol LMAgoraFrame
- (void *)buffer;
- (NSInteger)samplesPerChannel;
- (NSInteger)channels;
- (NSInteger)bytesPerSample;
- (NSInteger)samplesPerSec;
@end

@protocol LMAgoraParams <NSObject>
- (NSInteger)sampleRate;
- (NSInteger)channel;
- (NSInteger)mode;
- (NSInteger)samplesPerCall;
- (void)setSampleRate:(NSInteger)value;
- (void)setChannel:(NSInteger)value;
- (void)setMode:(NSInteger)value;
- (void)setSamplesPerCall:(NSInteger)value;
@end

@protocol LMAgoraFrameDelegate <NSObject>
- (NSUInteger)getObservedAudioFramePosition;
- (id<LMAgoraParams>)getRecordAudioParams;
- (BOOL)onRecordAudioFrame:(id<LMAgoraFrame>)frame;
@end

@protocol LMTRTCFrame
- (NSData *)data;
- (void)setData:(NSData *)pcm;
- (NSInteger)sampleRate;
- (int)channels;
@end

@protocol LMTRTCCloud <NSObject>
- (void)setAudioFrameDelegate:(id)observer;
- (int)setLocalProcessedAudioFrameDelegateFormat:(id)format;
- (void)setVoiceChangerType:(NSInteger)value;
- (id)getAudioEffectManager;
@end

@protocol LMTRTCVoiceEffect <NSObject>
- (void)setVoiceChangerType:(NSInteger)value;
@end

@protocol LMTRTCFormat <NSObject>
- (void)setSampleRate:(NSInteger)rate;
- (void)setChannels:(int)channels;
- (void)setSamplesPerCall:(int)samples;
- (void)setMode:(NSInteger)mode;
@end

@protocol LMTRTCFrameDelegate <NSObject>
- (void)onLocalProcessedAudioFrame:(id)frame;
@end

typedef NS_ENUM(int, LMRoute) { LMNoRoute, LMAgoraRoute, LMTRTCRoute };
enum { LMAgoraReadOnly = 0, LMAgoraReadWrite = 2, LMTRTCReadWrite = 0 };
static const uint64_t LMVoiceFrameTimeoutMs = 1800;
static const uint64_t LMVoiceCheckFrameTimeoutMs = 300;
static _Atomic(int) voiceMode;
static _Atomic(uint64_t) lastFrame[3];
static _Atomic(uint64_t) lastDistortedFrame[3];
NSNotificationName const LMVoiceRouteActivatedNotification = @"LMVoiceRouteActivated";
// SDK handles and effect selections are updated on the main queue.
static __weak id<LMAgoraEngine> activeAgora;
static __weak id<LMAgoraEngine> agoraPitchOwner;
static __weak id<LMTRTCCloud> activeTRTC;
static __weak id<LMTRTCVoiceEffect> trtcEffectOwner;
static BOOL activeTRTCMic;
static IMP trtcSetAudioFrameDelegate;
static const char agoraObserverKey, trtcObserverKey, trtcDelegateKey;
static os_unfair_lock dspLock = OS_UNFAIR_LOCK_INIT;
static LMVoiceDSP agoraDSP;
static os_unfair_lock trtcDSPLock = OS_UNFAIR_LOCK_INIT;
static LMVoiceDSP trtcDSP;
static os_unfair_lock captureLock = OS_UNFAIR_LOCK_INIT;
static int16_t capturePCM[48000 * 10];
static BOOL checking;
static size_t captured;
static int captureRate;
static LMRoute captureRoute;

static uint64_t NowMs(void) {
    struct timespec now = {0};
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_nsec / 1000000;
}

static Method FindMethod(Class cls, SEL sel, const char *types) {
    Method method = class_getInstanceMethod(cls, sel);
    return method && strcmp(method_getTypeEncoding(method), types) == 0 ? method : NULL;
}

static LMRoute RecentFrameRoute(uint64_t timeoutMs) {
    uint64_t agora = atomic_load(&lastFrame[LMAgoraRoute]);
    uint64_t trtc = atomic_load(&lastFrame[LMTRTCRoute]);
    uint64_t latest = MAX(agora, trtc);
    if (!latest || NowMs() - latest > timeoutMs) return LMNoRoute;
    return agora > trtc ? LMAgoraRoute : LMTRTCRoute;
}

static LMRoute ActiveRoute(void) {
    LMRoute route = RecentFrameRoute(LMVoiceFrameTimeoutMs);
    if (route) return route;
    if (activeTRTCMic && activeTRTC) return LMTRTCRoute;
    id<LMAgoraEngine> engine = activeAgora;
    // AgoraConnectionStateConnected in AgoraRtcKit 3.7.3.
    if (FindMethod(object_getClass(engine), @selector(getConnectionState), "q16@0:8") &&
        [engine getConnectionState] == 3) return LMAgoraRoute;
    return LMNoRoute;
}

NSString *LMActiveVoiceRoute(void) {
    switch (ActiveRoute()) {
        case LMAgoraRoute: return @"Agora";
        case LMTRTCRoute: return @"Tencent TRTC";
        default: return nil;
    }
}

static void ReceivePCM(LMRoute source, const int16_t *pcm, size_t frames, int rate, int channels, BOOL distorted) {
    uint64_t now = NowMs();
    atomic_store(&lastFrame[source], now);
    if (distorted) atomic_store(&lastDistortedFrame[source], now);
    if (!os_unfair_lock_trylock(&captureLock)) return;
    if (checking && captureRoute == source) {
        if (captureRate == 0) captureRate = rate;
        if (captureRate == rate) {
            size_t available = (size_t)rate * 10 - captured;
            size_t count = MIN(frames, available);
            if (channels == 1) {
                memcpy(capturePCM + captured, pcm, count * sizeof *pcm);
            } else {
                for (size_t i = 0; i < count; i++)
                    capturePCM[captured + i] = (int16_t)(((int)pcm[i * 2] + pcm[i * 2 + 1]) / 2);
            }
            captured += count;
        }
    }
    os_unfair_lock_unlock(&captureLock);
}

BOOL LMHasLiveVoiceFrames(void) {
    return RecentFrameRoute(LMVoiceCheckFrameTimeoutMs) != LMNoRoute;
}

BOOL LMBeginVoiceCheck(void) {
    os_unfair_lock_lock(&captureLock);
    captured = 0;
    captureRate = 0;
    captureRoute = RecentFrameRoute(LMVoiceCheckFrameTimeoutMs);
    BOOL started = captureRoute != LMNoRoute;
    checking = started;
    os_unfair_lock_unlock(&captureLock);
    return started;
}

BOOL LMCancelEmptyVoiceCheck(void) {
    os_unfair_lock_lock(&captureLock);
    BOOL empty = checking && captured == 0;
    if (empty) checking = NO;
    os_unfair_lock_unlock(&captureLock);
    return empty;
}

static void WriteLE(uint8_t *out, uint32_t data, size_t len) {
    for (size_t b = 0; b < len; b++) out[b] = (uint8_t)(data >> (b * 8));
}

NSData *LMVoiceCheckWAV(const int16_t *pcm, size_t frames, int rate) {
    if (!pcm || !frames || rate < 8000 || rate > 48000 || frames > (size_t)rate * 10) return nil;
    uint8_t header[44] = {0};
    uint32_t bytes = (uint32_t)(frames * sizeof *pcm);
    memcpy(header, "RIFF", 4);
    WriteLE(header + 4, bytes + 36, 4);
    memcpy(header + 8, "WAVEfmt ", 8);
    WriteLE(header + 16, 16, 4);
    WriteLE(header + 20, 1, 2);
    WriteLE(header + 22, 1, 2);
    WriteLE(header + 24, (uint32_t)rate, 4);
    WriteLE(header + 28, (uint32_t)rate * 2, 4);
    WriteLE(header + 32, 2, 2);
    WriteLE(header + 34, 16, 2);
    memcpy(header + 36, "data", 4);
    WriteLE(header + 40, bytes, 4);
    NSMutableData *wav = [NSMutableData dataWithCapacity:sizeof header + bytes];
    [wav appendBytes:header length:sizeof header];
    [wav appendBytes:pcm length:bytes];
    return wav;
}

NSData *LMEndVoiceCheck(void) {
    os_unfair_lock_lock(&captureLock);
    checking = NO;
    NSData *wav = LMVoiceCheckWAV(capturePCM, captured, captureRate);
    captured = 0;
    os_unfair_lock_unlock(&captureLock);
    return wav;
}

@interface LMAgoraObserver : NSObject
@property(nonatomic, strong) id<LMAgoraParams> params;
@property(nonatomic, readonly) LMFemaleVoice *femaleVoice;
@property(nonatomic, weak) id<LMAgoraFrameDelegate> upstream;
@property(atomic) BOOL usesSDKPitch;
@property(atomic) BOOL muted;
@property(atomic) BOOL forwardsRecordFrames;
- (instancetype)initWithUpstream:(id<LMAgoraFrameDelegate>)upstream;
@end

@implementation LMAgoraObserver
- (instancetype)initWithUpstream:(id<LMAgoraFrameDelegate>)upstream {
    if (!(self = [super init])) return nil;
    id<LMAgoraParams> params = [NSClassFromString(@"AgoraAudioParam") new];
    if (![params respondsToSelector:@selector(setSampleRate:)] ||
        ![params respondsToSelector:@selector(setChannel:)] ||
        ![params respondsToSelector:@selector(setMode:)] ||
        ![params respondsToSelector:@selector(setSamplesPerCall:)]) return nil;
    [params setSampleRate:48000];
    [params setChannel:1];
    [params setMode:LMAgoraReadWrite];
    [params setSamplesPerCall:480];
    self.params = params;
    _femaleVoice = LMCreateFemaleVoice();
    self.upstream = upstream;
    self.forwardsRecordFrames = YES;
    return self;
}
- (void)dealloc { LMDestroyFemaleVoice(_femaleVoice); }
- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.upstream respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    id upstream = self.upstream;
    return [upstream respondsToSelector:selector] ? upstream : [super forwardingTargetForSelector:selector];
}
- (NSUInteger)getObservedAudioFramePosition {
    id<LMAgoraFrameDelegate> upstream = self.upstream;
    const NSUInteger record = 1u << 1, playback = 1u << 0;
    NSUInteger positions = [upstream respondsToSelector:_cmd] ? [upstream getObservedAudioFramePosition] : record | playback;
    self.forwardsRecordFrames = (positions & record) != 0;
    return upstream ? record | positions : record;
}
- (id)getRecordAudioParams {
    id<LMAgoraFrameDelegate> upstream = self.forwardsRecordFrames ? self.upstream : nil;
    id<LMAgoraParams> requested = [upstream respondsToSelector:_cmd] ? [upstream getRecordAudioParams] : nil;
    if (!requested) return self.params;
    if ([requested mode] != LMAgoraReadOnly) return requested;
    id<LMAgoraParams> writable = [NSClassFromString(@"AgoraAudioParam") new];
    [writable setSampleRate:[requested sampleRate]];
    [writable setChannel:[requested channel]];
    [writable setSamplesPerCall:[requested samplesPerCall]];
    [writable setMode:LMAgoraReadWrite];
    return writable;
}
- (BOOL)onRecordAudioFrame:(id<LMAgoraFrame>)frame {
    id<LMAgoraFrameDelegate> upstream = self.forwardsRecordFrames ? self.upstream : nil;
    BOOL accepted = ![upstream respondsToSelector:_cmd] || [upstream onRecordAudioFrame:frame];
    if (!accepted) return NO;
    NSInteger rate = [frame samplesPerSec];
    NSInteger channels = [frame channels];
    NSInteger frames = [frame samplesPerChannel];
    int16_t *pcm = [frame buffer];
    if (!pcm || [frame bytesPerSample] != 2 || frames <= 0 || frames > 4800 ||
        channels < 1 || channels > 2 || rate < 8000 || rate > 48000) return YES;
    BOOL distorted = NO;
    if (os_unfair_lock_trylock(&dspLock)) {
        int mode = atomic_load(&voiceMode);
        if (mode != LMVoiceDistortion && self.usesSDKPitch) mode = LMVoiceOriginal;
        if (mode != LMVoiceFemale) LMResetFemaleVoice(self.femaleVoice);
        if (mode == LMVoiceFemale && LMProcessFemaleVoice(self.femaleVoice, pcm, (size_t)frames, (int)rate, (int)channels)) {
            agoraDSP.mode = LMVoiceOriginal;
        } else {
            LMProcessVoice(&agoraDSP, pcm, (size_t)frames, (int)rate, (int)channels, mode);
        }
        distorted = mode == LMVoiceDistortion;
        os_unfair_lock_unlock(&dspLock);
    }
    if (!self.muted) ReceivePCM(LMAgoraRoute, pcm, (size_t)frames, (int)rate, (int)channels, distorted);
    return YES;
}
@end

@interface LMTRTCObserver : NSObject
@property(nonatomic, weak) id<LMTRTCFrameDelegate> upstream;
@property(nonatomic, readonly) LMFemaleVoice *femaleVoice;
@property(atomic) int softwareMode;
@property(atomic) BOOL supportsProcessing;
@property(atomic) BOOL muted;
@property(atomic) BOOL registered;
@end

@implementation LMTRTCObserver
- (instancetype)init {
    if ((self = [super init])) _femaleVoice = LMCreateFemaleVoice();
    return self;
}
- (void)dealloc { LMDestroyFemaleVoice(_femaleVoice); }
- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.upstream respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    id upstream = self.upstream;
    return [upstream respondsToSelector:selector] ? upstream : [super forwardingTargetForSelector:selector];
}
- (void)onLocalProcessedAudioFrame:(id<LMTRTCFrame>)frame {
    id<LMTRTCFrameDelegate> upstream = self.upstream;
    if ([upstream respondsToSelector:_cmd]) [upstream onLocalProcessedAudioFrame:frame];
    NSData *data = [frame data];
    NSInteger rate = [frame sampleRate];
    int channels = [frame channels];
    if (!data.length || channels < 1 || channels > 2 || rate < 8000 || rate > 48000) return;
    size_t stride = sizeof(int16_t) * (size_t)channels;
    if (data.length % stride || data.length / stride > 4800) return;
    BOOL distorted = NO;
    if (self.supportsProcessing && os_unfair_lock_trylock(&trtcDSPLock)) {
        int mode = self.softwareMode;
        if (mode != LMVoiceFemale) LMResetFemaleVoice(self.femaleVoice);
        if (mode != LMVoiceOriginal) {
            NSMutableData *adjusted = [data mutableCopy];
            int16_t *pcm = adjusted.mutableBytes;
            if (pcm) {
                if (mode == LMVoiceFemale && LMProcessFemaleVoice(self.femaleVoice, pcm, data.length / stride, (int)rate, channels)) {
                    trtcDSP.mode = LMVoiceOriginal;
                } else {
                    LMProcessVoice(&trtcDSP, pcm, data.length / stride, (int)rate, channels, mode);
                }
                [frame setData:adjusted];
                data = adjusted;
                distorted = mode == LMVoiceDistortion;
            }
        } else {
            trtcDSP.mode = LMVoiceOriginal;
        }
        os_unfair_lock_unlock(&trtcDSPLock);
    }
    if (!self.muted) ReceivePCM(LMTRTCRoute, data.bytes, data.length / stride, (int)rate, channels, distorted);
}
@end

BOOL LMVoiceDistortionActive(void) {
    if (atomic_load(&voiceMode) != LMVoiceDistortion || !LMVoiceDistortionAvailable()) return NO;
    uint64_t last = atomic_load(&lastDistortedFrame[ActiveRoute()]);
    return last && NowMs() - last <= LMVoiceFrameTimeoutMs;
}

BOOL LMVoiceDistortionAvailable(void) {
    switch (ActiveRoute()) {
        case LMAgoraRoute: {
            id<LMAgoraEngine> engine = activeAgora;
            if (!engine) return NO;
            id observer = objc_getAssociatedObject(engine, &agoraObserverKey);
            return observer && [engine agoraAudioFrameDelegate] == observer;
        }
        case LMTRTCRoute: {
            id<LMTRTCCloud> cloud = activeTRTC;
            if (!cloud) return NO;
            LMTRTCObserver *observer = objc_getAssociatedObject(cloud, &trtcObserverKey);
            return observer.supportsProcessing;
        }
        default: return NO;
    }
}

static void AttachAgora(id<LMAgoraEngine> engine) {
    if (![engine respondsToSelector:@selector(agoraAudioFrameDelegate)] ||
        ![engine respondsToSelector:@selector(setAudioDataFrame:)]) return;
    id<LMAgoraFrameDelegate> upstream = [engine agoraAudioFrameDelegate];
    id installed = objc_getAssociatedObject(engine, &agoraObserverKey);
    if (installed && upstream == installed) return;
    LMAgoraObserver *observer = [[LMAgoraObserver alloc] initWithUpstream:upstream];
    if (observer && [engine setAudioDataFrame:observer]) {
        objc_setAssociatedObject(engine, &agoraObserverKey, observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void ResetAgora(id engine) {
    os_unfair_lock_lock(&dspLock);
    LMAgoraObserver *observer = objc_getAssociatedObject(engine, &agoraObserverKey);
    LMResetFemaleVoice(observer.femaleVoice);
    memset(&agoraDSP, 0, sizeof agoraDSP);
    os_unfair_lock_unlock(&dspLock);
    atomic_store(&lastFrame[LMAgoraRoute], 0);
    atomic_store(&lastDistortedFrame[LMAgoraRoute], 0);
}

static void ApplyAgora(void) {
    id<LMAgoraEngine> engine = activeAgora;
    if (!engine) return;
    LMAgoraObserver *observer = objc_getAssociatedObject(engine, &agoraObserverKey);
    int mode = atomic_load(&voiceMode);
    BOOL softwareFemale = mode == LMVoiceFemale && observer.femaleVoice && [engine agoraAudioFrameDelegate] == observer;
    if (mode == LMVoiceDistortion || softwareFemale) mode = LMVoiceOriginal;
    if ((!mode && agoraPitchOwner != engine) ||
        !FindMethod(object_getClass(engine), @selector(setLocalVoicePitch:), "i24@0:8d16")) {
        observer.usesSDKPitch = NO;
        return;
    }
    observer.usesSDKPitch = YES;
    if ([engine setLocalVoicePitch:LMVoicePitchRatio(mode)] == 0) {
        agoraPitchOwner = mode ? engine : nil;
    } else if (agoraPitchOwner == engine && [engine setLocalVoicePitch:1.0] == 0) {
        agoraPitchOwner = nil;
    }
    observer.usesSDKPitch = agoraPitchOwner == engine;
}

static void AgoraReady(id<LMAgoraEngine> engine) {
    dispatch_async(dispatch_get_main_queue(), ^{
        activeAgora = engine;
        ApplyAgora();
        [NSNotificationCenter.defaultCenter postNotificationName:LMVoiceRouteActivatedNotification object:nil];
    });
}

static void ApplyTRTC(void) {
    id<LMTRTCCloud> cloud = activeTRTC;
    if (!activeTRTCMic || !cloud) return;
    id<LMTRTCVoiceEffect> target = nil;
    if (FindMethod(object_getClass(cloud), @selector(getAudioEffectManager), "@16@0:8")) {
        target = [cloud getAudioEffectManager];
    }
    SEL change = @selector(setVoiceChangerType:);
    if (!FindMethod(object_getClass(target), change, "v24@0:8q16")) target = (id<LMTRTCVoiceEffect>)cloud;
    if (!FindMethod(object_getClass(target), change, "v24@0:8q16")) target = nil;

    LMTRTCObserver *observer = objc_getAssociatedObject(cloud, &trtcObserverKey);
    int mode = atomic_load(&voiceMode);
    BOOL softwareFemale = mode == LMVoiceFemale && observer.supportsProcessing && observer.femaleVoice;
    observer.softwareMode = (!target || mode == LMVoiceDistortion || softwareFemale) ? mode : LMVoiceOriginal;
    if (mode == LMVoiceDistortion || softwareFemale) mode = LMVoiceOriginal;
    if (target && (mode || trtcEffectOwner == target)) {
        static const NSInteger modes[] = {0, 3, 2}; // TXVoiceChangeType: off, uncle, girl.
        [target setVoiceChangerType:modes[mode]];
        trtcEffectOwner = mode ? target : nil;
    }
}

static void AttachTRTC(id<LMTRTCCloud> cloud) {
    if (!cloud || !trtcSetAudioFrameDelegate) return;
    LMTRTCObserver *observer = objc_getAssociatedObject(cloud, &trtcObserverKey);
    if (!observer) {
        observer = [LMTRTCObserver new];
        NSPointerArray *saved = objc_getAssociatedObject(cloud, &trtcDelegateKey);
        if (saved.count) observer.upstream = (__bridge id)[saved pointerAtIndex:0];
        objc_setAssociatedObject(cloud, &trtcObserverKey, observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!observer.registered) {
        SEL selector = @selector(setAudioFrameDelegate:);
        ((void (*)(id, SEL, id))trtcSetAudioFrameDelegate)(cloud, selector, observer);
        observer.registered = YES;
    }
    if (atomic_load(&voiceMode) == LMVoiceDistortion) observer.softwareMode = LMVoiceDistortion;
    if (observer.supportsProcessing || [observer.upstream respondsToSelector:@selector(onLocalProcessedAudioFrame:)]) return;
    id<LMTRTCFormat> format = [NSClassFromString(@"TRTCAudioFrameDelegateFormat") new];
    if ([format respondsToSelector:@selector(setMode:)] &&
        [format respondsToSelector:@selector(setSampleRate:)] &&
        [format respondsToSelector:@selector(setChannels:)] &&
        [format respondsToSelector:@selector(setSamplesPerCall:)] &&
        FindMethod(object_getClass(cloud), @selector(setLocalProcessedAudioFrameDelegateFormat:), "i24@0:8@16") &&
        [NSClassFromString(@"TRTCAudioFrame") instancesRespondToSelector:@selector(setData:)]) {
        [format setSampleRate:48000];
        [format setChannels:1];
        [format setSamplesPerCall:960];
        [format setMode:LMTRTCReadWrite];
        observer.supportsProcessing = [cloud setLocalProcessedAudioFrameDelegateFormat:format] == 0;
    }
}

void LMSelectVoice(NSUInteger voice) {
    if (voice > LMVoiceDistortion) return;
    int previous = atomic_exchange(&voiceMode, (int)voice);
    if (previous != (int)voice) {
        atomic_store(&lastDistortedFrame[LMAgoraRoute], 0);
        atomic_store(&lastDistortedFrame[LMTRTCRoute], 0);
        if (previous == LMVoiceFemale || voice == LMVoiceFemale) {
            id<LMAgoraEngine> engine = activeAgora;
            id<LMTRTCCloud> cloud = activeTRTC;
            if (engine) {
                LMAgoraObserver *observer = objc_getAssociatedObject(engine, &agoraObserverKey);
                os_unfair_lock_lock(&dspLock);
                LMResetFemaleVoice(observer.femaleVoice);
                os_unfair_lock_unlock(&dspLock);
            }
            if (cloud) {
                LMTRTCObserver *observer = objc_getAssociatedObject(cloud, &trtcObserverKey);
                os_unfair_lock_lock(&trtcDSPLock);
                LMResetFemaleVoice(observer.femaleVoice);
                os_unfair_lock_unlock(&trtcDSPLock);
            }
        }
    }
    if (voice == LMVoiceDistortion || voice == LMVoiceFemale) {
        AttachAgora(activeAgora);
        if (activeTRTCMic) AttachTRTC(activeTRTC);
    }
    ApplyAgora();
    ApplyTRTC();
}

static void InstallAgora(void) {
    static BOOL installed;
    if (installed) return;
    Class cls = NSClassFromString(@"AgoraRtcEngineKit");
    SEL join = NSSelectorFromString(@"joinChannelByToken:channelId:info:uid:options:joinSuccess:");
    Method method = FindMethod(cls, join, "i64@0:8@16@24@32Q40@48@?56");
    SEL legacy = NSSelectorFromString(@"joinChannelByToken:channelId:info:uid:joinSuccess:");
    Method legacyMethod = FindMethod(cls, legacy, "i56@0:8@16@24@32Q40@?48");
    SEL optionsOnly = NSSelectorFromString(@"joinChannelByToken:channelId:info:uid:options:");
    Method optionsMethod = FindMethod(cls, optionsOnly, "i56@0:8@16@24@32Q40@48");
    if (!method && !legacyMethod && !optionsMethod) return;
    if (method) {
        IMP original = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^int(id engine, id token, id channel,
            id info, NSUInteger uid, id options, id complete) {
            ResetAgora(engine);
            AttachAgora(engine);
            int result = ((int (*)(id, SEL, id, id, id, NSUInteger, id, id))original)(
                engine, join, token, channel, info, uid, options, complete);
            if (result == 0) AgoraReady(engine);
            return result;
        }));
    }
    if (legacyMethod) {
        IMP prior = method_getImplementation(legacyMethod);
        method_setImplementation(legacyMethod, imp_implementationWithBlock(^int(id engine, id token, id channel,
            id info, NSUInteger uid, id complete) {
            ResetAgora(engine);
            AttachAgora(engine);
            int result = ((int (*)(id, SEL, id, id, id, NSUInteger, id))prior)(
                engine, legacy, token, channel, info, uid, complete);
            if (result == 0) AgoraReady(engine);
            return result;
        }));
    }
    if (optionsMethod) {
        IMP prior = method_getImplementation(optionsMethod);
        method_setImplementation(optionsMethod, imp_implementationWithBlock(^int(id engine, id token, id channel,
            id info, NSUInteger uid, id options) {
            ResetAgora(engine);
            AttachAgora(engine);
            int result = ((int (*)(id, SEL, id, id, id, NSUInteger, id))prior)(
                engine, optionsOnly, token, channel, info, uid, options);
            if (result == 0) AgoraReady(engine);
            return result;
        }));
    }
    SEL role = NSSelectorFromString(@"setClientRole:");
    method = FindMethod(cls, role, "i24@0:8q16");
    if (method) {
        IMP prior = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^int(id engine, NSInteger value) {
            AttachAgora(engine);
            int result = ((int (*)(id, SEL, NSInteger))prior)(engine, role, value);
            if (result == 0) AgoraReady(engine);
            return result;
        }));
    }
    SEL roleOptions = NSSelectorFromString(@"setClientRole:options:");
    method = FindMethod(cls, roleOptions, "i32@0:8q16@24");
    if (method) {
        IMP prior = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^int(id engine, NSInteger value, id options) {
            AttachAgora(engine);
            int result = ((int (*)(id, SEL, NSInteger, id))prior)(engine, roleOptions, value, options);
            if (result == 0) AgoraReady(engine);
            return result;
        }));
    }
    SEL enable = NSSelectorFromString(@"enableLocalAudio:");
    method = FindMethod(cls, enable, "i20@0:8B16");
    if (method) {
        IMP prior = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^int(id engine, bool enabled) {
            if (enabled) AttachAgora(engine);
            int result = ((int (*)(id, SEL, bool))prior)(engine, enable, enabled);
            if (result == 0 && enabled) AgoraReady(engine);
            if (result == 0 && !enabled) {
                atomic_store(&lastFrame[LMAgoraRoute], 0);
                atomic_store(&lastDistortedFrame[LMAgoraRoute], 0);
            }
            return result;
        }));
    }
    SEL mute = NSSelectorFromString(@"muteLocalAudioStream:");
    method = FindMethod(cls, mute, "i20@0:8B16");
    if (method) {
        IMP prior = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^int(id engine, bool muted) {
            if (!muted) AttachAgora(engine);
            int result = ((int (*)(id, SEL, bool))prior)(engine, mute, muted);
            if (result == 0) {
                LMAgoraObserver *observer = objc_getAssociatedObject(engine, &agoraObserverKey);
                observer.muted = muted;
                if (muted) {
                    atomic_store(&lastFrame[LMAgoraRoute], 0);
                    atomic_store(&lastDistortedFrame[LMAgoraRoute], 0);
                } else {
                    AgoraReady(engine);
                }
            }
            return result;
        }));
    }
    SEL leave = NSSelectorFromString(@"leaveChannel:");
    method = FindMethod(cls, leave, "i24@0:8@?16");
    if (method) {
        IMP prior = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^int(id engine, id complete) {
            int result = ((int (*)(id, SEL, id))prior)(engine, leave, complete);
            if (result == 0) {
                ResetAgora(engine);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (activeAgora == engine) activeAgora = nil;
                    if (agoraPitchOwner == engine && [(id<LMAgoraEngine>)engine setLocalVoicePitch:1.0] == 0) {
                        agoraPitchOwner = nil;
                        LMAgoraObserver *observer = objc_getAssociatedObject(engine, &agoraObserverKey);
                        observer.usesSDKPitch = NO;
                    }
                });
            }
            return result;
        }));
    }
    installed = YES;
}

static void TRTCStarted(id cloud) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // Some SDK versions route the legacy start through startLocalAudio:.
        if (activeTRTC == cloud && activeTRTCMic) {
            ApplyTRTC();
            return;
        }
        activeTRTC = cloud;
        activeTRTCMic = YES;
        ApplyTRTC();
        [NSNotificationCenter.defaultCenter postNotificationName:LMVoiceRouteActivatedNotification object:nil];
    });
}

static void InstallTRTC(void) {
    static BOOL installed;
    if (installed) return;
    Class cls = NSClassFromString(@"TRTCCloud");
    SEL setDelegate = @selector(setAudioFrameDelegate:);
    SEL start = NSSelectorFromString(@"startLocalAudio:");
    Method setter = FindMethod(cls, setDelegate, "v24@0:8@16");
    Method starter = FindMethod(cls, start, "v24@0:8q16");
    if (!setter || !starter) return;

    IMP setOriginal = method_getImplementation(setter);
    trtcSetAudioFrameDelegate = setOriginal;
    method_setImplementation(setter, imp_implementationWithBlock(^(id cloud, id delegate) {
        LMTRTCObserver *observer = objc_getAssociatedObject(cloud, &trtcObserverKey);
        if (observer) {
            observer.upstream = delegate;
        } else {
            objc_setAssociatedObject(cloud, &trtcDelegateKey,
                [NSPointerArray weakObjectsPointerArray], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            NSPointerArray *saved = objc_getAssociatedObject(cloud, &trtcDelegateKey);
            [saved addPointer:(__bridge void *)delegate];
        }
        ((void (*)(id, SEL, id))setOriginal)(cloud, setDelegate, observer ?: delegate);
        observer.registered = YES;
    }));

    IMP startOriginal = method_getImplementation(starter);
    method_setImplementation(starter, imp_implementationWithBlock(^(id cloud, NSInteger quality) {
        AttachTRTC(cloud);
        ((void (*)(id, SEL, NSInteger))startOriginal)(cloud, start, quality);
        AttachTRTC(cloud);
        TRTCStarted(cloud);
    }));

    SEL legacy = NSSelectorFromString(@"startLocalAudio");
    Method legacyStart = FindMethod(cls, legacy, "v16@0:8");
    if (legacyStart) {
        IMP prior = method_getImplementation(legacyStart);
        method_setImplementation(legacyStart, imp_implementationWithBlock(^(id cloud) {
            AttachTRTC(cloud);
            ((void (*)(id, SEL))prior)(cloud, legacy);
            AttachTRTC(cloud);
            TRTCStarted(cloud);
        }));
    }
    SEL mute = NSSelectorFromString(@"muteLocalAudio:");
    Method muteMethod = FindMethod(cls, mute, "v20@0:8B16");
    if (muteMethod) {
        IMP prior = method_getImplementation(muteMethod);
        method_setImplementation(muteMethod, imp_implementationWithBlock(^(id cloud, bool muted) {
            if (!muted) AttachTRTC(cloud);
            ((void (*)(id, SEL, bool))prior)(cloud, mute, muted);
            LMTRTCObserver *observer = objc_getAssociatedObject(cloud, &trtcObserverKey);
            observer.muted = muted;
            if (!muted) {
                AttachTRTC(cloud);
                TRTCStarted(cloud);
            } else {
                atomic_store(&lastFrame[LMTRTCRoute], 0);
                atomic_store(&lastDistortedFrame[LMTRTCRoute], 0);
            }
        }));
    }
    for (NSString *name in @[@"stopLocalAudio", @"exitRoom"]) {
        SEL finish = NSSelectorFromString(name);
        Method method = FindMethod(cls, finish, "v16@0:8");
        if (!method) continue;
        IMP prior = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id cloud) {
            ((void (*)(id, SEL))prior)(cloud, finish);
            LMTRTCObserver *observer = objc_getAssociatedObject(cloud, &trtcObserverKey);
            observer.softwareMode = LMVoiceOriginal;
            observer.supportsProcessing = NO;
            observer.registered = NO;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (activeTRTC == cloud) {
                    activeTRTCMic = NO;
                    [trtcEffectOwner setVoiceChangerType:0];
                    trtcEffectOwner = nil;
                    activeTRTC = nil;
                    os_unfair_lock_lock(&trtcDSPLock);
                    LMResetFemaleVoice(observer.femaleVoice);
                    memset(&trtcDSP, 0, sizeof trtcDSP);
                    os_unfair_lock_unlock(&trtcDSPLock);
                    atomic_store(&lastFrame[LMTRTCRoute], 0);
                    atomic_store(&lastDistortedFrame[LMTRTCRoute], 0);
                }
            });
        }));
    }
    installed = YES;
}

void LMInstallVoiceHooks(void) {
    InstallAgora();
    InstallTRTC();
}

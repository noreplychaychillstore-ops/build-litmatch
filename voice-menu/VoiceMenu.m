#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <math.h>
#import <string.h>
#import "VoiceRoutes.h"
#include "VoicePCM.h"
#import "SeedVoiceClient.h"
#include "VoicePreview.h"
#include "ThreeFingerTap.h"
#if LM_OPENVOICE_ASSETS
#import "VoiceNeural.h"
#endif

@interface VoiceMenu : NSObject <AVAudioRecorderDelegate, AVAudioPlayerDelegate>
@property(nonatomic, weak) UIView *overlay;
@property(nonatomic, weak) UILabel *status;
@property(nonatomic, weak) UIStackView *checkPanel;
@property(nonatomic, strong) NSTimer *bannerTimer;
@property(nonatomic, strong) NSHashTable<UIView *> *hiddenBanners;
@property(nonatomic, weak) UIButton *recordButton;
@property(nonatomic, weak) UIButton *playButton;
@property(nonatomic, weak) UISegmentedControl *previewPreset;
@property(nonatomic, weak) UISwitch *radioPreview;
@property(nonatomic) BOOL playingRadio;
@property(nonatomic, weak) UIButton *seedPairingButton;
@property(nonatomic, weak) UITextField *seedPairingField;
@property(nonatomic, strong) NSURLSessionDataTask *seedTask;
@property(nonatomic, strong) NSData *voiceCheck;
@property(nonatomic) BOOL localVoiceCheck;
@property(nonatomic) BOOL recording;
@property(nonatomic) BOOL requestingMicrophone;
@property(nonatomic, strong) NSURL *pendingPreview;
@property(nonatomic) NSUInteger selectedVoice;
@property(nonatomic, strong) AVAudioRecorder *recorder;
@property(nonatomic, strong) AVAudioPlayer *player;
@property(nonatomic, strong) NSTimer *recordTimer;
@property(nonatomic, strong) NSTimer *distortionStatusTimer;
@property(nonatomic, copy) AVAudioSessionCategory previousAudioCategory;
@property(nonatomic, copy) AVAudioSessionMode previousAudioMode;
@property(nonatomic) AVAudioSessionRouteSharingPolicy previousAudioPolicy;
@property(nonatomic) AVAudioSessionCategoryOptions previousAudioOptions;
@property(nonatomic, weak) UIStackView *presetRows;
@property(nonatomic, copy) NSArray<UIButton *> *choices;
- (void)attach:(NSNotification *)notification;
- (UIWindow *)windowForMenuTap:(UIEvent *)event;
- (void)toggleMenuInWindow:(UIWindow *)window;
- (void)showInWindow:(UIWindow *)window;
- (void)attachWindow:(UIWindow *)window;
- (void)background:(NSNotification *)notification;
- (void)audioInterrupted:(NSNotification *)notification;
- (void)voiceRouteActivated:(NSNotification *)notification;
@end

static const int LMPreviewRate = 48000;
static const NSTimeInterval LMVoiceCheckDuration = 10;
static NSString *const SeedPairingSetting = @"LMSeedPairing";
static NSString *const SeedPresetSetting = @"LMSeedPreset";
static const AVAudioSessionCategoryOptions LMPreviewAudioOptions =
    AVAudioSessionCategoryOptionDefaultToSpeaker | AVAudioSessionCategoryOptionMixWithOthers;

static NSData *ReadMicPreview(NSURL *url, NSUInteger voice) {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:url
        commonFormat:AVAudioPCMFormatInt16 interleaved:NO error:NULL];
    int rate = (int)file.processingFormat.sampleRate;
    if (file.length <= 0 || rate < 8000 || rate > 48000 || file.processingFormat.channelCount != 1) return nil;
    AVAudioFramePosition frames = MIN(file.length, (AVAudioFramePosition)(rate * LMVoiceCheckDuration));
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
        frameCapacity:(AVAudioFrameCount)frames];
    if (!buffer || ![file readIntoBuffer:buffer error:NULL] || !buffer.int16ChannelData) return nil;
    int16_t *samples = buffer.int16ChannelData[0];
    if (voice == LMVoiceDistortion) {
        LMVoiceDSP dsp = {0};
        LMProcessVoice(&dsp, samples, buffer.frameLength, rate, 1, LMVoiceDistortion);
        return LMVoiceCheckWAV(samples, buffer.frameLength, rate);
    }
#if LM_OPENVOICE_ASSETS
    if (voice == LMVoiceFemale) {
        NSError *error = nil;
        NSData *audio = LMRenderReferencePCM(samples, buffer.frameLength, rate, &error);
        if (!audio) {
            if (error) NSLog(@"OpenVoice preview: %@ (%ld)", error.domain, (long)error.code);
            return nil;
        }
        return LMVoiceCheckWAV(audio.bytes, audio.length / sizeof(int16_t), LMNeuralVoiceRate);
    }
#endif
    if (!LMRenderVoicePreview(samples, buffer.frameLength, rate, (int)voice)) return nil;
    return LMVoiceCheckWAV(samples, buffer.frameLength, rate);
}

static NSData *RadioPlaybackCopy(NSData *wav) {
    // All preview paths produce a canonical mono PCM16 WAV.
    if (wav.length <= 44 || (wav.length - 44) % 2) return nil;
    const uint8_t *bytes = wav.bytes;
    if (memcmp(bytes, "RIFF", 4) || memcmp(bytes + 8, "WAVEfmt ", 8) || memcmp(bytes + 36, "data", 4) ||
        bytes[16] != 16 || bytes[20] != 1 || bytes[22] != 1 || bytes[34] != 16) return nil;
    uint32_t rate = (uint32_t)bytes[24] | (uint32_t)bytes[25] << 8 |
        (uint32_t)bytes[26] << 16 | (uint32_t)bytes[27] << 24;
    if (rate < 8000 || rate > 48000) return nil;
    NSMutableData *copy = [wav mutableCopy];
    LMRenderRadioPreview((int16_t *)((uint8_t *)copy.mutableBytes + 44), (copy.length - 44) / 2, (int)rate);
    return copy;
}

static UIColor *Accent(void) {
    return [UIColor colorWithRed:0.23 green:0.91 blue:0.96 alpha:1];
}

@interface LMRGBCredit : UIView
- (instancetype)initWithText:(NSString *)text;
@end

@implementation LMRGBCredit
+ (Class)layerClass {
    return CAGradientLayer.class;
}

- (instancetype)initWithText:(NSString *)text {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        UILabel *glyphs = [UILabel new];
        glyphs.text = text;
        glyphs.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold];
        glyphs.textColor = UIColor.whiteColor;
        glyphs.backgroundColor = UIColor.clearColor;
        glyphs.opaque = NO;
        glyphs.adjustsFontSizeToFitWidth = YES;
        glyphs.minimumScaleFactor = 0.75;
        self.maskView = glyphs;
        self.isAccessibilityElement = YES;
        self.accessibilityLabel = text;
        self.accessibilityTraits = UIAccessibilityTraitStaticText;
    }
    return self;
}

- (CGSize)intrinsicContentSize {
    return CGSizeMake(UIViewNoIntrinsicMetric, self.maskView.intrinsicContentSize.height);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.maskView.frame = self.bounds;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    CAGradientLayer *gradient = (CAGradientLayer *)self.layer;
    [gradient removeAnimationForKey:@"rgb"];
    gradient.startPoint = CGPointMake(0, 0.5);
    gradient.endPoint = CGPointMake(1, 0.5);
    NSArray<UIColor *> *palette = @[
        [UIColor colorWithRed:1 green:0.24 blue:0.38 alpha:1],
        [UIColor colorWithRed:1 green:0.78 blue:0.23 alpha:1],
        [UIColor colorWithRed:0.31 green:0.97 blue:0.52 alpha:1],
        [UIColor colorWithRed:0.18 green:0.86 blue:1 alpha:1],
        [UIColor colorWithRed:0.41 green:0.45 blue:1 alpha:1],
        [UIColor colorWithRed:0.89 green:0.32 blue:1 alpha:1],
    ];
    NSMutableArray *stages = [NSMutableArray arrayWithCapacity:palette.count + 1];
    for (NSUInteger phase = 0; phase <= palette.count; phase++) {
        NSMutableArray *colors = [NSMutableArray arrayWithCapacity:palette.count];
        for (NSUInteger i = 0; i < palette.count; i++)
            [colors addObject:(__bridge id)palette[(i + palette.count - phase) % palette.count].CGColor];
        [stages addObject:colors];
    }
    gradient.colors = stages.firstObject;
    if (self.window && !UIAccessibilityIsReduceMotionEnabled()) {
        CAKeyframeAnimation *cycle = [CAKeyframeAnimation animationWithKeyPath:@"colors"];
        cycle.values = stages;
        cycle.calculationMode = kCAAnimationLinear;
        cycle.duration = 1.2;
        cycle.repeatCount = HUGE_VALF;
        [gradient addAnimation:cycle forKey:@"rgb"];
    }
}
@end

static NSString *const BannerSetting = @"LMVoiceMenu.HideBanners";
static void InstallMenuTouchMonitor(VoiceMenu *menu);
static BOOL launchGateInstalled, returnGateInstalled;

static BOOL InstallSplashGate(NSString *className) {
    Class cls = NSClassFromString(className);
    SEL selector = NSSelectorFromString(@"isAdDisabled");
    Method method = class_getInstanceMethod(cls, selector);
    // Litmatch 7.79.2 uses this gate before requesting or showing cached ads.
    if (!method || strcmp(method_getTypeEncoding(method), "B16@0:8") != 0) return NO;
    IMP original = method_getImplementation(method);
    IMP wrapper = imp_implementationWithBlock(^BOOL(id receiver) {
        if ([NSUserDefaults.standardUserDefaults boolForKey:BannerSetting]) {
            return YES;
        }
        return ((BOOL (*)(id, SEL))original)(receiver, selector);
    });
    class_replaceMethod(cls, selector, wrapper, method_getTypeEncoding(method));
    return YES;
}

typedef void (^LMAdLoadCompletion)(id, NSError *);
typedef void (^LMAdRewardHandler)(void);

static BOOL AdBlockingEnabled(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:BannerSetting];
}

static NSError *SkippedAd(void) {
    return [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled
        userInfo:@{NSLocalizedDescriptionKey: @"Quảng cáo đã bị chặn."}];
}

static void FailAdLoad(LMAdLoadCompletion completion) {
    NSError *error = SkippedAd();
    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
}

static void FailAdPresentation(id ad, SEL failed, IMP callback) {
    NSError *error = SkippedAd();
    dispatch_async(dispatch_get_main_queue(), ^{
        ((void (*)(id, SEL, id, NSError *))callback)(ad, failed, ad, error);
    });
}

static BOOL InstallGoogleFilters(NSString *name, BOOL rewarded) {
    Class cls = NSClassFromString(name);
    if (!cls) return NO;

    SEL load = NSSelectorFromString(@"loadWithAdUnitID:request:completionHandler:");
    Method method = class_getClassMethod(cls, load);
    if (method && strcmp(method_getTypeEncoding(method), "v40@0:8@16@24@?32") == 0) {
        IMP original = method_getImplementation(method);
        IMP wrapper = imp_implementationWithBlock(^(id receiver, id unit, id request, LMAdLoadCompletion completion) {
            if (AdBlockingEnabled()) {
                FailAdLoad(completion);
            } else {
                ((void (*)(id, SEL, id, id, LMAdLoadCompletion))original)(receiver, load, unit, request, completion);
            }
        });
        class_replaceMethod(object_getClass(cls), load, wrapper, method_getTypeEncoding(method));
    }

    SEL loadResponse = NSSelectorFromString(@"loadWithAdResponseString:completionHandler:");
    method = class_getClassMethod(cls, loadResponse);
    if (method && strcmp(method_getTypeEncoding(method), "v32@0:8@16@?24") == 0) {
        IMP original = method_getImplementation(method);
        IMP wrapper = imp_implementationWithBlock(^(id receiver, id response, LMAdLoadCompletion completion) {
            if (AdBlockingEnabled()) {
                FailAdLoad(completion);
            } else {
                ((void (*)(id, SEL, id, LMAdLoadCompletion))original)(receiver, loadResponse, response, completion);
            }
        });
        class_replaceMethod(object_getClass(cls), loadResponse, wrapper, method_getTypeEncoding(method));
    }

    SEL present = NSSelectorFromString(rewarded ? @"presentFromRootViewController:userDidEarnRewardHandler:"
                                               : @"presentFromRootViewController:");
    SEL failed = NSSelectorFromString(@"ad:didFailToPresentFullScreenContentWithError:");
    method = class_getInstanceMethod(cls, present);
    Method failure = class_getInstanceMethod(cls, failed);
    const char *expected = rewarded ? "v32@0:8@16@?24" : "v24@0:8@16";
    if (method && failure && strcmp(method_getTypeEncoding(method), expected) == 0 &&
        strcmp(method_getTypeEncoding(failure), "v32@0:8@16@24") == 0) {
        IMP original = method_getImplementation(method);
        IMP callback = method_getImplementation(failure);
        IMP wrapper;
        if (rewarded) {
            wrapper = imp_implementationWithBlock(^(id receiver, id root, LMAdRewardHandler reward) {
                if (AdBlockingEnabled()) {
                    FailAdPresentation(receiver, failed, callback);
                } else {
                    ((void (*)(id, SEL, id, LMAdRewardHandler))original)(receiver, present, root, reward);
                }
            });
        } else {
            wrapper = imp_implementationWithBlock(^(id receiver, id root) {
                if (AdBlockingEnabled()) {
                    FailAdPresentation(receiver, failed, callback);
                } else {
                    ((void (*)(id, SEL, id))original)(receiver, present, root);
                }
            });
        }
        class_replaceMethod(cls, present, wrapper, method_getTypeEncoding(method));
    }
    return YES;
}

static void InstallAdFilters(void) {
    if (!launchGateInstalled)
        launchGateInstalled = InstallSplashGate(@"LitSplashAdManager");
    if (!returnGateInstalled)
        returnGateInstalled = InstallSplashGate(@"LitHotStartAdManager");
    static BOOL appOpen, interstitial, reward, rewardInterstitial;
    if (!appOpen) appOpen = InstallGoogleFilters(@"GADAppOpenAd", NO);
    if (!interstitial) interstitial = InstallGoogleFilters(@"GADInterstitialAd", NO);
    if (!reward) reward = InstallGoogleFilters(@"GADRewardedAd", YES);
    if (!rewardInterstitial) rewardInterstitial = InstallGoogleFilters(@"GADRewardedInterstitialAd", YES);
}

static BOOL IsBanner(UIView *view) {
    static NSSet<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithArray:@[@"GADBannerView", @"GAMBannerView", @"MAAdView",
            @"IMBanner", @"VungleBannerView", @"MolocoSDK.MolocoBannerAdView",
            @"_TtC9MolocoSDK18MolocoBannerAdView"]];
    });
    for (Class cls = object_getClass(view); cls && cls != UIView.class; cls = class_getSuperclass(cls)) {
        if ([names containsObject:NSStringFromClass(cls)]) return YES;
    }
    return NO;
}

@implementation VoiceMenu {
    LMThreeFingerDoubleTap _menuTap;
    __weak UIWindow *_tapWindow;
}
- (void)hideBannersInView:(UIView *)view {
    if (IsBanner(view)) {
        if (!view.hidden) {
            [self.hiddenBanners addObject:view];
            view.hidden = YES;
        }
        return;
    }
    for (UIView *child in view.subviews) [self hideBannersInView:child];
}

- (void)scanBanners {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.windowLevel == UIWindowLevelNormal)
                [self hideBannersInView:window.rootViewController.viewIfLoaded];
        }
    }
}

- (void)applyBannerSetting {
    InstallAdFilters();
    if ([NSUserDefaults.standardUserDefaults boolForKey:BannerSetting]) {
        if (!self.hiddenBanners) self.hiddenBanners = [NSHashTable weakObjectsHashTable];
        if (!self.bannerTimer) {
            __weak VoiceMenu *weakSelf = self;
            self.bannerTimer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
                [weakSelf scanBanners];
            }];
        }
        [self scanBanners];
    } else {
        [self.bannerTimer invalidate];
        self.bannerTimer = nil;
        for (UIView *view in self.hiddenBanners) view.hidden = NO;
        [self.hiddenBanners removeAllObjects];
    }
}

- (void)toggleBanners:(UISwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.on forKey:BannerSetting];
    [self applyBannerSetting];
}

- (void)attach:(NSNotification *)notification {
    if ([notification.object isKindOfClass:UIWindow.class]) [self attachWindow:notification.object];
}

- (void)attachWindow:(UIWindow *)window {
    LMInstallVoiceHooks();
    if (window.windowLevel == UIWindowLevelNormal) InstallMenuTouchMonitor(self);
}

- (UIWindow *)windowForMenuTap:(UIEvent *)event {
    if (event.type != UIEventTypeTouches) return nil;
    UIWindow *window = _tapWindow;
    if (!window.isKeyWindow) window = nil;
    if (!window) {
        _menuTap = (LMThreeFingerDoubleTap){0};
        for (UITouch *touch in event.allTouches) {
            UIWindow *candidate = touch.window;
            if (touch.type == UITouchTypeDirect && touch.phase == UITouchPhaseBegan &&
                candidate.isKeyWindow && candidate.windowLevel == UIWindowLevelNormal) {
                window = candidate;
                _tapWindow = window;
                break;
            }
        }
        if (!window) return nil;
    }

    LMTouchSample points[16];
    size_t count = 0;
    for (UITouch *touch in [event touchesForWindow:window]) {
        if (touch.type != UITouchTypeDirect) continue;
        if (count == sizeof points / sizeof points[0]) {
            _menuTap.tap.rejected = true;
            break;
        }
        CGPoint pos = [touch locationInView:window];
        LMTouchPhase phase = LMTouchHeld;
        if (touch.phase == UITouchPhaseBegan) phase = LMTouchBegan;
        else if (touch.phase == UITouchPhaseEnded) phase = LMTouchEnded;
        else if (touch.phase == UITouchPhaseCancelled) phase = LMTouchCancelled;
        points[count++] = (LMTouchSample){(uintptr_t)(__bridge void *)touch, pos.x, pos.y, phase};
    }
    bool recognized = LMUpdateThreeFingerDoubleTap(&_menuTap, points, count, event.timestamp);
    if (!_menuTap.tap.count && !_menuTap.waitingForSecond) _tapWindow = nil;
    return recognized ? window : nil;
}

- (void)toggleMenuInWindow:(UIWindow *)window {
    if (!window.isKeyWindow || window.hidden) return;
    if (self.overlay.superview == window) {
        [self close];
        return;
    }
    if (self.overlay) [self close];
    [self showInWindow:window];
}

- (void)showInWindow:(UIWindow *)window {
    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.accessibilityViewIsModal = YES;
    [window addSubview:overlay];
    self.overlay = overlay;

    UIView *backdrop = [[UIView alloc] initWithFrame:overlay.bounds];
    backdrop.autoresizingMask = overlay.autoresizingMask;
    backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];
    backdrop.isAccessibilityElement = NO;
    [overlay addSubview:backdrop];

    UIStackView *card = [UIStackView new];
    card.axis = UILayoutConstraintAxisVertical;
    card.spacing = 14;
    card.layoutMargins = UIEdgeInsetsMake(18, 18, 18, 18);
    card.layoutMarginsRelativeArrangement = YES;
    card.backgroundColor = [UIColor colorWithRed:0.085 green:0.09 blue:0.12 alpha:1];
    card.layer.cornerRadius = 24;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [Accent() colorWithAlphaComponent:0.72].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:card];
    UILayoutGuide *safe = overlay.safeAreaLayoutGuide;
    NSLayoutConstraint *wide = [card.widthAnchor constraintEqualToConstant:352];
    wide.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        wide, [card.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-24]
    ]];

    UIView *header = [UIView new];
    [header.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [card addArrangedSubview:header];
    [header addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.tintColor = UIColor.whiteColor;
    close.accessibilityLabel = @"Đóng";
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:close];
    [NSLayoutConstraint activateConstraints:@[
        [close.topAnchor constraintEqualToAnchor:header.topAnchor],
        [close.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [close.heightAnchor constraintEqualToConstant:44],
        [close.widthAnchor constraintEqualToConstant:44]
    ]];
    UILabel *title = [UILabel new];
    title.text = @"30x10th Fake giọng Litmatch";
    title.numberOfLines = 0;
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:20];
    title.accessibilityTraits = UIAccessibilityTraitHeader;
    LMRGBCredit *credit = [[LMRGBCredit alloc] initWithText:@"Developer Mphong...Tele : @xinkiu"];
    UIStackView *heading = [[UIStackView alloc] initWithArrangedSubviews:@[title, credit]];
    heading.axis = UILayoutConstraintAxisVertical;
    heading.spacing = 6;
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:heading];
    [NSLayoutConstraint activateConstraints:@[
        [heading.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [heading.trailingAnchor constraintEqualToAnchor:close.leadingAnchor constant:-4],
        [heading.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [heading.topAnchor constraintGreaterThanOrEqualToAnchor:header.topAnchor constant:4],
        [heading.bottomAnchor constraintLessThanOrEqualToAnchor:header.bottomAnchor constant:-4]
    ]];
    UISegmentedControl *tabs = [[UISegmentedControl alloc] initWithItems:@[@"Chức Năng", @"Check Voice"]];
    tabs.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    tabs.selectedSegmentIndex = 0;
    [tabs addTarget:self action:@selector(changeTab:) forControlEvents:UIControlEventValueChanged];
    [card addArrangedSubview:tabs];
    UIButtonConfiguration *recordStyle = [UIButtonConfiguration filledButtonConfiguration];
    recordStyle.title = @"Thu thử";
    recordStyle.image = [UIImage systemImageNamed:@"mic.fill"];
    recordStyle.imagePadding = 6;
    recordStyle.baseBackgroundColor = Accent();
    recordStyle.baseForegroundColor = UIColor.blackColor;
    recordStyle.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    UIButton *record = [UIButton buttonWithConfiguration:recordStyle primaryAction:nil];
    [record addTarget:self action:@selector(toggleRecording) forControlEvents:UIControlEventTouchUpInside];
    UIButtonConfiguration *playStyle = [UIButtonConfiguration grayButtonConfiguration];
    playStyle.title = @"Nghe lại";
    playStyle.image = [UIImage systemImageNamed:@"play.fill"];
    playStyle.imagePadding = 6;
    playStyle.baseForegroundColor = Accent();
    playStyle.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    UIButton *play = [UIButton buttonWithConfiguration:playStyle primaryAction:nil];
    [play addTarget:self action:@selector(playRecording) forControlEvents:UIControlEventTouchUpInside];
    for (UIButton *button in @[record, play]) {
        [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    }
    self.recordButton = record;
    self.playButton = play;
    UIStackView *previewButtons = [[UIStackView alloc] initWithArrangedSubviews:@[record, play]];
    previewButtons.distribution = UIStackViewDistributionFillEqually;
    previewButtons.spacing = 10;

    UISegmentedControl *previewPreset = [[UISegmentedControl alloc] initWithItems:@[@"Hiệu ứng", @"Nữ 1", @"Nữ 2"]];
    previewPreset.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    NSInteger savedPreset = [NSUserDefaults.standardUserDefaults integerForKey:SeedPresetSetting];
    previewPreset.selectedSegmentIndex = savedPreset >= 0 && savedPreset <= 2 ? savedPreset : 1;
    [previewPreset addTarget:self action:@selector(changePreviewPreset:) forControlEvents:UIControlEventValueChanged];
    self.previewPreset = previewPreset;

    UITextField *pairingField = [UITextField new];
    pairingField.placeholder = @"Dán mã máy Seed-VC";
    pairingField.accessibilityLabel = pairingField.placeholder;
    pairingField.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    pairingField.borderStyle = UITextBorderStyleRoundedRect;
    pairingField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    pairingField.autocorrectionType = UITextAutocorrectionTypeNo;
    pairingField.keyboardType = UIKeyboardTypeURL;
    pairingField.returnKeyType = UIReturnKeyDone;
    pairingField.clearButtonMode = UITextFieldViewModeWhileEditing;
    [pairingField addTarget:self action:@selector(configureSeedVoice) forControlEvents:UIControlEventEditingDidEndOnExit];
    pairingField.hidden = YES;
    self.seedPairingField = pairingField;

    UIButton *pairingButton = [UIButton buttonWithType:UIButtonTypeSystem];
    pairingButton.tintColor = Accent();
    [pairingButton addTarget:self action:@selector(configureSeedVoice) forControlEvents:UIControlEventTouchUpInside];
    self.seedPairingButton = pairingButton;

    UILabel *radioLabel = [UILabel new];
    radioLabel.text = @"Rè thử trên máy";
    radioLabel.textColor = UIColor.whiteColor;
    UISwitch *radio = [UISwitch new];
    radio.onTintColor = Accent();
    radio.accessibilityLabel = radioLabel.text;
    [radio addTarget:self action:@selector(changeRadioPreview:) forControlEvents:UIControlEventValueChanged];
    self.radioPreview = radio;
    UIStackView *radioRow = [[UIStackView alloc] initWithArrangedSubviews:@[radioLabel, radio]];
    radioRow.alignment = UIStackViewAlignmentCenter;
    radioRow.spacing = 8;

    UIStackView *check = [[UIStackView alloc] initWithArrangedSubviews:@[previewPreset, previewButtons, radioRow, pairingField, pairingButton]];
    check.axis = UILayoutConstraintAxisVertical;
    check.spacing = 10;
    check.hidden = YES;
    self.checkPanel = check;
    [card addArrangedSubview:check];
    UILabel *bannerLabel = [UILabel new];
    bannerLabel.text = @"Chặn quảng cáo";
    bannerLabel.textColor = UIColor.whiteColor;
    UISwitch *bannerSwitch = [UISwitch new];
    bannerSwitch.onTintColor = Accent();
    bannerSwitch.accessibilityLabel = bannerLabel.text;
    bannerSwitch.on = [NSUserDefaults.standardUserDefaults boolForKey:BannerSetting];
    [bannerSwitch addTarget:self action:@selector(toggleBanners:) forControlEvents:UIControlEventValueChanged];
    UIStackView *bannerRow = [[UIStackView alloc] initWithArrangedSubviews:@[bannerLabel, bannerSwitch]];
    bannerRow.alignment = UIStackViewAlignmentCenter;
    bannerRow.spacing = 12;
    [bannerRow.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    UILabel *status = [UILabel new];
    status.textColor = Accent();
    status.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    status.numberOfLines = 0;
    self.status = status;

    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisVertical;
    row.spacing = 8;
    [card addArrangedSubview:row];
    self.presetRows = row;
    NSMutableArray<UIButton *> *choices = [NSMutableArray array];
    NSArray<NSString *> *labels = @[@"Gốc", @"Nam", @"Nữ", @"Phá"];
    for (NSUInteger i = 0; i < labels.count; i++) {
        UIButtonConfiguration *config = [UIButtonConfiguration filledButtonConfiguration];
        config.title = labels[i];
        config.imagePlacement = NSDirectionalRectEdgeTrailing;
        config.imagePadding = 10;
        config.titleAlignment = UIButtonConfigurationTitleAlignmentLeading;
        config.cornerStyle = UIButtonConfigurationCornerStyleLarge;
        UIButton *choice = [UIButton buttonWithConfiguration:config primaryAction:nil];
        choice.tag = i;
        choice.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
        [choice.heightAnchor constraintEqualToConstant:46].active = YES;
        [choice addTarget:self action:@selector(choose:) forControlEvents:UIControlEventTouchUpInside];
        [row addArrangedSubview:choice];
        [choices addObject:choice];
    }
    [row addArrangedSubview:bannerRow];
    self.choices = choices;
    [card addArrangedSubview:status];
    [self refresh:nil];
}

- (void)changeTab:(UISegmentedControl *)sender {
    self.presetRows.hidden = sender.selectedSegmentIndex != 0;
    self.checkPanel.hidden = sender.selectedSegmentIndex != 1;
    if (self.checkPanel.hidden) {
        [self.seedPairingField resignFirstResponder];
        self.seedPairingField.hidden = YES;
        [self stopRecording];
        [self stopPlayback];
    }
    [self refresh:nil];
}

- (void)changePreviewPreset:(UISegmentedControl *)sender {
    [self stopPlayback];
    self.voiceCheck = nil;
    [self.seedPairingField resignFirstResponder];
    self.seedPairingField.hidden = YES;
    [NSUserDefaults.standardUserDefaults setInteger:sender.selectedSegmentIndex forKey:SeedPresetSetting];
    [self refresh:nil];
}

- (void)changeRadioPreview:(UISwitch *)sender {
    [self stopPlayback];
    if (sender.on && LMActiveVoiceRoute()) {
        [sender setOn:NO animated:YES];
        [self refresh:@"Rời phòng để nghe thử hiệu ứng rè."];
    } else {
        [self refresh:nil];
    }
}

- (void)configureSeedVoice {
    UITextField *field = self.seedPairingField;
    if (field.hidden) {
        field.hidden = NO;
        field.text = nil;
        [field becomeFirstResponder];
        [self refresh:nil];
        return;
    }
    NSString *code = [field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![[LMSeedVoiceClient alloc] initWithPairingCode:code ?: @""]) {
        [self refresh:@"Mã kết nối sai. Dán nguyên dòng từ seed-voice-pairing.txt."];
        return;
    }
    [NSUserDefaults.standardUserDefaults setObject:code forKey:SeedPairingSetting];
    [field resignFirstResponder];
    field.text = nil;
    field.hidden = YES;
    [self refresh:nil];
}

- (BOOL)preparePreviewSession {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    if (!self.previousAudioCategory) {
        AVAudioSessionCategory category = session.category;
        AVAudioSessionMode mode = session.mode;
        AVAudioSessionRouteSharingPolicy policy = session.routeSharingPolicy;
        AVAudioSessionCategoryOptions options = session.categoryOptions;
        if (![session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault
            options:LMPreviewAudioOptions error:NULL]) return NO;
        self.previousAudioCategory = category;
        self.previousAudioMode = mode;
        self.previousAudioPolicy = policy;
        self.previousAudioOptions = options;
    }
    if ([session setActive:YES error:NULL]) return YES;
    [self restorePreviewSession];
    return NO;
}

- (void)restorePreviewSession {
    if (!self.previousAudioCategory) return;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    // Leave later changes to the host app's shared audio session in place.
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
        [session.mode isEqualToString:AVAudioSessionModeDefault] &&
        session.routeSharingPolicy == AVAudioSessionRouteSharingPolicyDefault &&
        session.categoryOptions == LMPreviewAudioOptions) {
        [session setCategory:self.previousAudioCategory mode:self.previousAudioMode
            routeSharingPolicy:self.previousAudioPolicy options:self.previousAudioOptions error:NULL];
    }
    self.previousAudioCategory = nil;
    self.previousAudioMode = nil;
}

- (void)startLocalRecording {
    if (![self preparePreviewSession] || !AVAudioSession.sharedInstance.inputAvailable) {
        [self restorePreviewSession];
        [self refresh:@"Không mở được mic. Thử lại sau khi âm thanh khác đã dừng."];
        return;
    }
    NSString *filename = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"wav"];
    NSURL *url = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:filename];
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(LMPreviewRate),
        AVNumberOfChannelsKey: @1, AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO,
    };
    AVAudioRecorder *recorder = [[AVAudioRecorder alloc] initWithURL:url settings:settings error:NULL];
    recorder.delegate = self;
    if (![recorder recordForDuration:LMVoiceCheckDuration]) {
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
        [self restorePreviewSession];
        [self refresh:@"Không bắt đầu được bản thu. Bấm Thu thử để thử lại."];
        return;
    }
    self.recorder = recorder;
    self.localVoiceCheck = YES;
    self.recording = YES;
    self.voiceCheck = nil;
    [self refresh:nil];
}

- (void)toggleRecording {
    if (self.recording) {
        [self stopRecording];
        return;
    }
    if (self.requestingMicrophone || self.pendingPreview) return;
    BOOL seed = self.previewPreset.selectedSegmentIndex > 0;
    if (seed && LMActiveVoiceRoute()) {
        [self refresh:@"Kết thúc cuộc gọi để thu thử bằng Seed-VC."];
        return;
    }
    if (seed) {
        NSString *code = [NSUserDefaults.standardUserDefaults stringForKey:SeedPairingSetting];
        if (![[LMSeedVoiceClient alloc] initWithPairingCode:code ?: @""]) {
            if (self.seedPairingField.hidden) [self configureSeedVoice];
            return;
        }
        [self.seedPairingField resignFirstResponder];
        self.seedPairingField.hidden = YES;
    }
#if LM_OPENVOICE_ASSETS
    if (!seed && self.selectedVoice == LMVoiceFemale && !LMActiveVoiceRoute()) {
        if (@available(iOS 16.0, *)) {
            // The bundled Core ML model can load on this OS.
        } else {
            [self refresh:@"Giọng Nữ trong Check Voice yêu cầu iOS 16 trở lên."];
            return;
        }
    }
#endif
    [self stopPlayback];
    if (!LMActiveVoiceRoute()) {
        NSString *usage = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"];
        if (![usage isKindOfClass:NSString.class] || usage.length == 0) {
            [self refresh:@"Bản cài này thiếu cấu hình quyền mic."];
            return;
        }
        self.requestingMicrophone = YES;
        [self refresh:nil];
        __weak UIView *requestedOverlay = self.overlay;
        void (^completion)(BOOL) = ^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.requestingMicrophone = NO;
                if (!requestedOverlay.window || self.overlay != requestedOverlay || self.checkPanel.hidden) {
                    [self refresh:nil];
                } else if (granted) {
                    [self startLocalRecording];
                } else {
                    [self refresh:@"Bật quyền Micrô cho Litmatch trong Cài đặt."];
                }
            });
        };
        if (@available(iOS 17.0, *)) {
            [AVAudioApplication requestRecordPermissionWithCompletionHandler:completion];
        } else {
            [AVAudioSession.sharedInstance requestRecordPermission:completion];
        }
        return;
    }
    self.voiceCheck = nil;
    self.localVoiceCheck = NO;
    LMBeginVoiceCheck();
    self.recording = YES;
    __weak VoiceMenu *weakSelf = self;
    self.recordTimer = [NSTimer scheduledTimerWithTimeInterval:LMVoiceCheckDuration repeats:NO block:^(NSTimer *timer) {
        [weakSelf stopRecording];
    }];
    [self refresh:nil];
}

- (void)stopRecording {
    if (!self.recording) return;
    if (self.recorder) {
        [self finishLocalRecording:self.recorder successfully:YES];
        return;
    }
    self.recording = NO;
    [self.recordTimer invalidate];
    self.recordTimer = nil;
    self.voiceCheck = LMEndVoiceCheck();
    [self finishVoiceCheck:@"Bản thu trống. Bật mic trong cuộc gọi rồi thử lại."];
}

- (void)finishLocalRecording:(AVAudioRecorder *)recorder successfully:(BOOL)success {
    if (self.recorder != recorder) return;
    self.recorder = nil;
    self.recording = NO;
    recorder.delegate = nil;
    [recorder stop];
    NSURL *url = recorder.url;
    if (!success) {
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
        [self finishVoiceCheck:@"Bản thu bị gián đoạn. Bấm Thu thử để thử lại."];
        return;
    }
    NSInteger preset = self.previewPreset.selectedSegmentIndex;
    NSUInteger voice = preset > 0 ? 0 : self.selectedVoice;
    NSString *pairing = [NSUserDefaults.standardUserDefaults stringForKey:SeedPairingSetting];
    if (preset > 0) [self restorePreviewSession];
    self.pendingPreview = url;
    [self refresh:nil];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSData *audio = ReadMicPreview(url, voice);
            [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.pendingPreview != url) return;
                if (audio && preset > 0) {
                    LMSeedVoiceClient *client = [[LMSeedVoiceClient alloc] initWithPairingCode:pairing ?: @""];
                    if (client) {
                        self.seedTask = [client render:audio preset:(NSUInteger)preset completion:^(NSData *result, NSString *error) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                if (self.pendingPreview != url) return;
                                self.seedTask = nil;
                                self.pendingPreview = nil;
                                self.voiceCheck = result;
                                [self finishVoiceCheck:error];
                            });
                        }];
                        return;
                    }
                    self.pendingPreview = nil;
                    [self finishVoiceCheck:@"Dán lại mã kết nối máy Seed-VC."];
                    return;
                }
                self.pendingPreview = nil;
                self.voiceCheck = audio;
                [self finishVoiceCheck:@"Không xử lý được bản thu. Bấm Thu thử để thử lại."];
            });
        }
    });
}

- (void)audioRecorderDidFinishRecording:(AVAudioRecorder *)recorder successfully:(BOOL)success {
    dispatch_async(dispatch_get_main_queue(), ^{ [self finishLocalRecording:recorder successfully:success]; });
}

- (void)audioRecorderEncodeErrorDidOccur:(AVAudioRecorder *)recorder error:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{ [self finishLocalRecording:recorder successfully:NO]; });
}

- (void)finishVoiceCheck:(NSString *)emptyMessage {
    if (!self.voiceCheck) {
        [self restorePreviewSession];
        [self refresh:emptyMessage];
    } else if (self.overlay && !self.checkPanel.hidden) {
        [self playRecording];
    } else {
        [self restorePreviewSession];
        [self refresh:nil];
    }
}

- (void)playRecording {
    if (!self.voiceCheck || self.recording || self.requestingMicrophone || self.pendingPreview) return;
    BOOL radio = self.radioPreview.on;
    if (radio && LMActiveVoiceRoute()) {
        [self refresh:@"Rời phòng để nghe thử hiệu ứng rè."];
        return;
    }
    if (self.previewPreset.selectedSegmentIndex > 0 && LMActiveVoiceRoute()) {
        [self refresh:@"Kết thúc cuộc gọi để nghe bản thu Seed-VC."];
        return;
    }
    [self.player stop];
    if (self.localVoiceCheck && !LMActiveVoiceRoute() && ![self preparePreviewSession]) {
        [self refresh:@"Không mở được âm thanh. Bấm Nghe lại để thử lại."];
        return;
    }
    NSData *playback = radio ? RadioPlaybackCopy(self.voiceCheck) : self.voiceCheck;
    self.player = playback ? [[AVAudioPlayer alloc] initWithData:playback error:NULL] : nil;
    self.player.delegate = self;
    self.playingRadio = radio && self.player != nil;
    if (![self.player play]) {
        [self stopPlayback];
        [self refresh:@"Không phát được bản thu. Bấm Nghe lại để thử lại."];
    } else {
        [self refresh:nil];
    }
}

- (void)stopPlayback {
    self.player.delegate = nil;
    [self.player stop];
    self.player = nil;
    self.playingRadio = NO;
    [self restorePreviewSession];
}

- (void)voiceRouteActivated:(NSNotification *)notification {
    if (self.playingRadio) [self stopPlayback];
    [self.radioPreview setOn:NO animated:NO];
    if (self.overlay && !self.presetRows.hidden) [self refresh:nil];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)success {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.player != player) return;
        [self stopPlayback];
        [self refresh:success ? nil : @"Không phát hết bản thu. Bấm Nghe lại để thử lại."];
    });
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    [self audioPlayerDidFinishPlaying:player successfully:NO];
}

- (void)audioInterrupted:(NSNotification *)notification {
    if ([notification.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] != AVAudioSessionInterruptionTypeBegan) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.recorder) [self finishLocalRecording:self.recorder successfully:NO];
        if (self.pendingPreview) {
            self.pendingPreview = nil;
            [self.seedTask cancel];
            self.seedTask = nil;
            [self finishVoiceCheck:@"Bản thu bị gián đoạn. Bấm Thu thử để thử lại."];
        }
        if (self.player) [self stopPlayback];
    });
}

- (void)drag:(UIPanGestureRecognizer *)gesture {
    UIView *card = gesture.view.superview;
    UIView *overlay = self.overlay;
    if (!card || !overlay) return;
    CGPoint delta = [gesture translationInView:overlay];
    CGRect safe = overlay.safeAreaLayoutGuide.layoutFrame;
    CGRect frame = card.frame;
    CGFloat dx = MAX(CGRectGetMinX(safe) - CGRectGetMinX(frame),
                     MIN(delta.x, CGRectGetMaxX(safe) - CGRectGetMaxX(frame)));
    CGFloat dy = MAX(CGRectGetMinY(safe) - CGRectGetMinY(frame),
                     MIN(delta.y, CGRectGetMaxY(safe) - CGRectGetMaxY(frame)));
    card.transform = CGAffineTransformTranslate(card.transform, dx, dy);
    [gesture setTranslation:CGPointZero inView:overlay];
}

- (NSString *)liveVoiceStatus {
    NSString *route = LMActiveVoiceRoute();
    if (self.selectedVoice != LMVoiceDistortion) {
        return route ? [NSString stringWithFormat:@"Đường mic trực tiếp · %@", route] : nil;
    }
    if (!route) return @"Phá đã bật · Đang chờ vào phòng hoặc kết nối cuộc gọi.";
    if (!LMVoiceDistortionAvailable()) {
        return [NSString stringWithFormat:@"Đường mic %@ chưa cho chỉnh âm thanh gửi đi.", route];
    }
    if (LMVoiceDistortionActive()) {
        return [NSString stringWithFormat:@"Phá đang xử lý mic gửi đi · %@", route];
    }
    return [NSString stringWithFormat:@"Đang chờ khung mic · %@", route];
}

- (void)refresh:(NSString *)message {
    BOOL functionsVisible = self.presetRows && !self.presetRows.hidden;
    if (!message && functionsVisible) message = [self liveVoiceStatus];
    self.status.text = message;
    self.status.hidden = self.status.text.length == 0;
    if (functionsVisible && self.selectedVoice == LMVoiceDistortion) {
        if (!self.distortionStatusTimer) {
            __weak VoiceMenu *weakSelf = self;
            self.distortionStatusTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
                VoiceMenu *menu = weakSelf;
                menu.status.text = [menu liveVoiceStatus];
                menu.status.hidden = menu.status.text.length == 0;
            }];
        }
    } else {
        [self.distortionStatusTimer invalidate];
        self.distortionStatusTimer = nil;
    }
    BOOL pending = self.requestingMicrophone || self.pendingPreview;
    self.recordButton.enabled = !pending;
    BOOL seed = self.previewPreset.selectedSegmentIndex > 0;
    self.previewPreset.enabled = !pending && !self.recording;
    self.radioPreview.enabled = !pending && !self.recording;
    self.seedPairingButton.hidden = !seed;
    self.seedPairingButton.enabled = !pending && !self.recording;
    [self.seedPairingButton setTitle:self.seedPairingField.hidden ? @"Kết nối máy Seed-VC" : @"Lưu mã kết nối"
                           forState:UIControlStateNormal];
    UIButtonConfiguration *recordStyle = self.recordButton.configuration;
    recordStyle.title = self.recording ? @"Dừng thu" : self.pendingPreview ? @"Đang xử lý" : @"Thu thử";
    recordStyle.image = [UIImage systemImageNamed:self.recording ? @"stop.fill" : @"mic.fill"];
    self.recordButton.configuration = recordStyle;
    self.playButton.enabled = self.voiceCheck != nil && !self.recording && !pending;
    for (UIButton *choice in self.choices) {
        BOOL active = (NSUInteger)choice.tag == self.selectedVoice;
        UIButtonConfiguration *config = choice.configuration;
        config.image = [UIImage systemImageNamed:active ? @"largecircle.fill.circle" : @"circle"];
        config.baseBackgroundColor = active ? [Accent() colorWithAlphaComponent:0.17] : [UIColor colorWithWhite:1 alpha:0.08];
        config.baseForegroundColor = active ? Accent() : UIColor.whiteColor;
        choice.configuration = config;
        choice.accessibilityTraits = active ? UIAccessibilityTraitButton | UIAccessibilityTraitSelected : UIAccessibilityTraitButton;
    }
}

- (void)choose:(UIButton *)choice {
    NSUInteger index = (NSUInteger)choice.tag;
    if (index > LMVoiceDistortion) return;
    self.selectedVoice = index;
    LMSelectVoice(index);
    [self refresh:nil];
}

- (void)close {
    [self.distortionStatusTimer invalidate];
    self.distortionStatusTimer = nil;
    self.checkPanel.hidden = YES;
    [self stopRecording];
    self.pendingPreview = nil;
    [self.seedTask cancel];
    self.seedTask = nil;
    [self stopPlayback];
    self.voiceCheck = nil;
    [self.overlay removeFromSuperview];
    self.choices = nil;
}

- (void)background:(NSNotification *)notification {
    _menuTap = (LMThreeFingerDoubleTap){0};
    _tapWindow = nil;
    [self close];
}
@end

static void InstallMenuTouchMonitor(VoiceMenu *menu) {
    static BOOL installed;
    if (installed) return;
    UIApplication *application = UIApplication.sharedApplication;
    if (!application) return;
    Class cls = object_getClass(application);
    SEL selector = @selector(sendEvent:);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != 3 || signature.methodReturnType[0] != 'v' ||
        [signature getArgumentTypeAtIndex:2][0] != '@') return;
    IMP original = method_getImplementation(method);
    IMP wrapper = imp_implementationWithBlock(^(UIApplication *receiver, UIEvent *event) {
        UIWindow *window = [menu windowForMenuTap:event];
        ((void (*)(id, SEL, UIEvent *))original)(receiver, selector, event);
        if (window) dispatch_async(dispatch_get_main_queue(), ^{ [menu toggleMenuInWindow:window]; });
    });
    class_replaceMethod(cls, selector, wrapper, method_getTypeEncoding(method));
    installed = YES;
}

__attribute__((constructor)) static void StartVoiceMenu(void) {
    @autoreleasepool {
        [NSUserDefaults.standardUserDefaults registerDefaults:@{BannerSetting: @YES, SeedPresetSetting: @1}];
        LMInstallVoiceHooks();
        InstallAdFilters();
        static VoiceMenu *menu;
        menu = [VoiceMenu new];
        dispatch_async(dispatch_get_main_queue(), ^{
            InstallMenuTouchMonitor(menu);
            [menu applyBannerSetting];
            [NSNotificationCenter.defaultCenter addObserver:menu selector:@selector(attach:)
                name:UIWindowDidBecomeKeyNotification object:nil];
            [NSNotificationCenter.defaultCenter addObserver:menu selector:@selector(background:)
                name:UIApplicationDidEnterBackgroundNotification object:nil];
            [NSNotificationCenter.defaultCenter addObserver:menu selector:@selector(audioInterrupted:)
                name:AVAudioSessionInterruptionNotification object:AVAudioSession.sharedInstance];
            [NSNotificationCenter.defaultCenter addObserver:menu selector:@selector(voiceRouteActivated:)
                name:LMVoiceRouteActivatedNotification object:nil];
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *window in ((UIWindowScene *)scene).windows)
                    if (window.isKeyWindow) [menu attachWindow:window];
            }
        });
    }
}

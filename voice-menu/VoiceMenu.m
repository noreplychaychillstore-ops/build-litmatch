#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#import <string.h>
#import "VoiceRoutes.h"

@interface VoiceMenu : NSObject
@property(nonatomic, weak) UIView *overlay;
@property(nonatomic, weak) UILabel *status;
@property(nonatomic, weak) UIStackView *checkPanel;
@property(nonatomic, weak) UIStackView *adPanel;
@property(nonatomic, weak) UILabel *adStatus;
@property(nonatomic, strong) NSTimer *bannerTimer;
@property(nonatomic, strong) NSHashTable<UIView *> *hiddenBanners;
@property(nonatomic, weak) UIButton *recordButton;
@property(nonatomic, weak) UIButton *playButton;
@property(nonatomic, strong) NSData *voiceCheck;
@property(nonatomic, copy) NSString *voiceCheckSource;
@property(nonatomic) BOOL recording;
@property(nonatomic) NSUInteger selectedVoice;
@property(nonatomic, strong) AVAudioPlayer *player;
@property(nonatomic, strong) NSTimer *recordTimer;
@property(nonatomic, weak) UIStackView *presetRows;
@property(nonatomic, copy) NSArray<UIButton *> *choices;
- (void)attach:(NSNotification *)notification;
- (void)show:(UIButton *)sender;
- (void)attachWindow:(UIWindow *)window;
- (void)background:(NSNotification *)notification;
@end

static UIColor *Accent(void) {
    return [UIColor colorWithRed:0.23 green:0.91 blue:0.96 alpha:1];
}

static NSString *const BannerSetting = @"LMVoiceMenu.HideBanners";
static _Atomic(unsigned) launchBlocks, returnBlocks;
static _Atomic(unsigned) googleBlocks;
static BOOL launchGateInstalled, returnGateInstalled;

static BOOL InstallSplashGate(NSString *className, _Atomic(unsigned) *blocks) {
    Class cls = NSClassFromString(className);
    SEL selector = NSSelectorFromString(@"isAdDisabled");
    Method method = class_getInstanceMethod(cls, selector);
    // Litmatch 7.79.2 uses this gate before requesting or showing cached ads.
    if (!method || strcmp(method_getTypeEncoding(method), "B16@0:8") != 0) return NO;
    IMP original = method_getImplementation(method);
    IMP wrapper = imp_implementationWithBlock(^BOOL(id receiver) {
        if ([NSUserDefaults.standardUserDefaults boolForKey:BannerSetting]) {
            atomic_fetch_add_explicit(blocks, 1, memory_order_relaxed);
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
    atomic_fetch_add_explicit(&googleBlocks, 1, memory_order_relaxed);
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
        launchGateInstalled = InstallSplashGate(@"LitSplashAdManager", &launchBlocks);
    if (!returnGateInstalled)
        returnGateInstalled = InstallSplashGate(@"LitHotStartAdManager", &returnBlocks);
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

@implementation VoiceMenu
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
    [self updateAdStatus];
}

- (void)updateAdStatus {
    if (self.adPanel.hidden || !self.adStatus) return;
    if (![NSUserDefaults.standardUserDefaults boolForKey:BannerSetting]) {
        self.adStatus.text = @"Đang tắt.";
        return;
    }
    NSString *launch = launchGateInstalled ? [NSString stringWithFormat:@"%u", atomic_load(&launchBlocks)] : @"chưa gắn";
    NSString *resume = returnGateInstalled ? [NSString stringWithFormat:@"%u", atomic_load(&returnBlocks)] : @"chưa gắn";
    self.adStatus.text = [NSString stringWithFormat:@"Lượt kiểm tra đã chặn phiên này\nMở app: %@   •   Quay lại: %@   •   Google: %u", launch, resume, atomic_load(&googleBlocks)];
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
        [self updateAdStatus];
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
    if (window.windowLevel != UIWindowLevelNormal) return;
    UIView *existing = [window viewWithTag:0x564F4943];
    if (existing) {
        if (self.overlay.superview != window) [window bringSubviewToFront:existing];
        return;
    }
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tag = 0x564F4943;
    [button setTitle:@"Giọng" forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithRed:0.32 green:0.22 blue:0.64 alpha:1];
    button.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    button.layer.cornerRadius = 20;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button addTarget:self action:@selector(show:) forControlEvents:UIControlEventTouchUpInside];
    [window addSubview:button];
    UILayoutGuide *safe = window.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [button.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [button.topAnchor constraintEqualToAnchor:safe.topAnchor constant:52],
        [button.widthAnchor constraintEqualToConstant:64],
        [button.heightAnchor constraintEqualToConstant:44]
    ]];
}

- (void)show:(UIButton *)sender {
    UIWindow *window = sender.window;
    if (!window) return;
    [self.overlay removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.accessibilityViewIsModal = YES;
    [window addSubview:overlay];
    self.overlay = overlay;

    UIButton *backdrop = [[UIButton alloc] initWithFrame:overlay.bounds];
    backdrop.autoresizingMask = overlay.autoresizingMask;
    backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];
    backdrop.isAccessibilityElement = NO;
    [backdrop addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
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
    [header.heightAnchor constraintEqualToConstant:44].active = YES;
    [card addArrangedSubview:header];
    UIView *handle = [UIView new];
    handle.backgroundColor = [UIColor colorWithWhite:1 alpha:0.35];
    handle.layer.cornerRadius = 2.5;
    handle.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:handle];
    [header addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.tintColor = UIColor.whiteColor;
    close.accessibilityLabel = @"Đóng";
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:close];
    [NSLayoutConstraint activateConstraints:@[
        [handle.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
        [handle.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [handle.widthAnchor constraintEqualToConstant:38],
        [handle.heightAnchor constraintEqualToConstant:5],
        [close.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [close.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [close.heightAnchor constraintEqualToConstant:44],
        [close.widthAnchor constraintEqualToConstant:44]
    ]];
    UILabel *title = [UILabel new];
    title.text = @"30x10th Fake giọng Litmatch";
    title.numberOfLines = 0;
    title.textAlignment = NSTextAlignmentCenter;
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:24];
    title.accessibilityTraits = UIAccessibilityTraitHeader;
    [card addArrangedSubview:title];
    UISegmentedControl *tabs = [[UISegmentedControl alloc] initWithItems:@[@"Giọng", @"Check Voice", @"Quảng cáo"]];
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
    UIStackView *check = [[UIStackView alloc] initWithArrangedSubviews:@[record, play]];
    check.axis = UILayoutConstraintAxisHorizontal;
    check.distribution = UIStackViewDistributionFillEqually;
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
    UILabel *bannerHint = [UILabel new];
    bannerHint.text = @"Ẩn banner nhận diện được và chặn quảng cáo Google. Chặn video thưởng cũng tắt phần thưởng của video đó.";
    bannerHint.textColor = Accent();
    bannerHint.font = [UIFont systemFontOfSize:13];
    bannerHint.numberOfLines = 0;
    UILabel *adStatus = [UILabel new];
    adStatus.numberOfLines = 0;
    adStatus.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    adStatus.textColor = UIColor.whiteColor;
    self.adStatus = adStatus;
    UIStackView *adPanel = [[UIStackView alloc] initWithArrangedSubviews:@[bannerRow, bannerHint, adStatus]];
    adPanel.axis = UILayoutConstraintAxisVertical;
    adPanel.spacing = 8;
    adPanel.hidden = YES;
    self.adPanel = adPanel;
    [card addArrangedSubview:adPanel];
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
    NSArray<NSString *> *labels = @[@"Gốc", @"Nam", @"Nữ"];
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
    self.choices = choices;
    [card addArrangedSubview:status];
    [self refresh:nil];
}

- (void)changeTab:(UISegmentedControl *)sender {
    self.presetRows.hidden = sender.selectedSegmentIndex != 0;
    self.checkPanel.hidden = sender.selectedSegmentIndex != 1;
    self.adPanel.hidden = sender.selectedSegmentIndex != 2;
    [self updateAdStatus];
    if (self.checkPanel.hidden) {
        [self stopRecording];
        [self.player stop];
    }
    [self refresh:nil];
}

- (void)toggleRecording {
    if (self.recording) {
        [self stopRecording];
        return;
    }
    [self.player stop];
    self.player = nil;
    self.voiceCheck = nil;
    self.voiceCheckSource = nil;
    LMBeginVoiceCheck();
    self.recording = YES;
    __weak VoiceMenu *weakSelf = self;
    self.recordTimer = [NSTimer scheduledTimerWithTimeInterval:10 repeats:NO block:^(NSTimer *timer) {
        [weakSelf stopRecording];
    }];
    NSString *source = LMActiveVoiceRoute();
    [self refresh:source ? [@"Đang thu mic qua " stringByAppendingString:source]
                         : @"Đang chờ mẫu mic. Vào cuộc gọi và bật mic."];
}

- (void)stopRecording {
    if (!self.recording) return;
    self.recording = NO;
    [self.recordTimer invalidate];
    self.recordTimer = nil;
    self.voiceCheckSource = LMVoiceCheckSource();
    self.voiceCheck = LMEndVoiceCheck();
    if (!self.voiceCheck) {
        NSString *route = LMActiveVoiceRoute();
        [self refresh:route ? [NSString stringWithFormat:@"%@ có mẫu mic, nhưng bản thu trống. Bấm Thu thử và đợi vài giây trước khi dừng.", route]
                            : @"Không có mẫu mic từ Agora hoặc TRTC. Vào lại cuộc gọi và bật mic."];
    } else if (self.overlay && !self.checkPanel.hidden) {
        [self playRecording];
    } else {
        [self refresh:nil];
    }
}

- (void)playRecording {
    if (!self.voiceCheck || self.recording) return;
    [self.player stop];
    NSError *error = nil;
    self.player = [[AVAudioPlayer alloc] initWithData:self.voiceCheck error:&error];
    if (!self.player) {
        [self refresh:[NSString stringWithFormat:@"Không đọc được bản thu (%@ %ld).",
            error.domain, (long)error.code]];
    } else if (![self.player play]) {
        [self refresh:@"iOS chưa phát được trong cuộc gọi. Rời cuộc gọi rồi bấm Nghe lại."];
    } else {
        NSString *route = self.voiceCheckSource ?: @"mic";
        [self refresh:[NSString stringWithFormat:@"Đang phát %.1f giây từ %@.", self.player.duration, route]];
    }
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

- (void)refresh:(NSString *)message {
    self.status.text = message;
    self.status.hidden = self.status.text.length == 0 || (self.adPanel && !self.adPanel.hidden);
    UIButtonConfiguration *recordStyle = self.recordButton.configuration;
    recordStyle.title = self.recording ? @"Dừng thu" : @"Thu thử";
    recordStyle.image = [UIImage systemImageNamed:self.recording ? @"stop.fill" : @"mic.fill"];
    self.recordButton.configuration = recordStyle;
    self.playButton.enabled = self.voiceCheck != nil && !self.recording;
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
    if (index > 2) return;
    self.selectedVoice = index;
    LMSelectVoice(index);
    [self refresh:LMActiveVoiceRoute() ? nil : @"Đã chọn giọng. Chưa có mẫu mic từ cuộc gọi."];
}

- (void)close {
    self.checkPanel.hidden = YES;
    [self stopRecording];
    [self.player stop];
    self.player = nil;
    self.voiceCheck = nil;
    self.voiceCheckSource = nil;
    [self.overlay removeFromSuperview];
    self.choices = nil;
}

- (void)background:(NSNotification *)notification {
    [self close];
}
@end

__attribute__((constructor)) static void StartVoiceMenu(void) {
    @autoreleasepool {
        [NSUserDefaults.standardUserDefaults registerDefaults:@{BannerSetting: @YES}];
        LMInstallVoiceHooks();
        InstallAdFilters();
        static VoiceMenu *menu;
        menu = [VoiceMenu new];
        dispatch_async(dispatch_get_main_queue(), ^{
            [menu applyBannerSetting];
            [NSNotificationCenter.defaultCenter addObserver:menu selector:@selector(attach:)
                name:UIWindowDidBecomeKeyNotification object:nil];
            [NSNotificationCenter.defaultCenter addObserver:menu selector:@selector(background:)
                name:UIApplicationDidEnterBackgroundNotification object:nil];
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *window in ((UIWindowScene *)scene).windows)
                    if (window.isKeyWindow) [menu attachWindow:window];
            }
        });
    }
}

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <string.h>

@protocol LMRecordingEngine
- (int)startAudioRecordingWithConfig:(id)configuration;
- (int)stopAudioRecording;
@end

@protocol LMRecordingConfiguration
- (void)setFilePath:(NSString *)path;
- (void)setRecordingPosition:(NSInteger)position;
- (void)setRecordingSampleRate:(NSInteger)sampleRate;
- (void)setRecordingChannel:(NSInteger)channel;
@end

static __weak id activeEngine;
static BOOL installed;
// AgoraAudioEffectPreset: Off, VoiceChangerEffectUncle, VoiceChangerEffectGirl.
static const NSInteger effects[] = {0, 33685760, 33686784};
static NSUInteger selected;

static NSString *SetEffect(id engine, NSInteger effect) {
    SEL selector = NSSelectorFromString(@"setAudioEffectPreset:");
    NSMethodSignature *signature = [engine methodSignatureForSelector:selector];
    if (signature.numberOfArguments != 3 ||
        strcmp(signature.methodReturnType, @encode(int)) != 0) {
        return @"Không nhận diện được API hiệu ứng giọng Agora.";
    }
    NSInvocation *call = [NSInvocation invocationWithMethodSignature:signature];
    call.target = engine;
    call.selector = selector;
    const char *type = [signature getArgumentTypeAtIndex:2];
    if (strcmp(type, @encode(NSInteger)) == 0) {
        [call setArgument:&effect atIndex:2];
    } else if (strcmp(type, @encode(int)) == 0) {
        int value = (int)effect;
        [call setArgument:&value atIndex:2];
    } else {
        return @"Kiểu tham số preset không khớp.";
    }
    [call invoke];
    int result;
    [call getReturnValue:&result];
    return result == 0 ? nil : [NSString stringWithFormat:@"Agora trả mã %d.", result];
}

static void InstallAgoraHook(void) {
    if (installed) return;
    SEL selector = NSSelectorFromString(@"sharedEngineWithAppId:delegate:");
    Method method = class_getClassMethod(NSClassFromString(@"AgoraRtcEngineKit"), selector);
    if (!method) return;
    NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (sig.numberOfArguments != 4 || sig.methodReturnType[0] != '@' ||
        [sig getArgumentTypeAtIndex:2][0] != '@' || [sig getArgumentTypeAtIndex:3][0] != '@') return;
    IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^id(id receiver, id appID, id delegate) {
        id engine = ((id (*)(id, SEL, id, id))original)(receiver, selector, appID, delegate);
        @synchronized (NSObject.class) {
            activeEngine = engine;
        }
        return engine;
    });
    method_setImplementation(method, replacement);
    installed = YES;
}

@interface VoiceMenu : NSObject
@property(nonatomic, weak) UIView *overlay;
@property(nonatomic, weak) UILabel *status;
@property(nonatomic, weak) UIStackView *checkPanel;
@property(nonatomic, weak) UIStackView *adPanel;
@property(nonatomic, strong) NSTimer *bannerTimer;
@property(nonatomic, strong) NSHashTable<UIView *> *hiddenBanners;
@property(nonatomic, weak) UIButton *recordButton;
@property(nonatomic, weak) UIButton *playButton;
@property(nonatomic, copy) NSString *recordPath;
@property(nonatomic) BOOL recordingReady;
@property(nonatomic, strong) id<LMRecordingEngine> recordingEngine;
@property(nonatomic, strong) id recordingConfiguration;
@property(nonatomic, strong) AVAudioPlayer *player;
@property(nonatomic, strong) NSTimer *recordTimer;
@property(nonatomic, weak) UIStackView *presetRows;
@property(nonatomic, copy) NSArray<UIButton *> *choices;
- (void)attach:(NSNotification *)notification;
- (void)show:(UIButton *)sender;
- (void)attachWindow:(UIWindow *)window;
@end

static UIColor *Accent(void) {
    return [UIColor colorWithRed:0.23 green:0.91 blue:0.96 alpha:1];
}

static id CurrentEngine(void) {
    @synchronized (NSObject.class) {
        return activeEngine;
    }
}

static NSString *const BannerSetting = @"LMVoiceMenu.HideBanners";

typedef void (^LMAdLoadCompletion)(id, NSError *);

static void InstallAppOpenFilter(void) {
    static BOOL installedFilter;
    if (installedFilter) return;
    Class adClass = NSClassFromString(@"GADAppOpenAd");
    SEL selector = NSSelectorFromString(@"loadWithAdUnitID:request:completionHandler:");
    Method method = class_getClassMethod(adClass, selector);
    if (!method) return;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != 5 || signature.methodReturnType[0] != 'v' ||
        [signature getArgumentTypeAtIndex:2][0] != '@' ||
        [signature getArgumentTypeAtIndex:3][0] != '@' ||
        strcmp([signature getArgumentTypeAtIndex:4], "@?") != 0) return;

    IMP original = method_getImplementation(method);
    IMP wrapper = imp_implementationWithBlock(^(id receiver, NSString *unit, id request,
                                                LMAdLoadCompletion completion) {
        if (![NSUserDefaults.standardUserDefaults boolForKey:BannerSetting]) {
            ((void (*)(id, SEL, NSString *, id, LMAdLoadCompletion))original)(
                receiver, selector, unit, request, completion);
            return;
        }
        if (completion) {
            NSError *skipped = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled
                userInfo:@{NSLocalizedDescriptionKey: @"Đã bỏ qua quảng cáo mở app."}];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, skipped); });
        }
    });
    class_replaceMethod(object_getClass(adClass), selector, wrapper, method_getTypeEncoding(method));
    installedFilter = YES;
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
}

- (void)applyBannerSetting {
    InstallAppOpenFilter();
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
    InstallAgoraHook();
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
    UILabel *info = [UILabel new];
    info.numberOfLines = 0;
    info.textColor = UIColor.whiteColor;
    info.font = [UIFont systemFontOfSize:14];
    info.text = @"Chọn giọng rồi thu tối đa 10 giây trong cuộc gọi Agora. Bản thu mic của bạn sẽ tự phát khi lưu xong.";
    UIButton *record = [UIButton buttonWithType:UIButtonTypeSystem];
    [record setTitle:@"Thu thử" forState:UIControlStateNormal];
    [record addTarget:self action:@selector(toggleRecording) forControlEvents:UIControlEventTouchUpInside];
    UIButton *play = [UIButton buttonWithType:UIButtonTypeSystem];
    [play setTitle:@"Nghe lại" forState:UIControlStateNormal];
    [play addTarget:self action:@selector(playRecording) forControlEvents:UIControlEventTouchUpInside];
    for (UIButton *button in @[record, play]) {
        button.tintColor = Accent();
        [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    }
    self.recordButton = record;
    self.playButton = play;
    UIStackView *check = [[UIStackView alloc] initWithArrangedSubviews:@[info, record, play]];
    check.axis = UILayoutConstraintAxisVertical;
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
    bannerHint.text = @"Ẩn banner nhận diện được và bỏ qua quảng cáo mở app của Google.";
    bannerHint.textColor = Accent();
    bannerHint.font = [UIFont systemFontOfSize:13];
    bannerHint.numberOfLines = 0;
    UIStackView *adPanel = [[UIStackView alloc] initWithArrangedSubviews:@[bannerRow, bannerHint]];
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
    if (sender.selectedSegmentIndex != 1) {
        [self stopRecording];
        [self.player stop];
    }
    self.presetRows.hidden = sender.selectedSegmentIndex != 0;
    self.checkPanel.hidden = sender.selectedSegmentIndex != 1;
    self.adPanel.hidden = sender.selectedSegmentIndex != 2;
    [self refresh:nil];
}

- (void)toggleRecording {
    if (self.recordingEngine) {
        [self stopRecording];
        return;
    }
    [self.player stop];
    self.player = nil;
    id engine = CurrentEngine();
    id config = [NSClassFromString(@"AgoraAudioRecordingConfiguration") new];
    if (![engine respondsToSelector:@selector(startAudioRecordingWithConfig:)] ||
        ![engine respondsToSelector:@selector(stopAudioRecording)] ||
        ![config respondsToSelector:@selector(setFilePath:)] ||
        ![config respondsToSelector:@selector(setRecordingPosition:)]) {
        [self refresh:@"Không tìm thấy bộ ghi Agora. Hãy vào cuộc gọi Agora trước."];
        return;
    }
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *caches = [files URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *directory = [caches URLByAppendingPathComponent:@"LMVoiceMenu" isDirectory:YES];
    NSError *directoryError = nil;
    if (!directory || ![files createDirectoryAtURL:directory withIntermediateDirectories:YES
        attributes:nil error:&directoryError]) {
        [self refresh:[NSString stringWithFormat:@"Không tạo được thư mục thu (iOS %ld).", (long)directoryError.code]];
        return;
    }
    NSString *name = [NSString stringWithFormat:@"voice-check-%@.wav", NSUUID.UUID.UUIDString];
    NSString *path = [directory URLByAppendingPathComponent:name].path;
    [(id<LMRecordingConfiguration>)config setFilePath:path];
    // AgoraAudioRecordingPositionRecording: local mic only.
    [(id<LMRecordingConfiguration>)config setRecordingPosition:1];
    if ([config respondsToSelector:@selector(setRecordingSampleRate:)])
        [(id<LMRecordingConfiguration>)config setRecordingSampleRate:32000];
    if ([config respondsToSelector:@selector(setRecordingChannel:)])
        [(id<LMRecordingConfiguration>)config setRecordingChannel:1];
    int result = [(id<LMRecordingEngine>)engine startAudioRecordingWithConfig:config];
    if (result != 0) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        [self refresh:[NSString stringWithFormat:@"Không thu được (Agora %d).", result]];
        return;
    }
    if (self.recordPath) [NSFileManager.defaultManager removeItemAtPath:self.recordPath error:nil];
    self.recordPath = path;
    self.recordingReady = NO;
    self.recordingEngine = engine;
    self.recordingConfiguration = config;
    __weak VoiceMenu *weakSelf = self;
    self.recordTimer = [NSTimer scheduledTimerWithTimeInterval:10 repeats:NO block:^(NSTimer *timer) {
        [weakSelf stopRecording];
    }];
    [self refresh:@"Đang thu mic…"];
}

- (void)stopRecording {
    if (!self.recordingEngine) return;
    [self.recordTimer invalidate];
    self.recordTimer = nil;
    int result = [self.recordingEngine stopAudioRecording];
    self.recordingEngine = nil;
    self.recordingConfiguration = nil;
    if (result != 0) {
        [self refresh:[NSString stringWithFormat:@"Agora báo lỗi khi dừng thu (%d).", result]];
        return;
    }
    [self refresh:@"Đang lưu bản thu…"];
    [self waitForRecording:self.recordPath attempts:20];
}

- (void)waitForRecording:(NSString *)path attempts:(NSUInteger)attempts {
    if (!path || ![self.recordPath isEqualToString:path] || self.recordingEngine) return;
    NSError *fileError = nil;
    NSNumber *size = [NSFileManager.defaultManager attributesOfItemAtPath:path error:&fileError][NSFileSize];
    NSError *decodeError = nil;
    NSURL *url = [NSURL fileURLWithPath:path];
    AVAudioPlayer *probe = size.unsignedLongLongValue > 44 ?
        [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&decodeError] : nil;
    if (probe.duration > 0) {
        self.recordingReady = YES;
        if (self.overlay && self.checkPanel && !self.checkPanel.hidden) {
            [self playRecording];
        } else {
            [self refresh:@"Đã lưu bản thu. Bấm Nghe lại."];
        }
        return;
    }
    if (attempts > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            [self waitForRecording:path attempts:attempts - 1];
        });
        return;
    }
    if (!size) {
        [self refresh:[NSString stringWithFormat:@"Agora chưa tạo file (iOS %ld). Kiểm tra cuộc gọi Agora đang diễn ra và mic đang bật.",
            (long)fileError.code]];
    } else if (!probe && decodeError) {
        [self refresh:[NSString stringWithFormat:@"iOS không đọc được file thu (%@ %ld).",
            decodeError.domain, (long)decodeError.code]];
    } else {
        [self refresh:@"Bản thu chưa có âm thanh. Kiểm tra mic đang bật trong cuộc gọi Agora."];
    }
}

- (void)playRecording {
    if (!self.recordingReady || !self.recordPath || self.recordingEngine) return;
    [self.player stop];
    NSError *error = nil;
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:
        [NSURL fileURLWithPath:self.recordPath] error:&error];
    self.player = player;
    if (!player) {
        [self refresh:[NSString stringWithFormat:@"Không mở được bản thu (%@ %ld).",
            error.domain, (long)error.code]];
    } else if (![player prepareToPlay] || ![player play]) {
        [self refresh:@"File thu đọc được, nhưng iOS không phát được lúc này. Thử nghe lại sau khi rời cuộc gọi."];
    } else {
        [self refresh:@"Đang phát bản thu. Bấm Nghe lại để phát từ đầu."];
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
    self.status.text = message ?: (CurrentEngine() ? nil : @"Chưa nhận được Agora. Vào cuộc gọi rồi chọn giọng.");
    self.status.hidden = self.status.text.length == 0 || (self.adPanel && !self.adPanel.hidden);
    [self.recordButton setTitle:self.recordingEngine ? @"Dừng thu" : @"Thu thử" forState:UIControlStateNormal];
    self.playButton.enabled = self.recordingReady && self.recordingEngine == nil;
    for (UIButton *choice in self.choices) {
        BOOL active = (NSUInteger)choice.tag == selected;
        UIButtonConfiguration *config = choice.configuration;
        config.image = [UIImage systemImageNamed:active ? @"largecircle.fill.circle" : @"circle"];
        config.baseBackgroundColor = active ? [Accent() colorWithAlphaComponent:0.17] : [UIColor colorWithWhite:1 alpha:0.08];
        config.baseForegroundColor = active ? Accent() : UIColor.whiteColor;
        choice.configuration = config;
        choice.accessibilityTraits = active ? UIAccessibilityTraitButton | UIAccessibilityTraitSelected : UIAccessibilityTraitButton;
    }
}

- (void)choose:(UIButton *)choice {
    id engine = CurrentEngine();
    if (!engine) {
        [self refresh:nil];
        return;
    }
    NSUInteger index = (NSUInteger)choice.tag;
    if (index >= sizeof effects / sizeof effects[0]) return;
    NSString *error = SetEffect(engine, effects[index]);
    if (!error) selected = index;
    [self refresh:error];
}

- (void)close {
    [self stopRecording];
    [self.player stop];
    self.player = nil;
    if (self.recordPath) [NSFileManager.defaultManager removeItemAtPath:self.recordPath error:nil];
    self.recordPath = nil;
    self.recordingReady = NO;
    [self.overlay removeFromSuperview];
    self.choices = nil;
}
@end

__attribute__((constructor)) static void StartVoiceMenu(void) {
    @autoreleasepool {
        InstallAgoraHook();
        InstallAppOpenFilter();
        static VoiceMenu *menu;
        menu = [VoiceMenu new];
        dispatch_async(dispatch_get_main_queue(), ^{
            [menu applyBannerSetting];
            [NSNotificationCenter.defaultCenter addObserver:menu selector:@selector(attach:)
                name:UIWindowDidBecomeKeyNotification object:nil];
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *window in ((UIWindowScene *)scene).windows)
                    if (window.isKeyWindow) [menu attachWindow:window];
            }
        });
    }
}

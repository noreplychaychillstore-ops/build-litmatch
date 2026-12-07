#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>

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
- (void)attach:(NSNotification *)notification;
- (void)show:(UIButton *)sender;
@end

@implementation VoiceMenu
- (void)attach:(NSNotification *)notification {
    InstallAgoraHook();
    UIWindow *window = notification.object;
    if (![window isKindOfClass:UIWindow.class] || window.windowLevel != UIWindowLevelNormal ||
        [window viewWithTag:0x564F4943]) return;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tag = 0x564F4943;
    [button setTitle:@"Giọng" forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = UIColor.systemIndigoColor;
    button.layer.cornerRadius = 18;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button addTarget:self action:@selector(show:) forControlEvents:UIControlEventTouchUpInside];
    [window addSubview:button];
    UILayoutGuide *safe = window.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [button.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [button.topAnchor constraintEqualToAnchor:safe.topAnchor constant:52],
        [button.widthAnchor constraintEqualToConstant:64],
        [button.heightAnchor constraintEqualToConstant:36]
    ]];
}

- (void)show:(UIButton *)sender {
    UIViewController *top = sender.window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    id engine;
    @synchronized (NSObject.class) {
        engine = activeEngine;
    }
    NSArray<NSString *> *labels = @[@"Gốc", @"Nam (thử)", @"Nữ (thử)"];
    NSString *detail = engine ? [@"Preset Agora đang chọn: " stringByAppendingString:labels[selected]]
                              : @"Chưa bắt được engine Agora. Mở lại ứng dụng và vào cuộc gọi Agora.";
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"Đổi giọng"
        message:detail preferredStyle:UIAlertControllerStyleAlert];
    if (engine) {
        [labels enumerateObjectsUsingBlock:^(NSString *label, NSUInteger index, BOOL *stop) {
            [menu addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                NSString *error = SetEffect(engine, effects[index]);
                if (!error) {
                    selected = index;
                    [sender setTitle:label forState:UIControlStateNormal];
                } else {
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Lỗi chỉnh giọng"
                        message:error preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
                    [top presentViewController:alert animated:YES completion:nil];
                }
            }]];
        }];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:menu animated:YES completion:nil];
}
@end

__attribute__((constructor)) static void StartVoiceMenu(void) {
    @autoreleasepool {
        InstallAgoraHook();
        static VoiceMenu *menu;
        menu = [VoiceMenu new];
        [NSNotificationCenter.defaultCenter addObserver:menu selector:@selector(attach:)
            name:UIWindowDidBecomeKeyNotification object:nil];
    }
}

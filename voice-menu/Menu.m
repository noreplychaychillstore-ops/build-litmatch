#import <UIKit/UIKit.h>

// Each scene gets its own menu so the controls stay in the correct window.
@interface LMMenuButton : UIButton
@end

@implementation LMMenuButton
- (void)moveMenu:(UIPanGestureRecognizer *)gesture {
    UIWindow *window = self.window;
    if (!window) return;
    CGPoint delta = [gesture translationInView:window];
    CGRect bounds = UIEdgeInsetsInsetRect(window.bounds, window.safeAreaInsets);
    CGFloat halfW = self.bounds.size.width / 2;
    CGFloat halfH = self.bounds.size.height / 2;
    CGPoint center = self.center;
    center.x = MAX(CGRectGetMinX(bounds) + halfW,
                   MIN(center.x + delta.x, CGRectGetMaxX(bounds) - halfW));
    center.y = MAX(CGRectGetMinY(bounds) + halfH,
                   MIN(center.y + delta.y, CGRectGetMaxY(bounds) - halfH));
    self.center = center;
    [gesture setTranslation:CGPointZero inView:window];
}

- (void)showMenu {
    UIViewController *presenter = self.window.rootViewController;
    while (presenter.presentedViewController) presenter = presenter.presentedViewController;
    if (!presenter.viewIfLoaded.window || presenter.isBeingDismissed ||
        [presenter isKindOfClass:UIAlertController.class]) return;
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"Litmatch Menu"
        message:@"Menu dylib đã được nạp." preferredStyle:UIAlertControllerStyleAlert];
    [menu addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:menu animated:YES completion:nil];
}
@end

static void LMAttachMenu(UIWindow *window) {
    const NSInteger tag = 0x4C4D4D4E;
    if (window.windowLevel != UIWindowLevelNormal || !window.rootViewController ||
        [window viewWithTag:tag]) return;
    CGRect safe = UIEdgeInsetsInsetRect(window.bounds, window.safeAreaInsets);
    LMMenuButton *button = [[LMMenuButton alloc] initWithFrame:
        CGRectMake(MAX(CGRectGetMinX(safe), CGRectGetMaxX(safe) - 76),
                   CGRectGetMinY(safe) + 56, 64, 40)];
    button.tag = tag;
    button.accessibilityLabel = @"Mở menu Litmatch";
    button.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
    button.backgroundColor = UIColor.systemIndigoColor;
    button.layer.cornerRadius = 16;
    [button setTitle:@"Menu" forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [button addTarget:button action:@selector(showMenu) forControlEvents:UIControlEventTouchUpInside];
    [button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:button
        action:@selector(moveMenu:)]];
    [window addSubview:button];
}

__attribute__((constructor)) static void LMStartMenu(void) {
    @autoreleasepool {
        if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.litatom.Litmatch"]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeKeyNotification
                object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                    if ([note.object isKindOfClass:UIWindow.class]) LMAttachMenu(note.object);
                }];
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                    if (window.isKeyWindow) LMAttachMenu(window);
                }
            }
        });
    }
}

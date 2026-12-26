#import "Notice.h"
#import "../YTKACE.h"
#import "../Features/Downloads/ClipRangePicker.h"
#import "../Runtime/Localization.h"
#import "../Runtime/Preferences.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static const void *YTKACENoticeGlassAssociation = &YTKACENoticeGlassAssociation;

UIWindow *YTKACEMainWindow(void) {
    id<UIApplicationDelegate> delegate = UIApplication.sharedApplication.delegate;
    UIWindow *window = [delegate respondsToSelector:@selector(window)] ? delegate.window : nil;
    return window.hidden ? nil : window;
}

static CGFloat YTKACEKeyboardHeight(void) {
    // YouTube's own, watching since launch.
    Class watcherClass = NSClassFromString(@"MDCKeyboardWatcher");
    SEL sharedSelector = NSSelectorFromString(@"sharedKeyboardWatcher");
    SEL heightSelector = NSSelectorFromString(@"visibleKeyboardHeight");
    if (![watcherClass respondsToSelector:sharedSelector]) return 0.0;
    id watcher = ((id (*)(id, SEL))objc_msgSend)(watcherClass, sharedSelector);
    if (![watcher respondsToSelector:heightSelector]) return 0.0;
    return ((CGFloat (*)(id, SEL))objc_msgSend)(watcher, heightSelector);
}

// A dialog covers the middle of the screen until it's answered. It also stops a
// Short that is playing, and sends the keyboard away.
static BOOL YTKACEDialogWouldInterrupt(void) {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return YES;
    UIWindow *window = YTKACEMainWindow();
    // Another dialog has the keys.
    if (window == nil || !window.isKeyWindow) return YES;
    if (window.rootViewController.presentedViewController.viewIfLoaded.window != nil) return YES;
    return YTKACEYouTubeWatchExpanded() || YTKACEYouTubeWatchFullscreen() ||
        YTKACEShortsVisible() || YTKACEKeyboardHeight() > 0.0;
}

// Waiting for a moment, in the order they came; one dialog at a time.
static NSMutableArray<dispatch_block_t> *YTKACEHeldDialogs;

// `quiet` is how many looks in a row found nothing in the way: a moment between
// two screens, or two videos, isn't one.
static void YTKACELookForAMoment(NSUInteger quiet) {
    const NSUInteger now = YTKACEDialogWouldInterrupt() ? 0 : quiet + 1;
    if (now == 2) {
        dispatch_block_t block = YTKACEHeldDialogs.firstObject;
        [YTKACEHeldDialogs removeObjectAtIndex:0];
        block();
        if (YTKACEHeldDialogs.count == 0) return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((now == 1 ? 1.5 : 3.0) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ YTKACELookForAMoment(now == 1 ? 1 : 0); });
}

void YTKACEWhenOutOfTheWay(dispatch_block_t block) {
    if (block == nil) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (YTKACEHeldDialogs == nil) YTKACEHeldDialogs = [NSMutableArray array];
        [YTKACEHeldDialogs addObject:[block copy]];
        if (YTKACEHeldDialogs.count == 1) YTKACELookForAMoment(0);
    });
}

void YTKACEWhenOnScreen(dispatch_block_t block) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            block();
            return;
        }
        __block id observer = [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                         queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            [NSNotificationCenter.defaultCenter removeObserver:observer];
            observer = nil;
            // A moment for what was on the screen to be back on it. Left again
            // within that, it's the next time.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ YTKACEWhenOnScreen(block); });
        }];
    });
}

// What came out while YouTube was away, each its title and what there is to say.
static NSMutableArray<NSArray<NSString *> *> *YTKACEUntoldOutcomes;
static BOOL YTKACEUntoldTrouble;
// Both, for when YouTube is closed before it's back.
static NSString *const YTKACEUntoldKey = @"YTKACE.Pending.Outcomes";

static void YTKACETellOutcomes(void) {
    NSArray<NSArray<NSString *> *> *outcomes = [YTKACEUntoldOutcomes copy];
    const BOOL trouble = YTKACEUntoldTrouble;
    [YTKACEUntoldOutcomes removeAllObjects];
    YTKACEUntoldTrouble = NO;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:YTKACEUntoldKey];
    if (outcomes.count == 0) return;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSArray<NSString *> *outcome in outcomes) {
        [lines addObject:outcome.firstObject.length != 0
            ? [outcome componentsJoinedByString:@"\n"] : outcome.lastObject];
    }
    if (!trouble) {
        YTKACEShowNotice([lines componentsJoinedByString:@"\n"]);
        return;
    }
    const BOOL single = outcomes.count == 1 && outcomes.firstObject.firstObject.length != 0;
    NSString *title = single ? outcomes.firstObject.firstObject : YTKACELocalized(@"Downloads");
    NSString *message = single ? outcomes.firstObject.lastObject : [lines componentsJoinedByString:@"\n\n"];
    if (!YTKACEShowYouTubeDialog(title, message)) {
        YTKACEShowNotice([NSString stringWithFormat:@"%@\n%@", title, message]);
    }
}

void YTKACETellOutcome(NSString *title, NSString *message, BOOL trouble) {
    if (message.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
            YTKACEUntoldOutcomes.count == 0) {
            YTKACEShowNotice(message);
            return;
        }
        if (YTKACEUntoldOutcomes == nil) YTKACEUntoldOutcomes = [NSMutableArray array];
        [YTKACEUntoldOutcomes addObject:@[title ?: @"", message]];
        if (trouble) YTKACEUntoldTrouble = YES;
        [NSUserDefaults.standardUserDefaults
            setObject:@{@"outcomes": YTKACEUntoldOutcomes, @"trouble": @(YTKACEUntoldTrouble)}
               forKey:YTKACEUntoldKey];
        if (YTKACEUntoldOutcomes.count != 1) return;
        YTKACEWhenOnScreen(^{
            if (YTKACEUntoldTrouble) YTKACEWhenOutOfTheWay(^{ YTKACETellOutcomes(); });
            else YTKACETellOutcomes();
        });
    });
}

void YTKACETellOutcomesLeft(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSDictionary *left = [NSUserDefaults.standardUserDefaults dictionaryForKey:YTKACEUntoldKey];
        NSArray *outcomes = left[@"outcomes"];
        if (![outcomes isKindOfClass:NSArray.class] || outcomes.count == 0 ||
            YTKACEUntoldOutcomes.count != 0) return;
        YTKACEUntoldOutcomes = [outcomes mutableCopy];
        YTKACEUntoldTrouble = [left[@"trouble"] boolValue];
        YTKACEWhenOnScreen(^{ YTKACEWhenOutOfTheWay(^{ YTKACETellOutcomes(); }); });
    });
}

BOOL YTKACEApplyGlassBackground(UIView *view, BOOL dark) {
    UIVisualEffectView *glass = objc_getAssociatedObject(view, YTKACENoticeGlassAssociation);
    BOOL wanted = view != nil && YTKACELiquidGlassAvailable() &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Glass.Notices");
    if (!wanted) {
        [glass removeFromSuperview];
        return NO;
    }
    if (glass == nil) {
        Class effectClass = NSClassFromString(@"UIGlassEffect");
        SEL styleSelector = NSSelectorFromString(@"effectWithStyle:");
        UIVisualEffect *effect = [effectClass respondsToSelector:styleSelector]
            ? ((id (*)(id, SEL, NSInteger))objc_msgSend)(effectClass, styleSelector, 0)
            : [effectClass new];
        if (effect == nil) return NO;
        glass = [[UIVisualEffectView alloc] initWithEffect:effect];
        glass.userInteractionEnabled = NO;
        glass.translatesAutoresizingMaskIntoConstraints = NO;
        glass.layer.cornerCurve = kCACornerCurveContinuous;
        objc_setAssociatedObject(view, YTKACENoticeGlassAssociation, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (glass.superview != view) {
        [view insertSubview:glass atIndex:0];
        [NSLayoutConstraint activateConstraints:@[
            [glass.topAnchor constraintEqualToAnchor:view.topAnchor],
            [glass.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
            [glass.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
            [glass.trailingAnchor constraintEqualToAnchor:view.trailingAnchor]
        ]];
    } else {
        [view sendSubviewToBack:glass];
    }
    glass.layer.cornerRadius = view.layer.cornerRadius;
    view.backgroundColor = UIColor.clearColor;
    view.layer.shadowOpacity = 0.0;
    if (dark) view.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    return YES;
}

BOOL YTKACEShowYouTubeDialog(NSString *title, NSString *message) {
    Class alertClass = NSClassFromString(@"YTAlertView");
    SEL infoSelector = NSSelectorFromString(@"infoDialog");
    if (alertClass == Nil || ![alertClass respondsToSelector:infoSelector]) {
        return NO;
    }
    @try {
        id alert = ((id (*)(id, SEL))objc_msgSend)(alertClass, infoSelector);
        SEL titleSelector = NSSelectorFromString(@"setTitle:");
        SEL subtitleSelector = NSSelectorFromString(@"setSubtitle:");
        SEL showSelector = NSSelectorFromString(@"show");
        if (alert == nil || ![alert respondsToSelector:titleSelector] ||
            ![alert respondsToSelector:subtitleSelector] ||
            ![alert respondsToSelector:showSelector]) {
            return NO;
        }
        ((void (*)(id, SEL, id))objc_msgSend)(alert, titleSelector, title ?: @"");
        ((void (*)(id, SEL, id))objc_msgSend)(alert, subtitleSelector, message ?: @"");
        ((void (*)(id, SEL))objc_msgSend)(alert, showSelector);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

BOOL YTKACEShowYouTubeConfirmation(NSString *title,
                                    NSString *message,
                                    NSString *actionTitle,
                                    dispatch_block_t action) {
    return YTKACEShowYouTubeQuestion(title, message, actionTitle, action, nil);
}

BOOL YTKACEShowYouTubeQuestion(NSString *title,
                               NSString *message,
                               NSString *actionTitle,
                               dispatch_block_t action,
                               dispatch_block_t cancelled) {
    Class alertClass = NSClassFromString(@"YTAlertView");
    SEL dialogSelector = NSSelectorFromString(cancelled != nil
        ? @"confirmationDialogWithAction:actionTitle:cancelAction:cancelTitle:"
        : @"confirmationDialogWithAction:actionTitle:");
    if (alertClass == Nil || ![alertClass respondsToSelector:dialogSelector]) {
        return NO;
    }
    @try {
        id alert = cancelled != nil
            ? ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(
                alertClass, dialogSelector, [action copy], actionTitle ?: @"Continue",
                [cancelled copy], YTKACELocalized(@"Cancel"))
            : ((id (*)(id, SEL, id, id))objc_msgSend)(
                alertClass, dialogSelector, [action copy], actionTitle ?: @"Continue");
        SEL titleSelector = NSSelectorFromString(@"setTitle:");
        SEL subtitleSelector = NSSelectorFromString(@"setSubtitle:");
        SEL showSelector = NSSelectorFromString(@"show");
        if (alert == nil || ![alert respondsToSelector:titleSelector] ||
            ![alert respondsToSelector:subtitleSelector] ||
            ![alert respondsToSelector:showSelector]) {
            return NO;
        }
        ((void (*)(id, SEL, id))objc_msgSend)(alert, titleSelector, title ?: @"");
        ((void (*)(id, SEL, id))objc_msgSend)(alert, subtitleSelector, message ?: @"");
        ((void (*)(id, SEL))objc_msgSend)(alert, showSelector);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static UIViewController *YTKACENoticeController(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) {
                window = candidate;
                break;
            }
        }
    }
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController != nil) {
        controller = controller.presentedViewController;
    }
    if ([controller isKindOfClass:UINavigationController.class]) {
        controller = ((UINavigationController *)controller).visibleViewController;
    }
    if ([controller isKindOfClass:UITabBarController.class]) {
        controller = ((UITabBarController *)controller).selectedViewController;
    }
    return controller;
}

void YTKACEShowNotice(NSString *message) {
    if (message.length == 0) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *host = YTKACENoticeController().view;
        if (host.window == nil) return;
        UIView *old = [host viewWithTag:0x594B4E54];
        [old removeFromSuperview];
        UIView *banner = [UIView new];
        banner.tag = 0x594B4E54;
        // What's under it can still be tapped.
        banner.userInteractionEnabled = NO;
        banner.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.94];
        banner.layer.cornerRadius = 12.0;
        banner.layer.masksToBounds = YES;
        banner.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *label = [UILabel new];
        label.text = message;
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 0;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [banner addSubview:label];
        YTKACEApplyGlassBackground(banner, YES);
        [host addSubview:banner];
        UILayoutGuide *safe = host.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [banner.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
            // The range sheet has its choices at the bottom.
            YTKACEClipRangeSheetVisible()
                ? [banner.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14.0]
                : [banner.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-54.0],
            [banner.widthAnchor constraintGreaterThanOrEqualToConstant:160.0],
            [banner.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-28.0],
            [label.topAnchor constraintEqualToAnchor:banner.topAnchor constant:12.0],
            [label.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-12.0],
            [label.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:16.0],
            [label.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-16.0]
        ]];
        // Longer with more to read.
        const NSTimeInterval seconds = MIN(MAX(3.0, 1.5 + (double)message.length * 0.08), 8.0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                if (banner.superview != nil) {
                    [UIView animateWithDuration:0.2 animations:^{ banner.alpha = 0.0; }
                        completion:^(__unused BOOL finished) { [banner removeFromSuperview]; }];
                }
            });
    });
}

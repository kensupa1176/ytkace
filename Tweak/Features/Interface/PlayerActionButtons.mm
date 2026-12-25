#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"
#import "../../UI/OverlayButtonHost.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>

// Comments, Save and Share as player buttons, placed like YTKACE's own.
// Share uses the iOS share sheet; Save and Comments press YouTube's buttons.

NSString *YTKACESponsorActiveVideoID(void);

static NSString *const YTKACECommentsButtonKey = @"YTKACE.Preference.Player.CommentsButton";
static NSString *const YTKACESaveButtonKey = @"YTKACE.Preference.Player.SaveButton";
static NSString *const YTKACEShareButtonKey = @"YTKACE.Preference.Player.ShareButton";

static UIWindow *YTKACEActionKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window;
        }
    }
    return nil;
}

static UIViewController *YTKACEActionPresenter(void) {
    UIViewController *controller = YTKACEActionKeyWindow().rootViewController;
    while (controller.presentedViewController != nil &&
           !controller.presentedViewController.isBeingDismissed) {
        controller = controller.presentedViewController;
    }
    return controller;
}

static NSString *YTKACEElementIdentifier(id element) {
    if (![element respondsToSelector:@selector(accessibilityIdentifier)]) return @"";
    NSString *identifier = [element accessibilityIdentifier];
    return [identifier isKindOfClass:NSString.class] ? identifier : @"";
}

static NSString *YTKACEElementLabel(id element) {
    NSString *label = [element accessibilityLabel];
    return [label isKindOfClass:NSString.class] ? label : @"";
}

// Views and the accessibility elements Texture makes for layer-backed nodes,
// front to back so a sheet or the player is searched before what's behind.
static id YTKACEFindElement(UIView *view, BOOL (^match)(id element), NSUInteger depth) {
    if (view == nil || view.hidden || view.alpha < 0.01 || depth > 80) return nil;
    if ([view.accessibilityIdentifier hasPrefix:@"YTKACE"]) return nil;
    if (match(view)) return view;
    for (UIView *child in view.subviews.reverseObjectEnumerator) {
        id found = YTKACEFindElement(child, match, depth + 1);
        if (found != nil) return found;
    }
    NSArray *elements = nil;
    @try {
        elements = view.accessibilityElements;
    } @catch (__unused NSException *exception) {
        elements = nil;
    }
    for (id element in elements) {
        if ([element isKindOfClass:UIView.class]) continue;
        if (match(element)) return element;
    }
    return nil;
}

static BOOL YTKACEPressElement(id element) {
    if ([element isKindOfClass:UIControl.class]) {
        [(UIControl *)element sendActionsForControlEvents:UIControlEventTouchUpInside];
        return YES;
    }
    return [element accessibilityActivate];
}

// Notes what was on screen when a button couldn't be found, for fixing the
// match later.
static void YTKACELogCandidates(NSString *what, UIView *root) {
    NSMutableArray<NSString *> *seen = [NSMutableArray array];
    YTKACEFindElement(root, ^BOOL(id element) {
        NSString *identifier = YTKACEElementIdentifier(element);
        NSString *label = YTKACEElementLabel(element);
        if (seen.count < 60 && (identifier.length != 0 || label.length != 0) &&
            ([identifier hasPrefix:@"id."] || label.length < 40)) {
            [seen addObject:[NSString stringWithFormat:@"%@|%@", identifier, label]];
        }
        return NO;
    }, 0);
    YTKACEDownloadLog(@"player-buttons", @"%@ not found; saw %@", what,
                      [seen componentsJoinedByString:@", "]);
}

@interface YTKACEPlayerActionTarget : NSObject
+ (instancetype)sharedTarget;
- (void)showComments:(UIButton *)sender;
- (void)saveVideo:(UIButton *)sender;
- (void)shareVideo:(UIButton *)sender;
@end

@implementation YTKACEPlayerActionTarget

+ (instancetype)sharedTarget {
    static YTKACEPlayerActionTarget *target;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        target = [YTKACEPlayerActionTarget new];
    });
    return target;
}

- (void)pressFirst:(NSString *)what matching:(BOOL (^)(id element))match {
    UIWindow *window = YTKACEActionKeyWindow();
    id element = YTKACEFindElement(window, match, 0);
    if (element != nil && YTKACEPressElement(element)) return;
    YTKACELogCandidates(what, window);
    YTKACEShowNotice(YTKACELocalized(@"Couldn't open that here. Try the button under the video."));
}

- (void)showComments:(__unused UIButton *)sender {
    NSArray<NSString *> *prefixes = @[YTKACELocalized(@"Comments"), @"Comments", @"コメント"];
    [self pressFirst:@"comments" matching:^BOOL(id element) {
        NSString *identifier = YTKACEElementIdentifier(element).lowercaseString;
        if ([identifier containsString:@"comment"] &&
            ([identifier containsString:@"entry"] || [identifier containsString:@"teaser"] ||
             [identifier containsString:@"reel_comment"])) {
            return YES;
        }
        NSString *label = YTKACEElementLabel(element);
        for (NSString *prefix in prefixes) {
            if (prefix.length != 0 && [label hasPrefix:prefix]) return YES;
        }
        return NO;
    }];
}

- (void)saveVideo:(__unused UIButton *)sender {
    [self pressFirst:@"save" matching:^BOOL(id element) {
        return [YTKACEElementIdentifier(element) isEqualToString:@"id.video.add_to.button"];
    }];
}

- (void)shareVideo:(UIButton *)sender {
    // The last one YouTube asked about may be the next video, ahead of time.
    NSString *videoID = YTKACESponsorActiveVideoID() ?: YTKACELastVideoID();
    if (videoID.length == 0) {
        YTKACEShowNotice(YTKACELocalized(@"Couldn't open that here. Try the button under the video."));
        return;
    }
    NSURL *URL = [NSURL URLWithString:[@"https://youtu.be/" stringByAppendingString:videoID]];
    UIActivityViewController *sheet =
        [[UIActivityViewController alloc] initWithActivityItems:@[URL] applicationActivities:nil];
    sheet.popoverPresentationController.sourceView = sender;
    sheet.popoverPresentationController.sourceRect = sender.bounds;
    [YTKACEActionPresenter() presentViewController:sheet animated:YES completion:nil];
}

@end

static void YTKACERegisterActionButton(NSString *identifier, NSString *accessibilityID,
                                       NSString *symbol, NSString *key, SEL action) {
    YTKACERegisterOverlayConfigurator(identifier, ^(__unused UIView *overlay, UIStackView *stack) {
        UIButton *button = YTKACEOverlayButton(stack, accessibilityID, symbol,
                                               YTKACEPlayerActionTarget.sharedTarget, action);
        button.hidden = !YTKACEFeatureEnabled(key);
    });
}

void YTKACEInstallPlayerActionButtons(void) {
    YTKACERegisterActionButton(@"comments", @"YTKACE Comments", @"text.bubble",
                               YTKACECommentsButtonKey, @selector(showComments:));
    YTKACERegisterActionButton(@"save", @"YTKACE Save", @"bookmark",
                               YTKACESaveButtonKey, @selector(saveVideo:));
    YTKACERegisterActionButton(@"share", @"YTKACE Share", @"arrowshape.turn.up.right",
                               YTKACEShareButtonKey, @selector(shareVideo:));
}

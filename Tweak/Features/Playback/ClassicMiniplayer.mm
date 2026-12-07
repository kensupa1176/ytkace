#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>

// This YouTube only has the floating miniplayer, which can grow and be
// dragged to any corner or edge. Compact keeps it at its default size and
// always settles it in the bottom right corner.

static NSString *const YTKACECompactMiniplayerKey = @"YTKACE.Preference.Player.ClassicMiniplayer";

static IMP YTKACEOrigClosestSnap;
static IMP YTKACEOrigMaxScale;
static IMP YTKACEOrigFarthestScale;
static IMP YTKACEOrigRestAtMax;
static IMP YTKACEOrigRestAtMaxImpl;
static IMP YTKACEOrigInitialSnap;
// The bottom right position, as YouTube numbers it; learned on the first snap.
static long long YTKACEBottomRightSnap = -1;

static BOOL YTKACECompactMiniplayer(void) {
    return YTKACEFeatureEnabled(YTKACECompactMiniplayerKey);
}

static long long YTKACEClosestSnap(id receiver, SEL selector, id input, CGRect frame, long long options) {
    typedef long long (*Closest)(id, SEL, id, CGRect, long long);
    if (!YTKACECompactMiniplayer()) {
        return ((Closest)YTKACEOrigClosestSnap)(receiver, selector, input, frame, options);
    }
    // Wherever it was let go, ask YouTube for the spot nearest the corner.
    CGRect screen = UIScreen.mainScreen.bounds;
    CGRect corner = CGRectMake(CGRectGetMaxX(screen) - CGRectGetWidth(frame) - 12.0,
                               CGRectGetMaxY(screen) - CGRectGetHeight(frame) - 12.0,
                               CGRectGetWidth(frame), CGRectGetHeight(frame));
    long long snap = ((Closest)YTKACEOrigClosestSnap)(receiver, selector, input, corner, options);
    YTKACEBottomRightSnap = snap;
    return snap;
}

static double YTKACEMaxScale(id receiver, SEL selector, id input) {
    double scale = ((double (*)(id, SEL, id))YTKACEOrigMaxScale)(receiver, selector, input);
    YTKACEDebugLog(@"miniplayer", @"max scale=%.2f", scale);
    return YTKACECompactMiniplayer() ? MIN(scale, 1.0) : scale;
}

static double YTKACEFarthestScale(id receiver, SEL selector, id input, CGRect frame) {
    double scale = ((double (*)(id, SEL, id, CGRect))YTKACEOrigFarthestScale)(receiver, selector, input, frame);
    return YTKACECompactMiniplayer() ? MIN(scale, 1.0) : scale;
}

static BOOL YTKACERestAtMax(id receiver, SEL selector) {
    if (YTKACECompactMiniplayer()) return NO;
    return ((BOOL (*)(id, SEL))YTKACEOrigRestAtMax)(receiver, selector);
}

static BOOL YTKACERestAtMaxImpl(id receiver, SEL selector) {
    if (YTKACECompactMiniplayer()) return NO;
    return ((BOOL (*)(id, SEL))YTKACEOrigRestAtMaxImpl)(receiver, selector);
}

static long long YTKACEInitialSnap(id receiver, SEL selector) {
    if (YTKACECompactMiniplayer() && YTKACEBottomRightSnap >= 0) return YTKACEBottomRightSnap;
    return ((long long (*)(id, SEL))YTKACEOrigInitialSnap)(receiver, selector);
}

static IMP YTKACEOrigLayout;
static IMP YTKACEOrigResizeToMax;
static IMP YTKACEOrigLayerToMax;
static IMP YTKACEOrigWatchLayerToMax;

static id YTKACEMiniplayerValue(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static double YTKACEMiniplayerDouble(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((double (*)(id, SEL))objc_msgSend)(object, selector) : 0.0;
}

// YouTube's layout gives the miniplayer's frame; compact makes it a bit under
// half the screen's width and puts it in the bottom right. While a finger is
// on it (dragging, pinching, swiping it away) YouTube's own layout is kept.
static id YTKACEMiniplayerLayout(id receiver, SEL selector, id input) {
    id output = ((id (*)(id, SEL, id))YTKACEOrigLayout)(receiver, selector, input);
    if (!YTKACECompactMiniplayer() || output == nil) return output;
    id transient = YTKACEMiniplayerValue(input, @"transientInput");
    SEL gestureSelector = NSSelectorFromString(@"gestureState");
    long long gesture = [transient respondsToSelector:gestureSelector]
        ? ((long long (*)(id, SEL))objc_msgSend)(transient, gestureSelector) : 0;
    if (gesture == UIGestureRecognizerStateBegan || gesture == UIGestureRecognizerStateChanged) return output;
    SEL frameSelector = NSSelectorFromString(@"miniplayerFrame");
    SEL boundsSelector = NSSelectorFromString(@"parentBounds");
    if (![output respondsToSelector:frameSelector] || ![input respondsToSelector:boundsSelector]) return output;
    CGRect frame = ((CGRect (*)(id, SEL))objc_msgSend)(output, frameSelector);
    CGRect parent = ((CGRect (*)(id, SEL))objc_msgSend)(input, boundsSelector);
    if (CGRectGetWidth(frame) <= 1.0 || CGRectGetWidth(parent) <= 1.0) return output;
    CGFloat width = MIN(CGRectGetWidth(frame), round(CGRectGetWidth(parent) * 0.46));
    CGFloat ratio = width / CGRectGetWidth(frame);
    CGFloat height = round(CGRectGetHeight(frame) * ratio);
    CGRect compact = CGRectMake(
        CGRectGetMaxX(parent) - YTKACEMiniplayerDouble(input, @"appRightOffset") - width - 10.0,
        CGRectGetMaxY(parent) - YTKACEMiniplayerDouble(input, @"appBottomOffset") - height - 10.0,
        width, height);
    double scale = YTKACEMiniplayerDouble(output, @"scale") * ratio;
    Class outputClass = [output class];
    SEL make = NSSelectorFromString(
        @"initWithMiniplayerFrame:scale:maxScale:dockedYPercentage:isAtMaxScale:restingControlsBarHeight:");
    if (![outputClass instancesRespondToSelector:make]) return output;
    id fresh = ((id (*)(id, SEL, CGRect, double, double, double, BOOL, double))objc_msgSend)(
        [outputClass alloc], make, compact, scale > 0.0 ? scale : 1.0,
        MIN(YTKACEMiniplayerDouble(output, @"maxScale"), MAX(scale, 1.0)),
        YTKACEMiniplayerDouble(output, @"dockedYPercentage"), NO,
        YTKACEMiniplayerDouble(output, @"restingControlsBarHeight"));
    return fresh ?: output;
}

static BOOL YTKACEResizeToMax(id receiver, SEL selector) {
    if (YTKACECompactMiniplayer()) return NO;
    return ((BOOL (*)(id, SEL))YTKACEOrigResizeToMax)(receiver, selector);
}

static void YTKACELayerToMax(id receiver, SEL selector) {
    if (YTKACECompactMiniplayer()) return;
    ((void (*)(id, SEL))YTKACEOrigLayerToMax)(receiver, selector);
}

static void YTKACEWatchLayerToMax(id receiver, SEL selector) {
    if (YTKACECompactMiniplayer()) return;
    ((void (*)(id, SEL))YTKACEOrigWatchLayerToMax)(receiver, selector);
}

void YTKACEInstallClassicMiniplayer(void) {
    YTKACEInstallClassHook(@"YTWatchMiniplayerLayoutUtils", @"layoutWithInput:",
        (IMP)YTKACEMiniplayerLayout, &YTKACEOrigLayout);
    YTKACEInstallInstanceHook(@"YTWatchTransition", @"shouldResizeMiniplayerToMaxSize",
        (IMP)YTKACEResizeToMax, &YTKACEOrigResizeToMax);
    YTKACEInstallInstanceHook(@"YTMiniplayerLayerView", @"setMiniplayerToMaxScale",
        (IMP)YTKACELayerToMax, &YTKACEOrigLayerToMax);
    YTKACEInstallInstanceHook(@"YTWatchLayerView", @"setMiniplayerToMaxScale",
        (IMP)YTKACEWatchLayerToMax, &YTKACEOrigWatchLayerToMax);
    YTKACEInstallClassHook(@"YTWatchMiniplayerLayoutUtils",
        @"closestSnapPositionWithInput:currentMiniplayerFrame:closestSnapPositionOptions:",
        (IMP)YTKACEClosestSnap, &YTKACEOrigClosestSnap);
    YTKACEInstallClassHook(@"YTWatchMiniplayerLayoutUtils", @"maxScaleWithInput:",
        (IMP)YTKACEMaxScale, &YTKACEOrigMaxScale);
    YTKACEInstallClassHook(@"YTWatchMiniplayerLayoutUtils", @"farthestSnapScaleWithInput:currentMiniplayerFrame:",
        (IMP)YTKACEFarthestScale, &YTKACEOrigFarthestScale);
    YTKACEInstallInstanceHook(@"YTColdConfig", @"iosEnableMiniplayerRestAtMaxScale",
        (IMP)YTKACERestAtMax, &YTKACEOrigRestAtMax);
    YTKACEInstallInstanceHook(@"YTColdConfigWatchPlayerClientGlobalConfigImpl", @"iosEnableMiniplayerRestAtMaxScale",
        (IMP)YTKACERestAtMaxImpl, &YTKACEOrigRestAtMaxImpl);
    YTKACEInstallInstanceHook(@"YTWatchTransition", @"initialMiniplayerSnapPosition",
        (IMP)YTKACEInitialSnap, &YTKACEOrigInitialSnap);
}

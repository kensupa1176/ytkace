#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>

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

void YTKACEInstallClassicMiniplayer(void) {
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

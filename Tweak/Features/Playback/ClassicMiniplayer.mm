#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"

#import <objc/runtime.h>
#import <string.h>

// YouTube's floating miniplayer is a big draggable window over the page.
// Turning its flag off brings back the bar docked above the tab bar. The flag
// is read once at launch.

static NSString *const YTKACEClassicMiniplayerKey = @"YTKACE.Preference.Player.ClassicMiniplayer";

static IMP YTKACEOrigFloatingMiniplayer;

static BOOL YTKACEFloatingMiniplayer(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(YTKACEClassicMiniplayerKey)) return NO;
    return ((BOOL (*)(id, SEL))YTKACEOrigFloatingMiniplayer)(receiver, selector);
}

void YTKACEInstallClassicMiniplayer(void) {
    Class config = NSClassFromString(@"YTColdConfig");
    Method method = config != Nil
        ? class_getInstanceMethod(config, NSSelectorFromString(@"enableIosFloatingMiniplayer")) : NULL;
    // Only a plain BOOL getter, in case a later YouTube changes it.
    if (method == NULL || strncmp(method_getTypeEncoding(method), "B16", 3) != 0) return;
    YTKACEInstallInstanceHook(@"YTColdConfig", @"enableIosFloatingMiniplayer",
                              (IMP)YTKACEFloatingMiniplayer, &YTKACEOrigFloatingMiniplayer);
}

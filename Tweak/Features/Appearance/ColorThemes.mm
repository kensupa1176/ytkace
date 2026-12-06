#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// Theme color: YouTube's reds take the chosen color's hue, keeping how light
// or dark each red was. Caption style: MLCaptionDisplaySettings already
// lets a setting override a caption's own colors and size.

static NSString *const YTKACEThemeEnabledKey = @"YTKACE.Preference.Appearance.ThemeColorEnabled";
static NSString *const YTKACEThemeColorKey = @"YTKACE.Preference.Appearance.ThemeColor";
static NSString *const YTKACECaptionStyleKey = @"YTKACE.Preference.Captions.CustomStyle";
static NSString *const YTKACECaptionTextColorKey = @"YTKACE.Preference.Captions.TextColor";
static NSString *const YTKACECaptionBackgroundColorKey = @"YTKACE.Preference.Captions.BackgroundColor";
static NSString *const YTKACECaptionBackgroundOpacityKey = @"YTKACE.Preference.Captions.BackgroundOpacity";
static NSString *const YTKACECaptionSizeKey = @"YTKACE.Preference.Captions.Size";

static UIColor *YTKACEThemeColor;
static NSMutableDictionary<NSString *, NSValue *> *YTKACEThemeOriginals;

static UIColor *YTKACEHexColor(id value, UIColor *fallback) {
    if (![value isKindOfClass:NSString.class]) return fallback;
    NSString *hex = [[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
        stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (hex.length != 6) return fallback;
    unsigned int rgb = 0;
    if (![[NSScanner scannerWithString:hex] scanHexInt:&rgb]) return fallback;
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:1.0];
}

static UIColor *YTKACEThemeShift(UIColor *color) {
    CGFloat hue = 0.0, saturation = 0.0, brightness = 0.0, alpha = 0.0;
    if (![color getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha]) return color;
    if (saturation < 0.3 || (hue > 0.07 && hue < 0.9)) return color;
    CGFloat themeHue = 0.0, themeSaturation = 0.0, themeBrightness = 0.0, themeAlpha = 0.0;
    [YTKACEThemeColor getHue:&themeHue saturation:&themeSaturation
                  brightness:&themeBrightness alpha:&themeAlpha];
    return [UIColor colorWithHue:themeHue
                      saturation:saturation * themeSaturation
                      brightness:brightness * themeBrightness
                           alpha:alpha];
}

static UIColor *YTKACEThemedColor(id receiver, SEL selector) {
    IMP original = NULL;
    for (Class cls = object_isClass(receiver) ? receiver : [receiver class]; cls != Nil;
         cls = class_getSuperclass(cls)) {
        NSValue *value = YTKACEThemeOriginals[[NSString stringWithFormat:@"%@|%@|%@",
            object_isClass(receiver) ? @"+" : @"-", NSStringFromClass(cls),
            NSStringFromSelector(selector)]];
        if (value != nil) {
            [value getValue:&original];
            break;
        }
    }
    UIColor *base = original != NULL ? ((UIColor *(*)(id, SEL))original)(receiver, selector) : nil;
    if (base == nil) return nil;
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return YTKACEThemeShift([base resolvedColorWithTraitCollection:traits]);
    }];
}

static void YTKACEInstallThemeHook(NSString *className, NSString *selector, BOOL classMethod) {
    IMP original = NULL;
    BOOL installed = classMethod
        ? YTKACEInstallClassHook(className, selector, (IMP)YTKACEThemedColor, &original)
        : YTKACEInstallInstanceHook(className, selector, (IMP)YTKACEThemedColor, &original);
    if (!installed || original == NULL) return;
    YTKACEThemeOriginals[[NSString stringWithFormat:@"%@|%@|%@", classMethod ? @"+" : @"-",
                          className, selector]] = [NSValue value:&original withObjCType:@encode(IMP)];
}

static IMP OriginalCaptionTextColor;
static IMP OriginalCaptionBackgroundColor;
static IMP OriginalCaptionBackgroundOpacity;
static IMP OriginalCaptionSize;

static BOOL YTKACECaptionStyleOn(void) {
    return YTKACEFeatureEnabled(YTKACECaptionStyleKey);
}

static UIColor *YTKACECaptionTextColor(id receiver, SEL selector) {
    if (YTKACECaptionStyleOn()) {
        return YTKACEHexColor(YTKACEPreferenceObject(YTKACECaptionTextColorKey), UIColor.whiteColor);
    }
    return ((UIColor *(*)(id, SEL))OriginalCaptionTextColor)(receiver, selector);
}

static UIColor *YTKACECaptionBackgroundColor(id receiver, SEL selector) {
    if (YTKACECaptionStyleOn()) {
        return YTKACEHexColor(YTKACEPreferenceObject(YTKACECaptionBackgroundColorKey), UIColor.blackColor);
    }
    return ((UIColor *(*)(id, SEL))OriginalCaptionBackgroundColor)(receiver, selector);
}

static double YTKACECaptionBackgroundOpacity(id receiver, SEL selector) {
    if (YTKACECaptionStyleOn()) {
        double percent = [YTKACEPreferenceObject(YTKACECaptionBackgroundOpacityKey) doubleValue];
        return MAX(0.0, MIN(100.0, percent)) / 100.0;
    }
    return ((double (*)(id, SEL))OriginalCaptionBackgroundOpacity)(receiver, selector);
}

static double YTKACECaptionSize(id receiver, SEL selector) {
    if (YTKACECaptionStyleOn()) {
        double percent = [YTKACEPreferenceObject(YTKACECaptionSizeKey) doubleValue];
        return percent >= 50.0 && percent <= 200.0 ? percent / 100.0 : 1.0;
    }
    return ((double (*)(id, SEL))OriginalCaptionSize)(receiver, selector);
}

static IMP OriginalForceTextColor;
static IMP OriginalForceBackgroundColor;
static IMP OriginalForceBackgroundOpacity;
static IMP OriginalForceSize;

static IMP YTKACECaptionForceOriginal(SEL selector) {
    if (selector == @selector(forceTextColor)) return OriginalForceTextColor;
    if (selector == @selector(forceTextBackgroundColor)) return OriginalForceBackgroundColor;
    if (selector == @selector(forceTextBackgroundOpacity)) return OriginalForceBackgroundOpacity;
    return OriginalForceSize;
}

static BOOL YTKACECaptionForced(id receiver, SEL selector) {
    if (YTKACECaptionStyleOn()) return YES;
    IMP original = YTKACECaptionForceOriginal(selector);
    return original != NULL ? ((BOOL (*)(id, SEL))original)(receiver, selector) : NO;
}

void YTKACEInstallColorThemeHooks(void) {
    NSString *settings = @"MLCaptionDisplaySettings";
    YTKACEInstallInstanceHook(settings, @"textColor", (IMP)YTKACECaptionTextColor,
                              &OriginalCaptionTextColor);
    YTKACEInstallInstanceHook(settings, @"textBackgroundColor", (IMP)YTKACECaptionBackgroundColor,
                              &OriginalCaptionBackgroundColor);
    YTKACEInstallInstanceHook(settings, @"textBackgroundOpacity", (IMP)YTKACECaptionBackgroundOpacity,
                              &OriginalCaptionBackgroundOpacity);
    YTKACEInstallInstanceHook(settings, @"relativeCharacterSize", (IMP)YTKACECaptionSize,
                              &OriginalCaptionSize);
    YTKACEInstallInstanceHook(settings, @"forceTextColor", (IMP)YTKACECaptionForced,
                              &OriginalForceTextColor);
    YTKACEInstallInstanceHook(settings, @"forceTextBackgroundColor", (IMP)YTKACECaptionForced,
                              &OriginalForceBackgroundColor);
    YTKACEInstallInstanceHook(settings, @"forceTextBackgroundOpacity", (IMP)YTKACECaptionForced,
                              &OriginalForceBackgroundOpacity);
    YTKACEInstallInstanceHook(settings, @"forceRelativeCharacterSize", (IMP)YTKACECaptionForced,
                              &OriginalForceSize);

    // On/off and the color are read at launch, like OLED.
    if (!YTKACEFeatureEnabled(YTKACEThemeEnabledKey)) return;
    YTKACEThemeColor = YTKACEHexColor(YTKACEPreferenceObject(YTKACEThemeColorKey), nil);
    if (YTKACEThemeColor == nil) return;
    YTKACEThemeOriginals = [NSMutableDictionary dictionary];
    for (NSString *selector in @[
        @"youTubeRed", @"youtubeRed", @"red1", @"redAlpha40", @"darkRed", @"lightRed",
        @"mediumRed", @"lightRedLegacy", @"lightRedAlpha20", @"mediumRedAlpha90",
        @"red5", @"red10", @"red20", @"red30", @"red40", @"red50", @"red50Alpha25",
        @"red60", @"red70", @"red80", @"red80Alpha50", @"red90", @"red95", @"red99",
        @"expressiveRed10", @"expressiveRed20", @"expressiveRed30", @"expressiveRed40",
        @"expressiveRed50", @"expressiveRed60", @"expressiveRed70", @"expressiveRed80"
    ]) {
        YTKACEInstallThemeHook(@"YTColor", selector, YES);
    }
    for (NSString *selector in @[
        @"staticBrandRed", @"brandRedContrast", @"redIndicator", @"red3", @"red4",
        @"addOnRedPrimary"
    ]) {
        YTKACEInstallThemeHook(@"YTCommonColorPalette", selector, NO);
    }
}

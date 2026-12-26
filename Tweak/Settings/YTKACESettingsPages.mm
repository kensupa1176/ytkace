#import "YTKACESettingsPages.h"
#import "../UI/OverlayButtonHost.h"
#import "YTKACESettingsSearch.h"
#import "../Features/Downloads/SABRDownloader.h"
#import "YTKACERootOptionsController.h"
#import "YTKACETabEditorController.h"
#import "YTKACEActionBarLayoutView.h"
#import "YTKACEButtonLayoutView.h"
#import "../Runtime/Preferences.h"
#import "../YTKACE.h"
#import "DuoKit.h"
#import "../Runtime/Localization.h"
#import "../UI/Assets.h"
#import "../UI/Notice.h"
#import "../Features/Downloads/YTKACEBackupManager.h"
#import "../Features/Downloads/YTKACEMediaImporter.h"
#import "../Features/Downloads/DownloadProgressView.h"
#import "../Features/Downloads/PlaylistSync.h"
#import "../Features/Downloads/WaybackLookup.h"
#import "../Features/Downloads/StemSeparator.h"
#import "../Features/SponsorBlock/SponsorPreferences.h"
#import "../Features/SponsorBlock/DeArrow.h"
#import "../Features/Appearance/BackgroundImage.h"
#import "../Features/Appearance/CustomFont.h"
#import "../Features/Playback/PitchShift.h"
#import "../Features/Playback/PitchControls.h"
#import "../Features/Playback/AudioEffects.h"
#import "../Features/Playback/EffectsMenu.h"
#import "YTKACEShortsLayoutController.h"

#import <objc/runtime.h>
#import <objc/message.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <math.h>

typedef UIViewController * _Nonnull (^YTKACEControllerBuilder)(void);
typedef void (^YTKACEAction)(UIViewController *controller);

// A page's rows, built again every time the page shows: a value changed in the
// player while Settings sits behind it would otherwise be stale.
static NSDictionary *YTKACEDefinitionForPage(NSString *pageID);

static const void *YTKACEItemAssociation = &YTKACEItemAssociation;
static const void *YTKACEValueLabelAssociation = &YTKACEValueLabelAssociation;
// Set while a slider's value moved since the finger went down, so letting go
// says a restart is needed once instead of on every step of the drag.
static const void *YTKACESliderMovedAssociation = &YTKACESliderMovedAssociation;
static const UIControlEvents YTKACESliderReleaseEvents =
    UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel;

static NSArray<NSString *> *YTKACELocalizedList(NSArray<NSString *> *titles) {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:titles.count];
    for (NSString *title in titles) {
        [out addObject:YTKACELocalized(title)];
    }
    return out;
}

static NSDictionary *YTKACEToggle(NSString *title,
                                   NSString *key,
                                   NSString *asset,
                                   NSString *symbol) {
    return @{
        @"type": @"toggle",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"key": key,
        @"asset": asset ?: @"",
        @"symbol": symbol ?: @""
    };
}

static NSDictionary *YTKACEWithFooter(NSDictionary *item, NSString *footer) {
    NSMutableDictionary *copy = [item mutableCopy];
    copy[@"footer"] = YTKACELocalized(footer);
    return copy;
}

// More words a row is found by in the settings search: its name isn't always
// what it is looked for as.
static NSDictionary *YTKACEWithKeywords(NSDictionary *item, NSString *keywords) {
    NSMutableDictionary *copy = [item mutableCopy];
    copy[@"keywords"] = YTKACELocalized(keywords);
    return copy;
}

// `placeholder` is what an empty field comes to. `help` is told where it is
// typed in. One that is `required` goes back to its default when emptied.
static NSDictionary *YTKACETemplateInput(NSDictionary *item, NSString *help, BOOL required) {
    NSMutableDictionary *copy = [item mutableCopy];
    copy[@"help"] = YTKACELocalized(help);
    copy[@"required"] = @(required);
    return copy;
}

static NSDictionary *YTKACEInput(NSString *title, NSString *subtitle, NSString *key, NSString *placeholder) {
    return @{
        @"type": @"input",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"subtitle": YTKACELocalized(subtitle ?: @""),
        @"key": key,
        @"placeholder": YTKACELocalized(placeholder ?: @""),
        @"asset": @"",
        @"symbol": @""
    };
}

static NSDictionary *YTKACEToggleDetail(NSString *title,
                                         NSString *subtitle,
                                         NSString *key) {
    return @{
        @"type": @"toggle",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"subtitle": YTKACELocalized(subtitle ?: @""),
        @"key": key,
        @"asset": @"",
        @"symbol": @""
    };
}

static NSDictionary *YTKACEPickerDetail(NSString *title,
                                        NSString *subtitle,
                                        NSString *key,
                                        NSArray<NSString *> *titles,
                                        NSArray *values,
                                        NSUInteger defaultIndex) {
    return @{
        @"type": @"picker",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"subtitle": YTKACELocalized(subtitle ?: @""),
        @"key": key,
        @"titles": YTKACELocalizedList(titles),
        @"values": values,
        @"default": @(defaultIndex),
        @"asset": @"",
        @"symbol": @""
    };
}

static NSDictionary *YTKACEPicker(NSString *title,
                                   NSString *key,
                                   NSArray<NSString *> *titles,
                                   NSArray *values,
                                   NSUInteger defaultIndex,
                                   NSString *asset,
                                   NSString *symbol) {
    return @{
        @"type": @"picker",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"key": key,
        @"titles": YTKACELocalizedList(titles),
        @"values": values,
        @"default": @(defaultIndex),
        @"asset": asset ?: @"",
        @"symbol": symbol ?: @""
    };
}

static NSString *YTKACEStepperText(NSDictionary *item, double value) {
    NSString *number = [NSString stringWithFormat:@"%.0f", value];
    if ([item[@"unit"] isEqualToString:@"count"]) {
        return [NSString stringWithFormat:@"%@: %@",
                item[@"title"] ?: YTKACELocalized(@"Limit"), number];
    }
    return [NSString stringWithFormat:YTKACELocalized(@"Seconds: %@"), number];
}

static NSDictionary *YTKACEStepper(NSString *title,
                                    NSString *key,
                                    double minimum,
                                    double maximum,
                                    double step,
                                    double fallback) {
    return @{
        @"type": @"stepper",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"key": key,
        @"minimum": @(minimum),
        @"maximum": @(maximum),
        @"step": @(step),
        @"fallback": @(fallback)
    };
}

static NSDictionary *YTKACECountStepper(NSString *title,
                                        NSString *key,
                                        double minimum,
                                        double maximum,
                                        double step,
                                        double fallback) {
    NSMutableDictionary *row =
        [YTKACEStepper(title, key, minimum, maximum, step, fallback) mutableCopy];
    row[@"unit"] = @"count";
    return row;
}

static NSDictionary *YTKACESegmentedStacked(NSString *title,
                                            NSString *key,
                                            NSArray<NSString *> *titles,
                                            NSArray *values,
                                            NSUInteger defaultIndex) {
    return @{
        @"type": @"segmented",
        @"stacked": @YES,
        @"title": YTKACELocalized(title),
        @"en": title,
        @"key": key,
        @"titles": YTKACELocalizedList(titles),
        @"values": values,
        @"default": @(defaultIndex)
    };
}

static NSDictionary *YTKACESlider(NSString *title,
                                   NSString *key,
                                   double minimum,
                                   double maximum,
                                   double step,
                                   double fallback) {
    return @{
        @"type": @"slider",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"key": key,
        @"minimum": @(minimum),
        @"maximum": @(maximum),
        @"step": @(step),
        @"fallback": @(fallback)
    };
}

static const void *YTKACEStepTargetAssociation = &YTKACEStepTargetAssociation;

static NSDictionary *YTKACEStackedSlider(NSString *title,
                                         NSString *key,
                                         double minimum,
                                         double maximum,
                                         double step,
                                         double fallback,
                                         NSString *unit) {
    NSMutableDictionary *row =
        [YTKACESlider(title, key, minimum, maximum, step, fallback) mutableCopy];
    row[@"unit"] = unit ?: @"";
    row[@"stacked"] = @YES;
    return row;
}

static NSDictionary *YTKACEPercentSlider(NSString *title,
                                         NSString *key,
                                         double minimum,
                                         double maximum,
                                         double step,
                                         double fallback) {
    NSMutableDictionary *item =
        [YTKACESlider(title, key, minimum, maximum, step, fallback) mutableCopy];
    item[@"unit"] = @"percent";
    item[@"stacked"] = @YES;
    return item;
}

// A slider whose 0 turns the thing off, said in words rather than as "0".
static NSDictionary *YTKACEOffAtZero(NSDictionary *item) {
    NSMutableDictionary *copy = [item mutableCopy];
    copy[@"zero"] = YTKACELocalized(@"Off");
    return copy;
}

// A row that opens a field for one number. The value is kept as a number, not
// as the typed text, so everything that reads the key sees what it expects.
static NSDictionary *YTKACENumberInput(NSString *title,
                                       NSString *subtitle,
                                       NSString *key,
                                       double minimum,
                                       double maximum,
                                       double step,
                                       NSString *unit) {
    NSMutableDictionary *row = [YTKACEInput(title, subtitle, key, nil) mutableCopy];
    row[@"numeric"] = @YES;
    row[@"minimum"] = @(minimum);
    row[@"maximum"] = @(maximum);
    row[@"step"] = @(step);
    row[@"fallback"] = @(0.0);
    row[@"unit"] = unit ?: @"";
    return row;
}

static UIButton *YTKACEStepControl(BOOL increment,
                                   UISlider *slider,
                                   id target,
                                   SEL action) {
    UIImageSymbolConfiguration *glyph =
        [UIImageSymbolConfiguration configurationWithPointSize:14.0
                                                        weight:UIImageSymbolWeightSemibold];
    UIButton *control = [UIButton buttonWithType:UIButtonTypeSystem];
    control.tag = increment ? 1 : -1;
    control.tintColor = YTKACEAccentColor();
    [control setImage:[UIImage systemImageNamed:increment ? @"plus" : @"minus"
                              withConfiguration:glyph]
             forState:UIControlStateNormal];
    [control.widthAnchor constraintEqualToConstant:30.0].active = YES;
    objc_setAssociatedObject(control, YTKACEStepTargetAssociation, slider,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [control addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return control;
}

static NSString *YTKACETrimmedNumber(double value) {
    NSString *text = [NSString stringWithFormat:@"%.2f", value];
    while ([text containsString:@"."] && [text hasSuffix:@"0"]) {
        text = [text substringToIndex:text.length - 1];
    }
    if ([text hasSuffix:@"."]) text = [text substringToIndex:text.length - 1];
    return text;
}

// "+3", "−6", "0", with the minus sign people are shown (U+2212).
static NSString *YTKACESignedNumber(double value) {
    if (fabs(value) < 0.005) return @"0";
    return [(value > 0.0 ? @"+" : @"−")
        stringByAppendingString:YTKACETrimmedNumber(fabs(value))];
}

static NSString *YTKACESliderValueText(NSDictionary *item, double value) {
    // A row whose lowest value turns the thing off says so instead of "0".
    NSString *zero = item[@"zero"];
    if (zero.length != 0 && fabs(value) < 0.005) {
        return zero;
    }
    NSString *unit = item[@"unit"];
    if ([unit isEqualToString:@"percent"]) {
        return [NSString stringWithFormat:@"%.0f%%", value];
    }
    if ([unit isEqualToString:@"speed"]) {
        return [YTKACETrimmedNumber(value) stringByAppendingString:@"x"];
    }
    // The equalizer's dials and the pitch go below 0, so they keep their sign.
    if ([unit isEqualToString:@"decibels"]) {
        return [NSString stringWithFormat:YTKACELocalized(@"%@ dB"), YTKACESignedNumber(value)];
    }
    if ([unit isEqualToString:@"semitones"]) {
        return [NSString stringWithFormat:YTKACELocalized(@"%@ semitones"), YTKACESignedNumber(value)];
    }
    return [NSString stringWithFormat:YTKACELocalized(@"%@ seconds"),
            [NSString stringWithFormat:@"%.0f", value]];
}

// How a slider, stepper or number field reads its value. "0 means unset" used
// to stand in for the fallback, which no row below 0 could live with.
static double YTKACEStoredRowValue(NSDictionary *item) {
    id stored = YTKACEPreferenceObject(item[@"key"]);
    const double value = [stored respondsToSelector:@selector(doubleValue)]
        ? [stored doubleValue]
        : [item[@"fallback"] doubleValue];
    return MIN([item[@"maximum"] doubleValue], MAX([item[@"minimum"] doubleValue], value));
}

static NSDictionary *YTKACEColor(NSString *title,
                                 NSString *key,
                                 NSString *fallback) {
    return @{
        @"type": @"color",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"key": key,
        @"fallback": fallback
    };
}

static NSDictionary *YTKACEColorDetail(NSString *title, NSString *subtitle, NSString *key, NSString *fallback) {
    NSMutableDictionary *item = [YTKACEColor(title, key, fallback) mutableCopy];
    item[@"subtitle"] = YTKACELocalized(subtitle ?: @"");
    return item;
}

static NSString *YTKACEHexFromColor(UIColor *color) {
    CGFloat red = 0.0, green = 0.0, blue = 0.0, alpha = 0.0;
    if (![color getRed:&red green:&green blue:&blue alpha:&alpha]) return @"#00D400";
    return [NSString stringWithFormat:@"#%02X%02X%02X",
            (int)lround(red * 255.0), (int)lround(green * 255.0),
            (int)lround(blue * 255.0)];
}

static UIColor *YTKACEColorFromHex(NSString *hex) {
    NSString *value = [[hex ?: @"" stringByReplacingOccurrencesOfString:@"#"
                                                                withString:@""] uppercaseString];
    if (value.length != 6) return UIColor.systemGreenColor;
    unsigned int rgb = 0;
    [[NSScanner scannerWithString:value] scanHexInt:&rgb];
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:1.0];
}

static NSDictionary *YTKACEActionDetail(NSString *title,
                                         NSString *subtitle,
                                         YTKACEAction action) {
    return @{
        @"type": @"action",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"subtitle": YTKACELocalized(subtitle ?: @""),
        @"asset": @"",
        @"symbol": @"",
        @"action": [action copy]
    };
}

typedef NSString *_Nonnull (^YTKACEInfoProvider)(void);

// A read-only row: title with a value under it that's worked out each time
// the page shows.
static NSDictionary *YTKACEInfo(NSString *title, YTKACEInfoProvider provider) {
    return @{
        @"type": @"info",
        @"title": YTKACELocalized(title),
        @"en": title,
        @"subtitle": @" ",
        @"asset": @"",
        @"symbol": @"",
        @"provider": [provider copy]
    };
}

static NSString *const YTKACELastBackupDateKey = @"YTKACE.Backup.LastDate";
static NSString *const YTKACELastBackupSizeKey = @"YTKACE.Backup.LastSize";

static UIColor *YTKACESettingsBackground(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return YTKACEInterfaceBackgroundColor(traits);
    }];
}

static UIColor *YTKACESettingsCellBackground(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return YTKACEInterfaceBackgroundColor(traits);
    }];
}

BOOL YTKACEPreferenceNeedsRestart(NSString *key) {
    return [@[
        YTKACEOLEDKey,
        @"YTKACE.Preference.Player.ClassicMiniplayer",
        YTKACEBackgroundImageKey,
        YTKACEBackgroundBackingKey,
        YTKACEFontFamilyKey,
        YTKACEFontScaleKey,
        @"YTKACE.Preference.Appearance.SurfaceColors",
        // The button fill, outline and blur are worked out once at launch.
        @"YTKACE.Preference.Appearance.ButtonColor",
        @"YTKACE.Preference.Appearance.ButtonOpacity",
        @"YTKACE.Preference.Appearance.ButtonOutline",
        @"YTKACE.Preference.Appearance.ButtonOutlineColor",
        @"YTKACE.Preference.Appearance.ButtonOutlineOpacity",
        @"YTKACE.Preference.Appearance.ButtonFrost",
        @"YTKACE.Preference.Appearance.ButtonFrostStrength",
        @"YTKACE.Preference.Appearance.ButtonGradient",
        @"YTKACE.Preference.Appearance.ButtonGradientColor",
        @"YTKACE.Preference.Appearance.ThemeColorEnabled",
        @"YTKACE.Preference.Appearance.ThemeColor",
        @"YTKACE.Preference.Navigation.PremiumLogo",
        @"YTKACE.Preference.Navigation.LogoHidden",
        @"YTKACE.Preference.App.LayoutIdiom",
        @"YTKACE.Preference.App.RTLDisabled",
        @"YTKACE.Preference.Playback.LegacyQualityMenu",
        @"YTKACE.Preference.Navigation.StatusBarHidden",
        @"YTKACE.Preference.Tabs.Glass",
        @"YTKACE.Preference.Tabs.GlassMode",
        @"YTKACE.Preference.Glass.TopBar",
        @"YTKACE.Preference.Glass.Menus",
        @"YTKACE.Preference.Glass.Notices",
        @"YTKACE.Preference.Glass.Player",
        @"YTKACE.Preference.Tabs.Startup",
        @"YTKACE.Preference.Playback.CaptionsAlwaysOn",
        @"YTKACE.Preference.Playback.CaptionsMode",
        @"YTKACE.Preference.Feed.HomeTabsHidden",
        @"YTKACE.Preference.Shorts.LiveHidden",
        @"YTKACE.Preference.Shorts.PostsHidden",
        @"YTKACE.Preference.Language",
        @"YTKACE.Preference.Navigation.NotificationsHidden"
    ] containsObject:key];
}

void YTKACEShowRestartNotice(UIViewController *controller) {
    UIView *host = controller.navigationController.view ?: controller.view;
    UIView *old = [host viewWithTag:0x594B524E];
    [old removeFromSuperview];
    UIView *notice = [UIView new];
    notice.tag = 0x594B524E;
    notice.backgroundColor = [UIColor colorWithWhite:0.72 alpha:0.96];
    notice.layer.cornerRadius = 8.0;
    notice.layer.masksToBounds = YES;
    notice.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *label = [UILabel new];
    label.text = YTKACELocalized(@"Your changes take effect once YouTube restarts.");
    label.textColor = UIColor.labelColor;
    label.font = [UIFont systemFontOfSize:13.0];
    label.numberOfLines = 2;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [notice addSubview:label];
    if (YTKACEApplyGlassBackground(notice, NO)) notice.layer.cornerRadius = 16.0;
    [host addSubview:notice];
    UILayoutGuide *safe = host.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [notice.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8.0],
        [notice.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8.0],
        [notice.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8.0],
        [notice.heightAnchor constraintEqualToConstant:48.0],
        [label.leadingAnchor constraintEqualToAnchor:notice.leadingAnchor constant:14.0],
        [label.trailingAnchor constraintEqualToAnchor:notice.trailingAnchor constant:-14.0],
        [label.centerYAnchor constraintEqualToAnchor:notice.centerYAnchor]
    ]];
    notice.alpha = 0.0;
    [UIView animateWithDuration:0.2 animations:^{ notice.alpha = 1.0; }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.2 animations:^{ notice.alpha = 0.0; }
                         completion:^(__unused BOOL finished) { [notice removeFromSuperview]; }];
    });
}

static void YTKACEStorePickerValue(NSString *key, id value,
                                   __unused NSUInteger index) {
    YTKACESetPreferenceObject(key, value);
}

static UIImage *YTKACEBlankChoiceIcon(void) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(24.0, 24.0), NO, 0.0);
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

void YTKACEPresentSelectionMenu(UIViewController *presenter,
                                UIView *sourceView,
                                NSString *title,
                                NSArray<NSString *> *titles,
                                NSUInteger selectedIndex,
                                YTKACEChoiceHandler handler) {
    (void)title;
    (void)sourceView;
    if (titles.count == 0) {
        return;
    }
    selectedIndex = MIN(selectedIndex, titles.count - 1);
    Class actionClass = NSClassFromString(@"YTActionSheetAction");
    SEL makeAction = NSSelectorFromString(@"actionWithTitle:iconImage:style:handler:");
    id sheet = [actionClass respondsToSelector:makeAction] ? YTKACEMakeSheet(nil, nil) : nil;
    if (sheet != nil) {
        UIImage *check = [[UIImage systemImageNamed:@"checkmark"]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        UIImage *blank = YTKACEBlankChoiceIcon();
        [titles enumerateObjectsUsingBlock:^(NSString *choice, NSUInteger index, BOOL *stop) {
            (void)stop;
            dispatch_block_t selection = ^{
                if (handler != nil) {
                    handler(index);
                }
            };
            id action = ((id (*)(id, SEL, id, id, NSInteger, id))objc_msgSend)(
                actionClass, makeAction, choice,
                index == selectedIndex ? check : blank, 0, selection);
            SEL addAction = NSSelectorFromString(@"addAction:");
            if ([sheet respondsToSelector:addAction]) {
                ((void (*)(id, SEL, id))objc_msgSend)(sheet, addAction, action);
            }
        }];
        YTKACEShowSheet(sheet, presenter);
        return;
    }
    YTKACEShowNotice(YTKACELocalized(@"YouTube menu unavailable"));
}

void YTKACEPresentChoiceMenu(UIViewController *presenter,
                             UIView *sourceView,
                             NSString *title,
                             NSArray<NSString *> *titles,
                             NSArray *values,
                             NSString *key,
                             NSUInteger defaultIndex,
                             YTKACEChoiceHandler handler) {
    id selected = YTKACEPreferenceObject(key);
    NSUInteger selectedIndex = [values indexOfObject:selected];
    if (selectedIndex == NSNotFound) {
        selectedIndex = MIN(defaultIndex, values.count - 1);
    }
    YTKACEPresentSelectionMenu(presenter, sourceView, title, titles, selectedIndex,
        ^(NSUInteger index) {
            YTKACEStorePickerValue(key, values[index], index);
            if (([key isEqualToString:@"YTKACE.Preference.Gestures.BrightnessSide"] ||
                 [key isEqualToString:@"YTKACE.Preference.Gestures.VolumeSide"]) && index < 2) {
                NSString *otherKey = [key isEqualToString:@"YTKACE.Preference.Gestures.BrightnessSide"]
                    ? @"YTKACE.Preference.Gestures.VolumeSide" : @"YTKACE.Preference.Gestures.BrightnessSide";
                id otherValue = YTKACEPreferenceObject(otherKey);
                NSInteger otherSide = otherValue == nil
                    ? ([otherKey isEqualToString:@"YTKACE.Preference.Gestures.BrightnessSide"] ? 1 : 0)
                    : [otherValue integerValue];
                if (otherSide == [values[index] integerValue] || otherSide == 3) {
                    YTKACEStorePickerValue(otherKey, @([values[index] integerValue] == 0),
                                           [values[index] integerValue] == 0 ? 1 : 0);
                }
            }
            if ([key isEqualToString:@"YTKACE.Preference.Gestures.VolumeSide"] &&
                [values[index] integerValue] == 3) {
                YTKACEStorePickerValue(@"YTKACE.Preference.Gestures.BrightnessSide", @2, 2);
            }
            if (handler != nil) handler(index);
        });
}

NSString *YTKACEPickerSummary(NSString *key,
                              NSArray<NSString *> *titles,
                              NSArray *values,
                              NSUInteger defaultIndex) {
    id selected = YTKACEPreferenceObject(key);
    NSUInteger index = [values indexOfObject:selected];
    if (index == NSNotFound || index >= titles.count) {
        index = MIN(defaultIndex, titles.count - 1);
    }
    return titles.count == 0 ? @"" : titles[index];
}

@interface YTKACEPickerController : UITableViewController
- (instancetype)initWithTitle:(NSString *)title
                           key:(NSString *)key
                        titles:(NSArray<NSString *> *)titles
                        values:(NSArray *)values
                  defaultIndex:(NSUInteger)defaultIndex;
@end

@implementation YTKACEPickerController {
    NSString *_preferenceKey;
    NSArray<NSString *> *_titles;
    NSArray *_values;
    NSUInteger _defaultIndex;
}

- (instancetype)initWithTitle:(NSString *)title
                           key:(NSString *)key
                        titles:(NSArray<NSString *> *)titles
                        values:(NSArray *)values
                  defaultIndex:(NSUInteger)defaultIndex {
    self = [super initWithStyle:UITableViewStylePlain];
    if (self != nil) {
        self.title = title;
        _preferenceKey = [key copy];
        _titles = [titles copy];
        _values = [values copy];
        _defaultIndex = defaultIndex;
    }
    return self;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (YTKACEOwnsNavigationController(self.navigationController)) {
        [self.navigationController setNavigationBarHidden:NO animated:NO];
    }
    YTKACEApplyAppearance(self);
    self.tableView.backgroundColor = YTKACESettingsBackground();
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return (NSInteger)_titles.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"YTKACEPickerCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:identifier];
    }
    id selected = YTKACEPreferenceObject(_preferenceKey);
    NSUInteger selectedIndex = [_values indexOfObject:selected];
    if (selectedIndex == NSNotFound) {
        selectedIndex = MIN(_defaultIndex, _values.count - 1);
    }
    cell.textLabel.text = _titles[(NSUInteger)indexPath.row];
    cell.textLabel.font = [UIFont systemFontOfSize:17.0];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.backgroundColor = YTKACESettingsCellBackground();
    cell.accessoryType = (NSUInteger)indexPath.row == selectedIndex
        ? UITableViewCellAccessoryCheckmark
        : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    id value = _values[(NSUInteger)indexPath.row];
    YTKACEStorePickerValue(_preferenceKey, value, (NSUInteger)indexPath.row);
    [tableView reloadData];
}

@end

// What a picker or a typed row holds now, at its right edge.
static UILabel *YTKACERowValueLabel(NSDictionary *item) {
    UILabel *value = [UILabel new];
    CGFloat widest = CGFLOAT_MAX;
    if ([item[@"type"] isEqualToString:@"picker"]) {
        value.text = YTKACEPickerSummary(item[@"key"], item[@"titles"], item[@"values"],
                                         [item[@"default"] unsignedIntegerValue]);
    } else {
        widest = 160.0;
        id stored = YTKACEPreferenceObject(item[@"key"]);
        if ([item[@"numeric"] boolValue]) {
            // A number row shows the amount with its unit, as the sliders do.
            value.text = YTKACESliderValueText(item, YTKACEStoredRowValue(item));
        } else {
            value.text = [stored isKindOfClass:NSString.class] && [stored length] != 0 ? stored : item[@"placeholder"];
        }
    }
    value.font = [UIFont systemFontOfSize:15.0];
    value.textColor = YTKACEAccentColor();
    value.textAlignment = NSTextAlignmentRight;
    value.lineBreakMode = NSLineBreakByTruncatingTail;
    [value sizeToFit];
    if (CGRectGetWidth(value.frame) > widest) {
        value.frame = CGRectMake(0.0, 0.0, widest, CGRectGetHeight(value.frame));
    }
    return value;
}

// Rows whose text takes as many lines as it needs: cut short, what a setting
// is called or does says half of it.
static BOOL YTKACERowGrows(NSDictionary *item) {
    NSString *type = item[@"type"];
    if ([type isEqualToString:@"slider"] || [type isEqualToString:@"info"] ||
        [type isEqualToString:@"text"] || [item[@"stacked"] boolValue]) return NO;
    // Without a line under its title, a picker's value shares the title's.
    return ![type isEqualToString:@"picker"] || [item[@"subtitle"] length] != 0;
}

// How wide what stands at such a row's right edge is.
static CGFloat YTKACERowAccessoryWidth(NSDictionary *item) {
    static CGFloat toggle, stepper;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        toggle = CGRectGetWidth([UISwitch new].bounds);
        stepper = CGRectGetWidth([UIStepper new].bounds);
    });
    NSString *type = item[@"type"];
    if ([type isEqualToString:@"toggle"]) return toggle;
    if ([type isEqualToString:@"stepper"]) return stepper;
    if ([type isEqualToString:@"segmented"]) return MAX(128.0, [item[@"titles"] count] * 68.0);
    if ([type isEqualToString:@"picker"] || [type isEqualToString:@"input"]) {
        return CGRectGetWidth(YTKACERowValueLabel(item).bounds);
    }
    return 28.0;
}

static CGFloat YTKACETextHeight(NSString *text, CGFloat size, CGFloat width) {
    if (text.length == 0) return 0.0;
    return ceil([text boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                   options:NSStringDrawingUsesLineFragmentOrigin
                                attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:size]}
                                   context:nil].size.height);
}

@interface YTKACEOptionsController : UITableViewController
    <UIDocumentPickerDelegate, UIColorPickerViewControllerDelegate>
- (instancetype)initWithTitle:(NSString *)title
                      sections:(NSArray<NSArray<NSDictionary *> *> *)sections
                sectionTitles:(NSArray<NSString *> *)sectionTitles;
- (void)replaceSections:(NSArray<NSArray<NSDictionary *> *> *)sections
          sectionTitles:(NSArray<NSString *> *)sectionTitles;
// The page these rows were built from, so they can be built again.
@property(nonatomic, copy) NSString *definitionPage;
- (void)refreshDefinition;
@end

@implementation YTKACEOptionsController {
    NSArray<NSArray<NSDictionary *> *> *_sections;
    NSArray<NSString *> *_sectionTitles;
    NSInteger _pickerMode;
    NSString *_importCategory;
    NSString *_colorKey;
    NSIndexPath *_colorPath;
    BOOL _colorChanged;
    UIView *_backupOverlay;
    UILabel *_backupOverlayLabel;
    NSURL *_pendingBackupURL;
    BOOL _backupRunning;
    BOOL _restoreRunning;
    YTKACEButtonLayoutView *_layoutView;
    YTKACEActionBarLayoutView *_actionLayoutView;
}

- (instancetype)initWithTitle:(NSString *)title
                      sections:(NSArray<NSArray<NSDictionary *> *> *)sections
                sectionTitles:(NSArray<NSString *> *)sectionTitles {
    // Plain would hold a footer at the bottom of the screen, over the rows it
    // is about, until the whole section is in sight.
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self != nil) {
        self.title = title;
        _sections = [sections copy];
        _sectionTitles = [sectionTitles copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.cellLayoutMarginsFollowReadableWidth = NO;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.rowHeight = 50.0;
    if (@available(iOS 15.0, *)) {
        self.tableView.sectionHeaderTopPadding = 0.0;
    }
    if ([self.definitionPage isEqualToString:@"downloads"]) {
        // The once-a-day check can end while this page is showing.
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshDefinition)
            name:YTKACESyncedPlaylistsDidChangeNotification object:nil];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (YTKACEOwnsNavigationController(self.navigationController)) {
        [self.navigationController setNavigationBarHidden:NO animated:NO];
    }
    YTKACEApplyAppearance(self);
    self.tableView.backgroundColor = YTKACESettingsBackground();
    [self refreshDefinition];
}

// Builds the rows again from the page they came from. Some rows carry the
// value they hold (the pitch picker lists the current pitch), and that value
// can change in the player while this page waits behind it.
- (void)refreshDefinition {
    NSDictionary *definition = self.definitionPage.length != 0
        ? YTKACEDefinitionForPage(self.definitionPage) : nil;
    if (definition != nil) {
        _sections = [definition[@"sections"] copy];
        _sectionTitles = [YTKACELocalizedList(definition[@"headers"]) copy];
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return (NSInteger)_sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    return (NSInteger)_sections[(NSUInteger)section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    if ((NSUInteger)section >= _sectionTitles.count) {
        return nil;
    }
    NSString *title = _sectionTitles[(NSUInteger)section];
    return title.length == 0 ? nil : title;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    id footer = _sections[(NSUInteger)section].lastObject[@"footer"];
    return [footer isKindOfClass:NSString.class] ? footer : nil;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    (void)tableView;
    id footer = _sections[(NSUInteger)section].lastObject[@"footer"];
    // Zero would mean the height a grouped table gives on its own.
    return [footer isKindOfClass:NSString.class] ? UITableViewAutomaticDimension : CGFLOAT_MIN;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    (void)tableView;
    NSString *title = (NSUInteger)section < _sectionTitles.count
        ? _sectionTitles[(NSUInteger)section]
        : @"";
    return title.length == 0 ? 18.0 : 38.0;
}

- (YTKACEButtonLayoutView *)layoutView {
    if (_layoutView != nil) return _layoutView;
    _layoutView = [YTKACEButtonLayoutView new];
    __weak YTKACEOptionsController *weakSelf = self;
    _layoutView.changeHandler = ^{
        YTKACEOptionsController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        // the hidden tray can grow a line, and the button toggles follow along
        UITableView *table = strongSelf.tableView;
        NSMutableArray *paths = [NSMutableArray array];
        for (NSIndexPath *path in table.indexPathsForVisibleRows) {
            if (![strongSelf->_sections[(NSUInteger)path.section][(NSUInteger)path.row][@"type"] isEqualToString:@"layout"]) {
                [paths addObject:path];
            }
        }
        [UIView performWithoutAnimation:^{
            [table reloadRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationNone];
        }];
        [table beginUpdates];
        [table endUpdates];
    };
    _layoutView.heightHandler = ^{
        UITableView *table = weakSelf.tableView;
        [table beginUpdates];
        [table endUpdates];
    };
    return _layoutView;
}

- (YTKACEActionBarLayoutView *)actionLayoutView {
    if (_actionLayoutView != nil) return _actionLayoutView;
    _actionLayoutView = [YTKACEActionBarLayoutView new];
    __weak YTKACEOptionsController *weakSelf = self;
    // the Remove toggles below follow along
    _actionLayoutView.changeHandler = ^{
        YTKACEOptionsController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        UITableView *table = strongSelf.tableView;
        NSMutableArray *paths = [NSMutableArray array];
        for (NSIndexPath *path in table.indexPathsForVisibleRows) {
            if (![strongSelf->_sections[(NSUInteger)path.section][(NSUInteger)path.row][@"type"] isEqualToString:@"actionlayout"]) {
                [paths addObject:path];
            }
        }
        [UIView performWithoutAnimation:^{
            [table reloadRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationNone];
        }];
        [table beginUpdates];
        [table endUpdates];
    };
    _actionLayoutView.heightHandler = ^{
        UITableView *table = weakSelf.tableView;
        [UIView performWithoutAnimation:^{
            [table beginUpdates];
            [table endUpdates];
        }];
    };
    return _actionLayoutView;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = _sections[(NSUInteger)indexPath.section][(NSUInteger)indexPath.row];
    NSString *type = item[@"type"];
    if ([type isEqualToString:@"layout"]) {
        return [[self layoutView] heightForWidth:CGRectGetWidth(tableView.bounds)];
    }
    if ([type isEqualToString:@"actionlayout"]) {
        return [[self actionLayoutView] heightForWidth:CGRectGetWidth(tableView.bounds)];
    }
    if ([type isEqualToString:@"text"]) {
        return 92.0;
    }
    if ([type isEqualToString:@"slider"]) {
        return [item[@"stacked"] boolValue] ? 78.0 : 58.0;
    }
    if ([type isEqualToString:@"segmented"] && [item[@"stacked"] boolValue]) {
        return 74.0;
    }
    const CGFloat least = [item[@"subtitle"] length] == 0 ? 40.0 : 56.0;
    if (!YTKACERowGrows(item)) return least;
    // A little less than there is beside the switch or the value: a line
    // counted too many is some space, a line too few is text cut off.
    const UIEdgeInsets margins = tableView.layoutMargins;
    const CGFloat width = CGRectGetWidth(tableView.bounds) - margins.left - margins.right -
        YTKACERowAccessoryWidth(item) - 16.0;
    if (width < 60.0) return least;
    NSString *title = [type isEqualToString:@"stepper"]
        ? YTKACEStepperText(item, [item[@"maximum"] doubleValue]) : item[@"title"];
    const CGFloat text = YTKACETextHeight(title, 17.0, width) +
        YTKACETextHeight(item[@"subtitle"], 12.0, width);
    // One line, and two under it, fit a row as it always was.
    return text <= least - 6.0 ? least : text + 18.0;
}

- (void)tableView:(UITableView *)tableView
willDisplayHeaderView:(UIView *)view
        forSection:(NSInteger)section {
    if ([view isKindOfClass:UITableViewHeaderFooterView.class]) {
        UITableViewHeaderFooterView *header = (UITableViewHeaderFooterView *)view;
        // A grouped table puts it in capitals, YouTube's name included.
        header.textLabel.text = [self tableView:tableView titleForHeaderInSection:section];
        header.textLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
        header.textLabel.textColor = UIColor.secondaryLabelColor;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = _sections[(NSUInteger)indexPath.section][(NSUInteger)indexPath.row];
    NSString *type = item[@"type"];
    if ([type isEqualToString:@"layout"]) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"YTKACELayout"];
        if (cell == nil) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"YTKACELayout"];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
        cell.backgroundColor = YTKACESettingsCellBackground();
        YTKACEButtonLayoutView *view = [self layoutView];
        view.frame = cell.contentView.bounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.contentView addSubview:view];
        return cell;
    }
    if ([type isEqualToString:@"actionlayout"]) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"YTKACEActionLayout"];
        if (cell == nil) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"YTKACEActionLayout"];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
        cell.backgroundColor = YTKACESettingsCellBackground();
        YTKACEActionBarLayoutView *view = [self actionLayoutView];
        view.frame = cell.contentView.bounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.contentView addSubview:view];
        return cell;
    }
    UITableViewCellStyle style;
    if ([type isEqualToString:@"picker"]) {
        style = [item[@"subtitle"] length] == 0
            ? UITableViewCellStyleValue1
            : UITableViewCellStyleSubtitle;
    } else {
        style = [item[@"subtitle"] length] == 0
            ? UITableViewCellStyleDefault
            : UITableViewCellStyleSubtitle;
    }
    NSString *identifier = [NSString stringWithFormat:@"YTKACEOption-%ld", (long)style];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:style reuseIdentifier:identifier];
    }

    [[cell.contentView viewWithTag:8801] removeFromSuperview];
    [[cell.contentView viewWithTag:8802] removeFromSuperview];
    [[cell.contentView viewWithTag:4271] removeFromSuperview];

    cell.textLabel.text = item[@"title"];
    cell.detailTextLabel.text = item[@"subtitle"];
    cell.textLabel.font = [UIFont systemFontOfSize:17.0];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12.0];
    cell.textLabel.numberOfLines = YTKACERowGrows(item) ? 0 : 1;
    cell.detailTextLabel.numberOfLines = YTKACERowGrows(item) ? 0 : 2;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.backgroundColor = YTKACESettingsCellBackground();
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.imageView.image = nil;

    if ([type isEqualToString:@"toggle"]) {
        UISwitch *toggle = [UISwitch new];
        toggle.transform = CGAffineTransformMakeScale(0.95, 0.95);
        toggle.onTintColor = YTKACEAccentColor();
        id stored = YTKACEPreferenceObject(item[@"key"]);
        toggle.on = [stored respondsToSelector:@selector(boolValue)] && [stored boolValue];
        objc_setAssociatedObject(toggle,
                                 YTKACEItemAssociation,
                                 item,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [toggle addTarget:self
                   action:@selector(toggleChanged:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([type isEqualToString:@"segmented"]) {
        UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:item[@"titles"]];
        id selected = YTKACEPreferenceObject(item[@"key"]);
        NSUInteger selectedIndex = [item[@"values"] indexOfObject:selected];
        control.selectedSegmentIndex = selectedIndex == NSNotFound
            ? [item[@"default"] unsignedIntegerValue]
            : selectedIndex;
        objc_setAssociatedObject(control,
                                 YTKACEItemAssociation,
                                 item,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [control addTarget:self
                    action:@selector(segmentChanged:)
          forControlEvents:UIControlEventValueChanged];
        if ([item[@"stacked"] boolValue]) {
            UILabel *caption = [UILabel new];
            caption.tag = 8802;
            caption.text = item[@"title"];
            caption.font = [UIFont systemFontOfSize:16.0];
            caption.textColor = UIColor.labelColor;
            caption.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:caption];
            control.tag = 8801;
            control.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:control];
            UILayoutGuide *guide = cell.contentView.layoutMarginsGuide;
            [NSLayoutConstraint activateConstraints:@[
                [caption.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor],
                [caption.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
                [caption.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor
                                                  constant:8.0],
                [control.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor],
                [control.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
                [control.topAnchor constraintEqualToAnchor:caption.bottomAnchor
                                                  constant:8.0],
                [control.heightAnchor constraintEqualToConstant:30.0]
            ]];
            cell.textLabel.text = nil;
            cell.accessoryView = nil;
        } else {
            CGFloat width = MAX(128.0, [item[@"titles"] count] * 68.0);
            control.frame = CGRectMake(0.0, 0.0, width, 30.0);
            cell.accessoryView = control;
        }
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([type isEqualToString:@"stepper"]) {
        const double value = YTKACEStoredRowValue(item);
        cell.textLabel.text = YTKACEStepperText(item, value);
        UIStepper *stepper = [UIStepper new];
        stepper.tintColor = YTKACEAccentColor();
        stepper.minimumValue = [item[@"minimum"] doubleValue];
        stepper.maximumValue = [item[@"maximum"] doubleValue];
        stepper.stepValue = [item[@"step"] doubleValue];
        stepper.value = value;
        objc_setAssociatedObject(stepper,
                                 YTKACEItemAssociation,
                                 item,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(stepper,
                                 YTKACEValueLabelAssociation,
                                 cell,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [stepper addTarget:self
                    action:@selector(stepperChanged:)
          forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = stepper;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([type isEqualToString:@"slider"] && [item[@"stacked"] boolValue]) {
        const double value = YTKACEStoredRowValue(item);

        UILabel *caption = [UILabel new];
        caption.text = item[@"title"];
        caption.font = [UIFont systemFontOfSize:16.0];
        caption.textColor = UIColor.labelColor;

        UILabel *readout = [UILabel new];
        readout.font = [UIFont monospacedDigitSystemFontOfSize:15.0
                                                        weight:UIFontWeightSemibold];
        readout.textColor = YTKACEAccentColor();
        readout.textAlignment = NSTextAlignmentRight;
        readout.text = YTKACESliderValueText(item, value);
        [readout setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                 forAxis:UILayoutConstraintAxisHorizontal];

        UISlider *slider = [UISlider new];
        slider.minimumTrackTintColor = YTKACEAccentColor();
        slider.minimumValue = [item[@"minimum"] floatValue];
        slider.maximumValue = [item[@"maximum"] floatValue];
        slider.value = (float)value;
        objc_setAssociatedObject(slider, YTKACEItemAssociation, item,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(slider, YTKACEValueLabelAssociation, readout,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [slider addTarget:self
                   action:@selector(sliderChanged:)
         forControlEvents:UIControlEventValueChanged];
        [slider addTarget:self
                   action:@selector(sliderReleased:)
         forControlEvents:YTKACESliderReleaseEvents];

        UIStackView *heading = [[UIStackView alloc] initWithArrangedSubviews:@[caption, readout]];
        heading.axis = UILayoutConstraintAxisHorizontal;
        heading.spacing = 8.0;

        UIStackView *track = [[UIStackView alloc] initWithArrangedSubviews:@[
            YTKACEStepControl(NO, slider, self, @selector(sliderStepped:)),
            slider,
            YTKACEStepControl(YES, slider, self, @selector(sliderStepped:))
        ]];
        track.axis = UILayoutConstraintAxisHorizontal;
        track.alignment = UIStackViewAlignmentCenter;
        track.spacing = 10.0;

        UIStackView *container = [[UIStackView alloc] initWithArrangedSubviews:@[heading, track]];
        container.tag = 4271;
        container.axis = UILayoutConstraintAxisVertical;
        container.spacing = 6.0;
        container.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:container];

        UILayoutGuide *guide = cell.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [container.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor],
            [container.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
            [container.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor
                                                constant:8.0],
            [container.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor
                                                   constant:-8.0]
        ]];
        cell.textLabel.text = nil;
        cell.accessoryView = nil;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([type isEqualToString:@"slider"]) {
        const double value = YTKACEStoredRowValue(item);
        UIView *accessory = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 158.0, 46.0)];
        UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0.0, 0.0, 158.0, 30.0)];
        slider.minimumTrackTintColor = YTKACEAccentColor();
        slider.minimumValue = [item[@"minimum"] floatValue];
        slider.maximumValue = [item[@"maximum"] floatValue];
        slider.value = (float)value;
        UILabel *valueLabel = [[UILabel alloc] initWithFrame:CGRectMake(0.0, 28.0, 158.0, 14.0)];
        valueLabel.font = [UIFont systemFontOfSize:10.0];
        valueLabel.textColor = UIColor.tertiaryLabelColor;
        valueLabel.textAlignment = NSTextAlignmentRight;
        valueLabel.text = YTKACESliderValueText(item, value);
        objc_setAssociatedObject(slider, YTKACEItemAssociation, item, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(slider, YTKACEValueLabelAssociation, valueLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
        [slider addTarget:self action:@selector(sliderReleased:) forControlEvents:YTKACESliderReleaseEvents];
        [accessory addSubview:slider];
        [accessory addSubview:valueLabel];
        cell.accessoryView = accessory;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([type isEqualToString:@"picker"]) {
        if ([item[@"subtitle"] length] == 0) {
            cell.detailTextLabel.text = YTKACERowValueLabel(item).text;
            cell.detailTextLabel.textColor = YTKACEAccentColor();
        } else {
            cell.accessoryView = YTKACERowValueLabel(item);
        }
        cell.accessoryType = UITableViewCellAccessoryNone;
    } else if ([type isEqualToString:@"input"]) {
        cell.accessoryView = YTKACERowValueLabel(item);
        cell.accessoryType = UITableViewCellAccessoryNone;
    } else if ([type isEqualToString:@"color"]) {
        NSString *stored = YTKACEPreferenceObject(item[@"key"]);
        UIColor *color = YTKACEColorFromHex(
            [stored isKindOfClass:NSString.class] ? stored : item[@"fallback"]);
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 28.0, 28.0)];
        dot.backgroundColor = color;
        dot.layer.cornerRadius = 14.0;
        dot.layer.borderWidth = 2.0;
        dot.layer.borderColor = UIColor.secondaryLabelColor.CGColor;
        cell.accessoryView = dot;
    } else if ([type isEqualToString:@"info"]) {
        YTKACEInfoProvider provider = item[@"provider"];
        cell.detailTextLabel.text = provider != nil ? provider() : @"";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([type isEqualToString:@"text"]) {
        cell.textLabel.font = [UIFont systemFontOfSize:10.0];
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.textLabel.numberOfLines = 0;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)segmentChanged:(UISegmentedControl *)sender {
    NSDictionary *item = objc_getAssociatedObject(sender, YTKACEItemAssociation);
    NSArray *values = item[@"values"];
    if ((NSUInteger)sender.selectedSegmentIndex < values.count) {
        YTKACESetPreferenceObject(item[@"key"], values[(NSUInteger)sender.selectedSegmentIndex]);
        if (YTKACEPreferenceNeedsRestart(item[@"key"])) {
            YTKACEShowRestartNotice(self);
        }
    }
}

- (void)toggleChanged:(UISwitch *)sender {
    NSDictionary *item = objc_getAssociatedObject(sender, YTKACEItemAssociation);
    NSString *key = item[@"key"];
    YTKACESetPreference(key, sender.isOn);
    if ([key isEqualToString:YTKACEOLEDKey]) {
        YTKACEApplyAppearance(self);
        self.tableView.backgroundColor = YTKACESettingsBackground();
        [self.tableView reloadData];
    }
    if (YTKACEPreferenceNeedsRestart(key)) {
        YTKACEShowRestartNotice(self);
    }
}

- (void)stepperChanged:(UIStepper *)sender {
    NSDictionary *item = objc_getAssociatedObject(sender, YTKACEItemAssociation);
    UITableViewCell *cell = objc_getAssociatedObject(sender, YTKACEValueLabelAssociation);
    YTKACESetPreferenceObject(item[@"key"], @(sender.value));
    cell.textLabel.text = YTKACEStepperText(item, sender.value);
    if (YTKACEPreferenceNeedsRestart(item[@"key"])) {
        YTKACEShowRestartNotice(self);
    }
}

- (void)sliderStepped:(UIButton *)sender {
    UISlider *slider = objc_getAssociatedObject(sender, YTKACEStepTargetAssociation);
    NSDictionary *item = objc_getAssociatedObject(slider, YTKACEItemAssociation);
    if (slider == nil || item == nil) return;
    const double step = MAX(0.01, [item[@"step"] doubleValue]);
    const double lower = [item[@"minimum"] doubleValue];
    const double upper = [item[@"maximum"] doubleValue];
    double shifted = slider.value + step * (double)sender.tag;
    shifted = MIN(upper, MAX(lower, shifted));
    slider.value = (float)shifted;
    [self sliderChanged:slider];
    [self sliderReleased:slider];
}

- (void)sliderChanged:(UISlider *)sender {
    NSDictionary *item = objc_getAssociatedObject(sender, YTKACEItemAssociation);
    UILabel *label = objc_getAssociatedObject(sender, YTKACEValueLabelAssociation);
    double step = MAX(0.01, [item[@"step"] doubleValue]);
    double value = round(round(sender.value / step) * step * 100.0) / 100.0;
    if (fabs([YTKACEPreferenceObject(item[@"key"]) doubleValue] - value) >= 0.005) {
        objc_setAssociatedObject(sender, YTKACESliderMovedAssociation, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    YTKACESetPreferenceObject(item[@"key"], @(value));
    label.text = YTKACESliderValueText(item, value);
}

- (void)sliderReleased:(UISlider *)sender {
    if (objc_getAssociatedObject(sender, YTKACESliderMovedAssociation) == nil) return;
    objc_setAssociatedObject(sender, YTKACESliderMovedAssociation, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSDictionary *item = objc_getAssociatedObject(sender, YTKACEItemAssociation);
    if (YTKACEPreferenceNeedsRestart(item[@"key"])) {
        YTKACEShowRestartNotice(self);
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *item = _sections[(NSUInteger)indexPath.section][(NSUInteger)indexPath.row];
    NSString *type = item[@"type"];
    UIViewController *controller = nil;
    if ([type isEqualToString:@"controller"]) {
        YTKACEControllerBuilder builder = item[@"builder"];
        controller = builder();
    } else if ([type isEqualToString:@"picker"] && [item[@"key"] isEqualToString:YTKACEFontFamilyKey]) {
        __weak __typeof__(self) weakSelf = self;
        controller = YTKACEMakeFontChoiceController(item[@"title"], item[@"titles"], item[@"values"], ^{
            [weakSelf.tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
            if (weakSelf != nil) YTKACEShowRestartNotice(weakSelf);
        });
    } else if ([type isEqualToString:@"picker"]) {
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        YTKACEPresentChoiceMenu(self, cell, item[@"title"], item[@"titles"],
            item[@"values"], item[@"key"],
            [item[@"default"] unsignedIntegerValue], ^(__unused NSUInteger index) {
                // Rows hold one another's values (the two gesture sides, the
                // pitch picker and its number field), so the page is built
                // again rather than one row redrawn.
                [self refreshDefinition];
                if (YTKACEPreferenceNeedsRestart(item[@"key"])) {
                    YTKACEShowRestartNotice(self);
                }
            });
    } else if ([type isEqualToString:@"action"]) {
        YTKACEAction action = item[@"action"];
        action(self);
    } else if ([type isEqualToString:@"input"]) {
        const BOOL numeric = [item[@"numeric"] boolValue];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:item[@"title"]
                                                                       message:item[@"help"] ?: item[@"subtitle"]
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            id stored = YTKACEPreferenceObject(item[@"key"]);
            if (numeric) {
                // Plain digits with a keyboard that has "-" and "."; the shown
                // minus sign (U+2212) isn't on it, and is read back below.
                field.text = [stored respondsToSelector:@selector(doubleValue)]
                    ? YTKACETrimmedNumber([stored doubleValue]) : @"";
                field.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
            } else {
                field.text = [stored isKindOfClass:NSString.class] ? stored : @"";
            }
            field.placeholder = item[@"placeholder"];
            field.autocorrectionType = UITextAutocorrectionTypeNo;
            field.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];
        [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                                  style:UIAlertActionStyleCancel handler:nil]];
        __weak UIAlertController *weakAlert = alert;
        [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Save") style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            NSString *text = [weakAlert.textFields.firstObject.text
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (numeric) {
                // -doubleValue reads neither the minus sign people are shown
                // (U+2212) nor the comma that marks the decimal in most of the
                // languages here, so both become what it does read.
                NSString *digits = [[text ?: @"" stringByReplacingOccurrencesOfString:@"−"
                                                                           withString:@"-"]
                    stringByReplacingOccurrencesOfString:@"," withString:@"."];
                const double step = MAX(0.01, [item[@"step"] doubleValue]);
                double entered = round(digits.doubleValue / step) * step;
                entered = round(entered * 1000.0) / 1000.0;
                entered = MIN([item[@"maximum"] doubleValue],
                              MAX([item[@"minimum"] doubleValue], entered));
                // The pitch is kept in the steps the sound uses, so this row,
                // the picker above it and the player all agree.
                if ([item[@"key"] isEqualToString:YTKACEPitchSemitonesKey]) {
                    entered = YTKACEClampPitch(entered);
                }
                YTKACESetPreferenceObject(item[@"key"], @(entered));
                // A picker on the same page can hold the same key, and it
                // lists the current value among its choices.
                [self refreshDefinition];
                return;
            }
            YTKACESetPreferenceObject(item[@"key"],
                text.length == 0 && [item[@"required"] boolValue] ? nil : text ?: @"");
            [self.tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else if ([type isEqualToString:@"color"]) {
        NSString *stored = YTKACEPreferenceObject(item[@"key"]);
        UIColorPickerViewController *picker = [UIColorPickerViewController new];
        picker.title = item[@"title"];
        picker.supportsAlpha = NO;
        picker.selectedColor = YTKACEColorFromHex(
            [stored isKindOfClass:NSString.class] ? stored : item[@"fallback"]);
        picker.delegate = self;
        _colorKey = [item[@"key"] copy];
        _colorPath = indexPath;
        _colorChanged = NO;
        [self presentViewController:picker animated:YES completion:nil];
    }
    if (controller != nil) {
        [self.navigationController pushViewController:controller animated:YES];
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    if (_pickerMode == 3) {
        if (_pendingBackupURL != nil) {
            NSNumber *size = nil;
            [_pendingBackupURL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            [defaults setObject:NSDate.date forKey:YTKACELastBackupDateKey];
            [defaults setObject:size ?: @0 forKey:YTKACELastBackupSizeKey];
            [NSFileManager.defaultManager removeItemAtURL:_pendingBackupURL error:nil];
            [self.tableView reloadData];
        }
        _pendingBackupURL = nil;
        _pickerMode = 0;
        return;
    }
    if (urls.count == 0) return;
    NSMutableArray<NSURL *> *scoped = [NSMutableArray array];
    for (NSURL *URL in urls) {
        if ([URL startAccessingSecurityScopedResource]) [scoped addObject:URL];
    }
    if (_pickerMode == 1) {
        _restoreRunning = YES;
        [self setBackupProgressVisible:YES message:YTKACELocalized(@"Restoring Backup...")];
        [YTKACEBackupManager restoreBackupFromURL:urls.firstObject
            completion:^(NSError *error) {
                for (NSURL *URL in scoped) [URL stopAccessingSecurityScopedResource];
                self->_restoreRunning = NO;
                [self setBackupProgressVisible:NO message:nil];
                [self showResult:error == nil ? YTKACELocalized(@"Backup Restored") : YTKACELocalized(@"Restore Failed")
                          message:error.localizedDescription];
            }];
        _pickerMode = 0;
        return;
    }
    NSString *category = _importCategory ?: YTKACELocalized(@"Video");
    [YTKACEMediaImporter importURLs:urls category:category
        completion:^(NSUInteger count, NSError *error) {
            for (NSURL *URL in scoped) [URL stopAccessingSecurityScopedResource];
            NSString *message = error.localizedDescription ?: [NSString
                stringWithFormat:YTKACELocalized(@"%lu items added to %@."),
                (unsigned long)count, category];
            [self showResult:error == nil ? YTKACELocalized(@"Import Complete") : YTKACELocalized(@"Import Failed")
                      message:message];
        }];
}

// Keeps the picked color, noting when it's not the one that was there.
- (void)storePickedColor:(UIColor *)color {
    NSString *hex = YTKACEHexFromColor(color);
    id stored = YTKACEPreferenceObject(_colorKey);
    if (![stored isKindOfClass:NSString.class] ||
        [(NSString *)stored caseInsensitiveCompare:hex] != NSOrderedSame) {
        _colorChanged = YES;
    }
    YTKACESetPreferenceObject(_colorKey, hex);
    if (_colorPath != nil) {
        [self.tableView reloadRowsAtIndexPaths:@[_colorPath]
                              withRowAnimation:UITableViewRowAnimationNone];
    }
}

- (void)colorPickerViewController:(UIColorPickerViewController *)viewController
                   didSelectColor:(UIColor *)color
                     continuously:(BOOL)continuously {
    (void)viewController;
    (void)continuously;
    if (_colorKey.length == 0 || color == nil) return;
    [self storePickedColor:color];
}

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)viewController {
    if (_colorKey.length != 0) {
        [self storePickedColor:viewController.selectedColor];
        // The picker covered the page until now, so it's said here, once.
        if (_colorChanged && YTKACEPreferenceNeedsRestart(_colorKey)) {
            YTKACEShowRestartNotice(self);
        }
    }
    _colorKey = nil;
    _colorPath = nil;
    _colorChanged = NO;
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    NSInteger mode = _pickerMode;
    _pickerMode = 0;
    if (mode == 3) {
        if (_pendingBackupURL != nil) {
            [NSFileManager.defaultManager removeItemAtURL:_pendingBackupURL error:nil];
        }
        _pendingBackupURL = nil;
        NSString *message = YTKACELocalized(@"The backup was not saved to the Files app.");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                if (!YTKACEShowYouTubeDialog(YTKACELocalized(@"Backup Not Saved"), message)) {
                    YTKACEShowNotice(YTKACELocalized(@"Warning: Backup was not saved to Files app."));
                }
            });
    }
}

- (void)setBackupProgressVisible:(BOOL)visible message:(NSString *)message {
    if (!visible) {
        UIView *overlay = _backupOverlay;
        _backupOverlay = nil;
        _backupOverlayLabel = nil;
        [UIView animateWithDuration:0.18 animations:^{
            overlay.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            [overlay removeFromSuperview];
        }];
        return;
    }
    if (_backupOverlay != nil) {
        _backupOverlayLabel.text = message.length == 0 ? YTKACELocalized(@"Please Wait...") : message;
        return;
    }
    UIView *host = self.navigationController.view ?: self.view;
    UIView *overlay = [UIView new];
    overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.18];
    overlay.translatesAutoresizingMaskIntoConstraints = NO;
    overlay.alpha = 0.0;

    UIView *card = [UIView new];
    card.backgroundColor = YTKACEInterfaceSurfaceColor(self.traitCollection);
    card.layer.cornerRadius = 12.0;
    card.layer.masksToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = UIColor.labelColor;
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [spinner startAnimating];

    UILabel *label = [UILabel new];
    label.text = message.length == 0 ? YTKACELocalized(@"Please Wait...") : message;
    label.textColor = UIColor.labelColor;
    label.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    label.textAlignment = NSTextAlignmentCenter;
    label.translatesAutoresizingMaskIntoConstraints = NO;

    [card addSubview:spinner];
    [card addSubview:label];
    [overlay addSubview:card];
    [host addSubview:overlay];
    [NSLayoutConstraint activateConstraints:@[
        [overlay.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [overlay.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [overlay.topAnchor constraintEqualToAnchor:host.topAnchor],
        [overlay.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:190.0],
        [card.heightAnchor constraintEqualToConstant:94.0],
        [spinner.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [spinner.topAnchor constraintEqualToAnchor:card.topAnchor constant:17.0],
        [label.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12.0],
        [label.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12.0],
        [label.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-17.0]
    ]];
    _backupOverlay = overlay;
    _backupOverlayLabel = label;
    [UIView animateWithDuration:0.18 animations:^{ overlay.alpha = 1.0; }];
}

- (void)performBackupIncludingDownloads:(BOOL)includeDownloads {
    if (_backupRunning) return;
    _backupRunning = YES;
    [self setBackupProgressVisible:YES message:YTKACELocalized(@"Preparing Backup...")];
    __weak YTKACEOptionsController *weakSelf = self;
    [YTKACEBackupManager createBackupIncludingDownloads:includeDownloads completion:^(NSURL *URL, NSError *error) {
        YTKACEOptionsController *controller = weakSelf;
        if (controller == nil) return;
        controller->_backupRunning = NO;
        [controller setBackupProgressVisible:NO message:nil];
        if (URL == nil || error != nil) {
            NSString *message = error.localizedDescription ?: YTKACELocalized(@"The backup could not be created.");
            if (!YTKACEShowYouTubeDialog(YTKACELocalized(@"Backup Failed"), message)) {
                [controller showResult:YTKACELocalized(@"Backup Failed") message:message];
            }
            return;
        }
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
            initForExportingURLs:@[URL] asCopy:YES];
        controller->_pickerMode = 3;
        controller->_pendingBackupURL = URL;
        picker.delegate = controller;
        [controller presentViewController:picker animated:YES completion:nil];
    }];
}

- (void)beginBackup {
    if (_backupRunning) return;
    __weak YTKACEOptionsController *weakSelf = self;
    YTKACEPresentChoiceMenu(self, self.view, YTKACELocalized(@"Create Backup"),
        @[YTKACELocalized(@"Settings only: no downloaded videos"),
          YTKACELocalized(@"Everything: settings and downloaded videos")],
        @[@"Settings", @"Everything"],
        @"YTKACEBackupType", 0, ^(NSUInteger index) {
            dispatch_async(dispatch_get_main_queue(), ^{
                // Settings first: a backup with the videos in it runs to
                // gigabytes, and the picture and fonts come either way.
                [weakSelf performBackupIncludingDownloads:index == 1];
            });
        });
}

- (void)beginRestore {
    if (_restoreRunning) return;
    _pickerMode = 1;
    UTType *zip = [UTType typeWithFilenameExtension:@"zip"] ?: UTTypeData;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[zip] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)beginImportForCategory:(NSString *)category {
    _pickerMode = 2;
    _importCategory = [category copy];
    NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObjects:
        UTTypeMovie, UTTypeAudio, UTTypeImage, nil];
    UTType *srt = [UTType typeWithFilenameExtension:@"srt"];
    UTType *vtt = [UTType typeWithFilenameExtension:@"vtt"];
    if (srt != nil) [types addObject:srt];
    if (vtt != nil) [types addObject:vtt];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)chooseImportCategory {
    YTKACEPresentChoiceMenu(self, self.view, YTKACELocalized(@"Import Media"),
        @[YTKACELocalized(@"Video"), YTKACELocalized(@"Audio"), YTKACELocalized(@"Shorts")],
        @[@"Video", @"Audio", @"Shorts"],
        @"YTKACEImportMediaType", 0, ^(NSUInteger index) {
            NSArray *categories = @[@"Video", @"Audio", @"Shorts"];
            [self beginImportForCategory:categories[index]];
        });
}

- (void)showResult:(NSString *)title message:(NSString *)message {
    NSString *notice = message.length != 0
        ? [NSString stringWithFormat:@"%@\n%@", title, message] : title;
    YTKACEShowNotice(notice);
}

- (void)replaceSections:(NSArray<NSArray<NSDictionary *> *> *)sections
          sectionTitles:(NSArray<NSString *> *)sectionTitles {
    _sections = [sections copy];
    _sectionTitles = [sectionTitles copy];
    [self.tableView reloadData];
}

@end

UIViewController *YTKACEMakeSettingsResultsController(
        NSArray<NSArray<NSDictionary *> *> *sections,
        NSArray<NSString *> *sectionTitles) {
    return [[YTKACEOptionsController alloc] initWithTitle:@""
                                                 sections:sections
                                            sectionTitles:sectionTitles];
}

void YTKACEUpdateSettingsResultsController(UIViewController *controller,
        NSArray<NSArray<NSDictionary *> *> *sections,
        NSArray<NSString *> *sectionTitles) {
    if (![controller isKindOfClass:YTKACEOptionsController.class]) return;
    [(YTKACEOptionsController *)controller replaceSections:sections
                                            sectionTitles:sectionTitles];
}

static YTKACEOptionsController *YTKACEPage(NSString *title,
                                           NSArray *sections,
                                           NSArray *sectionTitles) {
    return [[YTKACEOptionsController alloc] initWithTitle:YTKACELocalized(title)
                                                 sections:sections
                                           sectionTitles:YTKACELocalizedList(sectionTitles)];
}

static NSArray<NSString *> *YTKACEQualityTitles(void) {
    return @[YTKACELocalized(@"Auto"), @"2160p60", @"2160p", @"1440p60", @"1440p", @"1080p60",
             @"1080p", @"720p60", @"720p", @"480p", @"360p", @"240p", @"144p"];
}

static NSArray *YTKACEQualityValues(void) {
    return @[@0, @1, @2, @3, @4, @5, @6, @7, @8, @9, @10, @11, @12];
}

static NSArray *YTKACEFilterDeviceRows(NSArray *sections) {
    NSMutableSet<NSString *> *hiddenKeys = [NSMutableSet set];
    if (!DUOIsDuo()) {
        [hiddenKeys addObjectsFromArray:@[
            @"YTKACE.Preference.Tabs.DuoNativeBar",
            @"YTKACE.Preference.Player.DuoDeskSplit",
            @"YTKACE.Preference.Player.DuoStatusBarHidden",
            @"YTKACE.Preference.Player.AutoFullscreenDuoOpenOnly"
        ]];
    }
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone) {
        [hiddenKeys addObject:YTKACEFullscreenOrientationKey];
        [hiddenKeys addObject:@"YTKACE.Preference.Player.NotchSafeVideo"];
    }
    if (hiddenKeys.count == 0) return sections;
    NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:sections.count];
    for (id section in sections) {
        if (![section isKindOfClass:NSArray.class]) {
            [filtered addObject:section];
            continue;
        }
        NSMutableArray *rows = [NSMutableArray array];
        for (id row in (NSArray *)section) {
            if ([row isKindOfClass:NSDictionary.class] &&
                [hiddenKeys containsObject:((NSDictionary *)row)[@"key"] ?: @""]) {
                continue;
            }
            [rows addObject:row];
        }
        [filtered addObject:rows];
    }
    return filtered;
}

static NSDictionary *YTKACEPageDefinition(NSString *pageID,
                                          NSString *title,
                                          NSArray *sections,
                                          NSArray *headers) {
    sections = YTKACEFilterDeviceRows(sections);
    return @{
        @"id": pageID,
        @"title": title,
        @"sections": sections,
        @"headers": headers
    };
}

static YTKACEOptionsController *YTKACEPageFromDefinition(NSDictionary *definition) {
    YTKACEOptionsController *page = YTKACEPage(definition[@"title"],
                                               definition[@"sections"],
                                               definition[@"headers"]);
    // Showing the page again builds these rows again, from the same page.
    page.definitionPage = definition[@"id"];
    return page;
}

void YTKACEStartupDestinations(NSArray<NSString *> * _Nullable * _Nullable outTitles,
                               NSArray<NSString *> * _Nullable * _Nullable outValues) {
    NSArray<NSArray<NSString *> *> *destinations = @[
        @[@"", YTKACELocalized(@"Default"), @""],
        @[@"home", YTKACELocalized(@"Home"), @"YTKACE.Preference.Tabs.Hidden.Home"],
        @[@"explore", YTKACELocalized(@"Explore"), @""],
        @[@"subscriptions", YTKACELocalized(@"Subscriptions"), @"YTKACE.Preference.Tabs.Hidden.Subscriptions"],
        @[@"shorts", YTKACELocalized(@"Shorts"), @"YTKACE.Preference.Tabs.Hidden.Shorts"],
        @[@"library", YTKACELocalized(@"You"), @"YTKACE.Preference.Tabs.Hidden.Library"],
        @[@"ytkace", YTKACEBrandName, @"YTKACE.Preference.Tabs.Hidden.YTKACETab"],
        @[@"create", YTKACELocalized(@"Create"), @"YTKACE.Preference.Tabs.Hidden.Create"],
        @[@"music", YTKACELocalized(@"Music"), @"YTKACE.Preference.Tabs.Hidden.Music"],
        @[@"live", YTKACELocalized(@"Live"), @"YTKACE.Preference.Tabs.Hidden.Live"],
        @[@"gaming", YTKACELocalized(@"Gaming"), @"YTKACE.Preference.Tabs.Hidden.Gaming"],
        @[@"news", YTKACELocalized(@"News"), @"YTKACE.Preference.Tabs.Hidden.News"],
        @[@"posts", YTKACELocalized(@"Posts"), @"YTKACE.Preference.Tabs.Hidden.Posts"],
        @[@"sports", YTKACELocalized(@"Sports"), @"YTKACE.Preference.Tabs.Hidden.Sports"],
        @[@"learning", YTKACELocalized(@"Learning"), @"YTKACE.Preference.Tabs.Hidden.Learning"],
        @[@"fashion", YTKACELocalized(@"Fashion"), @"YTKACE.Preference.Tabs.Hidden.Fashion"],
        @[@"playlists", YTKACELocalized(@"Playlists"), @"YTKACE.Preference.Tabs.Hidden.Playlists"],
        @[@"history", YTKACELocalized(@"History"), @"YTKACE.Preference.Tabs.Hidden.History"],
        @[@"notifications", YTKACELocalized(@"Notifs"), @"YTKACE.Preference.Tabs.Hidden.Notifs"],
        @[@"watchlater", YTKACELocalized(@"WLater"), @"YTKACE.Preference.Tabs.Hidden.WatchLater"],
        @[@"customplaylist", YTKACELocalized(@"Playlist"), @"YTKACE.Preference.Tabs.Hidden.CustomPlaylist"]
    ];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *selected = [defaults stringForKey:@"YTKACE.Preference.Tabs.Startup"];
    NSArray<NSString *> *known = [defaults arrayForKey:@"YTKACE.Preference.Tabs.Known"];
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    NSMutableArray<NSString *> *values = [NSMutableArray array];
    for (NSArray<NSString *> *entry in destinations) {
        NSString *token = entry[0];
        NSString *hideKey = entry[2];
        BOOL hidden = hideKey.length != 0 && [defaults boolForKey:hideKey];
        NSString *canonical =
            [token isEqualToString:@"library"] ? @"you" : token;
        if (token.length != 0 && known.count != 0 &&
            ![known containsObject:canonical] && ![token isEqualToString:selected]) {
            continue;
        }
        if (hidden && ![token isEqualToString:selected]) continue;
        [titles addObject:entry[1]];
        [values addObject:token];
    }
    if (outTitles != NULL) *outTitles = titles;
    if (outValues != NULL) *outValues = values;
}

UIViewController *YTKACEMakeStartupPickerController(void) {
    NSArray<NSString *> *titles = nil;
    NSArray<NSString *> *values = nil;
    YTKACEStartupDestinations(&titles, &values);
    return [[YTKACEPickerController alloc]
        initWithTitle:YTKACELocalized(@"Startup Page")
                   key:@"YTKACE.Preference.Tabs.Startup"
                titles:titles
                values:values
          defaultIndex:0];
}

UIViewController *YTKACEMakeWiFiQualityController(void) {
    return [[YTKACEPickerController alloc] initWithTitle:YTKACELocalized(@"Wi-Fi Quality")
                                                    key:@"YTKACE.Preference.Playback.WiFiQuality"
                                                 titles:YTKACEQualityTitles()
                                                 values:YTKACEQualityValues()
                                           defaultIndex:0];
}

UIViewController *YTKACEMakeCellularQualityController(void) {
    return [[YTKACEPickerController alloc] initWithTitle:YTKACELocalized(@"Cellular Quality")
                                                    key:@"YTKACE.Preference.Playback.CellularQuality"
                                                 titles:YTKACEQualityTitles()
                                                 values:YTKACEQualityValues()
                                           defaultIndex:0];
}

// Channels whitelisted from the SponsorBlock player menu. Swipe to remove.
@interface YTKACESponsorWhitelistController : UITableViewController
@end

@implementation YTKACESponsorWhitelistController {
    NSMutableArray<NSString *> *_handles;
}

static NSString * const YTKACESponsorWhitelistListKey = @"YTKACE.Preference.SponsorBlock.Whitelist";

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self != nil) self.title = YTKACELocalized(@"Whitelisted Channels");
    return self;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (YTKACEOwnsNavigationController(self.navigationController)) {
        [self.navigationController setNavigationBarHidden:NO animated:NO];
    }
    YTKACEApplyAppearance(self);
    self.tableView.backgroundColor = YTKACESettingsBackground();
    NSArray *stored = [NSUserDefaults.standardUserDefaults arrayForKey:YTKACESponsorWhitelistListKey];
    _handles = [NSMutableArray array];
    for (id handle in stored) {
        if ([handle isKindOfClass:NSString.class]) [_handles addObject:handle];
    }
    [_handles sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return (NSInteger)MAX(_handles.count, 1);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return _handles.count == 0
        ? YTKACELocalized(@"Whitelist a channel from the shield button in the player.")
        : YTKACELocalized(@"Swipe left to remove a channel.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"YTKACEWhitelistCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier];
    cell.backgroundColor = YTKACESettingsCellBackground();
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.font = [UIFont systemFontOfSize:17.0];
    if (_handles.count == 0) {
        cell.textLabel.text = YTKACELocalized(@"No channels");
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
    } else {
        cell.textLabel.text = _handles[(NSUInteger)indexPath.row];
        cell.textLabel.textColor = UIColor.labelColor;
    }
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    (void)indexPath;
    return _handles.count != 0;
}

- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete || _handles.count == 0) return;
    [_handles removeObjectAtIndex:(NSUInteger)indexPath.row];
    [NSUserDefaults.standardUserDefaults setObject:[_handles copy] forKey:YTKACESponsorWhitelistListKey];
    if (_handles.count == 0) {
        [tableView reloadData];
    } else {
        [tableView deleteRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
    }
}

@end

static NSDictionary *YTKACESponsorBlockDefinition(void) {
    NSMutableArray *sections = [NSMutableArray arrayWithObject:@[
        YTKACEToggleDetail(@"SponsorBlock",
                           @"Skip or mark video segments. Set each category below.",
                           YTKACESponsorBlockKey),
        YTKACEToggleDetail(@"Player Button",
                           @"Adds a shield to the player to whitelist channels, vote on segments and submit new ones.",
                           @"YTKACE.Preference.SponsorBlock.OverlayButton"),
        YTKACEPickerDetail(@"Skip Notice", @"Shown after a segment is skipped.",
                     @"YTKACE.Preference.SponsorBlock.NotificationMode",
                     @[@"With Unskip", @"Text Only", @"Off"],
                     @[@0, @1, @2], 0),
        YTKACEToggleDetail(@"Skip Sound", @"Play a sound and vibrate when a segment is skipped.",
                           @"YTKACE.Preference.SponsorBlock.AudioFeedback"),
        YTKACESlider(@"Notice Duration", @"YTKACE.Preference.SponsorBlock.SkipAlertSeconds",
                     1.0, 10.0, 1.0, 4.0),
        YTKACESlider(@"Unskip Duration", @"YTKACE.Preference.SponsorBlock.UnskipAlertSeconds",
                     1.0, 10.0, 1.0, 4.0),
        YTKACESlider(@"Minimum Segment Length", @"YTKACE.Preference.SponsorBlock.MinimumSeconds",
                     0.0, 20.0, 1.0, 0.0),
        YTKACEActionDetail(@"Whitelisted Channels", @"Channels where segments aren't skipped.",
                           ^(UIViewController *controller) {
            [controller.navigationController pushViewController:[YTKACESponsorWhitelistController new]
                                                       animated:YES];
        })
    ]];
    NSMutableArray<NSString *> *titles = [NSMutableArray arrayWithObject:YTKACELocalized(@"MAIN")];

    [sections addObject:@[
        YTKACEToggleDetail(@"DeArrow Thumbnails",
                           @"Replace clickbait thumbnails with community-picked "
                            "frames from DeArrow. Videos without a submission are "
                            "left untouched.",
                           YTKACEDeArrowThumbModeKey),
        YTKACEToggleDetail(@"DeArrow Titles",
                           @"Replace clickbait titles with community-written ones "
                            "from DeArrow. Videos without a submission keep their "
                            "original title.",
                           YTKACEDeArrowTitlesKey)
    ]];
    [titles addObject:YTKACELocalized(@"DEARROW")];

    for (NSDictionary<NSString *, NSString *> *definition in
         YTKACESponsorCategoryDefinitions()) {
        NSString *category = definition[@"id"];
        BOOL highlight = [category isEqualToString:@"poi_highlight"];
        [sections addObject:@[
            highlight
                ? YTKACEPicker(@"Behavior", YTKACESponsorBehaviorKey(category),
                               @[@"Show Marker", @"Disabled"], @[@3, @2], 1, @"", @"")
                : YTKACEPicker(@"Behavior", YTKACESponsorBehaviorKey(category),
                               @[@"Auto-skip", @"Ask", @"Show Marker", @"Disabled"],
                               @[@0, @1, @3, @2],
                               [category isEqualToString:@"sponsor"] ? 0 : 3,
                               @"", @""),
            YTKACEColor(@"Segment Color", YTKACESponsorColorKey(category),
                        definition[@"color"])
        ]];
        [titles addObject:YTKACELocalized([definition[@"title"] uppercaseString])];
    }
    return YTKACEPageDefinition(@"sponsorblock", @"SponsorBlock", sections, titles);
}

// The pitch presets as a picker. The values go below 0, which the sliders
// can't keep; a pitch set with the player's − and + is listed too.
static NSDictionary *YTKACEPitchPicker(void) {
    NSArray<NSNumber *> *values = YTKACEPitchChoices(YTKACEYouTubePitch());
    NSMutableArray<NSString *> *titles = [NSMutableArray arrayWithCapacity:values.count];
    for (NSNumber *value in values) {
        [titles addObject:YTKACEPitchChoiceTitle(value.doubleValue)];
    }
    const NSUInteger original = [values indexOfObject:@0];
    return YTKACEPickerDetail(@"Pitch",
                              @"Raise or lower the sound in semitones. The speed stays the same. Shorts aren't affected.",
                              YTKACEPitchSemitonesKey, titles, values,
                              original == NSNotFound ? 0 : original);
}

static NSDictionary *YTKACEPlayerDefinition(void) {
    return YTKACEPageDefinition(@"player", @"Player", @[
        @[
            @{@"type": @"layout", @"title": YTKACELocalized(@"Button Layout"), @"en": @"Button Layout", @"subtitle": @""},
            YTKACEToggleDetail(@"PiP Button", @"Add a button that opens the video in picture in picture.", YTKACEPiPKey),
            YTKACEToggleDetail(@"PiP Only With Button", @"PiP never opens on its own when you close a video or leave the app, only with the PiP button.", YTKACEPiPButtonOnlyKey),
            YTKACEPickerDetail(@"Miniplayer Style", @"How a closed video sits above the tabs.", @"YTKACE.Preference.Player.MiniplayerStyle", @[@"YouTube's Own", @"Small, Bottom Right", @"Bar with Title"], @[@0, @1, @2], 2),
            YTKACEToggleDetail(@"iPhone Duo Laptop Layout", @"Half open like a laptop, full-screen video plays above the crease with the controls below.", @"YTKACE.Preference.Player.DuoDeskSplit"),
            YTKACEToggleDetail(@"iPhone Duo Status Bar Over Video", @"Hide the clock and status icons while the watch page's video is under them.", @"YTKACE.Preference.Player.DuoStatusBarHidden"),
            YTKACEToggle(@"Loop Button", YTKACELoopKey, @"", @""),
            YTKACEToggleDetail(@"Quality Button", @"Add a button that opens the quality menu.", @"YTKACE.Preference.Player.QualityButton"),
            YTKACEPicker(@"Quality Button Style", @"YTKACE.Preference.Player.QualityButtonStyle",
                         @[@"Standard", @"Compact"], @[@0, @1], 0, @"", @""),
            YTKACEToggle(@"Sleep Timer Button", YTKACESleepTimerKey, @"", @""),
            YTKACEToggle(@"Speed Button", YTKACESpeedKey, @"", @""),
            YTKACEPickerDetail(@"Speed Button Style",
                @"Speed Menu shows the current speed and opens YouTube's speed menu with speeds up to 5x.",
                @"YTKACE.Preference.Player.SpeedButtonStyle",
                @[@"− / +", @"Speed Menu"], @[@0, @1], 0),
            YTKACEToggleDetail(@"Pitch Button",
                @"Add − and + buttons that change the pitch. Tap the number for presets, hold it to reset.",
                YTKACEPitchButtonKey),
            YTKACEToggleDetail(@"Audio Button",
                @"Add a button that opens the sound effects: the equalizer, the reverb and the rest.",
                YTKACEEffectsButtonKey)
        ],
        @[
            YTKACEPicker(@"Default Playback Speed",
                         @"YTKACE.Preference.Player.StartRate",
                         @[@"Follow YouTube", @"Match last used", @"Custom"],
                         @[@0, @(-1), @(-2)], 0, @"", @""),
            YTKACEStackedSlider(@"Custom speed",
                                @"YTKACE.Preference.Player.CustomRate",
                                0.25, 5.0, 0.05, 1.0, @"speed"),
            YTKACEToggleDetail(@"Custom Hold Speed",
                               @"Change the speed used when you hold to speed up. "
                               @"Restart YouTube after changing.",
                               @"YTKACE.Preference.Player.HoldSpeedEnabled"),
            YTKACEStackedSlider(@"Hold speed",
                                @"YTKACE.Preference.Player.HoldSpeedRate",
                                0.25, 5.0, 0.25, 2.0, @"speed"),
            YTKACEToggleDetail(@"Swipe to Change Speed",
                               @"While holding, swipe up or down to change the speed.",
                               @"YTKACE.Preference.Player.HoldSpeedSwipe")
        ],
        @[
            YTKACEPitchPicker(),
            YTKACENumberInput(@"Exact Pitch",
                              @"Type a pitch between −12 and +12, in steps of 0.1.",
                              YTKACEPitchSemitonesKey, -12.0, 12.0, 0.1, @"semitones"),
            YTKACEToggleDetail(@"Pitch Follows Speed",
                               @"Faster speeds sound higher and slower ones lower, like sped-up songs.",
                               YTKACEPitchFollowsSpeedKey)
        ],
        @[
            YTKACEToggleDetail(@"Background Audio",
                               @"Keep playing when you leave the app or lock the screen.",
                               YTKACEBackgroundPlaybackKey),
            YTKACEToggleDetail(@"Disable PiP for Miniplayer",
                               @"Don't open picture in picture when you leave the app from the miniplayer.",
                               @"YTKACE.Preference.Playback.MiniplayerPiPDisabled"),
            YTKACEToggleDetail(@"Stop Autoplay Next",
                               @"Do not roll into the next video when one ends.",
                               @"YTKACE.Preference.Playback.AutoplayDisabled"),
            YTKACEToggleDetail(@"Open Videos Paused",
                               @"Videos load without starting playback.",
                               @"YTKACE.Preference.Playback.OpenPaused"),
            YTKACEToggleDetail(@"Keep Playing",
                               @"Don't stop to ask if you're still watching.",
                               @"YTKACE.Preference.Playback.YouThereDisabled"),
            YTKACEToggleDetail(@"Bypass Premium Device Limit",
                               @"Stop YouTube counting this device toward your plan's stream limit.",
                               @"YTKACE.Preference.Playback.BlockHeartbeat"),
            YTKACEToggleDetail(@"Auto Fullscreen",
                               @"Videos open in fullscreen.",
                               @"YTKACE.Preference.Player.AutoFullscreen"),
            YTKACEToggleDetail(@"Auto Fullscreen Only When Open",
                               @"On the iPhone Duo, keep videos upright while it's closed.",
                               @"YTKACE.Preference.Player.AutoFullscreenDuoOpenOnly"),
            YTKACEPickerDetail(@"Charging Port in Fullscreen",
                               @"Keep landscape fullscreen on one side.",
                               YTKACEFullscreenOrientationKey,
                               @[@"Off", @"Left", @"Right"],
                               @[@(YTKACEFullscreenOrientationNeither), @(YTKACEFullscreenOrientationLeft),
                                 @(YTKACEFullscreenOrientationRight)], 0),
            YTKACEToggleDetail(@"Avoid Notch Cutoff",
                               @"Don't let the notch or Dynamic Island cover wide videos in fullscreen.",
                               @"YTKACE.Preference.Player.NotchSafeVideo"),
            YTKACEToggleDetail(@"Disable Ambient Mode",
                               @"Remove the colored glow around videos.",
                               @"YTKACE.Preference.Player.AmbientDisabled"),
            YTKACEToggleDetail(@"Exit Fullscreen at End",
                               @"Leave fullscreen when a video ends.",
                               @"YTKACE.Preference.Player.ExitFullscreenAtEnd"),
            YTKACEToggleDetail(@"Local Queue",
                               @"Play next and play last without Premium.",
                               @"YTKACE.Preference.Playback.LocalQueue"),
            YTKACEPickerDetail(@"Lock Screen Skip",
                @"Replace next and previous on the lock screen and in Control Center with skip buttons.",
                @"YTKACE.Preference.Playback.RemoteSkip",
                @[@"Off", @"10 seconds", @"15 seconds", @"30 seconds"], @[@0, @10, @15, @30], 0),
            YTKACEToggleDetail(@"Disable Lock Screen Scrubbing",
                               @"Stops the progress bar on the lock screen and in Control Center from seeking.",
                               @"YTKACE.Preference.Playback.NowPlayingScrubDisabled"),
            YTKACEToggle(@"Remove Ads", YTKACENoAdsKey, @"", @""),
            YTKACEPickerDetail(@"Playback Fix",
                @"Try this if videos won't load or keep buffering. Restart YouTube after changing.",
                @"YTKACE.Preference.Playback.FixMode",
                @[@"Off", @"Reload", @"HLS Streams"],
                @[@0, @1, @2], (NSUInteger)YTKACEPlaybackFixMode())
        ],
        @[
            YTKACEToggleDetail(@"Keep Controls Visible", @"Player controls never fade out.",
                               @"YTKACE.Preference.Overlay.AlwaysShowControls"),
            YTKACEToggle(@"Keep Play Button Visible", @"YTKACE.Preference.Overlay.AlwaysShowPlayPause", @"", @""),
            YTKACEToggle(@"Keep Progress Bar Visible", @"YTKACE.Preference.Overlay.ProgressAlwaysVisible", @"", @""),
            YTKACEToggleDetail(@"Show End Time", @"Show when the video will end next to its length.",
                               @"YTKACE.Preference.Overlay.EndTimeShown"),
            YTKACEToggleDetail(@"Remove Player Dimming",
                               @"Stop the video from darkening when the controls show.",
                               @"YTKACE.Preference.Overlay.DimmingRemoved"),
            YTKACEToggle(@"Show Status Bar in Fullscreen", @"YTKACE.Preference.Overlay.StatusBarVisible", @"", @""),
            YTKACEPickerDetail(@"Video Zoom",
                @"Stop pinch zoom at fill, or zoom past YouTube's 8x limit.",
                @"YTKACE.Preference.Playback.VideoZoom",
                @[@"Original", @"Cap to Fill", @"Unlimited"],
                @[@0, @1, @2], 0)
        ],
        @[
            YTKACEPickerDetail(@"Previous/Next Skip",
                @"Previous and next skip back and forward in the video instead.",
                @"YTKACE.Preference.Overlay.PreviousNextSeek",
                @[@"Off", @"5 seconds", @"10 seconds", @"15 seconds", @"30 seconds"], @[@0, @5, @10, @15, @30], 0),
            YTKACEToggleDetail(@"Disable Previous/Next", @"Grey out previous and next so they can't be tapped.",
                               @"YTKACE.Preference.Overlay.PreviousNextDisabled"),
            YTKACEToggle(@"Smaller Previous/Next", @"YTKACE.Preference.Overlay.CompactPreviousNext", @"", @""),
            YTKACEToggle(@"Remove Previous/Next", @"YTKACE.Preference.Overlay.PreviousNextHidden", @"", @"")
        ],
        @[
            YTKACEToggle(@"Remove Play Button", @"YTKACE.Preference.Overlay.PlayPauseHidden", @"", @""),
            YTKACEToggle(@"Remove Settings Button", @"YTKACE.Preference.Overlay.MoreButtonHidden", @"", @""),
            YTKACEToggle(@"Remove Captions Button", @"YTKACE.Preference.Overlay.CaptionsButtonHidden", @"", @""),
            YTKACEToggle(@"Remove Cast Button", @"YTKACE.Preference.Overlay.CastHidden", @"", @""),
            YTKACEToggle(@"Remove Autoplay Switch", @"YTKACE.Preference.Overlay.AutoplayHidden", @"", @""),
            YTKACEToggle(@"Remove Info Cards", @"YTKACE.Preference.Overlay.InfoCardsHidden", @"", @""),
            YTKACEToggle(@"Remove Channel Watermark", @"YTKACE.Preference.Overlay.WatermarkHidden", @"", @""),
            YTKACEToggle(@"Remove End Screen", @"YTKACE.Preference.Overlay.EndScreenHidden", @"", @""),
            YTKACEToggleDetail(@"Remove Autoplay Prompt",
                               @"Hides the Suggested video and Suggested music prompts at the end of a video.",
                               @"YTKACE.Preference.Overlay.AutoplayPromptHidden"),
            YTKACEToggle(@"Remove Quick Actions", @"YTKACE.Preference.Overlay.QuickActionsHidden", @"", @""),
            YTKACEToggle(@"Remove Continue Watching", @"YTKACE.Preference.Overlay.ContinueWatchingDisabled", @"", @"")
        ],
        @[
            YTKACEToggleDetail(@"Remove Fullscreen Actions",
                               @"Hide the whole row under the progress bar in fullscreen.",
                               @"YTKACE.Preference.Overlay.FullscreenActionsHidden"),
            YTKACEToggleDetail(@"Remove More Videos",
                               @"Hide the More videos button and the swipe up that opens it.",
                               @"YTKACE.Preference.Overlay.MoreVideosHidden"),
            YTKACEToggle(@"Remove Like", @"YTKACE.Preference.Fullscreen.LikeHidden", @"", @""),
            YTKACEToggle(@"Remove Dislike", @"YTKACE.Preference.Fullscreen.DislikeHidden", @"", @""),
            YTKACEToggle(@"Remove Comments", @"YTKACE.Preference.Fullscreen.CommentsHidden", @"", @""),
            YTKACEToggle(@"Remove Save", @"YTKACE.Preference.Fullscreen.SaveHidden", @"", @""),
            YTKACEToggle(@"Remove Share", @"YTKACE.Preference.Fullscreen.ShareHidden", @"", @""),
            YTKACEToggle(@"Remove Ask Button", @"YTKACE.Preference.Fullscreen.AskHidden", @"", @""),
            YTKACEToggle(@"Remove ⋯ Button", @"YTKACE.Preference.Fullscreen.OverflowHidden", @"", @"")
        ],
        @[
            YTKACESegmentedStacked(@"Progress bar style", @"YTKACE.Preference.Progress.Style",
                                   @[@"Default", @"Solid color", @"Gradient"], @[@0, @1, @2], 0),
            YTKACEColor(@"Main color", @"YTKACE.Preference.Progress.MainColor", @"#FF0000"),
            YTKACEColorDetail(@"Gradient highlight", @"Used only with Gradient.",
                              @"YTKACE.Preference.Progress.HighlightColor", @"#8E8EFF"),
            YTKACEColorDetail(@"Scrubber color", @"Not used with the Default style.",
                              @"YTKACE.Preference.Progress.ScrubberColor", @"#FF0000")
        ]
    ], @[YTKACELocalized(@"BUTTONS"), YTKACELocalized(@"SPEED"), YTKACELocalized(@"PITCH"),
         YTKACELocalized(@"PLAYBACK"), YTKACELocalized(@"CONTROLS"), YTKACELocalized(@"PREVIOUS & NEXT"),
         YTKACELocalized(@"HIDE FROM PLAYER"), YTKACELocalized(@"FULLSCREEN BAR"),
         YTKACELocalized(@"PROGRESS BAR")]);
}

// The sound effects. Their own page: added to the player's, which already
// carries nine sections, they would be scrolled past rather than found.
static NSDictionary *YTKACEAudioDefinition(void) {
    NSArray *equalizerValues = @[@0, @1, @2, @3, @4, @5];
    NSArray *presetValues = @[@0, @1, @2, @3];
    return YTKACEPageDefinition(@"audio", @"Audio", @[
        @[
            YTKACEPickerDetail(@"Equalizer",
                               @"A ready-made tone, or Manual for the three dials below.",
                               YTKACEEqualizerPresetKey, YTKACEEqualizerPresetNames(),
                               equalizerValues, 0),
            YTKACEStackedSlider(@"Bass", YTKACEEqualizerBassKey,
                                -12.0, 12.0, 1.0, 0.0, @"decibels"),
            YTKACEStackedSlider(@"Mid", YTKACEEqualizerMidKey,
                                -12.0, 12.0, 1.0, 0.0, @"decibels"),
            YTKACEWithFooter(YTKACEStackedSlider(@"Treble", YTKACEEqualizerTrebleKey,
                                                 -12.0, 12.0, 1.0, 0.0, @"decibels"),
                             @"The three dials are used while the equalizer is set to Manual.")
        ],
        @[
            YTKACEPickerDetail(@"Reverb",
                               @"Adds the sound of a room. With a slower speed, this is slowed and reverb.",
                               YTKACEReverbPresetKey, YTKACEReverbPresetNames(), presetValues, 0),
            YTKACEPercentSlider(@"Reverb Mix", YTKACEReverbMixKey, 0.0, 100.0, 5.0, 50.0)
        ],
        @[
            YTKACEPickerDetail(@"Even Out Volume",
                               @"Lifts quiet parts and holds loud ones down. This is not YouTube's own Stable Volume.",
                               YTKACELevellerKey, YTKACELevellerNames(), presetValues, 0),
            YTKACEToggleDetail(@"Prevent Clipping",
                               @"Keeps YouTube Volume above 100% from breaking up.",
                               YTKACESafeBoostKey)
        ],
        @[
            YTKACEPercentSlider(@"Stereo Width", YTKACEStereoWidthKey, 0.0, 200.0, 5.0, 100.0),
            // In fives: the spin's own floor is four seconds a turn, so a
            // slider that could store one or two would read back as four.
            YTKACEOffAtZero(YTKACEStackedSlider(@"Spin", YTKACESpinSecondsKey,
                                                0.0, 30.0, 5.0, 0.0, @"")),
            YTKACEWithFooter(YTKACEOffAtZero(YTKACEPercentSlider(@"Quieter Vocals", YTKACEVocalReduceKey,
                                                                 0.0, 100.0, 5.0, 0.0)),
                             @"Stereo Width spreads the sides apart: 0% is mono, 100% leaves the sound "
                             @"as it is. Spin moves the sound around your head, in seconds per turn. "
                             @"Quieter Vocals takes out what both sides share, where a song's voice "
                             @"usually sits, so it needs sound with two sides, and the voice's echo stays.")
        ]
    ], @[YTKACELocalized(@"EQUALIZER"), YTKACELocalized(@"REVERB"), YTKACELocalized(@"VOLUME"),
         YTKACELocalized(@"WIDTH")]);
}

static NSDictionary *YTKACEQualityDefinition(void) {
    NSArray *qualities = @[@"Auto", @"2160p60", @"2160p", @"1440p60", @"1440p",
                           @"1080p60", @"1080p", @"720p60", @"720p", @"480p",
                           @"360p", @"240p", @"144p"];
    NSArray *values = @[@0, @1, @2, @3, @4, @5, @6, @7, @8, @9, @10, @11, @12];
    // Off uses the Wi-Fi or Mobile Data quality.
    NSArray *overrideQualities = [@[@"Off"] arrayByAddingObjectsFromArray:qualities];
    NSArray *overrideValues = [@[@(-1)] arrayByAddingObjectsFromArray:values];
    return YTKACEPageDefinition(@"quality", @"Video Quality", @[
        @[
            YTKACEPicker(@"Wi-Fi Quality", @"YTKACE.Preference.Playback.WiFiQuality",
                         qualities, values, 0, @"", @""),
            YTKACEPicker(@"Mobile Data Quality", @"YTKACE.Preference.Playback.CellularQuality",
                         qualities, values, 0, @"", @""),
            YTKACEToggleDetail(@"HD on Mobile Data", @"Remove YouTube's quality limit on mobile data.",
                               @"YTKACE.Preference.Playback.HDOnCellular")
        ],
        @[
            YTKACEPicker(@"AirPlay on Wi-Fi", @"YTKACE.Preference.Playback.AirPlayWiFiQuality",
                         overrideQualities, overrideValues, 0, @"", @""),
            YTKACEPicker(@"AirPlay on Mobile Data", @"YTKACE.Preference.Playback.AirPlayCellularQuality",
                         overrideQualities, overrideValues, 0, @"", @""),
            YTKACEPicker(@"Low Power Mode", @"YTKACE.Preference.Playback.LowPowerQuality",
                         overrideQualities, overrideValues, 0, @"", @""),
            YTKACEToggleDetail(@"Fix AirPlay on Roku", @"Fixes AirPlay stuck loading on Roku.",
                               @"YTKACE.Preference.Playback.AirPlayRokuFix")
        ],
        @[
            YTKACEToggleDetail(@"Classic Quality Menu", @"Show the full resolution list instead of YouTube's simple menu.",
                               @"YTKACE.Preference.Playback.LegacyQualityMenu"),
            YTKACEToggleDetail(@"Hide Premium Quality",
                               @"Removes 1080p Premium from the quality menu.",
                               @"YTKACE.Preference.Playback.PremiumQualityHidden"),
            YTKACEToggleDetail(@"Disable HDR",
                               @"Play videos in standard dynamic range.",
                               @"YTKACE.Preference.Playback.HDRDisabled")
        ]
    ], @[YTKACELocalized(@"DEFAULT QUALITY"), YTKACELocalized(@"AIRPLAY & LOW POWER"), YTKACELocalized(@"QUALITY MENU")]);
}

static NSDictionary *YTKACECaptionsDefinition(void) {
    return YTKACEPageDefinition(@"captions", @"Captions", @[
        @[
            YTKACEPickerDetail(@"Captions",
                @"Default follows YouTube. Restart YouTube after changing.",
                @"YTKACE.Preference.Playback.CaptionsMode",
                @[@"Default", @"Always On", @"Always Off"], @[@0, @1, @2], 0),
            YTKACEPickerDetail(@"Caption Language",
                         @"Turns captions on in this language when a video has them.",
                         @"YTKACE.Preference.Playback.CaptionLanguage",
                         @[@"Default", @"English", @"Spanish", @"Portuguese",
                           @"French", @"German", @"Italian", @"Dutch",
                           @"Polish", @"Turkish", @"Russian", @"Arabic",
                           @"Hindi", @"Indonesian", @"Vietnamese", @"Thai",
                           @"Japanese", @"Korean", @"Chinese"],
                         @[@"", @"en", @"es", @"pt", @"fr", @"de", @"it",
                           @"nl", @"pl", @"tr", @"ru", @"ar", @"hi", @"id",
                           @"vi", @"th", @"ja", @"ko", @"zh"],
                         0),
            YTKACEToggleDetail(@"Captions on AirPlay",
                               @"Show captions on the TV during AirPlay.",
                               @"YTKACE.Preference.Playback.AirPlayCaptions"),
            YTKACEPickerDetail(@"AirPlay Caption Position",
                               @"Where captions sit on the TV. Applies to the next video.",
                               @"YTKACE.Preference.Playback.AirPlayCaptionPosition",
                               @[@"Bottom", @"Raised", @"Top"], @[@0, @1, @2], 0),
            YTKACEToggleDetail(@"Hide Speaker Markers on AirPlay",
                               @"Removes the >> that auto captions put where the speaker changes.",
                               @"YTKACE.Preference.Playback.AirPlayHideSpeakerMarkers")
        ],
        @[
            YTKACEToggleDetail(@"Custom Caption Style",
                               @"Use your own caption colors and size instead of the video's.",
                               @"YTKACE.Preference.Captions.CustomStyle"),
            YTKACEColor(@"Text Color", @"YTKACE.Preference.Captions.TextColor", @"#FFFFFF"),
            YTKACEColor(@"Background Color", @"YTKACE.Preference.Captions.BackgroundColor", @"#000000"),
            YTKACEPercentSlider(@"Background Opacity", @"YTKACE.Preference.Captions.BackgroundOpacity",
                                0.0, 100.0, 5.0, 0.0),
            YTKACEPercentSlider(@"Caption Size", @"YTKACE.Preference.Captions.Size",
                                50.0, 200.0, 10.0, 100.0)
        ],
        @[
            YTKACEToggleDetail(@"Transcript Button",
                               @"Copy or share a video's captions from the player.",
                               @"YTKACE.Preference.Playback.Transcript")
        ]
    ], @[YTKACELocalized(@"CAPTIONS"), YTKACELocalized(@"CAPTION STYLE"), YTKACELocalized(@"TRANSCRIPT")]);
}

static NSDictionary *YTKACEWatchPageDefinition(void) {
    return YTKACEPageDefinition(@"watch", @"Watch Page", @[
        @[
            YTKACEToggle(@"Remove Suggested Videos", @"YTKACE.Preference.Overlay.SuggestedVideosHidden", @"", @""),
            YTKACEToggleDetail(@"Remove Comments", @"Hide the comments box under the video.",
                               @"YTKACE.Preference.Overlay.CommentsHidden"),
            YTKACEToggle(@"Remove Comment Preview", @"YTKACE.Preference.Overlay.CommentPreviewsHidden", @"", @""),
            YTKACEToggle(@"Remove Comment Guidelines", @"YTKACE.Preference.Overlay.CommentGuidelinesHidden", @"", @""),
            YTKACEToggle(@"Remove Paid Promotion Label", @"YTKACE.Preference.Overlay.PaidPromotionHidden", @"", @""),
            YTKACEToggleDetail(@"Remove Products", @"Hide shopping and product tags in videos, Shorts and feeds.",
                               @"YTKACE.Preference.Overlay.ProductsHidden")
        ],
        @[
            @{@"type": @"actionlayout", @"title": YTKACELocalized(@"Action Bar"), @"en": @"Action Bar", @"subtitle": @""},
            YTKACEToggleDetail(@"Return YouTube Dislike", @"Show dislike counts from returnyoutubedislike.com.",
                               @"YTKACE.Preference.ActionBar.ReturnDislike"),
            YTKACEToggleDetail(@"Submit Votes", @"Send your likes and dislikes to Return YouTube Dislike with an anonymous ID.",
                               @"YTKACE.Preference.ActionBar.ReturnDislikeVotes")
        ]
    ], @[YTKACELocalized(@"UNDER THE VIDEO"), YTKACELocalized(@"ACTION BAR")]);
}

static NSDictionary *YTKACEFeedDefinition(void) {
    return YTKACEPageDefinition(@"feed", @"Home & Feed", @[
        @[
            YTKACEToggleDetail(@"Normal Home Layout",
                               @"Switches the tabbed Home redesign some accounts get back to the normal layout.",
                               @"YTKACE.Preference.Feed.HomeTabsHidden"),
            YTKACEToggleDetail(@"Remove Filter Chips", @"Hide the filter chips at the top of Home and Subscriptions.",
                               @"YTKACE.Preference.Navigation.TopicsHidden"),
            YTKACEToggleDetail(@"Stop Feed Previews", @"Don't play videos in the feed when you scroll or rest a finger on them.",
                               @"YTKACE.Preference.Feed.InlinePlaybackDisabled")
        ],
        @[
            YTKACEToggle(@"Remove Shorts Shelves", @"YTKACE.Preference.Shorts.FeedHidden", @"", @""),
            YTKACEToggleDetail(@"Keep Shorts in Home",
                @"Still show Shorts on the Home feed when shelves are removed.",
                @"YTKACE.Preference.Shorts.HomeKept"),
            YTKACEToggleDetail(@"Keep Shorts in Subscriptions",
                @"Still show Shorts in the Subscriptions feed when shelves are removed.",
                @"YTKACE.Preference.Shorts.SubscriptionsKept"),
            YTKACEToggleDetail(@"Keep Shorts in Search",
                @"Still show Shorts in search results when shelves are removed.",
                @"YTKACE.Preference.Shorts.SearchKept"),
            YTKACEToggleDetail(@"Keep Shorts on Channels",
                @"Still show Shorts on channel pages when shelves are removed.",
                @"YTKACE.Preference.Shorts.ChannelsKept"),
            YTKACEToggleDetail(@"Remove Horizontal Shelves",
                               @"Removes horizontal shelves like Watch again from the feed.",
                               @"YTKACE.Preference.Feed.HorizontalShelvesHidden"),
            YTKACEToggleDetail(@"Remove Community Posts",
                               @"Removes community posts from the feed.",
                               @"YTKACE.Preference.Feed.CommunityPostsHidden"),
            YTKACEToggleDetail(@"Keep Posts on Channels",
                @"Still show posts on channel pages when posts are removed.",
                @"YTKACE.Preference.Feed.ChannelPostsKept"),
            YTKACEToggleDetail(@"Remove AI Summaries",
                               @"Hide the AI summary under videos in Home, search and suggestions.",
                               @"YTKACE.Preference.Feed.AISummariesHidden"),
            YTKACEToggleDetail(@"Remove Live Videos from Home",
                               @"Removes live streams from the Home feed. Subscriptions, search and channels keep them.",
                               @"YTKACE.Preference.Feed.HomeLiveHidden"),
            YTKACEToggleDetail(@"Remove Mixes",
                               @"Removes YouTube Mix playlists from the feed.",
                               @"YTKACE.Preference.Feed.MixesHidden"),
            YTKACEToggleDetail(@"Remove Playables",
                               @"Removes playable games from the feed.",
                               @"YTKACE.Preference.Feed.PlayablesHidden"),
            YTKACEToggleDetail(@"Hidden Videos in Playlists",
                               @"Shows a playlist's private, deleted and unlisted videos at the top of it.",
                               @"YTKACE.Preference.Playlists.HiddenSection")
        ],
        @[
            YTKACEToggle(@"Remove Play on Different Device", @"YTKACE.Preference.Menu.CastHidden", @"", @""),
            YTKACEToggle(@"Remove Play Next in Queue", @"YTKACE.Preference.Menu.PlayNextHidden", @"", @""),
            YTKACEToggle(@"Remove Play Last in Queue", @"YTKACE.Preference.Menu.PlayLastHidden", @"", @""),
            YTKACEToggle(@"Remove Save to Watch Later", @"YTKACE.Preference.Menu.WatchLaterHidden", @"", @""),
            YTKACEToggle(@"Remove Save to Playlist", @"YTKACE.Preference.Menu.SaveHidden", @"", @""),
            YTKACEToggleDetail(@"Remove Download", @"Also removes YTKACE's download from this menu.",
                               @"YTKACE.Preference.Menu.DownloadHidden"),
            YTKACEToggle(@"Remove Share", @"YTKACE.Preference.Menu.ShareHidden", @"", @""),
            YTKACEToggle(@"Remove Not Interested", @"YTKACE.Preference.Menu.NotInterestedHidden", @"", @""),
            YTKACEToggle(@"Remove Don't Recommend Channel", @"YTKACE.Preference.Menu.DontRecommendHidden", @"", @""),
            YTKACEToggle(@"Remove Report", @"YTKACE.Preference.Menu.ReportHidden", @"", @""),
            YTKACEToggle(@"Remove Listen with YouTube Music", @"YTKACE.Preference.Menu.YouTubeMusicHidden", @"", @"")
        ],
        @[
            YTKACEToggleDetail(@"Hide AI Channels",
                               @"Hides videos from channels on the AiSList blocklist.",
                               @"YTKACE.Preference.Feed.AIChannelsHidden"),
            YTKACEToggleDetail(@"Hide Suspected AI Channels",
                               @"Also hides channels on the AiSList warnlist.",
                               @"YTKACE.Preference.Feed.SuspectedAIChannelsHidden"),
            YTKACEToggleDetail(@"Report AI Channels",
                               @"Adds Report AI Channel to the ⋯ menu of videos.",
                               @"YTKACE.Preference.Feed.AIChannelReporting"),
            YTKACEWithFooter(YTKACEInput(@"Report Name", @"Sent with your reports to AiSList.",
                                         @"YTKACE.Preference.Feed.AIReportName", @"YTKACE"),
                             @"List from aisloplist.com, updates automatically.")
        ]
    ], @[YTKACELocalized(@"HOME"), YTKACELocalized(@"FEED"), YTKACELocalized(@"VIDEO MENU"),
          YTKACELocalized(@"AI CHANNELS")]);
}

static NSDictionary *YTKACEShortsOptionsDefinition(void) {
    return YTKACEPageDefinition(@"shorts", @"Shorts", @[
        @[
            YTKACEToggleDetail(@"Shorts Progress Bar", @"Show a thin progress line at the bottom of Shorts.", @"shortsProgress"),
            YTKACEToggle(@"Auto-Scroll to Next Short", @"autoSkipShorts", @"", @""),
            YTKACEPicker(@"Auto-Scroll Delay", @"YTKACE.Preference.Shorts.AutoScrollDelay",
                         @[@"Off", @"0.5s", @"1s", @"2s", @"3s"],
                         @[@0, @0.5, @1, @2, @3], 0, @"", @""),
            YTKACEToggleDetail(@"Wait While Reading Comments",
                               @"Don't auto-scroll while comments are open.",
                               @"YTKACE.Preference.Shorts.AutoScrollWaitForComments"),
            YTKACEToggleDetail(@"Shorts Dislike Count",
                               @"Show dislikes from returnyoutubedislike.com under Like.",
                               @"YTKACE.Preference.Shorts.DislikeCount"),
            YTKACEToggleDetail(@"Play Shorts Once",
                               @"Pause at the end instead of replaying.",
                               @"YTKACE.Preference.Shorts.LoopDisabled"),
            YTKACEPicker(@"Shorts Speed", @"YTKACE.Preference.Shorts.PlaybackRate",
                         @[@"Same as videos", @"0.5x", @"0.75x", @"1x", @"1.25x",
                           @"1.5x", @"1.75x", @"2x"],
                         @[@0, @0.5, @0.75, @1, @1.25, @1.5, @1.75, @2], 0, @"", @""),
            YTKACEToggleDetail(@"Pinch to Fullscreen",
                               @"Pinch out in Shorts to hide the overlay and tab bar.",
                               @"YTKACE.Preference.Shorts.PinchFullscreen"),
            YTKACEToggle(@"Disable PiP for Shorts", @"YTKACE.Preference.Shorts.PiPDisabled", @"", @""),
            YTKACEToggleDetail(@"Shorts Download Button", @"A download button at the top right of Shorts.",
                               @"YTKACE.Preference.Shorts.DownloadButton"),
            YTKACEToggleDetail(@"Shorts PiP Button",
                               @"A button under it that opens the Short in picture in picture.",
                               @"YTKACE.Preference.Shorts.PiPButton"),
            YTKACEPickerDetail(@"Download Button Position", @"Where the Shorts download and PiP buttons sit.",
                         @"YTKACE.Preference.Shorts.DownloadPosition",
                         @[@"Top Corner", @"Action Buttons"], @[@0, @1], 0),
            YTKACEActionDetail(@"Button Layout",
                               @"Move the Shorts side buttons to the right, left or top, or hide them.",
                               ^(UIViewController *controller) {
                [controller.navigationController
                    pushViewController:[YTKACEShortsLayoutController new] animated:YES];
            })
        ],
        @[
            YTKACEToggleDetail(@"Limit Shorts",
                @"Stop scrolling after a set number of Shorts. Resets when YouTube restarts.",
                @"YTKACE.Preference.Shorts.LimitEnabled"),
            YTKACECountStepper(@"Shorts limit", @"YTKACE.Preference.Shorts.LimitCount",
                               5.0, 200.0, 5.0, 20.0)
        ],
        @[
            YTKACEToggleDetail(@"Remove Live Shorts",
                               @"Hide live broadcasts from the Shorts feed.",
                               @"YTKACE.Preference.Shorts.LiveHidden"),
            YTKACEToggleDetail(@"Remove Posts from Shorts",
                               @"Hide community posts shown in the Shorts feed.",
                               @"YTKACE.Preference.Shorts.PostsHidden"),
            YTKACEToggleDetail(@"Remove Pause Suggestions", @"Hide the videos shown when you pause a Short.",
                               @"YTKACE.Preference.Shorts.PauseCardHidden"),
            YTKACEToggle(@"Remove Sticker Ads", @"YTKACE.Preference.Shorts.StickerAdsHidden", @"", @""),
            YTKACEToggleDetail(@"Remove Suggestion Pill",
                               @"Hide the suggestion pill above a Short's title.",
                               @"YTKACE.Preference.Shorts.SuggestionPillHidden"),
            YTKACEToggle(@"Remove Like", @"YTKACE.Preference.Shorts.LikeHidden", @"", @""),
            YTKACEToggle(@"Remove Comments", @"YTKACE.Preference.Shorts.CommentsHidden", @"", @""),
            YTKACEToggle(@"Remove Share", @"YTKACE.Preference.Shorts.ShareHidden", @"", @""),
            YTKACEToggle(@"Remove Save", @"YTKACE.Preference.Shorts.SaveHidden", @"", @""),
            YTKACEToggle(@"Remove Remix", @"YTKACE.Preference.Shorts.RemixHidden", @"", @""),
            YTKACEToggle(@"Remove Sound Button", @"YTKACE.Preference.Shorts.SoundHidden", @"", @""),
            YTKACEToggle(@"Remove Ask", @"YTKACE.Preference.Shorts.AskHidden", @"", @""),
            YTKACEToggleDetail(@"Remove Lens", @"Hide the Lens button that shows when you pause a Short.",
                               @"YTKACE.Preference.Shorts.LensHidden")
        ]
    ], @[YTKACELocalized(@"PLAYBACK"), YTKACELocalized(@"SCREEN TIME"), YTKACELocalized(@"HIDE FROM SHORTS")]);
}

static NSDictionary *YTKACETopBarDefinition(void) {
    return YTKACEPageDefinition(@"topbar", @"Top Bar", @[
        @[
            YTKACEToggle(@"Premium Logo", @"YTKACE.Preference.Navigation.PremiumLogo", @"", @""),
            YTKACEToggle(@"Remove YouTube Logo", @"YTKACE.Preference.Navigation.LogoHidden", @"", @"")
        ],
        @[
            YTKACEToggle(@"Remove Notifications Button", @"YTKACE.Preference.Navigation.NotificationsHidden", @"", @""),
            YTKACEToggle(@"Remove Messages Button", @"YTKACE.Preference.Navigation.MessagesHidden", @"", @""),
            YTKACEToggle(@"Remove Search Button", @"YTKACE.Preference.Navigation.SearchHidden", @"", @""),
            YTKACEToggleDetail(@"Hold Search to Open Link", @"Hold the search button to open a copied YouTube link.",
                               @"YTKACE.Preference.Navigation.HoldSearchOpenLink"),
            YTKACEToggle(@"Remove Account Button", @"YTKACE.Preference.Navigation.AccountHidden", @"", @""),
            YTKACEToggle(@"Remove Cast Button", @"YTKACE.Preference.Navigation.CastHidden", @"", @""),
            YTKACEToggleDetail(@"Confirm Before Casting", @"Ask before opening the Cast menu.",
                               @"YTKACE.Preference.Navigation.CastConfirmation")
        ],
        @[
            YTKACEToggle(@"Hide Status Bar", @"YTKACE.Preference.Navigation.StatusBarHidden", @"", @"")
        ]
    ], @[YTKACELocalized(@"LOGO"), YTKACELocalized(@"BUTTONS"), YTKACELocalized(@"STATUS BAR")]);
}

static NSDictionary *YTKACEGlassOptionsDefinition(void) {
    return YTKACEPageDefinition(@"glass", @"Liquid Glass", @[
        @[
            YTKACEPickerDetail(@"Tab Bar", @"Default leaves YouTube's own tab bar as is.",
                               @"YTKACE.Preference.Tabs.GlassMode",
                               @[@"Default", YTKACEBrandName, @"YouTube", @"Off"], @[@0, @1, @2, @3],
                               YTKACETabBarOwnGlass() ? 1 : 0),
            YTKACEToggle(@"Top Bar Buttons", @"YTKACE.Preference.Glass.TopBar", @"", @""),
            YTKACEToggle(@"Menus and Sheets", @"YTKACE.Preference.Glass.Menus", @"", @""),
            YTKACEToggle(@"YTKACE Toasts and Popups", @"YTKACE.Preference.Glass.Notices", @"", @""),
            YTKACEToggle(@"Player Buttons", @"YTKACE.Preference.Glass.Player", @"", @"")
        ],
        @[
            YTKACEToggleDetail(@"Shrink Tab Bar When Scrolling", @"Needs the Liquid Glass tab bar.",
                               @"YTKACE.Preference.Tabs.GlassMinimize"),
            YTKACEPicker(@"Selected Tab Color", @"YTKACE.Preference.Tabs.SelectedTint",
                         @[@"Off", @"Text Only", @"Text and Icon"],
                         @[@0, @1, @2], 0, @"", @""),
            YTKACEColor(@"Color", @"YTKACE.Preference.Tabs.SelectedTintColor", @"#0A84FF")
        ]
    ], @[YTKACELocalized(@"GLASS"), YTKACELocalized(@"EXTRAS")]);
}

static NSDictionary *YTKACEGeneralDefinition(void) {
    NSMutableArray *languageTitles = [NSMutableArray array];
    for (NSString *code in YTKACEAvailableLanguages()) {
        [languageTitles addObject:[code isEqualToString:@"system"]
            ? @"System" : YTKACELanguageDisplayName(code)];
    }
    NSMutableArray<NSString *> *fontTitles = [@[@"Default", @"Hiragino Sans",
        @"Hiragino Maru Gothic", @"Hiragino Mincho"] mutableCopy];
    NSMutableArray<NSString *> *fontValues = [@[@"", @"Hiragino Sans",
        @"Hiragino Maru Gothic ProN", @"Hiragino Mincho ProN"] mutableCopy];
    NSMutableArray<NSString *> *otherFonts = [YTKACEImportedFontFamilies() mutableCopy];
    id chosenFont = YTKACEPreferenceObject(YTKACEFontFamilyKey);
    if ([chosenFont isKindOfClass:NSString.class] && [chosenFont length] != 0) {
        [otherFonts addObject:chosenFont];
    }
    for (NSString *family in otherFonts) {
        if ([fontValues containsObject:family]) continue;
        [fontTitles addObject:family];
        [fontValues addObject:family];
    }
    YTKACEAction fontChanged = ^(UIViewController *controller) {
        [((UITableViewController *)controller).tableView reloadData];
        YTKACEShowRestartNotice(controller);
    };
    return YTKACEPageDefinition(@"general", @"General", @[
        @[
            YTKACEPickerDetail(@"Language",
                @"Language for YTKACE menus. System follows your iPhone.",
                YTKACELanguageKey, languageTitles, YTKACEAvailableLanguages(), 0)
        ],
        @[
            YTKACEToggleDetail(@"OLED Black", @"Pure black background in dark mode.", YTKACEOLEDKey),
            YTKACEPercentSlider(@"Extra Dim",
                                @"YTKACE.Preference.Appearance.ExtraDim",
                                0.0, 80.0, 5.0, 0.0),
            YTKACEToggleDetail(@"Skip Launch Animation", @"Starts YouTube faster.",
                               @"YTKACE.Preference.Appearance.LaunchAnimationDisabled"),
            YTKACEPickerDetail(@"Launch Animation",
                @"Plays when YouTube opens. Turn off Skip Launch Animation to see it.",
                @"YTKACE.Preference.Appearance.LaunchStyle",
                @[@"Standard", @"Neon", @"Zoom", @"Glitch"], @[@0, @1, @2, @3], 0),
            YTKACEActionDetail(@"Preview Launch Animation", @"",
                               ^(__unused UIViewController *controller) {
                YTKACEPreviewLaunchAnimation();
            }),
            YTKACEToggleDetail(@"Theme Color",
                @"Recolor YouTube's reds, like badges and the progress bar. Restart YouTube after changing.",
                @"YTKACE.Preference.Appearance.ThemeColorEnabled"),
            YTKACEColor(@"Color", @"YTKACE.Preference.Appearance.ThemeColor", @"#7C4DFF"),
            YTKACEPickerDetail(@"Device Layout",
                @"Force the iPhone or iPad layout instead of following the device.",
                @"YTKACE.Preference.App.LayoutIdiom",
                @[@"Default", @"iPhone", @"iPad"],
                @[@0, @1, @2], 0),
            YTKACEToggleDetail(@"Force Left-to-Right Layout", @"Keep a left-to-right layout in right-to-left languages.",
                               @"YTKACE.Preference.App.RTLDisabled"),
            YTKACEToggleDetail(@"Block Drag and Drop", @"Stop thumbnails and text from being dragged.",
                               @"YTKACE.Preference.App.DragDropDisabled"),
            YTKACEToggleDetail(@"Turn Off Haptics", @"Stops vibration feedback in YouTube, including YTKACE's own.",
                               @"YTKACE.Preference.App.HapticsDisabled")
        ],
        @[
            YTKACEToggleDetail(@"Background Image",
                @"Show your own picture behind YouTube's pages. Text Backing applies after restarting YouTube.",
                YTKACEBackgroundImageKey),
            YTKACEActionDetail(@"Choose Image",
                @"A picture, GIF, Live Photo or video from your photo library.",
                               ^(UIViewController *controller) {
                YTKACEPickBackgroundImage(controller, ^(BOOL needsRestart) {
                    [((UITableViewController *)controller).tableView reloadData];
                    if (needsRestart) YTKACEShowRestartNotice(controller);
                });
            }),
            YTKACEActionDetail(@"Adjust Visible Area",
                @"Choose which part fills the screen and, for a moving background, which seconds loop.",
                               ^(UIViewController *controller) {
                YTKACEAdjustBackground(controller);
            }),
            YTKACEActionDetail(@"Remove Image", @"", ^(UIViewController *controller) {
                BOOL needsRestart = YTKACERemoveBackgroundImage();
                [((UITableViewController *)controller).tableView reloadData];
                if (needsRestart) YTKACEShowRestartNotice(controller);
            }),
            YTKACEToggleDetail(@"Animate Background",
                @"Plays a GIF, Live Photo or video background. Pauses in Low Power Mode and while YouTube is in the background.",
                YTKACEBackgroundAnimateKey),
            YTKACEToggleDetail(@"Pause While Watching", @"Stops the moving background while a video is open.",
                               YTKACEBackgroundPauseWatchingKey),
            YTKACEPercentSlider(@"Image Fade", YTKACEBackgroundFadeKey, 0.0, 90.0, 5.0, 0.0),
            YTKACEPercentSlider(@"Image Blur", YTKACEBackgroundBlurKey, 0.0, 100.0, 10.0, 0.0),
            YTKACEPercentSlider(@"Text Backing", YTKACEBackgroundBackingKey, 0.0, 90.0, 5.0, 0.0)
        ],
        @[
            YTKACEToggleDetail(@"Custom Button and Card Colors",
                @"Give YouTube's buttons and cards your own color. Restart YouTube after changing.",
                @"YTKACE.Preference.Appearance.SurfaceColors"),
            YTKACEColor(@"Button Color", @"YTKACE.Preference.Appearance.ButtonColor", @"#FFFFFF"),
            YTKACEPercentSlider(@"Button Opacity", @"YTKACE.Preference.Appearance.ButtonOpacity",
                                0.0, 100.0, 5.0, 0.0),
            YTKACEColor(@"Card Color", @"YTKACE.Preference.Appearance.FrameColor", @"#000000"),
            YTKACEPercentSlider(@"Card Opacity", @"YTKACE.Preference.Appearance.FrameOpacity",
                                0.0, 100.0, 5.0, 0.0),
            YTKACEToggleDetail(@"Button Outline", @"A thin line around buttons.",
                               @"YTKACE.Preference.Appearance.ButtonOutline"),
            YTKACEColor(@"Outline Color", @"YTKACE.Preference.Appearance.ButtonOutlineColor", @"#FFFFFF"),
            YTKACEPercentSlider(@"Outline Opacity", @"YTKACE.Preference.Appearance.ButtonOutlineOpacity",
                                0.0, 100.0, 5.0, 0.0),
            YTKACEToggleDetail(@"Frosted Buttons", @"Blur what's behind buttons, like frosted glass.",
                               @"YTKACE.Preference.Appearance.ButtonFrost"),
            YTKACEPercentSlider(@"Blur Strength", @"YTKACE.Preference.Appearance.ButtonFrostStrength",
                                10.0, 100.0, 10.0, 50.0),
            YTKACEToggleDetail(@"Gradient Buttons",
                               @"Experimental. Buttons fade from Button Color to Gradient Color.",
                               @"YTKACE.Preference.Appearance.ButtonGradient"),
            YTKACEColor(@"Gradient Color", @"YTKACE.Preference.Appearance.ButtonGradientColor", @"#FF4FA3")
        ],
        @[
            YTKACEPickerDetail(@"Font",
                @"Changes the font in YouTube and YTKACE, including video titles. Restart YouTube after changing.",
                YTKACEFontFamilyKey, fontTitles, fontValues, 0),
            YTKACEActionDetail(@"Import Font File", @"Add a .ttf or .otf font from Files.",
                               ^(UIViewController *controller) {
                YTKACEImportFontFile(controller, ^{ fontChanged(controller); });
            }),
            YTKACEActionDetail(@"Choose Installed Font", @"Pick from the fonts on your iPhone.",
                               ^(UIViewController *controller) {
                YTKACEPickInstalledFont(controller, ^{ fontChanged(controller); });
            }),
            YTKACEPercentSlider(@"Text Size", YTKACEFontScaleKey, 80.0, 130.0, 5.0, 100.0)
        ],
        @[
            YTKACEToggleDetail(@"Use iOS Share Sheet", @"Use the iOS share sheet instead of YouTube's.",
                               @"YTKACE.Preference.Sharing.NativeSheet"),
            YTKACEToggleDetail(@"Share at Current Time",
                               @"Links shared from the iOS share sheet start where you are in the video.",
                               @"YTKACE.Preference.Sharing.Timestamp"),
            YTKACEToggleDetail(@"Clean Copied Links",
                               @"Removes tracking like si= from links you copy or share.",
                               @"YTKACE.Preference.Sharing.CleanLinks"),
            YTKACEToggleDetail(@"Open Links Directly",
                               @"Skips YouTube's redirect page when you open a link from a description or comment.",
                               @"YTKACE.Preference.Sharing.DirectLinks"),
            YTKACEToggle(@"Hold Avatar to Enlarge", @"YTKACE.Preference.Profiles.Preview", @"", @""),
            YTKACEToggleDetail(@"Save Post Images",
                @"Adds a save button when you open an image from a community post.",
                @"YTKACE.Preference.Posts.SaveImage"),
            YTKACEToggleDetail(@"Hold to Copy Text", @"Hold a post or comment to copy its text.",
                               @"YTKACE.Preference.Posts.CopyText"),
            YTKACEToggleDetail(@"Mini Player for Kids Videos",
                @"Allow the mini player on made-for-kids videos.",
                @"YTKACE.Preference.Playback.KidsMiniPlayer")
        ],
        @[
            YTKACEToggleDetail(@"Remove Search History", @"Hides past searches. Searches are still saved.",
                               @"YTKACE.Preference.Privacy.SearchHistoryDisabled"),
            YTKACEToggle(@"Hide Voice Search", @"YTKACE.Preference.Search.VoiceButtonHidden", @"", @""),
            YTKACEToggleDetail(@"Block Premium Prompts", @"Also hides \"Are you still watching?\" and upgrade dialogs.",
                               @"YTKACE.Preference.Ads.PremiumPromosHidden"),
            YTKACEToggleDetail(@"Hide YouTube Pop-up Messages",
                @"Hides the small messages YouTube shows at the bottom, like Saved to Watch later.",
                @"YTKACE.Preference.App.HUDAlertsHidden"),
            YTKACEToggleDetail(@"Skip Age Gate", @"Skip the age check screen. Some videos may still be blocked.",
                               @"YTKACE.Preference.Content.AgeGateBypass")
        ]
    ], @[YTKACELocalized(@"LANGUAGE"), YTKACELocalized(@"APPEARANCE"), YTKACELocalized(@"BACKGROUND IMAGE"),
         YTKACELocalized(@"BUTTONS & CARDS"), YTKACELocalized(@"FONT"), YTKACELocalized(@"SHARING & EXTRAS"),
         YTKACELocalized(@"PRIVACY & PROMPTS")]);
}

static NSDictionary *YTKACEBackupDefinition(void) {
    YTKACEAction backup = ^(UIViewController *controller) {
        [(YTKACEOptionsController *)controller beginBackup];
    };
    YTKACEAction restore = ^(UIViewController *controller) {
        [(YTKACEOptionsController *)controller beginRestore];
    };
    YTKACEInfoProvider last = ^NSString *{
        NSDate *date = [NSUserDefaults.standardUserDefaults objectForKey:YTKACELastBackupDateKey];
        if (![date isKindOfClass:NSDate.class]) return YTKACELocalized(@"Never");
        NSString *when = [NSDateFormatter localizedStringFromDate:date
                                                        dateStyle:NSDateFormatterMediumStyle
                                                        timeStyle:NSDateFormatterShortStyle];
        long long size = [[NSUserDefaults.standardUserDefaults objectForKey:YTKACELastBackupSizeKey] longLongValue];
        if (size <= 0) return when;
        return [NSString stringWithFormat:@"%@ · %@", when,
            [NSByteCountFormatter stringFromByteCount:size countStyle:NSByteCountFormatterCountStyleFile]];
    };
    YTKACEInfoProvider settings = ^NSString *{
        // Only values that differ from YTKACE's defaults.
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSDictionary *values = defaults.dictionaryRepresentation;
        NSDictionary *registered = [defaults volatileDomainForName:NSRegistrationDomain];
        NSUInteger count = 0;
        for (NSString *key in values) {
            if (![key hasPrefix:@"YTKACE.Preference."]) continue;
            if (![values[key] isEqual:registered[key]]) count++;
        }
        return [NSString stringWithFormat:YTKACELocalized(@"%lu changed"), (unsigned long)count];
    };
    YTKACEInfoProvider downloads = ^NSString *{
        NSURL *folder = [YTKACEApplicationSupportDirectory() URLByAppendingPathComponent:@"Downloads"
                                                                             isDirectory:YES];
        NSDirectoryEnumerator<NSURL *> *items = [NSFileManager.defaultManager enumeratorAtURL:folder
            includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                               options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
        unsigned long long bytes = 0;
        NSUInteger files = 0;
        for (NSURL *URL in items) {
            NSNumber *regular = nil, *size = nil;
            [URL getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
            if (!regular.boolValue) continue;
            [URL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
            bytes += size.unsignedLongLongValue;
            files++;
        }
        NSString *total = [NSByteCountFormatter stringFromByteCount:(long long)bytes
                                                         countStyle:NSByteCountFormatterCountStyleFile];
        if (files == 1) return [NSString stringWithFormat:YTKACELocalized(@"1 file · %@"), total];
        return [NSString stringWithFormat:YTKACELocalized(@"%lu files · %@"), (unsigned long)files, total];
    };
    return YTKACEPageDefinition(@"backup", @"Backup", @[
        @[
            YTKACEActionDetail(@"Back Up", @"Save settings and media to a ZIP file.", backup),
            YTKACEActionDetail(@"Restore", @"Open a YTKACE backup from Files.", restore)
        ],
        @[
            YTKACEInfo(@"Last Backup", last),
            YTKACEInfo(@"Settings", settings),
            YTKACEInfo(@"Downloads", downloads)
        ]
    ], @[YTKACELocalized(@"BACKUP"), YTKACELocalized(@"INCLUDED")]);
}

// When a downloaded playlist was last looked at for additions.
static NSString *YTKACESyncCheckedText(NSDate *date) {
    if (![date isKindOfClass:NSDate.class]) return YTKACELocalized(@"Never checked");
    return [NSString stringWithFormat:YTKACELocalized(@"Checked %@"),
        [NSDateFormatter localizedStringFromDate:date
                                       dateStyle:NSDateFormatterShortStyle
                                       timeStyle:NSDateFormatterShortStyle]];
}

// How many playlists are written down, and when the newest check was, for the
// row that opens the list. Worked out each time the page shows.
static NSString *YTKACESyncedPlaylistsSummary(void) {
    NSArray<YTKACESyncedPlaylist *> *playlists = YTKACESyncedPlaylists();
    if (playlists.count == 0) return YTKACELocalized(@"No playlists");
    NSDate *latest = nil;
    for (YTKACESyncedPlaylist *playlist in playlists) {
        NSDate *checked = playlist.checkedAt;
        if (![checked isKindOfClass:NSDate.class]) continue;
        if (latest == nil || [checked compare:latest] == NSOrderedDescending) latest = checked;
    }
    return [NSString stringWithFormat:@"%@ · %@",
        [NSString stringWithFormat:YTKACELocalized(@"%lu playlists"),
            (unsigned long)playlists.count],
        YTKACESyncCheckedText(latest)];
}

// The playlists that were downloaded into the library and can be kept up to
// date. A tap looks for what was added to one. Forgetting one leaves its files
// alone; only the note of which playlist they came from goes.
@interface YTKACESyncedPlaylistsController : UITableViewController
@end

@implementation YTKACESyncedPlaylistsController {
    NSArray<YTKACESyncedPlaylist *> *_playlists;
}

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self != nil) self.title = YTKACELocalized(@"Downloaded Playlists");
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // The check a tap starts ends while the list is still showing, and so may
    // the download it leads to: each row says how many files there are.
    for (NSNotificationName name in @[YTKACESyncedPlaylistsDidChangeNotification,
                                      @"YTKACEDownloadLibraryChanged"]) {
        [NSNotificationCenter.defaultCenter addObserver:self
            selector:@selector(playlistsChanged) name:name object:nil];
    }
}

- (void)playlistsChanged {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self playlistsChanged]; });
        return;
    }
    _playlists = YTKACESyncedPlaylists();
    [self.tableView reloadData];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (YTKACEOwnsNavigationController(self.navigationController)) {
        [self.navigationController setNavigationBarHidden:NO animated:NO];
    }
    YTKACEApplyAppearance(self);
    self.tableView.backgroundColor = YTKACESettingsBackground();
    _playlists = YTKACESyncedPlaylists();
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return (NSInteger)MAX(_playlists.count, 1);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return _playlists.count == 0
        ? YTKACELocalized(@"On the Downloads page, set Download Button to anything but Off and turn on Playlist Download Button. Then open a playlist in YouTube and tap the download button at the top right. A playlist you download into the library is listed here; tap it to look for new videos. One you downloaded before is listed once you pick Check for Updates in its download menu.")
        : YTKACELocalized(@"Tap a playlist to look for new videos. Swipe left to forget it; its files stay in the library.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"YTKACESyncedPlaylistCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                  reuseIdentifier:identifier];
    cell.backgroundColor = YTKACESettingsCellBackground();
    cell.textLabel.font = [UIFont systemFontOfSize:17.0];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12.0];
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (_playlists.count == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryView = nil;
        cell.textLabel.text = YTKACELocalized(@"No playlists");
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = @"";
        return cell;
    }
    YTKACESyncedPlaylist *playlist = _playlists[(NSUInteger)indexPath.row];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIImageView *glyph = [[UIImageView alloc]
        initWithImage:[UIImage systemImageNamed:@"arrow.triangle.2.circlepath"]];
    glyph.tintColor = YTKACEAccentColor();
    cell.accessoryView = glyph;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.text = playlist.title.length != 0 ? playlist.title : playlist.folder;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (playlist.category.length != 0) [parts addObject:YTKACELocalized(playlist.category)];
    [parts addObject:[NSString stringWithFormat:YTKACELocalized(@"%lu videos"),
        (unsigned long)YTKACESyncedPlaylistFileCount(playlist)]];
    [parts addObject:YTKACESyncCheckedText(playlist.checkedAt)];
    if (playlist.pendingIDs.count != 0) {
        [parts addObject:[NSString stringWithFormat:YTKACELocalized(@"%lu to download"),
            (unsigned long)playlist.pendingIDs.count]];
    }
    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ((NSUInteger)indexPath.row >= _playlists.count) return;
    YTKACEPresentPlaylistUpdate(_playlists[(NSUInteger)indexPath.row], self);
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    (void)indexPath;
    return _playlists.count != 0;
}

- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete || _playlists.count == 0) return;
    YTKACESyncedPlaylist *playlist = _playlists[(NSUInteger)indexPath.row];
    YTKACEForgetSyncedPlaylist(playlist.playlistID, playlist.category);
    _playlists = YTKACESyncedPlaylists();
    // The list falls back to one "no playlists" row, so it is redrawn whole.
    [tableView reloadData];
}

@end

UIViewController *YTKACEMakeSyncedPlaylistsController(void) {
    YTKACESyncedPlaylistsController *list = [YTKACESyncedPlaylistsController new];
    __weak YTKACESyncedPlaylistsController *weakList = list;
    list.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                      primaryAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            [weakList dismissViewControllerAnimated:YES completion:nil];
        }]];
    return list;
}

static NSDictionary *YTKACEDownloadsDefinition(void) {
    YTKACEAction importMedia = ^(UIViewController *controller) {
        [(YTKACEOptionsController *)controller chooseImportCategory];
    };
    YTKACEAction explainBacking = ^(UIViewController *controller) {
        NSString *message = YTKACELocalized(@"Open a video, tap the download button, and pick Backing Track Only. For a file you already have, tap ⋮ beside it in the YTKACE tab and pick Separate Vocals and Backing.");
        if (!YTKACEStemSeparationAvailable()) {
            message = YTKACELocalized(@"Separating audio needs iOS 17 or later.");
        } else if (!YTKACEDownloadsEnabled()) {
            message = YTKACELocalized(@"To make one from a video, first set Download Button on this page to anything but Off. A file you already have can be taken apart as it is: tap ⋮ beside it in the YTKACE tab and pick Separate Vocals and Backing.");
        }
        [(YTKACEOptionsController *)controller showResult:YTKACELocalized(@"Make a Backing Track")
                                                  message:message];
    };
    YTKACEAction clearCache = ^(UIViewController *controller) {
        NSFileManager *manager = NSFileManager.defaultManager;
        NSURL *cache = [YTKACEApplicationSupportDirectory()
            URLByAppendingPathComponent:@"Cache"
                            isDirectory:YES];
        NSUInteger freed = 0;
        NSDirectoryEnumerator *walker = [manager enumeratorAtURL:cache
            includingPropertiesForKeys:@[NSURLTotalFileAllocatedSizeKey]
                               options:0 errorHandler:nil];
        for (NSURL *child in walker) {
            NSNumber *size = nil;
            [child getResourceValue:&size forKey:NSURLTotalFileAllocatedSizeKey
                              error:nil];
            freed += size.unsignedIntegerValue;
        }
        [manager removeItemAtURL:cache error:nil];
        YTKACEWaybackForgetAll();
        // A card on screen is still working on its files, or keeps them for Retry.
        if (YTKACEDownloadProgressView.sharedView.jobSnapshot.count == 0) {
            freed += YTKACEPurgeDownloadScratch(YES);
        }
        // Fetched again the next time it's needed.
        freed += (NSUInteger)YTKACEPurgeStemModel();
        freed += YTKACEPurgeSystemCaches();
        NSString *summary = freed == 0
            ? YTKACELocalized(@"Nothing to clear.")
            : [NSString stringWithFormat:YTKACELocalized(@"Freed %@."),
               [NSByteCountFormatter stringFromByteCount:(long long)freed
                   countStyle:NSByteCountFormatterCountStyleFile]];
        [(YTKACEOptionsController *)controller
            showResult:YTKACELocalized(@"Cache Cleared") message:summary];
    };
    NSString *syncWords = @"playlist sync automatic update new videos batch";
    NSString *postWords = @"upload clip range trim cut share channel";
    NSString *backingWords = @"karaoke instrumental backing track off vocal vocals voice song remove";
    return YTKACEPageDefinition(@"downloads", @"Downloads", @[
        @[
            YTKACEPickerDetail(@"Download Button",
                         @"Where it goes. Off takes it off videos and playlists and stops the daily playlist check. The button on Shorts has its own switch, on the Shorts page.",
                         @"YTKACE.Preference.Downloads.Placement",
                         @[@"Off", @"Player overlay", @"YouTube's button", @"Both"],
                         @[@0, @1, @2, @3], 0),
            YTKACEPicker(@"Save Videos To",
                         @"YTKACE.Preference.Downloads.SaveLocation",
                         @[@"YTKACE Library", @"Photos", @"Ask", @"Share Sheet"],
                         @[@0, @1, @2, @3], 0, @"", @""),
            YTKACEInput(@"Photos Album",
                        @"Videos saved to Photos go into this album. It needs full access to Photos in the iPhone's settings. Leave it empty to skip the album.",
                        @"YTKACE.Preference.Downloads.PhotosAlbum", @"None"),
            YTKACEPicker(@"Save Audio To",
                         @"YTKACE.Preference.Downloads.AudioSaveLocation",
                         @[@"YTKACE Library", @"Photos", @"Ask", @"Share Sheet"],
                         @[@0, @1, @2, @3], 0, @"", @""),
            YTKACEPickerDetail(@"Video Quality",
                @"Skip the quality list and use the best at or below this. For 1440p and up, turn off Compatible MP4 below. Playlists always ask.",
                @"YTKACE.Preference.Downloads.DefaultQuality",
                @[@"Ask", @"Best", @"2160p", @"1440p", @"1080p", @"720p", @"480p", @"360p"],
                @[@0, @(-1), @2160, @1440, @1080, @720, @480, @360], 0),
            YTKACEPickerDetail(@"Audio Language",
                @"Skip the language list and use the video's default audio.",
                @"YTKACE.Preference.Downloads.DefaultAudio",
                @[@"Ask", @"Default Track"], @[@0, @1], 0),
            YTKACEPickerDetail(@"Download Pitch",
                @"Same as Playback saves at the player's pitch, and at its speed too when both are changed the same way. The download menu's Pitch row changes it for one download. Playlists are always saved with their original sound.",
                YTKACEDownloadPitchKey,
                @[@"Off", @"Same as Playback"], @[@0, @1], 0),
            YTKACEToggleDetail(@"Include Subtitles",
                               @"Embed captions into downloaded videos.",
                               @"YTKACE.Preference.Downloads.Subtitles"),
            YTKACEToggleDetail(@"Compatible MP4",
                @"Save videos as H.264 and AAC so they play anywhere, like on a PC or in editing apps. Up to 1080p.",
                @"YTKACE.Preference.Downloads.CompatibleMP4"),
            YTKACEToggleDetail(@"Resume Where You Left Off",
                @"Downloaded videos and audio continue from where you stopped. Off starts them from the beginning.",
                @"YTKACE.Preference.Downloads.ResumePlayback"),
            YTKACEToggleDetail(@"Keep Downloading in Background",
                @"Downloads keep going after you leave YouTube. Uses a little more battery.",
                @"YTKACE.Preference.Downloads.KeepRunning"),
            YTKACEPickerDetail(@"Download Method",
                @"SABR is the default. Use TV Client or Direct if downloads fail.",
                @"YTKACE.Preference.Downloads.Method",
                @[@"SABR", @"TV Client", @"Direct"], @[@0, @2, @1], 0),
            YTKACEActionDetail(@"Import", @"Add video, audio, Shorts, artwork, or subtitles.", importMedia),
            YTKACEActionDetail(@"Diagnostic Log",
                               @"What YTPRO recorded. Copy it and send it when something doesn't work.",
                               ^(UIViewController *controller) {
                [controller.navigationController pushViewController:YTKACEMakeDownloadLogController() animated:YES];
            })
        ],
        // A row's own text is cut after two lines, so how these two work is
        // told under them.
        @[
            YTKACEWithKeywords(YTKACEToggleDetail(@"Playlist Download Button",
                @"Show a button on a playlist's page that downloads all of it.",
                @"YTKACE.Preference.Downloads.PlaylistEnabled"), syncWords),
            YTKACEWithKeywords(YTKACEToggleDetail(@"Check Playlists for Updates",
                @"Once a day while YouTube is open, looks for videos added to the playlists below, and tells you once you aren't watching anything. It doesn't look while Download Button above is Off.",
                @"YTKACE.Preference.Downloads.PlaylistSyncCheck"), syncWords),
            YTKACEWithFooter(
                YTKACEWithKeywords(YTKACEActionDetail(@"Downloaded Playlists",
                    YTKACESyncedPlaylistsSummary(), ^(UIViewController *controller) {
                    [controller.navigationController
                        pushViewController:[YTKACESyncedPlaylistsController new] animated:YES];
                }), syncWords),
                @"A playlist you download into the library is remembered. To look for videos added "
                @"since, or ones that failed to download, tap it in Downloaded Playlists, or tap ⋮ "
                @"beside its folder in the YTKACE tab and pick Check for Updates. Nothing is "
                @"downloaded until you choose it, and what you choose goes into the same folder at "
                @"the same quality, or at the best one for a playlist an earlier version "
                @"downloaded. Videos you leave out in Select videos aren't offered again. With "
                @"Later, they come up the next time you pick Check for Updates; the daily check "
                @"tells you about a video only once. If a playlist an earlier version downloaded "
                @"isn't in the list, tap the download button on its page and pick Check for "
                @"Updates, and it joins the list.")
        ],
        @[
            YTKACEWithKeywords(YTKACEPickerDetail(@"Clip Privacy",
                         @"What a post starts with. You can change it for each post.",
                         @"YTKACE.Preference.Clips.Privacy",
                         @[@"Private", @"Unlisted", @"Public"], @[@0, @1, @2], 0), postWords),
            YTKACEWithKeywords(YTKACETemplateInput(
                YTKACEInput(@"Clip Title", @"The title that is filled in when you post.",
                            @"YTKACE.Preference.Clips.TitleTemplate", @"{title}【{start}〜{end}】"),
                @"{title} is the video's title, {channel} its channel, {start} and {end} the range, "
                @"and {date} today's date. Leave it empty to go back to the default.", YES), postWords),
            YTKACEWithKeywords(YTKACETemplateInput(
                YTKACEInput(@"Clip Description", @"Goes with every post. {url} is the original video's link.",
                            @"YTKACE.Preference.Clips.DescriptionTemplate", @"None"),
                @"{url} is the original video's link; {title}, {channel}, {start}, {end} and {date} "
                @"work here too. <br> starts a new line. Leave it empty to post without a "
                @"description.", NO), postWords),
            YTKACEWithFooter(
                YTKACEWithKeywords(YTKACEToggleDetail(@"Add #Shorts",
                    @"Adds #Shorts to the title that is filled in. YouTube makes a Short only from vertical or square clips up to 3 minutes.",
                    @"YTKACE.Preference.Clips.ShortsTag"), postWords),
                @"Part of a video or a Short can be posted to your channel. A video's download "
                @"button needs Download Button above to be anything but Off; Shorts have a button "
                @"of their own. In the download menu, pick Download or Post a Range, set the "
                @"range, and choose Post to YouTube at the bottom. Check the privacy and the title "
                @"there, then tap the button; if it asks where to save, or for a quality, an audio "
                @"track or subtitles, posting starts once you've picked. The title is filled in "
                @"from here until you edit it. What you post is also saved where videos are saved.")
        ],
        @[
            YTKACEToggleDetail(@"Download Live Activity",
                @"Show download progress on the Lock Screen and in the Dynamic Island.",
                @"YTKACE.Preference.LiveActivity.Downloads"),
            YTKACEToggleDetail(@"Now Playing Live Activity",
                @"Show the playing video on the Lock Screen and in the Dynamic Island.",
                @"YTKACE.Preference.LiveActivity.NowPlaying"),
            YTKACEActionDetail(@"Test Live Activity", @"Shows a sample and tells you if iOS refused it.",
                               ^(UIViewController *controller) {
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:YTKACELocalized(@"Test Live Activity")
                                     message:YTKACELiveActivityTestMessage()
                              preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"OK")
                    style:UIAlertActionStyleDefault handler:nil]];
                [controller presentViewController:alert animated:YES completion:nil];
            })
        ],
        @[
            YTKACEWithFooter(
                YTKACEWithKeywords(YTKACEActionDetail(@"Make a Backing Track",
                    @"In a video's download menu, pick Backing Track Only.", explainBacking),
                    backingWords),
                @"The download menu's Backing Track Only saves a video's sound without the voice. "
                @"For a file you already have, tap ⋮ beside it in the YTKACE tab, pick Separate "
                @"Vocals and Backing, and choose what to keep: Backing Track Only, which is "
                @"everything but the voice, or one of the four parts a song comes apart into: "
                @"Vocals, Drums, Bass Line, and Other, which is guitars, pianos, strings, whatever "
                @"is left. There are no more parts than that, so a way of playing, like an arpeggio "
                @"or a solo, can't be asked for. It needs iOS 17 or later and takes from tens of "
                @"seconds to a few minutes a song; ask for several and they're done one after "
                @"another. The first time, about 11 MB is downloaded to get ready. Keep YouTube "
                @"open until it's done; the screen stays on by itself. The result is never "
                @"perfect: a little of the voice stays in the backing track, and the voice keeps "
                @"its echo.")
        ],
        @[
            YTKACEToggleDetail(@"Exclude Downloads from iCloud Backup",
                @"Downloaded videos and audio aren't included in this iPhone's iCloud backup. They stay on the iPhone.",
                @"YTKACE.Preference.Downloads.ExcludeFromBackup"),
            YTKACEToggleDetail(@"Clear Cache at Launch", @"Clear cache when YouTube opens, at most once a day.",
                               @"YTKACE.Preference.Downloads.ClearOnStartup"),
            YTKACEActionDetail(@"Clear Cache Now", @"Delete temporary files and YouTube's cache.", clearCache)
        ]
    ], @[YTKACELocalized(@"DOWNLOADS"), YTKACELocalized(@"PLAYLISTS"),
         YTKACELocalized(@"POST A RANGE TO YOUTUBE"), YTKACELocalized(@"LIVE ACTIVITIES"),
         YTKACELocalized(@"SEPARATE VOCALS AND BACKING"), YTKACELocalized(@"STORAGE")]);
}

static NSDictionary *YTKACEGestureOptionsDefinition(void) {
    NSArray *actionTitles = @[@"None", @"Brightness", @"Volume", @"Brightness + Volume", @"YouTube Volume"];
    NSArray *actionValues = @[@0, @1, @2, @3, @5];
    return YTKACEPageDefinition(@"gestures", @"Gestures", @[
        @[
            YTKACEPicker(@"Left Side", @"YTKACE.Preference.Gestures.LeftAction",
                         actionTitles, actionValues, 0, @"", @""),
            YTKACEPicker(@"Right Side", @"YTKACE.Preference.Gestures.RightAction",
                         actionTitles, actionValues, 0, @"", @""),
            YTKACEPickerDetail(@"YouTube Volume Max",
                               @"YouTube Volume only changes YouTube, not the phone.",
                               @"YTKACE.Preference.Gestures.YouTubeVolumeMax",
                               @[@"100%", @"200%", @"400%", @"800%"], @[@1, @2, @4, @8], 2),
            YTKACEPercentSlider(@"Edge Width",
                                @"YTKACE.Preference.Gestures.ActivationArea",
                                10.0, 50.0, 5.0, 20.0),
            YTKACEToggleDetail(@"Landscape Only",
                               @"Disable gestures while the player is in portrait.",
                               @"YTKACE.Preference.Gestures.LandscapeOnly")
        ],
        @[
            YTKACEToggleDetail(@"Level Indicator",
                               @"Show the current brightness or volume level.",
                               @"YTKACE.Preference.Gestures.HUDEnabled"),
            YTKACEPicker(@"Indicator Size", @"YTKACE.Preference.Gestures.HUDSize",
                         @[@"Compact", @"Standard", @"Large"], @[@0, @1, @2],
                         1, @"", @""),
            YTKACEPicker(@"Indicator Position", @"YTKACE.Preference.Gestures.HUDPosition",
                         @[@"Top", @"Center", @"Bottom"], @[@0, @1, @2],
                         0, @"", @"")
        ],
        @[
            YTKACEToggleDetail(@"Turn Off Double Tap", @"Double tapping the video does nothing.",
                               @"YTKACE.Preference.Overlay.DoubleTapDisabled"),
            YTKACEToggle(@"Custom Double-Tap Skip", @"YTKACE.Preference.Playback.CustomDoubleTap", @"", @""),
            YTKACEStepper(@"Seconds", @"YTKACE.Preference.Playback.DoubleTapSeconds", 5.0, 60.0, 5.0, 10.0)
        ],
        @[
            YTKACEToggleDetail(@"Hold to Seek", @"Hold the left or right side to rewind or fast-forward.",
                               @"YTKACE.Preference.Gestures.HoldToSeek"),
            YTKACESlider(@"Seek Step", @"YTKACE.Preference.Gestures.HoldSeekSeconds", 1.0, 60.0, 1.0, 10.0),
            YTKACEToggleDetail(@"Tap to Seek", @"Tap the progress bar to jump to that point.",
                               @"YTKACE.Preference.Playback.TapToSeek"),
            YTKACEToggleDetail(@"Swipe to Seek", @"Swipe left or right on the video to rewind or fast-forward.",
                               @"YTKACE.Preference.Gestures.SwipeToSeek"),
            YTKACEPickerDetail(@"Swipe Range", @"How far a swipe across the video seeks.",
                @"YTKACE.Preference.Gestures.SwipeSeekRange",
                @[@"30 Seconds", @"1 Minute", @"90 Seconds", @"3 Minutes", @"5 Minutes", @"Whole Video"],
                @[@30, @60, @90, @180, @300, @0], 2),
            YTKACEPickerDetail(@"Whole Video Limit", @"With Whole Video, long videos seek at most this far per swipe.",
                @"YTKACE.Preference.Gestures.SwipeSeekWholeLimit",
                @[@"Off", @"3 Minutes", @"5 Minutes", @"10 Minutes", @"20 Minutes"],
                @[@0, @180, @300, @600, @1200], 0),
            YTKACEToggleDetail(@"Two-Finger Tap to Pause",
                               @"Tap the video with two fingers to pause or play.",
                               @"YTKACE.Preference.Gestures.TwoFingerTap")
        ]
    ], @[YTKACELocalized(@"SWIPE ON EDGES"), YTKACELocalized(@"LEVEL INDICATOR"),
         YTKACELocalized(@"DOUBLE TAP"), YTKACELocalized(@"SEEK")]);
}

UIViewController *YTKACEMakeTabBarOptionsController(void) {
    return [YTKACETabEditorController new];
}

NSArray<NSDictionary *> *YTKACESettingsMenu(void) {
    NSMutableArray *look = [NSMutableArray arrayWithArray:@[
        @{@"id": @"watch", @"title": @"Watch Page", @"detail": @"Comments, suggestions, and the button row", @"symbol": @"rectangle.on.rectangle"},
        @{@"id": @"feed", @"title": @"Home & Feed", @"detail": @"Home redesign, shelves, mixes, and posts", @"symbol": @"house"},
        @{@"id": @"shorts", @"title": @"Shorts", @"detail": @"Playback, limit, and buttons", @"symbol": @"shorts"},
        @{@"id": @"shortslayout", @"title": @"Shorts Button Layout",
          @"detail": @"Move the side buttons right, left or top, or hide them",
          @"symbol": @"rectangle.portrait.on.rectangle.portrait"},
        @{@"id": @"tabs", @"title": @"Tabs", @"detail": @"Choose, reorder, and rename tabs", @"symbol": @"rectangle.bottomthird.inset.filled"},
        @{@"id": @"topbar", @"title": @"Top Bar", @"detail": @"Logo, buttons, and status bar", @"symbol": @"rectangle.topthird.inset.filled"}
    ]];
    if (YTKACELiquidGlassAvailable()) {
        [look addObject:@{@"id": @"glass", @"title": @"Liquid Glass", @"detail": @"Tab bar, menus, toasts, and player", @"symbol": @"drop"}];
    }
    return @[
        @{@"header": @"PLAYBACK", @"rows": @[
            @{@"id": @"player", @"title": @"Player", @"detail": @"Buttons, speed, background audio, and controls", @"symbol": @"play.rectangle"},
            @{@"id": @"audio", @"title": @"Audio", @"detail": @"Equalizer, reverb, stereo width, and quieter vocals", @"symbol": @"waveform"},
            @{@"id": @"quality", @"title": @"Video Quality", @"detail": @"Default quality on Wi-Fi and mobile data", @"symbol": @"sparkles.tv"},
            @{@"id": @"captions", @"title": @"Captions", @"detail": @"Captions on or off, language, and transcript", @"symbol": @"captions.bubble"},
            @{@"id": @"gestures", @"title": @"Gestures", @"detail": @"Brightness, volume, double tap, and seeking", @"symbol": @"hand.draw"},
            @{@"id": @"sponsorblock", @"title": @"SponsorBlock", @"detail": @"Skip or mark sponsored segments", @"symbol": @"sponsor"}
        ]},
        @{@"header": @"LOOK & LAYOUT", @"rows": look},
        @{@"header": @"APP", @"rows": @[
            @{@"id": @"downloads", @"title": @"Downloads", @"detail": @"Where to save, playlists, posting, and backing tracks", @"symbol": @"arrow.down.circle"},
            @{@"id": @"backup", @"title": @"Backup", @"detail": @"Back up and restore settings and downloads", @"symbol": @"arrow.clockwise.icloud"},
            @{@"id": @"general", @"title": @"General", @"detail": @"Language, appearance, privacy, and prompts", @"symbol": @"gearshape"}
        ]}
    ];
}

static NSDictionary *YTKACEDefinitionForPage(NSString *pageID) {
    if ([pageID isEqualToString:@"sponsorblock"]) return YTKACESponsorBlockDefinition();
    if ([pageID isEqualToString:@"player"]) return YTKACEPlayerDefinition();
    if ([pageID isEqualToString:@"audio"]) return YTKACEAudioDefinition();
    if ([pageID isEqualToString:@"quality"]) return YTKACEQualityDefinition();
    if ([pageID isEqualToString:@"captions"]) return YTKACECaptionsDefinition();
    if ([pageID isEqualToString:@"gestures"]) return YTKACEGestureOptionsDefinition();
    if ([pageID isEqualToString:@"watch"]) return YTKACEWatchPageDefinition();
    if ([pageID isEqualToString:@"feed"]) return YTKACEFeedDefinition();
    if ([pageID isEqualToString:@"shorts"]) return YTKACEShortsOptionsDefinition();
    if ([pageID isEqualToString:@"topbar"]) return YTKACETopBarDefinition();
    if ([pageID isEqualToString:@"glass"]) return YTKACEGlassOptionsDefinition();
    if ([pageID isEqualToString:@"general"]) return YTKACEGeneralDefinition();
    if ([pageID isEqualToString:@"downloads"]) return YTKACEDownloadsDefinition();
    if ([pageID isEqualToString:@"backup"]) return YTKACEBackupDefinition();
    return nil;
}

UIViewController *YTKACEMakeSettingsPage(NSString *pageID) {
    if ([pageID isEqualToString:@"tabs"]) return YTKACEMakeTabBarOptionsController();
    if ([pageID isEqualToString:@"shortslayout"]) return [YTKACEShortsLayoutController new];
    NSDictionary *definition = YTKACEDefinitionForPage(pageID);
    return definition != nil ? YTKACEPageFromDefinition(definition) : nil;
}

UIViewController *YTKACEMakeSponsorBlockController(void) { return YTKACEMakeSettingsPage(@"sponsorblock"); }
UIViewController *YTKACEMakePlayerControlsController(void) { return YTKACEMakeSettingsPage(@"player"); }
UIViewController *YTKACEMakeOverlayOptionsController(void) { return YTKACEMakeSettingsPage(@"watch"); }
UIViewController *YTKACEMakeStreamingOptionsController(void) { return YTKACEMakeSettingsPage(@"quality"); }
UIViewController *YTKACEMakeNavigationOptionsController(void) { return YTKACEMakeSettingsPage(@"topbar"); }
UIViewController *YTKACEMakeGlassOptionsController(void) { return YTKACEMakeSettingsPage(@"glass"); }
UIViewController *YTKACEMakeShortsOptionsController(void) { return YTKACEMakeSettingsPage(@"shorts"); }
UIViewController *YTKACEMakeMiscOptionsController(void) { return YTKACEMakeSettingsPage(@"general"); }
UIViewController *YTKACEMakeGestureOptionsController(void) { return YTKACEMakeSettingsPage(@"gestures"); }

NSArray<NSDictionary *> *YTKACEAllPageDefinitions(void) {
    NSMutableArray *pages = [NSMutableArray array];
    for (NSDictionary *section in YTKACESettingsMenu()) {
        for (NSDictionary *row in section[@"rows"]) {
            NSDictionary *definition = YTKACEDefinitionForPage(row[@"id"]);
            if (definition != nil) [pages addObject:definition];
        }
    }
    [pages addObject:YTKACEPageDefinition(@"tabs", @"Tabs", @[
        @[
            YTKACEWithFooter(YTKACEToggle(@"iPhone Duo System Tab Bar", @"YTKACE.Preference.Tabs.DuoNativeBar", @"", @""),
                             @"Shows the tabs in the iPhone Duo's own tab bar: the vertical bar, which expands with labels when held, or the floating bar at the bottom when unfolded upright."),
            YTKACEToggle(@"Hide Tab Labels", @"YTKACE.Preference.Tabs.LabelsHidden", @"", @""),
            YTKACEToggleDetail(@"Hide Tab Dots", @"Hide the red dot on tabs with new content.",
                               @"YTKACE.Preference.Tabs.DotsHidden"),
            YTKACEToggle(@"Don't Open App in Shorts", @"YTKACE.Preference.Shorts.PreventAutoOpen", @"", @""),
            YTKACEPicker(@"Frosted Tab Bar", @"YTKACE.Preference.Tabs.Frosted",
                         @[@"Default", @"On", @"Off"], @[@0, @1, @2], 0, @"", @""),
            YTKACEPicker(@"Selected Tab Color", @"YTKACE.Preference.Tabs.SelectedTint",
                         @[@"Off", @"Text Only", @"Text and Icon"],
                         @[@0, @1, @2], 0, @"", @""),
            YTKACEColor(@"Color", @"YTKACE.Preference.Tabs.SelectedTintColor", @"#0A84FF")
        ]
    ], @[YTKACELocalized(@"MAIN")])];
    return pages;
}

UIViewController *YTKACEMakeCreditsController(void) {
    UILabel *label = [UILabel new];
    // Based on YTKACE (MIT): its credit stays as it was.
    label.text = [NSString stringWithFormat:@"%@\n\n%@", YTKACEBrandName,
        @"Based on YTKACE\ngithub.com/itzzace/ytkace\nClean-room implementation\nMIT licensed code\nBuilt by Epic"];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.textColor = UIColor.secondaryLabelColor;
    UIViewController *controller = [UIViewController new];
    controller.title = YTKACELocalized(@"Credits");
    controller.view.backgroundColor = YTKACESettingsBackground();
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [controller.view addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
        [label.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor],
        [label.leadingAnchor constraintGreaterThanOrEqualToAnchor:controller.view.leadingAnchor constant:24.0],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:controller.view.trailingAnchor constant:-24.0]
    ]];
    return controller;
}

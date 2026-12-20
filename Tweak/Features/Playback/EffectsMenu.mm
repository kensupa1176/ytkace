#import "EffectsMenu.h"
#import "AudioEffects.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Notice.h"
#import "../../UI/OverlayButtonHost.h"
#import "../Downloads/DownloadLog.h"

#import <math.h>

// The player's Audio button and the sheet behind it. The sound itself is made
// by AudioEffects.mm; this only stores the settings, which it picks up through
// YTKACEPreferencesDidChangeNotification.

NSString *const YTKACEEffectsButtonKey = @"YTKACE.Preference.Player.EffectsButton";

NSArray<NSString *> *YTKACEEqualizerPresetNames(void) {
    return @[@"Off", @"More Bass", @"More Treble", @"Clearer Voice", @"Radio", @"Manual"];
}

NSArray<NSString *> *YTKACEReverbPresetNames(void) {
    return @[@"Off", @"Small Room", @"Hall", @"Cathedral"];
}

NSArray<NSString *> *YTKACELevellerNames(void) {
    return @[@"Off", @"Light", @"Medium", @"Strong"];
}

// Sheet icons are never nil: a nil image in the actions' dictionaries crashes.
static UIImage *YTKACEEffectsIcon(NSString *symbol) {
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightRegular];
    UIImage *image = [UIImage systemImageNamed:symbol withConfiguration:configuration];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] ?: [UIImage new];
}

// An empty icon, so the choices line up with the row that has the mark.
static UIImage *YTKACEEffectsBlankIcon(void) {
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(24.0, 24.0)];
    UIImage *image = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {}];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] ?: [UIImage new];
}

// After YouTube's sheet has gone, so the next one can show.
static void YTKACEEffectsLater(dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), block);
}

// Brought into range the way the sound is (AudioEffects.mm clamps every preset
// it reads), so a stored value from elsewhere shows the row it will be heard as.
static NSInteger YTKACEEffectsIndexIn(NSArray<NSString *> *names, NSInteger index) {
    if (names.count == 0) return 0;
    return MIN((NSInteger)names.count - 1, MAX((NSInteger)0, index));
}

static NSString *YTKACEEffectsNameAt(NSArray<NSString *> *names, NSInteger index) {
    if (names.count == 0) return YTKACELocalized(@"Off");
    return YTKACELocalized(names[(NSUInteger)YTKACEEffectsIndexIn(names, index)]);
}

// One preset list as its own sheet: the stored one is checked, and picking a
// row saves it. 0...names.count - 1 are the values AudioEffects.mm reads.
static void YTKACEPresentEffectChoice(NSString *title,
                                      NSString *key,
                                      NSArray<NSString *> *names,
                                      UIView *sourceView) {
    const NSInteger current =
        YTKACEEffectsIndexIn(names, [YTKACEPreferenceObject(key) integerValue]);
    UIImage *blank = YTKACEEffectsBlankIcon();
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray arrayWithCapacity:names.count];
    [names enumerateObjectsUsingBlock:^(NSString *name, NSUInteger index, __unused BOOL *stop) {
        [actions addObject:@{
            @"title": YTKACELocalized(name),
            @"icon": blank,
            @"check": @(current == (NSInteger)index),
            @"handler": [^{ YTKACESetPreferenceObject(key, @((NSInteger)index)); } copy]
        }];
    }];
    YTKACEPresentNativeSheet(title, nil, sourceView, actions);
}

// As much of it as the sound will use: AudioEffects.mm holds this to 0...100.
static double YTKACEVocalAmount(void) {
    const double stored = [YTKACEPreferenceObject(YTKACEVocalReduceKey) doubleValue];
    return MIN(100.0, MAX(0.0, stored));
}

// The quarters are enough to choose from while watching, but Settings moves in
// fives, so an amount between them joins the list in its place and keeps the
// mark - the same way the pitch sheet lists a pitch that is not a preset.
static NSArray<NSNumber *> *YTKACEVocalChoices(double current) {
    NSMutableArray<NSNumber *> *amounts = [@[@0.0, @25.0, @50.0, @75.0, @100.0] mutableCopy];
    for (NSUInteger index = 0; index < amounts.count; index++) {
        const double amount = amounts[index].doubleValue;
        if (fabs(amount - current) < 0.5) break;
        if (amount > current) {
            [amounts insertObject:@(current) atIndex:index];
            break;
        }
    }
    return amounts;
}

// How much of the voice is taken out, in the steps worth offering on a sheet.
static void YTKACEPresentVocalChoice(UIView *sourceView) {
    const double current = YTKACEVocalAmount();
    NSArray<NSNumber *> *amounts = YTKACEVocalChoices(current);
    UIImage *blank = YTKACEEffectsBlankIcon();
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray arrayWithCapacity:amounts.count];
    for (NSNumber *amount in amounts) {
        const double value = amount.doubleValue;
        [actions addObject:@{
            @"title": value < 0.5 ? YTKACELocalized(@"Off")
                                  : [NSString stringWithFormat:@"%.0f%%", value],
            @"icon": blank,
            @"check": @(fabs(current - value) < 0.5),
            @"handler": [^{ YTKACESetPreferenceObject(YTKACEVocalReduceKey, @(value)); } copy]
        }];
    }
    YTKACEPresentNativeSheet(YTKACELocalized(@"Quieter Vocals"), nil, sourceView, actions);
}

static NSString *YTKACEVocalValueText(void) {
    const double amount = YTKACEVocalAmount();
    return amount < 0.5 ? YTKACELocalized(@"Off")
                        : [NSString stringWithFormat:@"%.0f%%", amount];
}

void YTKACEPresentEffectsSheet(UIView *sourceView) {
    // The sheet may open seconds later, by which time the player can be gone.
    __weak UIView *weakView = sourceView;
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];

    [actions addObject:@{
        @"title": YTKACELocalized(@"Equalizer"),
        @"value": YTKACEEffectsNameAt(YTKACEEqualizerPresetNames(),
                                      [YTKACEPreferenceObject(YTKACEEqualizerPresetKey) integerValue]),
        @"icon": YTKACEEffectsIcon(@"slider.horizontal.3"),
        @"handler": [^{
            YTKACEEffectsLater(^{
                UIView *source = weakView;
                YTKACEPresentEffectChoice(YTKACELocalized(@"Equalizer"), YTKACEEqualizerPresetKey,
                                          YTKACEEqualizerPresetNames(),
                                          source.window != nil ? source : nil);
            });
        } copy]
    }];

    [actions addObject:@{
        @"title": YTKACELocalized(@"Reverb"),
        @"value": YTKACEEffectsNameAt(YTKACEReverbPresetNames(),
                                      [YTKACEPreferenceObject(YTKACEReverbPresetKey) integerValue]),
        @"icon": YTKACEEffectsIcon(@"waveform.path"),
        @"handler": [^{
            YTKACEEffectsLater(^{
                UIView *source = weakView;
                YTKACEPresentEffectChoice(YTKACELocalized(@"Reverb"), YTKACEReverbPresetKey,
                                          YTKACEReverbPresetNames(),
                                          source.window != nil ? source : nil);
            });
        } copy]
    }];

    [actions addObject:@{
        @"title": YTKACELocalized(@"Even Out Volume"),
        @"value": YTKACEEffectsNameAt(YTKACELevellerNames(),
                                      [YTKACEPreferenceObject(YTKACELevellerKey) integerValue]),
        @"icon": YTKACEEffectsIcon(@"speaker.wave.2"),
        @"handler": [^{
            YTKACEEffectsLater(^{
                UIView *source = weakView;
                YTKACEPresentEffectChoice(YTKACELocalized(@"Even Out Volume"), YTKACELevellerKey,
                                          YTKACELevellerNames(),
                                          source.window != nil ? source : nil);
            });
        } copy]
    }];

    [actions addObject:@{
        @"title": YTKACELocalized(@"Quieter Vocals"),
        @"value": YTKACEVocalValueText(),
        @"icon": YTKACEEffectsIcon(@"mic.slash"),
        @"handler": [^{
            YTKACEEffectsLater(^{
                UIView *source = weakView;
                YTKACEPresentVocalChoice(source.window != nil ? source : nil);
            });
        } copy]
    }];

    // A switch rather than a list: the row says what it is now, and a notice
    // says what it became once the sheet has closed.
    [actions addObject:@{
        @"title": YTKACELocalized(@"Prevent Clipping"),
        @"value": YTKACELocalized(YTKACEFeatureEnabled(YTKACESafeBoostKey) ? @"On" : @"Off"),
        @"icon": YTKACEEffectsIcon(@"shield"),
        @"handler": [^{
            const BOOL wanted = !YTKACEFeatureEnabled(YTKACESafeBoostKey);
            YTKACESetPreference(YTKACESafeBoostKey, wanted);
            YTKACEShowNotice([NSString stringWithFormat:@"%@: %@", YTKACELocalized(@"Prevent Clipping"),
                              YTKACELocalized(wanted ? @"On" : @"Off")]);
        } copy]
    }];

    YTKACEPresentNativeSheet(YTKACELocalized(@"Audio"), nil, sourceView, actions);
}

@interface YTKACEEffectsCoordinator : NSObject
+ (instancetype)sharedCoordinator;
- (void)effectsTapped:(UIButton *)sender;
@end

@implementation YTKACEEffectsCoordinator

+ (instancetype)sharedCoordinator {
    static YTKACEEffectsCoordinator *coordinator;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        coordinator = [YTKACEEffectsCoordinator new];
    });
    return coordinator;
}

- (void)effectsTapped:(UIButton *)sender {
    YTKACEDebugLog(@"effects", @"audio sheet from button");
    YTKACEPresentEffectsSheet(sender);
}

@end

void YTKACEInstallEffectsControls(void) {
    YTKACERegisterOverlayConfigurator(@"effects", ^(__unused UIView *overlay, UIStackView *stack) {
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE Audio", @"waveform",
                                               YTKACEEffectsCoordinator.sharedCoordinator,
                                               @selector(effectsTapped:));
        // Without an image the button is a blank 40pt hole, so an older
        // system's missing symbol falls back to one it is sure to have.
        if ([button imageForState:UIControlStateNormal] == nil) {
            [button setImage:[UIImage systemImageNamed:@"slider.horizontal.3"]
                    forState:UIControlStateNormal];
        }
        button.hidden = !YTKACEFeatureEnabled(YTKACEEffectsButtonKey);
    });
}

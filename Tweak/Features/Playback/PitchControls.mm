#import "PitchControls.h"
#import "PitchShift.h"
#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Assets.h"
#import "../../UI/Notice.h"
#import "../../UI/OverlayButtonHost.h"
#import "../Downloads/DownloadLog.h"

#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>

// The player's − pitch + buttons, next to speed's, and the sheet the number
// opens: presets, Pitch Follows Speed and Reset. The sound itself is changed
// by PitchShift.mm.

NSString *YTKACEPitchLabel(double semitones) {
    NSString *text = YTKACEPitchText(semitones);
    // "+2" has no letters, so right-to-left text would show it as "2+".
    if (UIApplication.sharedApplication.userInterfaceLayoutDirection ==
        UIUserInterfaceLayoutDirectionRightToLeft) {
        return [NSString stringWithFormat:@"\u2066%@\u2069", text];
    }
    return text;
}

NSString *YTKACEPitchChoiceTitle(double semitones) {
    return fabs(semitones) < 0.01 ? YTKACELocalized(@"Original") : YTKACEPitchLabel(semitones);
}

NSArray<NSNumber *> *YTKACEPitchChoices(double current) {
    NSMutableArray<NSNumber *> *choices = [YTKACEPitchPresets() mutableCopy] ?: [NSMutableArray array];
    current = YTKACEClampPitch(current);
    for (NSNumber *choice in choices) {
        if (fabs(choice.doubleValue - current) < 0.01) return choices;
    }
    // A pitch reached with − and + that no preset has still shows, checked.
    NSUInteger index = 0;
    while (index < choices.count && choices[index].doubleValue < current) index++;
    [choices insertObject:@(current) atIndex:index];
    return choices;
}

// Sheet icons are never nil: a nil image in the actions' dictionaries crashes.
static UIImage *YTKACEPitchIcon(NSString *symbol) {
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightRegular];
    UIImage *image = [UIImage systemImageNamed:symbol withConfiguration:configuration];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] ?: [UIImage new];
}

// An empty icon, so the presets line up with the checked one.
static UIImage *YTKACEPitchBlankIcon(void) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(24.0, 24.0)];
    UIImage *image = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {}];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] ?: [UIImage new];
}

// Speed's drawn − and +, made once instead of on every layout.
static UIImage *YTKACEPitchStepImage(BOOL plus) {
    static UIImage *minusImage;
    static UIImage *plusImage;
    if (plus) return plusImage ?: (plusImage = YTKACESpeedButtonImage(YES));
    return minusImage ?: (minusImage = YTKACESpeedButtonImage(NO));
}

// System buttons crossfade title changes, which made fast − and + taps feel
// laggy; the row also makes room when the number gets wider.
static void YTKACESetPitchTitle(UIButton *button, NSString *title) {
    if (button == nil || [title isEqualToString:[button titleForState:UIControlStateNormal]]) return;
    [UIView performWithoutAnimation:^{
        [button setTitle:title forState:UIControlStateNormal];
        [button layoutIfNeeded];
    }];
    YTKACEOverlayButtonResized(button);
}

@interface YTKACEPitchCoordinator : NSObject
+ (instancetype)sharedCoordinator;
// Every player's number button, to retitle them all when the pitch changes.
@property(nonatomic, strong) NSHashTable<UIButton *> *valueButtons;
- (void)applyPitch:(double)semitones;
- (void)decrease;
- (void)increase;
- (void)reset;
- (void)valueTapped:(UIButton *)sender;
- (void)valueHeld:(UILongPressGestureRecognizer *)recognizer;
- (void)refreshTitles;
@end

@implementation YTKACEPitchCoordinator

+ (instancetype)sharedCoordinator {
    static YTKACEPitchCoordinator *coordinator;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        coordinator = [YTKACEPitchCoordinator new];
    });
    return coordinator;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _valueButtons = [NSHashTable weakObjectsHashTable];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(pitchChanged:)
                                                   name:YTKACEPitchDidChangeNotification
                                                 object:nil];
        // The settings page's Pitch picker saves the value directly.
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(preferencesChanged:)
                                                   name:YTKACEPreferencesDidChangeNotification
                                                 object:nil];
    }
    return self;
}

- (void)pitchChanged:(NSNotification *)notification {
    (void)notification;
    [self refreshTitles];
}

- (void)preferencesChanged:(NSNotification *)notification {
    NSString *key = notification.userInfo[@"key"];
    if ([key isKindOfClass:NSString.class] && [key isEqualToString:YTKACEPitchSemitonesKey]) {
        [self refreshTitles];
    }
}

- (void)refreshTitles {
    NSString *title = YTKACEPitchLabel(YTKACEYouTubePitch());
    for (UIButton *button in self.valueButtons.allObjects) {
        YTKACESetPitchTitle(button, title);
    }
}

- (void)applyPitch:(double)semitones {
    YTKACESetYouTubePitch(YTKACEClampPitch(semitones));
    [self refreshTitles];
}

// Whole semitone steps; a half step left by a preset snaps to the next whole one.
- (void)decrease {
    [self applyPitch:ceil(YTKACEYouTubePitch() - 0.001) - 1.0];
}

- (void)increase {
    [self applyPitch:floor(YTKACEYouTubePitch() + 0.001) + 1.0];
}

- (void)reset {
    [self applyPitch:0.0];
}

// Tapping the number opens the sheet. The fullscreen ⋯ menu's Pitch row taps
// it too, so a tap must not reset.
- (void)valueTapped:(UIButton *)sender {
    YTKACEPresentPitchSheet(sender);
}

// Holding the number goes back to the original pitch.
- (void)valueHeld:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    UIButton *button = [recognizer.view isKindOfClass:UIButton.class] ? (UIButton *)recognizer.view : nil;
    button.highlighted = NO;
    [button cancelTrackingWithEvent:nil];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self reset];
}

@end

void YTKACEPresentPitchSheet(UIView *sourceView) {
    YTKACEPitchCoordinator *coordinator = YTKACEPitchCoordinator.sharedCoordinator;
    // Clamped as YTKACEPitchChoices lists it, so its row is the checked one.
    const double current = YTKACEClampPitch(YTKACEYouTubePitch());
    UIImage *check = [YTKACEYouTubeImage(@[@"yt_outline_check_24pt"], @"checkmark")
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] ?: [UIImage new];
    UIImage *blank = YTKACEPitchBlankIcon();
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];
    for (NSNumber *choice in YTKACEPitchChoices(current)) {
        const double semitones = choice.doubleValue;
        [actions addObject:@{
            @"title": YTKACEPitchChoiceTitle(semitones),
            @"icon": fabs(semitones - current) < 0.01 ? check : blank,
            @"handler": [^{ [coordinator applyPitch:semitones]; } copy]
        }];
    }
    [actions addObject:@{
        @"title": YTKACELocalized(@"Pitch Follows Speed"),
        @"value": YTKACELocalized(YTKACEPitchFollowsSpeed() ? @"On" : @"Off"),
        @"icon": YTKACEPitchIcon(@"speedometer"),
        @"handler": [^{
            const BOOL follows = !YTKACEPitchFollowsSpeed();
            YTKACESetPitchFollowsSpeed(follows);
            YTKACEShowNotice([NSString stringWithFormat:@"%@: %@", YTKACELocalized(@"Pitch Follows Speed"),
                              YTKACELocalized(follows ? @"On" : @"Off")]);
        } copy]
    }];
    [actions addObject:@{
        @"title": YTKACELocalized(@"Reset"),
        @"icon": YTKACEPitchIcon(@"arrow.counterclockwise"),
        @"handler": [^{ [coordinator reset]; } copy]
    }];
    YTKACEPresentNativeSheet(YTKACELocalized(@"Pitch"), nil, sourceView, actions);
}

static id YTKACEPitchValue(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

// YouTube's settings sheet is the menu with the Playback speed row, found the
// way YTKACERouteSpeedMenuItem finds it.
static BOOL YTKACEPitchMenuHasSpeedRow(id renderers) {
    if (![renderers isKindOfClass:NSArray.class]) return NO;
    SEL extensionSelector = NSSelectorFromString(@"messageForFieldNumber:");
    for (id item in (NSArray *)renderers) {
        id options = YTKACEPitchValue(YTKACEPitchValue(item, @"elementRenderer"), @"compatibilityOptions");
        if (![options respondsToSelector:extensionSelector]) continue;
        id extension = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(options, extensionSelector, 396644439);
        id identifier = YTKACEPitchValue(extension, @"menuItemIdentifier");
        if ([identifier isKindOfClass:NSString.class] &&
            [identifier isEqualToString:@"menu_item_playback_speed"]) {
            return YES;
        }
    }
    return NO;
}

// Added at the end, like the AI channel report row: inserting between
// YouTube's rows hasn't been tried on a device.
id YTKACEPitchAppendMenuAction(id renderers, id actions, UIView *view) {
    if (!YTKACEMasterEnabled() || !YTKACEPitchMenuHasSpeedRow(renderers)) return actions;
    if (![actions isKindOfClass:NSArray.class] || [actions count] == 0) return actions;
    Class actionClass = NSClassFromString(@"YTActionSheetAction");
    if (actionClass == Nil || ![[actions firstObject] isKindOfClass:actionClass]) return actions;
    SEL makeValued = NSSelectorFromString(@"actionWithTitle:currentValue:iconImage:accessibilityIdentifier:handler:");
    SEL makeSimple = NSSelectorFromString(@"actionWithTitle:iconImage:style:handler:");
    __weak UIView *weakView = [view isKindOfClass:UIView.class] ? view : nil;
    dispatch_block_t handler = ^{
        // After YouTube's sheet is gone, so ours can show.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *source = weakView;
            YTKACEPresentPitchSheet(source.window != nil ? source : nil);
        });
    };
    NSString *title = YTKACELocalized(@"Pitch");
    // "Original" at 0, the way YouTube's speed row says Normal at 1x.
    NSString *value = YTKACEPitchChoiceTitle(YTKACEYouTubePitch());
    UIImage *icon = YTKACEPitchIcon(@"music.note");
    id action = nil;
    if ([actionClass respondsToSelector:makeValued]) {
        action = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
            actionClass, makeValued, title, value, icon, nil, handler);
    } else if ([actionClass respondsToSelector:makeSimple]) {
        action = ((id (*)(id, SEL, id, id, NSInteger, id))objc_msgSend)(
            actionClass, makeSimple, [NSString stringWithFormat:@"%@ · %@", title, value], icon, 0, handler);
    }
    YTKACEDebugLog(@"pitch", @"settings sheet row added=%d count=%lu", (int)(action != nil),
                   (unsigned long)[actions count]);
    if (action == nil) return actions;
    return [(NSArray *)actions arrayByAddingObject:action];
}

// The number between − and +, styled like speed's once per button: white
// semibold text that widens the button rather than shrinking, and a hold
// that resets.
static const void *YTKACEPitchStyledAssociation = &YTKACEPitchStyledAssociation;

static void YTKACEStylePitchValue(UIButton *value) {
    if (objc_getAssociatedObject(value, YTKACEPitchStyledAssociation) != nil) return;
    objc_setAssociatedObject(value, YTKACEPitchStyledAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [value setImage:nil forState:UIControlStateNormal];
    [value setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    value.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    value.titleLabel.adjustsFontSizeToFitWidth = NO;
    value.titleLabel.lineBreakMode = NSLineBreakByClipping;
    for (NSLayoutConstraint *constraint in value.constraints) {
        if (constraint.firstItem == value && constraint.firstAttribute == NSLayoutAttributeWidth &&
            constraint.relation == NSLayoutRelationEqual) {
            constraint.active = NO;
        }
    }
    [value.widthAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
        initWithTarget:YTKACEPitchCoordinator.sharedCoordinator action:@selector(valueHeld:)];
    hold.minimumPressDuration = 0.4;
    [value addGestureRecognizer:hold];
}

void YTKACEInstallPitchControls(void) {
    (void)YTKACEPitchCoordinator.sharedCoordinator;

    YTKACERegisterOverlayConfigurator(@"pitch", ^(__unused UIView *overlay, UIStackView *stack) {
        YTKACEPitchCoordinator *coordinator = YTKACEPitchCoordinator.sharedCoordinator;
        UIButton *minus = YTKACEOverlayButton(stack, @"YTKACE Lower Pitch", @"minus.circle",
                                              coordinator, @selector(decrease));
        UIButton *value = YTKACEOverlayButton(stack, @"YTKACE Pitch", @"music.note",
                                              coordinator, @selector(valueTapped:));
        UIButton *plus = YTKACEOverlayButton(stack, @"YTKACE Raise Pitch", @"plus.circle",
                                             coordinator, @selector(increase));
        UIImage *minusImage = YTKACEPitchStepImage(NO);
        UIImage *plusImage = YTKACEPitchStepImage(YES);
        if ([minus imageForState:UIControlStateNormal] != minusImage) {
            [minus setImage:minusImage forState:UIControlStateNormal];
        }
        if ([plus imageForState:UIControlStateNormal] != plusImage) {
            [plus setImage:plusImage forState:UIControlStateNormal];
        }
        [coordinator.valueButtons addObject:value];
        YTKACEStylePitchValue(value);
        YTKACESetPitchTitle(value, YTKACEPitchLabel(YTKACEYouTubePitch()));

        const BOOL hidden = !YTKACEFeatureEnabled(YTKACEPitchButtonKey);
        minus.hidden = hidden;
        value.hidden = hidden;
        plus.hidden = hidden;
    });
}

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

id YTKACESponsorActiveController(void);

// The player's − pitch + buttons, next to speed's, and the sheet the number
// opens: a semitone ruler, the amounts people reach for, Pitch Follows Speed
// and Reset. The sound itself is changed by PitchShift.mm.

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

#pragma mark - What a shift sounds like

// The tweak knows how far the sound moves, never the note it started from
// (PitchShift.h), so the ruler names the interval and gives the frequency
// ratio; it can't name a note and doesn't pretend to.
static NSString *YTKACEPitchDegreeName(NSInteger semitones) {
    NSArray<NSString *> *names = @[@"Minor second", @"Major second", @"Minor third", @"Major third",
                                   @"Perfect fourth", @"Tritone", @"Perfect fifth", @"Minor sixth",
                                   @"Major sixth", @"Minor seventh", @"Major seventh", @"Octave"];
    if (semitones < 1 || (NSUInteger)semitones > names.count) return nil;
    return YTKACELocalized(names[(NSUInteger)semitones - 1]);
}

// "Perfect fifth up · ×1.50" on a whole semitone, the ratio alone between two,
// and "Original" at 0.
static NSString *YTKACEPitchIntervalText(double semitones) {
    const double tenths = round(semitones * 10.0) / 10.0;
    if (fabs(tenths) < 0.05) return YTKACELocalized(@"Original");
    NSString *ratio = [NSString stringWithFormat:@"×%.2f", pow(2.0, tenths / 12.0)];
    const double magnitude = fabs(tenths);
    NSString *name = fabs(magnitude - round(magnitude)) < 0.001
        ? YTKACEPitchDegreeName((NSInteger)lround(magnitude))
        : nil;
    if (name == nil) return ratio;
    NSString *directed = [NSString stringWithFormat:YTKACELocalized(tenths > 0.0 ? @"%@ up" : @"%@ down"), name];
    return [NSString stringWithFormat:@"%@ · %@", directed, ratio];
}

#pragma mark - The semitone ruler

// A ruler from −12 to +12 with 0 in the middle: a thin line on every semitone,
// a taller one every five, and the tallest on the two octaves. Built like
// YTKACEClipTimeline (ClipRangePicker.mm) — a UIControl that places its parts
// by frame in layoutSubviews, which is what YouTube's sheet rows need.
//
// The finger moves the value a semitone at a time while it stays on the bar,
// and in halves and tenths the further up or down it is held, as the Music
// app's scrubber does. 0 and the two octaves hold it for a moment on the way
// past, which is the only time it buzzes.

static const double YTKACEPitchDialRange = 12.0;
static const CGFloat YTKACEPitchDialInset = 18.0;
static const CGFloat YTKACEPitchDialBand = 44.0;
static const CGFloat YTKACEPitchDialLegend = 14.0;
static const CGFloat YTKACEPitchDialHeight = 114.0;
static const CGFloat YTKACEPitchChipHeight = 32.0;

@interface YTKACEPitchDial : UIControl
@property(nonatomic, assign) double semitones;
// `done` is NO while the finger is down and YES once as it lifts.
@property(nonatomic, copy) void (^changed)(double semitones, BOOL done);
@property(nonatomic, assign, getter=isDragging) BOOL dragging;
@end

@interface YTKACEPitchDial ()
// What the finger has asked for, unrounded, so turning back moves the value
// again at once.
@property(nonatomic, assign) double raw;
@property(nonatomic, assign) double step;
@property(nonatomic, assign) CGPoint lastPoint;
@property(nonatomic, strong) NSNumber *snapped;
@property(nonatomic, strong) UISelectionFeedbackGenerator *feedback;
@property(nonatomic, strong) UILabel *valueLabel;
@property(nonatomic, strong) UILabel *intervalLabel;
@property(nonatomic, strong) UIView *track;
@property(nonatomic, strong) UIView *fill;
@property(nonatomic, strong) UIView *thumb;
@property(nonatomic, strong) NSMutableArray<UIView *> *ticks;
@property(nonatomic, strong) NSMutableArray<UILabel *> *legend;
@end

@implementation YTKACEPitchDial

static UILabel *YTKACEPitchDialLabel(UIFont *font, UIColor *color) {
    UILabel *label = [UILabel new];
    label.font = font;
    label.textColor = color;
    label.textAlignment = NSTextAlignmentCenter;
    label.adjustsFontForContentSizeCategory = NO;
    label.userInteractionEnabled = NO;
    return label;
}

static UIView *YTKACEPitchDialPart(void) {
    UIView *view = [UIView new];
    view.userInteractionEnabled = NO;
    return view;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    _step = 1.0;
    _ticks = [NSMutableArray array];
    _legend = [NSMutableArray array];
    _feedback = [UISelectionFeedbackGenerator new];
    // Higher sounds are to the right whichever way the language reads, so the
    // ruler keeps its direction; only the numbers on it follow the language,
    // and YTKACEPitchLabel already isolates those.
    self.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;

    _valueLabel = YTKACEPitchDialLabel([UIFont monospacedDigitSystemFontOfSize:24.0
                                                                       weight:UIFontWeightSemibold],
                                       UIColor.labelColor);
    [self addSubview:_valueLabel];
    _intervalLabel = YTKACEPitchDialLabel([UIFont systemFontOfSize:13.0], UIColor.secondaryLabelColor);
    [self addSubview:_intervalLabel];

    _track = YTKACEPitchDialPart();
    _track.layer.cornerRadius = 2.0;
    [self addSubview:_track];
    for (NSInteger semitone = -12; semitone <= 12; semitone++) {
        UIView *tick = YTKACEPitchDialPart();
        [self addSubview:tick];
        [_ticks addObject:tick];
    }
    _fill = YTKACEPitchDialPart();
    _fill.layer.cornerRadius = 2.0;
    [self addSubview:_fill];
    for (NSNumber *mark in @[@(-YTKACEPitchDialRange), @0.0, @(YTKACEPitchDialRange)]) {
        UILabel *label = YTKACEPitchDialLabel([UIFont monospacedDigitSystemFontOfSize:11.0
                                                                               weight:UIFontWeightRegular],
                                              UIColor.tertiaryLabelColor);
        label.text = YTKACEPitchLabel(mark.doubleValue);
        [self addSubview:label];
        [_legend addObject:label];
    }
    _thumb = YTKACEPitchDialPart();
    _thumb.layer.cornerRadius = 5.0;
    _thumb.layer.cornerCurve = kCACornerCurveContinuous;
    UIView *grip = YTKACEPitchDialPart();
    grip.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.9];
    grip.layer.cornerRadius = 1.0;
    grip.tag = 1;
    [_thumb addSubview:grip];
    [self addSubview:_thumb];

    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitAdjustable;
    self.accessibilityLabel = YTKACELocalized(@"Pitch");
    [self applyColors];
    [self refreshText];
    return self;
}

#pragma mark Colors

- (void)applyColors {
    UIColor *accent = self.tintColor ?: YTKACEAccentColor();
    NSUInteger index = 0;
    for (NSInteger semitone = -12; semitone <= 12 && index < self.ticks.count; semitone++) {
        UIView *tick = self.ticks[index++];
        if (semitone == 0) {
            tick.backgroundColor = accent;
        } else if (semitone % 12 == 0) {
            tick.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.7];
        } else {
            tick.backgroundColor =
                [UIColor.labelColor colorWithAlphaComponent:semitone % 5 == 0 ? 0.45 : 0.22];
        }
    }
    self.track.backgroundColor = UIColor.tertiarySystemFillColor;
    self.fill.backgroundColor = [accent colorWithAlphaComponent:0.85];
    self.thumb.backgroundColor = accent;
}

- (void)tintColorDidChange {
    [super tintColorDidChange];
    [self applyColors];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    [self applyColors];
}

#pragma mark Geometry

- (CGFloat)trackMinX {
    return YTKACEPitchDialInset;
}

- (CGFloat)trackWidth {
    return MAX(1.0, CGRectGetWidth(self.bounds) - YTKACEPitchDialInset * 2.0);
}

// The ruler sits above the −12 / 0 / +12 marks at the bottom, so a row made
// shorter than asked for loses the top text rather than the bar.
- (CGFloat)bandTop {
    return MAX(0.0, CGRectGetHeight(self.bounds) - YTKACEPitchDialLegend - YTKACEPitchDialBand);
}

- (CGFloat)baseline {
    return [self bandTop] + YTKACEPitchDialBand * 0.64;
}

- (CGFloat)xForSemitones:(double)semitones {
    const double fraction = (semitones + YTKACEPitchDialRange) / (YTKACEPitchDialRange * 2.0);
    return [self trackMinX] + (CGFloat)MIN(MAX(fraction, 0.0), 1.0) * [self trackWidth];
}

- (double)semitonesForX:(CGFloat)x {
    const double fraction = (double)(x - [self trackMinX]) / (double)[self trackWidth];
    return (MIN(MAX(fraction, 0.0), 1.0) * 2.0 - 1.0) * YTKACEPitchDialRange;
}

#pragma mark Layout

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat width = CGRectGetWidth(self.bounds);
    const CGFloat baseline = [self baseline];
    self.valueLabel.frame = CGRectMake(0.0, 0.0, width, 30.0);
    self.intervalLabel.frame = CGRectMake(0.0, 30.0, width, 18.0);
    self.track.frame = CGRectMake([self trackMinX], baseline, [self trackWidth], 4.0);

    NSUInteger index = 0;
    for (NSInteger semitone = -12; semitone <= 12 && index < self.ticks.count; semitone++) {
        UIView *tick = self.ticks[index++];
        const CGFloat height = semitone % 12 == 0 ? 26.0 : (semitone % 5 == 0 ? 18.0 : 11.0);
        const CGFloat thickness = semitone % 12 == 0 ? 2.5 : (semitone % 5 == 0 ? 1.5 : 1.0);
        const CGFloat x = [self xForSemitones:(double)semitone];
        tick.frame = CGRectMake(round(x - thickness * 0.5), baseline - height, thickness, height);
    }

    const CGFloat zeroX = [self xForSemitones:0.0];
    const CGFloat valueX = [self xForSemitones:self.semitones];
    self.fill.frame = CGRectMake(MIN(zeroX, valueX), baseline, fabs(valueX - zeroX), 4.0);
    self.thumb.frame = CGRectMake(valueX - 5.0, baseline - 13.0, 10.0, 26.0);
    UIView *grip = [self.thumb viewWithTag:1];
    grip.frame = CGRectMake(4.0, 8.0, 2.0, 10.0);

    const CGFloat legendTop = CGRectGetHeight(self.bounds) - YTKACEPitchDialLegend;
    index = 0;
    for (NSNumber *mark in @[@(-YTKACEPitchDialRange), @0.0, @(YTKACEPitchDialRange)]) {
        if (index >= self.legend.count) break;
        UILabel *label = self.legend[index++];
        // As wide as the inset either side of its line, so the two end marks
        // sit under their own line instead of being pushed in by the bounds.
        const CGFloat x = [self xForSemitones:mark.doubleValue] - YTKACEPitchDialInset;
        label.frame = CGRectMake(MIN(MAX(x, 0.0), MAX(width - YTKACEPitchDialInset * 2.0, 0.0)),
                                 legendTop, YTKACEPitchDialInset * 2.0, YTKACEPitchDialLegend);
    }
}

#pragma mark Value

- (void)refreshText {
    NSString *value = YTKACEPitchLabel(self.semitones);
    NSString *interval = YTKACEPitchIntervalText(self.semitones);
    self.valueLabel.text = value;
    self.intervalLabel.text = interval;
    self.accessibilityValue = [NSString stringWithFormat:@"%@, %@", value, interval];
}

- (void)setSemitones:(double)semitones {
    const double clamped = isfinite(semitones)
        ? MIN(MAX(semitones, -YTKACEPitchDialRange), YTKACEPitchDialRange)
        : 0.0;
    double tenths = round(clamped * 10.0) / 10.0;
    if (fabs(tenths) < 0.05) tenths = 0.0;
    if (fabs(tenths - _semitones) < 0.001) return;
    _semitones = tenths;
    [self refreshText];
    [self setNeedsLayout];
}

// 0 and the two octaves hold the value a little past the halfway mark of the
// step in hand, so they can be found without looking. Measured in semitones
// rather than points, so the tenths are all still reachable.
- (NSNumber *)snapTargetFor:(double)value {
    const double reach = self.step * 0.6;
    for (NSNumber *target in @[@0.0, @(-YTKACEPitchDialRange), @(YTKACEPitchDialRange)]) {
        if (fabs(value - target.doubleValue) <= reach) return target;
    }
    return nil;
}

- (void)applyRawAndFinish:(BOOL)done {
    const double value = MIN(MAX(self.raw, -YTKACEPitchDialRange), YTKACEPitchDialRange);
    self.raw = value;
    double stepped = round(value / self.step) * self.step;
    NSNumber *snap = [self snapTargetFor:value];
    if (snap != nil && ![snap isEqual:self.snapped]) [self.feedback selectionChanged];
    self.snapped = snap;
    if (snap != nil) stepped = snap.doubleValue;
    const double before = self.semitones;
    self.semitones = stepped;
    // Only where the value really moved: a drag reports every touch, and each
    // report retitles the buttons under the ruler.
    if (self.changed == nil || (!done && fabs(self.semitones - before) < 0.001)) return;
    self.changed(self.semitones, done);
}

#pragma mark Dragging

// Further from the bar, finer: on it the value moves a semitone at a time,
// then a half, then a tenth, and the finger travels further for each one.
- (double)stepForY:(CGFloat)y {
    const CGFloat top = [self bandTop];
    const CGFloat bottom = top + YTKACEPitchDialBand;
    const CGFloat away = y < top ? top - y : (y > bottom ? y - bottom : 0.0);
    if (away < 36.0) return 1.0;
    return away < 90.0 ? 0.5 : 0.1;
}

static double YTKACEPitchDialGain(double step) {
    if (step >= 1.0) return 1.0;
    return step >= 0.5 ? 0.5 : 0.25;
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    CGPoint point = [touch locationInView:self];
    self.lastPoint = point;
    self.step = [self stepForY:point.y];
    self.snapped = nil;
    self.dragging = YES;
    [self.feedback prepare];
    // The thumb grabbed keeps its value and moves from there; a touch further
    // along the bar jumps to where the finger landed.
    self.raw = fabs(point.x - [self xForSemitones:self.semitones]) <= 22.0
        ? self.semitones
        : [self semitonesForX:point.x];
    [self applyRawAndFinish:NO];
    return YES;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    CGPoint point = [touch locationInView:self];
    const CGFloat moved = point.x - self.lastPoint.x;
    self.lastPoint = point;
    const double step = [self stepForY:point.y];
    if (step != self.step) {
        self.step = step;
        [self.feedback selectionChanged];
    }
    self.raw += (double)moved * YTKACEPitchDialGain(step) * (YTKACEPitchDialRange * 2.0) /
                (double)[self trackWidth];
    [self applyRawAndFinish:NO];
    return YES;
}

- (void)finishTracking {
    self.dragging = NO;
    self.step = 1.0;
    self.snapped = nil;
    if (self.changed != nil) self.changed(self.semitones, YES);
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)touch;
    (void)event;
    [self finishTracking];
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    (void)event;
    [self finishTracking];
}

// Only the bar starts a drag, so a tap on the number above it doesn't move the
// pitch. Once the finger is down it is followed wherever it goes — out of the
// row and off the sheet — which is where the finer steps are.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    (void)event;
    const CGFloat top = [self bandTop] - 8.0;
    return point.x >= 0.0 && point.x <= CGRectGetWidth(self.bounds) && point.y >= top &&
           point.y <= top + YTKACEPitchDialBand + 16.0;
}

// While the ruler is held, the sheet and its scroll view leave the touch
// alone, so the finger can go up and down for finer steps.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (self.dragging && gestureRecognizer.view != self) return NO;
    return [super gestureRecognizerShouldBegin:gestureRecognizer];
}

#pragma mark VoiceOver

- (void)nudgeBy:(double)delta {
    self.step = 1.0;
    self.snapped = nil;
    self.raw = self.semitones + delta;
    [self applyRawAndFinish:YES];
}

- (void)accessibilityIncrement {
    [self nudgeBy:1.0];
}

- (void)accessibilityDecrement {
    [self nudgeBy:-1.0];
}

@end

#pragma mark - The sheet's first row

// The ruler with the amounts people reach for under it, as one row of
// YouTube's sheet. It lays out by frame because YTSpacerButton puts the row's
// bounds straight into its content view's frame.

@interface YTKACEPitchPanel : UIView
@property(nonatomic, strong) YTKACEPitchDial *dial;
// Set by whoever shows the sheet; `done` is YES once the finger lifts.
@property(nonatomic, copy) void (^apply)(double semitones, BOOL done);
@property(nonatomic, strong) NSArray<UIButton *> *chips;
+ (CGFloat)panelHeight;
// Takes the pitch as it now stands, for when something else changed it.
- (void)refresh;
// Marks the amount the ruler is on; the ruler itself calls this as it moves.
- (void)refreshChips;
@end

@interface YTKACEPitchPanel ()
// The chip the ruler is standing on, so the twelve are only restyled when it
// moves from one to another; NSIntegerMax for a value between them.
@property(nonatomic, assign) NSInteger activeChip;
@end

@implementation YTKACEPitchPanel

+ (CGFloat)panelHeight {
    return YTKACEPitchDialHeight + 8.0 + YTKACEPitchChipHeight + 6.0 + YTKACEPitchChipHeight + 6.0;
}

// Low to high, left to right, in the two rows under the ruler, so a chip sits
// on the side of the ruler it belongs to.
static NSArray<NSNumber *> *YTKACEPitchChipValues(void) {
    return @[@(-12), @(-7), @(-5), @(-3), @(-2), @(-1), @1, @2, @3, @5, @7, @12];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    self.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    // Nothing yet, so the first pass titles every chip.
    _activeChip = NSIntegerMin;
    _dial = [[YTKACEPitchDial alloc] initWithFrame:CGRectZero];
    [self addSubview:_dial];
    NSMutableArray<UIButton *> *chips = [NSMutableArray array];
    for (NSNumber *value in YTKACEPitchChipValues()) {
        UIButton *chip = [UIButton buttonWithConfiguration:UIButtonConfiguration.grayButtonConfiguration
                                             primaryAction:nil];
        chip.tag = value.integerValue;
        chip.accessibilityLabel = YTKACEPitchChoiceTitle(value.doubleValue);
        [chip addTarget:self action:@selector(chipTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:chip];
        [chips addObject:chip];
    }
    _chips = chips;

    __weak YTKACEPitchPanel *weakSelf = self;
    _dial.changed = ^(double semitones, BOOL done) {
        YTKACEPitchPanel *panel = weakSelf;
        if (panel == nil) return;
        [panel refreshChips];
        if (panel.apply != nil) panel.apply(semitones, done);
    };
    [self refreshChips];
    return self;
}

// Taps on the panel's own background do nothing. Left alone they would reach
// YouTube's row button under it and close the sheet; the sheet still scrolls,
// because a plain view lets the scroll view take a touch over from it.
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    (void)event;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    (void)event;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    (void)event;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    (void)event;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat width = CGRectGetWidth(self.bounds);
    self.dial.frame = CGRectMake(0.0, 0.0, width, YTKACEPitchDialHeight);
    const NSUInteger columns = 6;
    const CGFloat spacing = 6.0;
    const CGFloat side = YTKACEPitchDialInset - 4.0;
    const CGFloat chipWidth =
        MAX(24.0, (width - side * 2.0 - spacing * (CGFloat)(columns - 1)) / (CGFloat)columns);
    NSUInteger index = 0;
    for (UIButton *chip in self.chips) {
        const NSUInteger row = index / columns;
        const NSUInteger column = index % columns;
        index++;
        chip.frame = CGRectMake(side + (chipWidth + spacing) * (CGFloat)column,
                                YTKACEPitchDialHeight + 8.0 +
                                    (YTKACEPitchChipHeight + spacing) * (CGFloat)row,
                                chipWidth, YTKACEPitchChipHeight);
    }
}

- (void)styleChip:(UIButton *)chip active:(BOOL)active {
    UIButtonConfiguration *configuration = active ? UIButtonConfiguration.filledButtonConfiguration
                                                  : UIButtonConfiguration.grayButtonConfiguration;
    configuration.title = YTKACEPitchLabel((double)chip.tag);
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(6.0, 2.0, 6.0, 2.0);
    if (active) {
        configuration.baseBackgroundColor = YTKACEAccentColor();
        configuration.baseForegroundColor = UIColor.whiteColor;
    }
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *result = [attributes mutableCopy];
        result[NSFontAttributeName] = [UIFont monospacedDigitSystemFontOfSize:14.0
                                                                       weight:UIFontWeightSemibold];
        return result;
    };
    chip.configuration = configuration;
}

- (void)refreshChips {
    const double semitones = self.dial.semitones;
    const NSInteger active = fabs(semitones - round(semitones)) < 0.05
        ? (NSInteger)lround(semitones)
        : NSIntegerMax;
    if (active == self.activeChip) return;
    self.activeChip = active;
    for (UIButton *chip in self.chips) {
        [self styleChip:chip active:chip.tag == active];
    }
}

- (void)refresh {
    // Not while the finger is down: the sound is set in whole semitones as the
    // ruler is dragged, and the value coming back would fight the finger.
    if (!self.dial.dragging) self.dial.semitones = YTKACEClampPitch(YTKACEYouTubePitch());
    [self refreshChips];
}

- (void)chipTapped:(UIButton *)sender {
    const double semitones = (double)sender.tag;
    self.dial.semitones = semitones;
    [self refreshChips];
    if (self.apply != nil) self.apply(semitones, YES);
}

@end

#pragma mark - Icons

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

#pragma mark - Coordinator

@interface YTKACEPitchCoordinator : NSObject
+ (instancetype)sharedCoordinator;
// Every player's number button, to retitle them all when the pitch changes.
@property(nonatomic, strong) NSHashTable<UIButton *> *valueButtons;
// The open sheet's ruler, so a pitch set elsewhere shows up on it.
@property(nonatomic, weak) YTKACEPitchPanel *panel;
- (void)applyPitch:(double)semitones;
- (void)decrease;
- (void)increase;
- (void)reset;
- (void)valueTapped:(UIButton *)sender;
- (void)valueHeld:(UILongPressGestureRecognizer *)recognizer;
- (void)refreshTitles;
@end

@interface YTKACEPitchCoordinator ()
// One generator each, kept ready, the way ClipRangePicker and the button
// layout editor hold theirs: making one per tap arrives late.
@property(nonatomic, strong) UISelectionFeedbackGenerator *stepFeedback;
@property(nonatomic, strong) UIImpactFeedbackGenerator *resetFeedback;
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

// On the first buzz, not in init: the coordinator is made while the dylib
// loads, before there is a UIKit to make a feedback generator in.
- (UISelectionFeedbackGenerator *)stepFeedback {
    if (_stepFeedback == nil) _stepFeedback = [UISelectionFeedbackGenerator new];
    return _stepFeedback;
}

- (UIImpactFeedbackGenerator *)resetFeedback {
    if (_resetFeedback == nil) {
        _resetFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    }
    return _resetFeedback;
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
    [self.panel refresh];
}

- (void)applyPitch:(double)semitones {
    YTKACESetYouTubePitch(YTKACEClampPitch(semitones));
    [self refreshTitles];
}

// Whole semitone steps; a part of a step left by the ruler snaps to the next
// whole one. Prepared again afterwards, so a second tap buzzes on time.
- (void)decrease {
    [self.stepFeedback selectionChanged];
    [self.stepFeedback prepare];
    [self applyPitch:ceil(YTKACEYouTubePitch() - 0.001) - 1.0];
}

- (void)increase {
    [self.stepFeedback selectionChanged];
    [self.stepFeedback prepare];
    [self applyPitch:floor(YTKACEYouTubePitch() + 0.001) + 1.0];
}

- (void)reset {
    [self.resetFeedback impactOccurred];
    [self.resetFeedback prepare];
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
    [self reset];
}

@end

#pragma mark - The pitch sheet

// YTKACESheetPresenter isn't published, and the sheet here is put together by
// hand so the ruler can be its first row; this is the same walk up from the
// button, as in OverlayButtonHost.mm and Notice.mm.
static UIViewController *YTKACEPitchSheetPresenter(UIView *sourceView) {
    UIResponder *responder = sourceView;
    for (NSUInteger depth = 0; responder != nil && depth < 20; depth++) {
        SEL eventsSelector = NSSelectorFromString(@"eventsDelegate");
        if ([responder respondsToSelector:eventsSelector]) {
            id events = ((id (*)(id, SEL))objc_msgSend)(responder, eventsSelector);
            if (events != nil) return events;
        }
        if ([responder isKindOfClass:UIViewController.class]) return (UIViewController *)responder;
        responder = responder.nextResponder;
    }
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) window = candidate;
        }
    }
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController != nil && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

// The sheet makes the row as wide as itself; this is only the size handed over
// with the view, so it starts out about right.
static CGFloat YTKACEPitchPanelWidth(UIView *sourceView) {
    CGRect bounds = sourceView.window != nil ? sourceView.window.bounds : UIScreen.mainScreen.bounds;
    const CGFloat narrow = MIN(CGRectGetWidth(bounds), CGRectGetHeight(bounds));
    return MIN(MAX(narrow - 32.0, 240.0), 420.0);
}

// YouTube's sheets take a plain view as a row: addActionWithView:size:handler:
// wraps it in a YTSpacerButton, whose layoutSubviews puts the row's bounds
// straight into the view's frame. Nothing else in the tweak uses this yet, so
// the presets are listed instead where the selector is missing.
static BOOL YTKACEPitchAddPanelRow(id sheet, UIView *panel) {
    SEL addView = NSSelectorFromString(@"addActionWithView:size:handler:");
    if (sheet == nil || ![sheet respondsToSelector:addView]) return NO;
    dispatch_block_t handler = ^{};
    ((void (*)(id, SEL, id, CGSize, id))objc_msgSend)(sheet, addView, panel, panel.bounds.size, handler);
    return YES;
}

// One of YouTube's own rows, as YTKACEPresentNativeSheet makes them.
static void YTKACEPitchAddRow(id sheet, NSString *title, NSString *value, NSString *symbol,
                              dispatch_block_t handler) {
    Class actionClass = NSClassFromString(@"YTActionSheetAction");
    SEL makeValued = NSSelectorFromString(@"actionWithTitle:currentValue:iconImage:accessibilityIdentifier:handler:");
    SEL makeSimple = NSSelectorFromString(@"actionWithTitle:iconImage:style:handler:");
    UIImage *icon = YTKACEPitchIcon(symbol);
    id action = nil;
    if (value.length != 0 && [actionClass respondsToSelector:makeValued]) {
        action = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
            actionClass, makeValued, title, value, icon, nil, handler);
    } else if ([actionClass respondsToSelector:makeSimple]) {
        action = ((id (*)(id, SEL, id, id, NSInteger, id))objc_msgSend)(
            actionClass, makeSimple, title, icon, 0, handler);
    }
    if (action == nil) return;
    ((void (*)(id, SEL, id))objc_msgSend)(sheet, NSSelectorFromString(@"addAction:"), action);
}

static dispatch_block_t YTKACEPitchFollowsSpeedHandler(void) {
    // A strong local, so ARC copies the block off the stack before it travels.
    dispatch_block_t handler = ^{
        const BOOL follows = !YTKACEPitchFollowsSpeed();
        YTKACESetPitchFollowsSpeed(follows);
        YTKACEShowNotice([NSString stringWithFormat:@"%@: %@", YTKACELocalized(@"Pitch Follows Speed"),
                          YTKACELocalized(follows ? @"On" : @"Off")]);
    };
    return handler;
}

static dispatch_block_t YTKACEPitchResetHandler(void) {
    dispatch_block_t handler = ^{
        [YTKACEPitchCoordinator.sharedCoordinator reset];
    };
    return handler;
}

// The ruler, the amounts under it, then the two settings rows.
static BOOL YTKACEPresentPitchDialSheet(UIView *sourceView, double current) {
    YTKACEPitchCoordinator *coordinator = YTKACEPitchCoordinator.sharedCoordinator;
    UIViewController *presenter = YTKACEPitchSheetPresenter(sourceView);
    if (presenter == nil) return NO;
    id sheet = YTKACEMakeSheet(
        YTKACELocalized(@"Pitch"),
        YTKACELocalized(@"Drag the bar. Hold your finger further from it for finer steps."));
    if (sheet == nil || ![sheet respondsToSelector:NSSelectorFromString(@"addAction:")]) return NO;

    CGRect frame = CGRectMake(0.0, 0.0, YTKACEPitchPanelWidth(sourceView),
                              [YTKACEPitchPanel panelHeight]);
    YTKACEPitchPanel *panel = [[YTKACEPitchPanel alloc] initWithFrame:frame];
    panel.tintColor = YTKACEAccentColor();
    panel.dial.semitones = current;
    [panel refresh];
    // Setting the pitch makes PitchShift.mm seek the player to replace the
    // audio already queued, so while the finger is down only whole semitones
    // go through; the value it settles on follows when the finger lifts.
    __block double applied = current;
    panel.apply = ^(double semitones, BOOL done) {
        const double wanted = done ? semitones : round(semitones);
        if (!done && fabs(wanted - applied) < 0.001) return;
        applied = wanted;
        [coordinator applyPitch:wanted];
    };
    if (!YTKACEPitchAddPanelRow(sheet, panel)) return NO;

    YTKACEPitchAddRow(sheet, YTKACELocalized(@"Pitch Follows Speed"),
                      YTKACELocalized(YTKACEPitchFollowsSpeed() ? @"On" : @"Off"), @"speedometer",
                      YTKACEPitchFollowsSpeedHandler());
    YTKACEPitchAddRow(sheet, YTKACELocalized(@"Reset"), nil, @"arrow.counterclockwise",
                      YTKACEPitchResetHandler());
    if (!YTKACEShowSheet(sheet, presenter)) return NO;
    // Only once it is really up: a sheet that failed to show would otherwise
    // take the place of one that is still open, and be refreshed instead of it.
    coordinator.panel = panel;
    YTKACEDebugLog(@"pitch", @"ruler sheet shown at %@", YTKACEPitchText(current));
    return YES;
}

// Where YouTube's sheet won't take a view as a row: the presets, one per row,
// with the current one checked.
static void YTKACEPresentPitchListSheet(UIView *sourceView, double current) {
    YTKACEPitchCoordinator *coordinator = YTKACEPitchCoordinator.sharedCoordinator;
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
        @"handler": YTKACEPitchFollowsSpeedHandler()
    }];
    [actions addObject:@{
        @"title": YTKACELocalized(@"Reset"),
        @"icon": YTKACEPitchIcon(@"arrow.counterclockwise"),
        @"handler": YTKACEPitchResetHandler()
    }];
    YTKACEPresentNativeSheet(YTKACELocalized(@"Pitch"), nil, sourceView, actions);
}

void YTKACEPresentPitchSheet(UIView *sourceView) {
    // Clamped as the ruler and YTKACEPitchChoices show it, so the checked row
    // and the thumb land where the sound is.
    const double current = YTKACEClampPitch(YTKACEYouTubePitch());
    if (YTKACEPresentPitchDialSheet(sourceView, current)) return;
    YTKACEPresentPitchListSheet(sourceView, current);
}

#pragma mark - YouTube's settings sheet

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
    // The Shorts menu can have a speed row as well.
    if (YTKACEPitchSkipsPlayer(YTKACESponsorActiveController())) return actions;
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

#pragma mark - The player's buttons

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

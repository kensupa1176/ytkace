#import "ClipRangePicker.h"
#import "ClipUploader.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Assets.h"

// Download a Range. The sheet stays at half height so the video above it
// keeps showing: dragging a handle moves the player to that frame, and
// Preview plays the range once.

static const NSTimeInterval YTKACEClipMinimumLength = 0.5;
static const CGFloat YTKACEClipHandleWidth = 16.0;

NSString *YTKACEClipPreciseText(NSTimeInterval seconds) {
    double value = isfinite(seconds) ? MAX(0.0, seconds) : 0.0;
    long tenths = lround(value * 10.0);
    long whole = tenths / 10;
    long fraction = tenths % 10;
    NSString *base = whole >= 3600
        ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", whole / 3600, whole / 60 % 60, whole % 60]
        : [NSString stringWithFormat:@"%ld:%02ld", whole / 60, whole % 60];
    return fraction == 0 ? base : [NSString stringWithFormat:@"%@.%ld", base, fraction];
}

static NSTimeInterval YTKACEClipRound(NSTimeInterval value) {
    return round(value * 10.0) / 10.0;
}

#pragma mark - Timeline

// A trimmer like the Photos one: the range is framed in the accent color with
// a handle on each side; chapters are marked, and so is the playing position.
@interface YTKACEClipTimeline : UIControl
@property(nonatomic, assign) NSTimeInterval duration;
@property(nonatomic, assign) NSTimeInterval start;
@property(nonatomic, assign) NSTimeInterval end;
@property(nonatomic, assign) NSTimeInterval position;
@property(nonatomic, assign) NSInteger activeHandle;
@property(nonatomic, copy) NSArray<NSNumber *> *chapterStarts;
@property(nonatomic, copy) void (^changed)(NSInteger handle, BOOL finished);
@property(nonatomic, assign) NSInteger dragging;
@property(nonatomic, assign) NSTimeInterval grabOffset;
@property(nonatomic, assign) NSTimeInterval grabLength;
@property(nonatomic, assign) CGFloat grabX;
@property(nonatomic, assign) NSTimeInterval snapPosition;
@property(nonatomic, strong) NSNumber *snapped;
@property(nonatomic, strong) UISelectionFeedbackGenerator *feedback;
@property(nonatomic, strong) UIView *track;
@property(nonatomic, strong) UIView *selection;
@property(nonatomic, strong) UIView *startHandle;
@property(nonatomic, strong) UIView *endHandle;
@property(nonatomic, strong) UIView *playhead;
@property(nonatomic, strong) NSMutableArray<UIView *> *ticks;
@end

@implementation YTKACEClipTimeline

static UIView *YTKACEClipHandle(void) {
    UIView *handle = [UIView new];
    handle.userInteractionEnabled = NO;
    handle.layer.cornerRadius = 6.0;
    handle.layer.cornerCurve = kCACornerCurveContinuous;
    UIView *grip = [UIView new];
    grip.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.9];
    grip.layer.cornerRadius = 1.5;
    grip.tag = 1;
    [handle addSubview:grip];
    return handle;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    _dragging = -1;
    _position = -1.0;
    _ticks = [NSMutableArray array];
    _feedback = [UISelectionFeedbackGenerator new];
    _track = [UIView new];
    _track.userInteractionEnabled = NO;
    _track.backgroundColor = UIColor.tertiarySystemFillColor;
    _track.layer.cornerRadius = 8.0;
    _track.layer.cornerCurve = kCACornerCurveContinuous;
    _track.clipsToBounds = YES;
    [self addSubview:_track];
    _selection = [UIView new];
    _selection.userInteractionEnabled = NO;
    _selection.layer.borderWidth = 3.0;
    [self addSubview:_selection];
    _playhead = [UIView new];
    _playhead.userInteractionEnabled = NO;
    _playhead.backgroundColor = UIColor.labelColor;
    _playhead.layer.cornerRadius = 1.0;
    _playhead.hidden = YES;
    [self addSubview:_playhead];
    _startHandle = YTKACEClipHandle();
    _endHandle = YTKACEClipHandle();
    [self addSubview:_startHandle];
    [self addSubview:_endHandle];
    [self tintColorDidChange];
    return self;
}

- (void)tintColorDidChange {
    [super tintColorDidChange];
    UIColor *accent = self.tintColor;
    self.selection.backgroundColor = [accent colorWithAlphaComponent:0.18];
    self.selection.layer.borderColor = accent.CGColor;
    self.startHandle.backgroundColor = accent;
    self.endHandle.backgroundColor = accent;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    [self tintColorDidChange];
}

- (CGFloat)trackMinX {
    return YTKACEClipHandleWidth;
}

- (CGFloat)trackWidth {
    return MAX(1.0, CGRectGetWidth(self.bounds) - YTKACEClipHandleWidth * 2.0);
}

- (CGFloat)xForTime:(NSTimeInterval)time {
    if (self.duration <= 0.0) return [self trackMinX];
    return [self trackMinX] + (CGFloat)(MIN(MAX(time / self.duration, 0.0), 1.0)) * [self trackWidth];
}

- (NSTimeInterval)timeForX:(CGFloat)x {
    double fraction = (x - [self trackMinX]) / [self trackWidth];
    return MIN(MAX(fraction, 0.0), 1.0) * self.duration;
}

- (void)setChapterStarts:(NSArray<NSNumber *> *)chapterStarts {
    _chapterStarts = [chapterStarts copy];
    for (UIView *tick in self.ticks) [tick removeFromSuperview];
    [self.ticks removeAllObjects];
    for (NSNumber *start in chapterStarts) {
        if (start.doubleValue <= 0.0) continue;
        UIView *tick = [UIView new];
        tick.userInteractionEnabled = NO;
        tick.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.35];
        [self.track addSubview:tick];
        [self.ticks addObject:tick];
    }
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat height = CGRectGetHeight(self.bounds);
    CGFloat barHeight = MIN(44.0, height - 8.0);
    CGFloat top = (height - barHeight) * 0.5;
    self.track.frame = CGRectMake([self trackMinX], top, [self trackWidth], barHeight);
    NSUInteger index = 0;
    for (NSNumber *start in self.chapterStarts) {
        if (start.doubleValue <= 0.0 || index >= self.ticks.count) continue;
        CGFloat x = [self xForTime:start.doubleValue] - [self trackMinX];
        self.ticks[index++].frame = CGRectMake(round(x), 0.0, 1.0, barHeight);
    }
    CGFloat startX = [self xForTime:self.start];
    CGFloat endX = MAX([self xForTime:self.end], startX + 2.0);
    self.selection.frame = CGRectMake(startX, top, endX - startX, barHeight);
    self.startHandle.frame = CGRectMake(startX - YTKACEClipHandleWidth, top, YTKACEClipHandleWidth, barHeight);
    self.endHandle.frame = CGRectMake(endX, top, YTKACEClipHandleWidth, barHeight);
    self.startHandle.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner;
    self.endHandle.layer.maskedCorners = kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner;
    for (UIView *handle in @[self.startHandle, self.endHandle]) {
        UIView *grip = [handle viewWithTag:1];
        grip.frame = CGRectMake((YTKACEClipHandleWidth - 3.0) * 0.5, barHeight * 0.3, 3.0, barHeight * 0.4);
    }
    self.startHandle.alpha = self.activeHandle == 0 ? 1.0 : 0.75;
    self.endHandle.alpha = self.activeHandle == 1 ? 1.0 : 0.75;
    BOOL showsPlayhead = self.position >= 0.0 && self.duration > 0.0;
    self.playhead.hidden = !showsPlayhead;
    if (showsPlayhead) {
        self.playhead.frame = CGRectMake([self xForTime:self.position] - 1.0, top - 4.0, 2.0, barHeight + 8.0);
        [self bringSubviewToFront:self.playhead];
    }
}

- (void)setPosition:(NSTimeInterval)position {
    if (fabs(position - _position) < 0.05) return;
    _position = position;
    [self setNeedsLayout];
}

// Handles stick to a chapter's start or the playing position when close.
- (NSTimeInterval)snap:(NSTimeInterval)time {
    NSMutableArray<NSNumber *> *targets = [self.chapterStarts mutableCopy] ?: [NSMutableArray array];
    // The position from when the drag began: dragging seeks the player, and
    // the live one would follow the handle around.
    if (self.snapPosition >= 0.0) [targets addObject:@(self.snapPosition)];
    CGFloat x = [self xForTime:time];
    NSNumber *found = nil;
    for (NSNumber *target in targets) {
        if (fabs([self xForTime:target.doubleValue] - x) <= 6.0) {
            found = target;
            break;
        }
    }
    if (found != nil && ![found isEqual:self.snapped]) [self.feedback selectionChanged];
    self.snapped = found;
    return found != nil ? found.doubleValue : time;
}

- (void)applyPoint:(CGPoint)point {
    NSTimeInterval time = [self timeForX:point.x - (self.dragging == 2 ? 0.0 : self.grabX)];
    if (self.dragging == 0) {
        time = [self snap:time];
        self.start = YTKACEClipRound(MAX(0.0, MIN(time, self.end - YTKACEClipMinimumLength)));
    } else if (self.dragging == 1) {
        time = [self snap:time];
        self.end = YTKACEClipRound(MIN(self.duration, MAX(time, self.start + YTKACEClipMinimumLength)));
    } else if (self.dragging == 2) {
        NSTimeInterval start = MIN(MAX(time - self.grabOffset, 0.0), MAX(self.duration - self.grabLength, 0.0));
        self.start = YTKACEClipRound(start);
        self.end = YTKACEClipRound(MIN(self.duration, start + self.grabLength));
    }
    [self setNeedsLayout];
}

- (NSInteger)reportedHandle {
    return self.dragging == 2 ? 0 : self.dragging;
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    if (self.duration <= 0.0) return NO;
    CGPoint point = [touch locationInView:self];
    CGFloat startX = [self xForTime:self.start];
    CGFloat endX = MAX([self xForTime:self.end], startX + 2.0);
    CGFloat toStart = fabs(point.x - (startX - YTKACEClipHandleWidth * 0.5));
    CGFloat toEnd = fabs(point.x - (endX + YTKACEClipHandleWidth * 0.5));
    // A handle that's grabbed keeps its place until the finger moves; the
    // finger's distance from the edge is kept through the drag.
    BOOL grabbed = NO;
    self.grabX = 0.0;
    if (MIN(toStart, toEnd) <= 26.0) {
        self.dragging = toStart < toEnd || (toStart == toEnd && point.x < startX) ? 0 : 1;
        self.grabX = point.x - (self.dragging == 0 ? startX : endX);
        grabbed = YES;
    } else if (point.x > startX && point.x < endX) {
        self.dragging = 2;
        self.grabOffset = [self timeForX:point.x] - self.start;
        self.grabLength = self.end - self.start;
    } else {
        self.dragging = point.x <= startX ? 0 : 1;
    }
    if (self.dragging != 2) self.activeHandle = self.dragging;
    NSTimeInterval edge = self.dragging == 1 ? self.end : self.start;
    self.snapPosition = self.position >= 0.0 && fabs(self.position - edge) > 0.3 ? self.position : -1.0;
    self.snapped = nil;
    [self.feedback prepare];
    if (!grabbed) [self applyPoint:point];
    [self setNeedsLayout];
    if (self.changed != nil) self.changed([self reportedHandle], NO);
    return YES;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    [self applyPoint:[touch locationInView:self]];
    if (self.changed != nil) self.changed([self reportedHandle], NO);
    return YES;
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)touch;
    (void)event;
    NSInteger handle = [self reportedHandle];
    self.dragging = -1;
    if (self.changed != nil && handle >= 0) self.changed(handle, YES);
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    (void)event;
    NSInteger handle = [self reportedHandle];
    self.dragging = -1;
    if (self.changed != nil && handle >= 0) self.changed(handle, YES);
}

@end

@interface YTKACEClipScrollView : UIScrollView
@end

@implementation YTKACEClipScrollView

// Buttons give way to a scroll as in any list; the timeline keeps its drag.
- (BOOL)touchesShouldCancelInContentView:(UIView *)view {
    return ![view isKindOfClass:YTKACEClipTimeline.class];
}

@end

#pragma mark - Sheet

@interface YTKACEClipRangeController ()
@property(nonatomic, copy) NSString *videoTitle;
@property(nonatomic, assign) NSTimeInterval duration;
@property(nonatomic, assign) NSTimeInterval start;
@property(nonatomic, assign) NSTimeInterval end;
@property(nonatomic, copy) YTKACEClipRangeHandler handler;
@property(nonatomic, assign) NSInteger activeHandle;
@property(nonatomic, strong) YTKACEClipTimeline *timeline;
@property(nonatomic, strong) UIButton *startButton;
@property(nonatomic, strong) UIButton *endButton;
@property(nonatomic, strong) UILabel *lengthLabel;
@property(nonatomic, strong) UILabel *durationLabel;
@property(nonatomic, strong) UIButton *nowButton;
@property(nonatomic, strong) UIButton *previewButton;
@property(nonatomic, strong) UIButton *downloadButton;
@property(nonatomic, strong) UISegmentedControl *kindControl;
@property(nonatomic, strong) UIView *uploadRow;
@property(nonatomic, strong) UISwitch *uploadSwitch;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, assign) BOOL previewing;
@property(nonatomic, assign) BOOL previewReachedRange;
@property(nonatomic, assign) CFTimeInterval previewStartedAt;
@property(nonatomic, assign) CFTimeInterval lastSeek;
@end

@implementation YTKACEClipRangeController

- (instancetype)initWithTitle:(NSString *)title
                     duration:(NSTimeInterval)duration
                        start:(NSTimeInterval)start
                          end:(NSTimeInterval)end
                      handler:(YTKACEClipRangeHandler)handler {
    self = [super initWithNibName:nil bundle:nil];
    if (self == nil) return nil;
    _videoTitle = [title copy] ?: @"";
    _duration = isfinite(duration) && duration > 0.0 ? duration : 0.0;
    _start = YTKACEClipRound(MAX(0.0, start));
    _end = YTKACEClipRound(end);
    if (_duration > 0.0) {
        _start = MIN(_start, MAX(_duration - YTKACEClipMinimumLength, 0.0));
        _end = MIN(_end, _duration);
    }
    if (_end < _start + YTKACEClipMinimumLength) _end = _start + YTKACEClipMinimumLength;
    _handler = [handler copy];
    return self;
}

- (void)dealloc {
    [_timer invalidate];
}

- (BOOL)live {
    return self.seek != nil && self.currentTime != nil;
}

- (NSTimeInterval)maximumTime {
    return self.duration > 0.0 ? self.duration : 24.0 * 3600.0;
}

#pragma mark Building

static UILabel *YTKACEClipLabel(UIFont *font, UIColor *color) {
    UILabel *label = [UILabel new];
    label.font = font;
    label.textColor = color;
    label.adjustsFontForContentSizeCategory = NO;
    return label;
}

- (UIButton *)smallButton:(NSString *)title action:(SEL)action tag:(NSInteger)tag {
    UIButtonConfiguration *configuration = UIButtonConfiguration.grayButtonConfiguration;
    configuration.title = title;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(7.0, 8.0, 7.0, 8.0);
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *result = [attributes mutableCopy];
        result[NSFontAttributeName] = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightSemibold];
        return result;
    };
    UIButton *button = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
    button.tag = tag;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIButton *)timeButtonWithTag:(NSInteger)tag {
    UIButton *button = [UIButton buttonWithConfiguration:UIButtonConfiguration.grayButtonConfiguration
                                           primaryAction:nil];
    button.tag = tag;
    [button addTarget:self action:@selector(timeTapped:) forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIStackView *)row:(NSArray<UIView *> *)views spacing:(CGFloat)spacing {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:views];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = spacing;
    row.alignment = UIStackViewAlignmentCenter;
    return row;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.tintColor = YTKACEAccentColor();

    UILabel *heading = YTKACEClipLabel([UIFont systemFontOfSize:17.0 weight:UIFontWeightBold], UIColor.labelColor);
    heading.text = YTKACELocalized(@"Download a Range");
    UILabel *subtitle = YTKACEClipLabel([UIFont systemFontOfSize:13.0], UIColor.secondaryLabelColor);
    subtitle.text = self.videoTitle;
    subtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    UIStackView *titles = [[UIStackView alloc] initWithArrangedSubviews:@[heading, subtitle]];
    titles.axis = UILayoutConstraintAxisVertical;
    titles.spacing = 2.0;
    UIButton *close = [UIButton buttonWithType:UIButtonTypeClose];
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [close setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [titles setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                            forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *header = [self row:@[titles, close] spacing:12.0];
    header.alignment = UIStackViewAlignmentTop;

    self.startButton = [self timeButtonWithTag:0];
    self.endButton = [self timeButtonWithTag:1];
    self.lengthLabel = YTKACEClipLabel([UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold],
                                       UIColor.secondaryLabelColor);
    self.lengthLabel.textAlignment = NSTextAlignmentCenter;
    self.lengthLabel.numberOfLines = 2;
    [self.lengthLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *times = [self row:@[self.startButton, self.lengthLabel, self.endButton] spacing:10.0];
    times.alignment = UIStackViewAlignmentFill;
    [self.startButton.widthAnchor constraintEqualToAnchor:self.endButton.widthAnchor].active = YES;

    self.timeline = [YTKACEClipTimeline new];
    self.timeline.duration = self.duration;
    self.timeline.start = self.start;
    self.timeline.end = self.end;
    self.timeline.activeHandle = 0;
    NSMutableArray<NSNumber *> *chapterStarts = [NSMutableArray array];
    for (NSDictionary *chapter in self.chapters) [chapterStarts addObject:chapter[@"start"] ?: @0];
    self.timeline.chapterStarts = chapterStarts;
    __weak YTKACEClipRangeController *weakSelf = self;
    self.timeline.changed = ^(NSInteger handle, BOOL finished) {
        [weakSelf timelineChangedHandle:handle finished:finished];
    };
    NSLayoutConstraint *timelineHeight = [self.timeline.heightAnchor constraintEqualToConstant:52.0];
    timelineHeight.priority = UILayoutPriorityRequired - 1;
    timelineHeight.active = YES;
    self.timeline.hidden = self.duration <= 0.0;
    UILabel *zero = YTKACEClipLabel([UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular],
                                    UIColor.tertiaryLabelColor);
    zero.text = @"0:00";
    self.durationLabel = YTKACEClipLabel([UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular],
                                         UIColor.tertiaryLabelColor);
    self.durationLabel.text = YTKACEClipPreciseText(self.duration);
    self.durationLabel.textAlignment = NSTextAlignmentRight;
    UIStackView *scale = [self row:@[zero, self.durationLabel] spacing:0.0];
    scale.distribution = UIStackViewDistributionEqualSpacing;
    scale.hidden = self.timeline.hidden;

    // Fine moves for the selected handle, and the playing position.
    NSArray<NSArray *> *steps = @[@[@"−1", @(-1.0)], @[@"−0.1", @(-0.1)], @[@"+0.1", @(0.1)], @[@"+1", @(1.0)]];
    NSMutableArray<UIView *> *nudges = [NSMutableArray array];
    for (NSUInteger index = 0; index < steps.count; index++) {
        [nudges addObject:[self smallButton:steps[index][0] action:@selector(nudgeTapped:) tag:(NSInteger)index]];
    }
    self.nowButton = [self smallButton:YTKACELocalized(@"Current Position") action:@selector(nowTapped) tag:0];
    [nudges insertObject:self.nowButton atIndex:2];
    self.nowButton.hidden = ![self live];
    UIStackView *nudgeRow = [self row:nudges spacing:6.0];
    nudgeRow.distribution = UIStackViewDistributionFillProportionally;

    // Quick lengths from the start.
    UILabel *lengthTitle = YTKACEClipLabel([UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold],
                                           UIColor.secondaryLabelColor);
    lengthTitle.text = YTKACELocalized(@"Length");
    NSMutableArray<UIView *> *quick = [NSMutableArray arrayWithObject:lengthTitle];
    NSArray<NSNumber *> *lengths = @[@15, @30, @60, @180, @300];
    for (NSNumber *length in lengths) {
        NSInteger seconds = length.integerValue;
        NSString *title = seconds < 60
            ? [NSString stringWithFormat:YTKACELocalized(@"%lds"), (long)seconds]
            : [NSString stringWithFormat:YTKACELocalized(@"%ldm"), (long)(seconds / 60)];
        [quick addObject:[self smallButton:title action:@selector(lengthTapped:) tag:seconds]];
    }
    UIScrollView *quickScroll = [self scrollingRow:quick];

    NSMutableArray<UIView *> *arranged = [NSMutableArray arrayWithArray:@[header, times, self.timeline, scale,
                                                                           nudgeRow, quickScroll]];
    if (self.chapters.count > 1) {
        UILabel *chapterTitle = YTKACEClipLabel([UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold],
                                                UIColor.secondaryLabelColor);
        chapterTitle.text = YTKACELocalized(@"Chapters");
        NSMutableArray<UIView *> *chapterButtons = [NSMutableArray arrayWithObject:chapterTitle];
        for (NSUInteger index = 0; index < self.chapters.count; index++) {
            NSDictionary *chapter = self.chapters[index];
            NSString *name = [chapter[@"title"] length] != 0 ? chapter[@"title"]
                : [NSString stringWithFormat:@"%lu", (unsigned long)(index + 1)];
            UIButtonConfiguration *configuration = UIButtonConfiguration.grayButtonConfiguration;
            configuration.title = name.length > 24
                ? [[name substringToIndex:[name rangeOfComposedCharacterSequenceAtIndex:23].location]
                      stringByAppendingString:@"…"]
                : name;
            configuration.subtitle = YTKACEClipPreciseText([chapter[@"start"] doubleValue]);
            configuration.cornerStyle = UIButtonConfigurationCornerStyleLarge;
            UIButton *button = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
            button.tag = (NSInteger)index;
            [button addTarget:self action:@selector(chapterTapped:) forControlEvents:UIControlEventTouchUpInside];
            [chapterButtons addObject:button];
        }
        [arranged addObject:[self scrollingRow:chapterButtons]];
    }

    self.kindControl = [[UISegmentedControl alloc] initWithItems:@[YTKACELocalized(@"Video"),
                                                                   YTKACELocalized(@"Audio")]];
    self.kindControl.selectedSegmentIndex = 0;
    [self.kindControl addTarget:self action:@selector(kindChanged) forControlEvents:UIControlEventValueChanged];
    [arranged addObject:self.kindControl];

    UILabel *uploadLabel = YTKACEClipLabel([UIFont systemFontOfSize:15.0], UIColor.labelColor);
    uploadLabel.text = YTKACELocalized(@"Post to YouTube After Download");
    uploadLabel.numberOfLines = 2;
    self.uploadSwitch = [UISwitch new];
    [self.uploadSwitch setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    self.uploadRow = [self row:@[uploadLabel, self.uploadSwitch] spacing:12.0];
    [arranged addObject:self.uploadRow];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:arranged];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14.0;
    [stack setCustomSpacing:18.0 afterView:header];
    [stack setCustomSpacing:2.0 afterView:self.timeline];
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIScrollView *scroll = [YTKACEClipScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    // The handles follow the finger from the first touch.
    scroll.delaysContentTouches = NO;
    [scroll addSubview:stack];
    [self.view addSubview:scroll];

    UIButtonConfiguration *previewConfiguration = UIButtonConfiguration.grayButtonConfiguration;
    previewConfiguration.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    previewConfiguration.imagePadding = 6.0;
    self.previewButton = [UIButton buttonWithConfiguration:previewConfiguration primaryAction:nil];
    [self.previewButton addTarget:self action:@selector(previewTapped) forControlEvents:UIControlEventTouchUpInside];
    self.previewButton.hidden = ![self live];
    UIButtonConfiguration *downloadConfiguration = UIButtonConfiguration.filledButtonConfiguration;
    downloadConfiguration.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    downloadConfiguration.titleAlignment = UIButtonConfigurationTitleAlignmentCenter;
    self.downloadButton = [UIButton buttonWithConfiguration:downloadConfiguration primaryAction:nil];
    [self.downloadButton addTarget:self action:@selector(downloadTapped) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *actions = [self row:@[self.previewButton, self.downloadButton] spacing:10.0];
    actions.alignment = UIStackViewAlignmentFill;
    actions.translatesAutoresizingMaskIntoConstraints = NO;
    NSLayoutConstraint *previewWidth = [self.previewButton.widthAnchor constraintEqualToAnchor:actions.widthAnchor
                                                                                    multiplier:0.34];
    previewWidth.priority = UILayoutPriorityRequired - 1;
    previewWidth.active = YES;
    [self.view addSubview:actions];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:actions.topAnchor constant:-8.0],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:22.0],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-8.0],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:18.0],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-18.0],
        [actions.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:18.0],
        [actions.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-18.0],
        [actions.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10.0],
        [actions.heightAnchor constraintEqualToConstant:54.0],
    ]];
    [self refresh];
}

- (UIScrollView *)scrollingRow:(NSArray<UIView *> *)views {
    UIStackView *row = [self row:views spacing:8.0];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [UIScrollView new];
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.alwaysBounceHorizontal = YES;
    [scroll addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [row.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [row.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [row.heightAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.heightAnchor],
    ]];
    CGFloat height = 0.0;
    for (UIView *view in views) height = MAX(height, view.intrinsicContentSize.height);
    [scroll.heightAnchor constraintEqualToConstant:MAX(height, 34.0)].active = YES;
    return scroll;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (![self live] || self.timer != nil) return;
    __weak YTKACEClipRangeController *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(__unused NSTimer *timer) {
        [weakSelf tick];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self tick];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
    if (self.previewing && self.playback != nil) self.playback(NO);
    self.previewing = NO;
    [self refresh];
}

- (void)tick {
    if (self.currentTime == nil) return;
    NSTimeInterval now = self.currentTime();
    if (!isfinite(now)) return;
    self.timeline.position = now;
    if (self.previewing) {
        // YouTube's player reports the old time for a moment after a seek
        // (the end handle's), so the end only counts once the player is seen
        // inside the range, or after a moment for very short ranges.
        if (now < self.end - 0.3) self.previewReachedRange = YES;
        BOOL settled = self.previewReachedRange || CACurrentMediaTime() - self.previewStartedAt > 1.0;
        if (settled && now >= self.end - 0.05) {
            self.previewing = NO;
            if (self.playback != nil) self.playback(NO);
            [self refresh];
        }
    }
}

#pragma mark State

- (void)refresh {
    NSArray<UIButton *> *buttons = @[self.startButton, self.endButton];
    NSArray<NSString *> *names = @[YTKACELocalized(@"Start"), YTKACELocalized(@"End")];
    NSArray<NSNumber *> *values = @[@(self.start), @(self.end)];
    for (NSUInteger index = 0; index < 2; index++) {
        BOOL active = (NSInteger)index == self.activeHandle;
        UIButtonConfiguration *configuration = active
            ? UIButtonConfiguration.tintedButtonConfiguration : UIButtonConfiguration.grayButtonConfiguration;
        configuration.cornerStyle = UIButtonConfigurationCornerStyleLarge;
        configuration.titleAlignment = UIButtonConfigurationTitleAlignmentCenter;
        configuration.contentInsets = NSDirectionalEdgeInsetsMake(8.0, 6.0, 8.0, 6.0);
        configuration.attributedTitle = [[NSAttributedString alloc]
            initWithString:YTKACEClipPreciseText(values[index].doubleValue)
                attributes:@{NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:22.0
                                                                                   weight:UIFontWeightSemibold]}];
        configuration.attributedSubtitle = [[NSAttributedString alloc]
            initWithString:names[index]
                attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium]}];
        buttons[index].configuration = configuration;
    }
    NSString *length = YTKACEClipPreciseText(self.end - self.start);
    self.lengthLabel.text = [NSString stringWithFormat:@"%@\n%@", YTKACELocalized(@"Length"), length];
    self.timeline.start = self.start;
    self.timeline.end = self.end;
    self.timeline.activeHandle = self.activeHandle;
    [self.timeline setNeedsLayout];

    UIButtonConfiguration *preview = self.previewButton.configuration;
    preview.title = self.previewing ? YTKACELocalized(@"Stop") : YTKACELocalized(@"Preview");
    preview.image = [UIImage systemImageNamed:self.previewing ? @"stop.fill" : @"play.fill"];
    self.previewButton.configuration = preview;

    BOOL audio = self.kindControl.selectedSegmentIndex == 1;
    self.uploadRow.hidden = audio;
    UIButtonConfiguration *download = self.downloadButton.configuration;
    download.attributedTitle = [[NSAttributedString alloc]
        initWithString:audio ? YTKACELocalized(@"Download Audio") : YTKACELocalized(@"Download Video")
            attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold]}];
    download.attributedSubtitle = [[NSAttributedString alloc]
        initWithString:[NSString stringWithFormat:@"%@〜%@ (%@)", YTKACEClipPreciseText(self.start),
                        YTKACEClipPreciseText(self.end), length]
            attributes:@{NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:12.0
                                                                              weight:UIFontWeightMedium]}];
    self.downloadButton.configuration = download;
}

// Keeps the range in the video and at least half a second long, moving the
// other end when the one being set would pass it.
- (void)setStart:(NSTimeInterval)start end:(NSTimeInterval)end moving:(NSInteger)handle {
    NSTimeInterval maximum = [self maximumTime];
    start = YTKACEClipRound(MIN(MAX(start, 0.0), MAX(maximum - YTKACEClipMinimumLength, 0.0)));
    end = YTKACEClipRound(MIN(MAX(end, YTKACEClipMinimumLength), maximum));
    if (end - start < YTKACEClipMinimumLength) {
        if (handle == 0) end = MIN(start + YTKACEClipMinimumLength, maximum);
        else start = MAX(end - YTKACEClipMinimumLength, 0.0);
    }
    self.start = start;
    self.end = end;
    [self refresh];
}

- (void)seekToHandle:(NSInteger)handle force:(BOOL)force {
    if (self.seek == nil) return;
    if (self.previewing) {
        self.previewing = NO;
        if (self.playback != nil) self.playback(NO);
        [self refresh];
    }
    CFTimeInterval now = CACurrentMediaTime();
    if (!force && now - self.lastSeek < 0.12) return;
    self.lastSeek = now;
    self.seek(handle == 1 ? self.end : self.start);
}

- (void)timelineChangedHandle:(NSInteger)handle finished:(BOOL)finished {
    self.activeHandle = self.timeline.activeHandle;
    self.start = self.timeline.start;
    self.end = self.timeline.end;
    [self refresh];
    [self seekToHandle:handle force:finished];
}

#pragma mark Actions

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)timeTapped:(UIButton *)button {
    if (button.tag != self.activeHandle) {
        self.activeHandle = button.tag;
        [self refresh];
        [self seekToHandle:self.activeHandle force:YES];
        return;
    }
    // A second tap types the time.
    NSInteger handle = button.tag;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:handle == 0 ? YTKACELocalized(@"Start") : YTKACELocalized(@"End")
                         message:YTKACELocalized(@"Enter as 1:23 or 1:02:03.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = YTKACEClipPreciseText(handle == 0 ? self.start : self.end);
        field.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak YTKACEClipRangeController *weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                              style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"OK")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        YTKACEClipRangeController *strongSelf = weakSelf;
        NSTimeInterval value = YTKACEParseClipTime(weakAlert.textFields.firstObject.text ?: @"");
        if (strongSelf == nil || value < 0.0) return;
        if (handle == 0) [strongSelf setStart:value end:strongSelf.end moving:0];
        else [strongSelf setStart:strongSelf.start end:value moving:1];
        [strongSelf seekToHandle:handle force:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)nudgeTapped:(UIButton *)button {
    static const double steps[] = {-1.0, -0.1, 0.1, 1.0};
    if (button.tag < 0 || button.tag > 3) return;
    double step = steps[button.tag];
    if (self.activeHandle == 0) [self setStart:self.start + step end:self.end moving:0];
    else [self setStart:self.start end:self.end + step moving:1];
    [self seekToHandle:self.activeHandle force:YES];
}

- (void)nowTapped {
    if (self.currentTime == nil) return;
    NSTimeInterval now = self.currentTime();
    if (!isfinite(now)) return;
    if (self.activeHandle == 0) [self setStart:now end:self.end moving:0];
    else [self setStart:self.start end:now moving:1];
    [[UISelectionFeedbackGenerator new] selectionChanged];
}

- (void)lengthTapped:(UIButton *)button {
    [self setStart:self.start end:self.start + (NSTimeInterval)button.tag moving:0];
    self.activeHandle = 1;
    [self refresh];
    [self seekToHandle:1 force:YES];
}

- (void)chapterTapped:(UIButton *)button {
    if (button.tag < 0 || button.tag >= (NSInteger)self.chapters.count) return;
    NSDictionary *chapter = self.chapters[(NSUInteger)button.tag];
    double start = [chapter[@"start"] doubleValue];
    double end = [chapter[@"end"] doubleValue];
    if (!(end > start)) end = button.tag + 1 < (NSInteger)self.chapters.count
        ? [self.chapters[(NSUInteger)button.tag + 1][@"start"] doubleValue] : [self maximumTime];
    self.activeHandle = 0;
    [self setStart:start end:end moving:0];
    [self seekToHandle:0 force:YES];
}

- (void)kindChanged {
    [self refresh];
}

- (void)previewTapped {
    if (self.seek == nil || self.playback == nil) return;
    if (self.previewing) {
        self.previewing = NO;
        self.playback(NO);
    } else {
        self.previewing = YES;
        self.previewReachedRange = NO;
        self.previewStartedAt = CACurrentMediaTime();
        self.seek(self.start);
        self.playback(YES);
    }
    [self refresh];
}

- (void)downloadTapped {
    BOOL audio = self.kindControl.selectedSegmentIndex == 1;
    BOOL upload = !audio && self.uploadSwitch.isOn;
    NSTimeInterval start = self.start;
    NSTimeInterval end = self.end;
    YTKACEClipRangeHandler handler = self.handler;
    [self dismissViewControllerAnimated:YES completion:^{
        if (handler != nil) handler(start, end, audio, upload);
    }];
}

- (void)presentFromViewController:(UIViewController *)presenter {
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (sheet != nil) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                          UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
        sheet.prefersScrollingExpandsWhenScrolledToEdge = NO;
        // The player above stays bright so the chosen frame can be seen.
        if ([self live]) {
            sheet.largestUndimmedDetentIdentifier = UISheetPresentationControllerDetentIdentifierMedium;
        }
    }
    [presenter presentViewController:self animated:YES completion:nil];
}

@end

#import "ClipRangePicker.h"
#import "ClipUploader.h"
#import "DownloadProgressView.h"
#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Assets.h"
#import "../../UI/Notice.h"

double YTKACECurrentPlaybackRate(void);

// Download a Range. The sheet is no taller than leaves the video above it
// showing: dragging a handle moves the player to that frame, and Preview plays
// the range once. What becomes of the range (a video, audio, or a post) is
// picked at the bottom, which never scrolls away.

static NSString *const YTKACEClipSheetDetent = @"YTKACEClipRange";
static const CGFloat YTKACEClipSheetMargin = 18.0;
static const CGFloat YTKACEClipSheetTop = 22.0;
static const CGFloat YTKACEClipSheetGap = 10.0;
static const NSUInteger YTKACEClipTitleLength = 100;
// The choices at the bottom of the sheet.
static const NSInteger YTKACEClipKindAudio = 1;
static const NSInteger YTKACEClipKindPost = 2;
static const NSInteger YTKACEClipPrivacyPublic = 2;
static const NSTimeInterval YTKACEClipMinimumLength = 0.5;
// A video put at its very end counts as finished, even when paused.
static const NSTimeInterval YTKACEClipEndMargin = 0.5;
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

static BOOL YTKACEClipSheetVisible;
static BOOL YTKACEClipSheetLive;

BOOL YTKACEClipRangeSheetVisible(void) {
    return YTKACEClipSheetVisible;
}

BOOL YTKACEClipRangeSheetHoldsVideo(void) {
    return YTKACEClipSheetVisible && YTKACEClipSheetLive &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

static NSTimeInterval YTKACEClipRound(NSTimeInterval value) {
    return round(value * 10.0) / 10.0;
}

#pragma mark - Timeline

// A trimmer like the Photos one: the range is framed in the accent color with
// a handle on each side; chapters are marked, and so is the playing position.
//
// For short ranges in long videos the bar can be zoomed in on the range; a thin
// bar above it then shows the whole video and where the zoomed part is, and
// dragging there moves it. A handle pulled past either end of the zoomed bar
// scrolls it along. Handles move with the finger, and slower the further the
// finger is moved up or down from the bar, as with the Music app's scrubber.

static const CGFloat YTKACEClipBarHeight = 44.0;
static const CGFloat YTKACEClipOverviewHeight = 6.0;
static const CGFloat YTKACEClipKnobSize = 16.0;
// How far along the bar a finger goes before a touch isn't a tap any more, and
// how far across it still is one.
static const CGFloat YTKACEClipTapSlack = 5.0;
static const CGFloat YTKACEClipTapDrift = 10.0;
// One that goes across the bar this soon was meant for the sheet.
static const NSTimeInterval YTKACEClipSwipeTime = 0.25;
// How much is heard of the range before its end when that is set.
static const NSTimeInterval YTKACEClipTail = 3.0;
// Videos up to this long are fine-grained enough on the whole bar.
static const NSTimeInterval YTKACEClipZoomableDuration = 30.0;

@interface YTKACEClipTimeline ()
// The part of the video the bar shows; the whole video unless zoomed.
@property(nonatomic, assign) NSTimeInterval zoomLength;
@property(nonatomic, assign) NSTimeInterval windowOrigin;
@property(nonatomic, assign) NSTimeInterval dragTime;
@property(nonatomic, assign) NSTimeInterval grabLength;
@property(nonatomic, assign) CGPoint lastPoint;
@property(nonatomic, assign) NSTimeInterval snapPosition;
@property(nonatomic, strong) NSNumber *snapped;
@property(nonatomic, strong) UISelectionFeedbackGenerator *feedback;
@property(nonatomic, strong) CADisplayLink *panLink;
@property(nonatomic, strong) UIView *track;
@property(nonatomic, strong) UIView *selection;
@property(nonatomic, strong) UIView *startHandle;
@property(nonatomic, strong) UIView *endHandle;
@property(nonatomic, strong) UIView *playhead;
@property(nonatomic, strong) UIView *knob;
@property(nonatomic, assign) CGPoint touchPoint;
@property(nonatomic, assign) NSTimeInterval touchedAt;
// It may still be a tap, which brings the playhead to the finger. Nothing moves
// until that is settled.
@property(nonatomic, assign) BOOL tapping;
// The playhead is away from the finger, and comes to it once that moves.
@property(nonatomic, assign) BOOL fetching;
@property(nonatomic, strong) UIView *overview;
@property(nonatomic, strong) UIView *overviewSelection;
@property(nonatomic, strong) UIView *overviewWindow;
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

static UIView *YTKACEClipPlainView(void) {
    UIView *view = [UIView new];
    view.userInteractionEnabled = NO;
    return view;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    _dragging = -1;
    _position = -1.0;
    _fineScale = 1.0;
    _ticks = [NSMutableArray array];
    _feedback = [UISelectionFeedbackGenerator new];
    _track = YTKACEClipPlainView();
    _track.backgroundColor = UIColor.tertiarySystemFillColor;
    _track.layer.cornerRadius = 8.0;
    _track.layer.cornerCurve = kCACornerCurveContinuous;
    _track.clipsToBounds = YES;
    [self addSubview:_track];
    _overview = YTKACEClipPlainView();
    _overview.backgroundColor = UIColor.tertiarySystemFillColor;
    _overview.layer.cornerRadius = YTKACEClipOverviewHeight * 0.5;
    _overview.clipsToBounds = YES;
    _overview.hidden = YES;
    [self addSubview:_overview];
    _overviewSelection = YTKACEClipPlainView();
    [_overview addSubview:_overviewSelection];
    _overviewWindow = YTKACEClipPlainView();
    _overviewWindow.layer.borderWidth = 1.5;
    _overviewWindow.layer.cornerRadius = 3.0;
    _overviewWindow.hidden = YES;
    [self addSubview:_overviewWindow];
    _selection = YTKACEClipPlainView();
    _selection.layer.borderWidth = 3.0;
    [self addSubview:_selection];
    _playhead = YTKACEClipPlainView();
    _playhead.backgroundColor = UIColor.labelColor;
    _playhead.layer.cornerRadius = 1.0;
    _playhead.hidden = YES;
    [self addSubview:_playhead];
    _knob = YTKACEClipPlainView();
    _knob.backgroundColor = UIColor.labelColor;
    _knob.layer.cornerRadius = YTKACEClipKnobSize * 0.5;
    _knob.hidden = YES;
    [self addSubview:_knob];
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
    self.overviewSelection.backgroundColor = accent;
    self.overviewWindow.layer.borderColor = UIColor.labelColor.CGColor;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    [self tintColorDidChange];
}

- (void)willMoveToWindow:(UIWindow *)window {
    [super willMoveToWindow:window];
    if (window == nil) [self stopAutoPan];
}

// While a handle is held, the sheet and its scroll view leave the touch alone,
// so the finger can go up and down for finer steps.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (self.dragging >= 0 && gestureRecognizer.view != self) return NO;
    return [super gestureRecognizerShouldBegin:gestureRecognizer];
}

#pragma mark Geometry

// What is left under the bar: the end of the playhead, or its knob.
- (CGFloat)barBottomRoom {
    return self.scrubbed != nil ? 4.0 + YTKACEClipKnobSize : 4.0;
}

- (CGFloat)barHeight {
    return MIN(YTKACEClipBarHeight, MAX(8.0, CGRectGetHeight(self.bounds) - 14.0 - [self barBottomRoom]));
}

// The bar sits at the bottom, under the overview, with room for the playhead.
- (CGFloat)barTop {
    return CGRectGetHeight(self.bounds) - [self barHeight] - [self barBottomRoom];
}

- (CGFloat)trackMinX {
    return YTKACEClipHandleWidth;
}

- (CGFloat)trackWidth {
    return MAX(1.0, CGRectGetWidth(self.bounds) - YTKACEClipHandleWidth * 2.0);
}

- (BOOL)canZoom {
    return self.duration > YTKACEClipZoomableDuration;
}

- (BOOL)zoomed {
    return self.zoomLength > 0.0 && self.zoomLength < self.duration;
}

- (NSTimeInterval)windowLength {
    return [self zoomed] ? self.zoomLength : self.duration;
}

- (NSTimeInterval)windowStart {
    return [self zoomed] ? self.windowOrigin : 0.0;
}

- (void)setWindowOrigin:(NSTimeInterval)windowOrigin {
    NSTimeInterval latest = MAX(self.duration - self.zoomLength, 0.0);
    _windowOrigin = MIN(MAX(isfinite(windowOrigin) ? windowOrigin : 0.0, 0.0), latest);
}

- (CGFloat)xForTime:(NSTimeInterval)time {
    NSTimeInterval length = [self windowLength];
    if (length <= 0.0) return [self trackMinX];
    double fraction = (time - [self windowStart]) / length;
    return [self trackMinX] + (CGFloat)MIN(MAX(fraction, 0.0), 1.0) * [self trackWidth];
}

- (NSTimeInterval)timeForX:(CGFloat)x {
    double fraction = (x - [self trackMinX]) / [self trackWidth];
    return [self windowStart] + MIN(MAX(fraction, 0.0), 1.0) * [self windowLength];
}

- (BOOL)showsTime:(NSTimeInterval)time {
    NSTimeInterval from = [self windowStart];
    return time >= from - 0.001 && time <= from + [self windowLength] + 0.001;
}

#pragma mark Zoom

- (void)changedWindow {
    [self setNeedsLayout];
    if (self.windowChanged != nil) self.windowChanged();
}

// Shows the range three times over (20 s to 2 min, and at most half the
// video). A range too long for that is zoomed around the handle being set.
- (void)zoomAroundHandle:(NSInteger)handle {
    if (![self canZoom]) return;
    NSTimeInterval length = self.end - self.start;
    NSTimeInterval window = MIN(MIN(MAX(length * 3.0, 20.0), 120.0), self.duration * 0.5);
    NSTimeInterval center = length * 1.2 <= window ? (self.start + self.end) * 0.5
        : (handle == 1 ? self.end : self.start);
    self.zoomLength = window;
    self.windowOrigin = center - window * 0.5;
    [self changedWindow];
}

- (void)showWholeVideo {
    if (![self zoomed]) return;
    self.zoomLength = 0.0;
    self.windowOrigin = 0.0;
    [self changedWindow];
}

// Scrolls the zoomed bar just enough that a time set some other way (a button,
// typing, a handle left off the bar) shows, a little in from its end.
- (void)reveal:(NSTimeInterval)time {
    if (![self zoomed]) return;
    NSTimeInterval from = [self windowStart];
    NSTimeInterval length = [self windowLength];
    NSTimeInterval margin = length * 0.1;
    if (time < from + margin) self.windowOrigin = time - margin;
    else if (time > from + length - margin) self.windowOrigin = time - length + margin;
    else return;
    [self changedWindow];
}

- (void)revealIfHidden:(NSTimeInterval)time {
    if (![self showsTime:time]) [self reveal:time];
}

#pragma mark Layout

- (void)setChapterStarts:(NSArray<NSNumber *> *)chapterStarts {
    _chapterStarts = [chapterStarts copy];
    for (UIView *tick in self.ticks) [tick removeFromSuperview];
    [self.ticks removeAllObjects];
    for (NSNumber *start in chapterStarts) {
        if (start.doubleValue <= 0.0) continue;
        UIView *tick = YTKACEClipPlainView();
        tick.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.35];
        [self.track addSubview:tick];
        [self.ticks addObject:tick];
    }
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat barHeight = [self barHeight];
    CGFloat top = [self barTop];
    self.track.frame = CGRectMake([self trackMinX], top, [self trackWidth], barHeight);
    NSUInteger index = 0;
    for (NSNumber *start in self.chapterStarts) {
        if (start.doubleValue <= 0.0 || index >= self.ticks.count) continue;
        UIView *tick = self.ticks[index++];
        tick.hidden = ![self showsTime:start.doubleValue];
        CGFloat x = [self xForTime:start.doubleValue] - [self trackMinX];
        tick.frame = CGRectMake(round(x), 0.0, 1.0, barHeight);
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
    BOOL showsPlayhead = self.position >= 0.0 && self.duration > 0.0 && [self showsTime:self.position];
    self.playhead.hidden = !showsPlayhead;
    if (showsPlayhead) {
        self.playhead.frame = CGRectMake([self xForTime:self.position] - 1.0, top - 4.0, 2.0, barHeight + 8.0);
        [self bringSubviewToFront:self.playhead];
    }
    self.knob.hidden = !showsPlayhead || self.scrubbed == nil;
    if (!self.knob.hidden) {
        self.knob.bounds = CGRectMake(0.0, 0.0, YTKACEClipKnobSize, YTKACEClipKnobSize);
        self.knob.center = CGPointMake([self xForTime:self.position],
                                       top + barHeight + 3.0 + YTKACEClipKnobSize * 0.5);
        self.knob.transform = self.dragging == 4 ? CGAffineTransformMakeScale(1.25, 1.25)
            : CGAffineTransformIdentity;
        [self bringSubviewToFront:self.knob];
    }

    // The whole video above the zoomed bar: the range, and a frame where the bar is.
    BOOL zoomed = [self zoomed] && self.duration > 0.0;
    self.overview.hidden = !zoomed;
    self.overviewWindow.hidden = !zoomed;
    if (zoomed) {
        CGFloat width = [self trackWidth];
        CGFloat overviewTop = top - 8.0 - YTKACEClipOverviewHeight;
        self.overview.frame = CGRectMake([self trackMinX], overviewTop, width, YTKACEClipOverviewHeight);
        CGFloat (^at)(NSTimeInterval) = ^CGFloat(NSTimeInterval time) {
            return (CGFloat)MIN(MAX(time / self.duration, 0.0), 1.0) * width;
        };
        CGFloat selectionX = at(self.start);
        self.overviewSelection.frame = CGRectMake(selectionX, 0.0, MAX(at(self.end) - selectionX, 2.0),
                                                  YTKACEClipOverviewHeight);
        CGFloat windowX = at([self windowStart]);
        CGFloat windowWidth = MAX(at([self windowStart] + [self windowLength]) - windowX, 6.0);
        self.overviewWindow.frame = CGRectMake([self trackMinX] + windowX - 1.5, overviewTop - 3.0,
                                               windowWidth + 3.0, YTKACEClipOverviewHeight + 6.0);
    }
}

- (void)setPosition:(NSTimeInterval)position {
    if (fabs(position - _position) < 0.05) return;
    _position = position;
    [self setNeedsLayout];
}

#pragma mark Dragging

// Handles stick to a chapter's start or the playing position when close.
- (NSTimeInterval)snap:(NSTimeInterval)time {
    NSMutableArray<NSNumber *> *targets = [self.chapterStarts mutableCopy] ?: [NSMutableArray array];
    // The position from when the drag began: dragging seeks the player, and
    // the live one would follow the handle around.
    if (self.snapPosition >= 0.0) [targets addObject:@(self.snapPosition)];
    CGFloat x = [self xForTime:time];
    NSNumber *found = nil;
    for (NSNumber *target in targets) {
        if ([self showsTime:target.doubleValue] && fabs([self xForTime:target.doubleValue] - x) <= 6.0) {
            found = target;
            break;
        }
    }
    if (found != nil && ![found isEqual:self.snapped]) [self.feedback selectionChanged];
    self.snapped = found;
    return found != nil ? found.doubleValue : time;
}

// The time the finger asks for is kept unrounded and inside what the held part
// can reach, so turning back moves it again at once.
- (void)applyDragTime {
    if (self.dragging == 0) {
        self.dragTime = MIN(MAX(self.dragTime, 0.0), MAX(self.end - YTKACEClipMinimumLength, 0.0));
        NSTimeInterval time = self.fineScale < 1.0 ? self.dragTime : [self snap:self.dragTime];
        self.start = YTKACEClipRound(MIN(time, MAX(self.end - YTKACEClipMinimumLength, 0.0)));
    } else if (self.dragging == 1) {
        self.dragTime = MIN(MAX(self.dragTime, self.start + YTKACEClipMinimumLength), self.duration);
        NSTimeInterval time = self.fineScale < 1.0 ? self.dragTime : [self snap:self.dragTime];
        self.end = YTKACEClipRound(MIN(MAX(time, self.start + YTKACEClipMinimumLength), self.duration));
    } else if (self.dragging == 2) {
        self.dragTime = MIN(MAX(self.dragTime, 0.0), MAX(self.duration - self.grabLength, 0.0));
        self.start = YTKACEClipRound(self.dragTime);
        self.end = MIN(self.duration, YTKACEClipRound(self.start + self.grabLength));
    } else if (self.dragging == 4) {
        self.dragTime = MIN(MAX(self.dragTime, 0.0), self.duration);
        self.position = self.dragTime;
    }
    [self setNeedsLayout];
}

// Something held was moved, or for the playhead taken hold of.
- (void)tell:(YTKACEClipScrub)phase {
    if (self.dragging == 4) {
        if (self.scrubbed != nil) self.scrubbed(self.position, phase);
    } else if (self.changed != nil) {
        self.changed([self reportedHandle], NO);
    }
}

// The knob's strip under the bar is the playhead's all along, and brings it to
// the finger. On the bar the handles come first: at the start of the range the
// playhead stands right beside one.
- (BOOL)takesPlayheadAt:(CGPoint)point handle:(CGFloat)away {
    if (self.scrubbed == nil || self.position < 0.0) return NO;
    if (point.y > [self barTop] + [self barHeight]) return YES;
    return away > 26.0 && [self showsTime:self.position] &&
        fabs(point.x - [self xForTime:self.position]) <= 14.0;
}

// Further from the bar, slower: up to 36 pt away the handle keeps up with the
// finger, then it moves at a half, a quarter and a tenth of its speed.
- (CGFloat)fineScaleForY:(CGFloat)y {
    CGFloat top = [self barTop];
    CGFloat bottom = top + [self barHeight];
    CGFloat away = y < top ? top - y : (y > bottom ? y - bottom : 0.0);
    if (away < 36.0) return 1.0;
    if (away < 90.0) return 0.5;
    if (away < 150.0) return 0.25;
    return 0.1;
}

// Dragging on the overview centers the zoomed part on the finger.
- (void)panOverviewTo:(CGFloat)x {
    double fraction = MIN(MAX((x - [self trackMinX]) / [self trackWidth], 0.0), 1.0);
    self.windowOrigin = fraction * self.duration - [self windowLength] * 0.5;
    [self changedWindow];
}

- (NSInteger)reportedHandle {
    if (self.dragging == 2) return 0;
    return self.dragging >= 3 ? -1 : self.dragging;
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    if (self.duration <= 0.0) return NO;
    CGPoint point = [touch locationInView:self];
    self.lastPoint = point;
    self.fineScale = 1.0;
    self.snapped = nil;
    self.touchPoint = point;
    self.touchedAt = touch.timestamp;
    self.tapping = NO;
    [self.feedback prepare];
    if ([self zoomed] && point.y < [self barTop] - 2.0) {
        self.dragging = 3;
        [self panOverviewTo:point.x];
        return YES;
    }
    CGFloat startX = [self xForTime:self.start];
    CGFloat endX = MAX([self xForTime:self.end], startX + 2.0);
    CGFloat toStart = fabs(point.x - (startX - YTKACEClipHandleWidth * 0.5));
    CGFloat toEnd = fabs(point.x - (endX + YTKACEClipHandleWidth * 0.5));
    if ([self takesPlayheadAt:point handle:MIN(toStart, toEnd)]) {
        self.dragging = 4;
        const CGFloat off = [self showsTime:self.position]
            ? fabs(point.x - [self xForTime:self.position]) : INFINITY;
        const BOOL beneath = point.y > [self barTop] + [self barHeight];
        // Right beside it, it's taken from where it is.
        self.fetching = off > 22.0;
        self.tapping = off > (beneath ? 12.0 : 6.0);
        self.dragTime = self.position;
        [self applyDragTime];
        if (!self.tapping) [self tell:YTKACEClipScrubBegan];
        return YES;
    }
    // A grabbed handle keeps its place until the finger moves, then follows
    // it from there; a touch elsewhere on the bar brings the nearer handle.
    BOOL grabbed = NO;
    if (MIN(toStart, toEnd) <= 26.0) {
        self.dragging = toStart < toEnd || (toStart == toEnd && point.x < startX) ? 0 : 1;
        grabbed = YES;
    } else if (point.x > startX && point.x < endX) {
        self.dragging = 2;
        self.grabLength = self.end - self.start;
    } else {
        self.dragging = point.x <= startX ? 0 : 1;
    }
    if (self.dragging != 2) self.activeHandle = self.dragging;
    NSTimeInterval edge = self.dragging == 1 ? self.end : self.start;
    self.snapPosition = self.position >= 0.0 && fabs(self.position - edge) > 0.3 ? self.position : -1.0;
    if (grabbed || self.dragging == 2) {
        // A handle off the zoomed bar is drawn at its end; held, the bar is
        // scrolled to put it right there, under the finger, where it can be
        // seen moving and pushed on to scroll further.
        if (grabbed && ![self showsTime:edge]) {
            self.windowOrigin = edge < [self windowStart] ? edge : edge - [self windowLength];
            [self changedWindow];
        }
        self.dragTime = edge;
    } else {
        self.dragTime = [self timeForX:point.x];
        [self applyDragTime];
    }
    [self setNeedsLayout];
    self.tapping = self.dragging == 2 && self.scrubbed != nil && self.position >= 0.0;
    if (!self.tapping) [self tell:YTKACEClipScrubMoved];
    return YES;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    CGPoint point = [touch locationInView:self];
    CGFloat moved = point.x - self.lastPoint.x;
    self.lastPoint = point;
    if (self.dragging == 3) {
        [self panOverviewTo:point.x];
        return YES;
    }
    if (self.dragging < 0) return NO;
    if (self.tapping) {
        const CGFloat along = fabs(point.x - self.touchPoint.x);
        const CGFloat across = fabs(point.y - self.touchPoint.y);
        if (across >= YTKACEClipTapDrift && across > along &&
            touch.timestamp - self.touchedAt < YTKACEClipSwipeTime) {
            self.dragging = -1;
            [self finishTracking:YES];
            return NO;
        }
        if (along < YTKACEClipTapSlack) return YES;
        self.tapping = NO;
        if (self.dragging == 4) {
            if (self.fetching) {
                self.dragTime = [self timeForX:point.x - moved];
                [self applyDragTime];
            }
            [self tell:YTKACEClipScrubBegan];
        }
    }
    CGFloat scale = [self fineScaleForY:point.y];
    if (scale != self.fineScale) {
        // Slowing down while the bar scrolls stops the scroll: the handle is
        // put back on the bar, and has to be pushed past its end again.
        if (scale < 1.0 && self.dragging != 2) {
            NSTimeInterval from = [self windowStart];
            self.dragTime = MIN(MAX(self.dragTime, from), from + [self windowLength]);
        }
        self.fineScale = scale;
        [self.feedback selectionChanged];
    }
    self.dragTime += (NSTimeInterval)(moved * scale) * [self windowLength] / [self trackWidth];
    [self applyDragTime];
    [self updateAutoPan];
    [self tell:YTKACEClipScrubMoved];
    return YES;
}

- (void)finishTracking:(BOOL)cancelled {
    [self stopAutoPan];
    self.tapping = NO;
    const BOOL scrubbing = self.dragging == 4;
    NSInteger handle = [self reportedHandle];
    // Let go past the end of the zoomed bar, the handle comes back onto it.
    if (self.dragging == 0) [self revealIfHidden:self.start];
    else if (self.dragging == 1) [self revealIfHidden:self.end];
    else if (scrubbing) [self revealIfHidden:self.position];
    self.dragging = -1;
    self.fineScale = 1.0;
    [self setNeedsLayout];
    if (scrubbing && self.scrubbed != nil) {
        self.scrubbed(self.position, cancelled ? YTKACEClipScrubCancelled : YTKACEClipScrubEnded);
    }
    if (self.changed != nil && handle >= 0) self.changed(handle, !cancelled || self.scrubbed == nil);
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    if (self.tapping) {
        const CGPoint point = touch != nil ? [touch locationInView:self] : self.touchPoint;
        if (fabs(point.y - self.touchPoint.y) < YTKACEClipTapDrift) {
            self.dragging = 4;
            self.dragTime = [self timeForX:point.x];
            [self applyDragTime];
        } else {
            // Up or down it was meant for the sheet.
            self.dragging = -1;
        }
    }
    [self finishTracking:NO];
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    (void)event;
    // Not moved yet, so there is nothing to tell.
    if (self.tapping) self.dragging = -1;
    [self finishTracking:YES];
}

#pragma mark Scrolling while dragging

// How far the held handle (or, moving the whole range, the finger) is past
// either end of the bar; negative on the left. Measured at the handle, one
// held at the end of the bar doesn't scroll it until pushed on, and one
// stopped by the other handle doesn't scroll the bar away from them.
- (CGFloat)overshoot {
    CGFloat minX = [self trackMinX];
    CGFloat maxX = minX + [self trackWidth];
    CGFloat x = self.lastPoint.x;
    NSTimeInterval length = [self windowLength];
    if (self.dragging != 2 && length > 0.0) {
        x = minX + (CGFloat)((self.dragTime - [self windowStart]) / length) * [self trackWidth];
    }
    if (x < minX - 0.5) return x - minX;
    if (x > maxX + 0.5) return x - maxX;
    return 0.0;
}

- (void)updateAutoPan {
    BOOL wanted = [self zoomed] && self.dragging >= 0 && self.dragging != 3 && [self overshoot] != 0.0;
    if (!wanted) {
        [self stopAutoPan];
        return;
    }
    if (self.panLink != nil) return;
    // The link holds the timeline until it's invalidated, at the latest when
    // the drag ends or the timeline leaves the window.
    self.panLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(autoPan:)];
    [self.panLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopAutoPan {
    [self.panLink invalidate];
    self.panLink = nil;
}

// The zoomed bar scrolls faster the further the finger is past its end, and
// the held handle comes along.
- (void)autoPan:(CADisplayLink *)link {
    CGFloat over = [self overshoot];
    if (over == 0.0 || ![self zoomed] || self.dragging < 0 || self.dragging == 3) {
        [self stopAutoPan];
        return;
    }
    CFTimeInterval step = link.targetTimestamp - link.timestamp;
    if (!(step > 0.0) || step > 0.1) step = 1.0 / 60.0;
    double speed = [self windowLength] * 0.8 * MIN(fabs(over) / 50.0, 2.0);
    NSTimeInterval before = self.windowOrigin;
    self.windowOrigin = before + copysign(speed * step, (double)over);
    NSTimeInterval shifted = self.windowOrigin - before;
    if (shifted == 0.0) return;
    self.dragTime += shifted;
    [self applyDragTime];
    [self changedWindow];
    [self tell:YTKACEClipScrubMoved];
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

@interface YTKACEClipRangeController () <UITextFieldDelegate>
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
@property(nonatomic, strong) UILabel *windowStartLabel;
@property(nonatomic, strong) UILabel *durationLabel;
@property(nonatomic, strong) UIButton *zoomButton;
@property(nonatomic, strong) UILabel *hintLabel;
@property(nonatomic, strong) UIButton *nowButton;
@property(nonatomic, strong) NSTimer *repeatTimer;
@property(nonatomic, assign) NSInteger repeatStep;
@property(nonatomic, assign) BOOL repeated;
@property(nonatomic, assign) CFTimeInterval repeatBegan;
@property(nonatomic, strong) UIButton *previewButton;
@property(nonatomic, strong) UIButton *downloadButton;
@property(nonatomic, strong) UIScrollView *scroll;
@property(nonatomic, strong) UIStackView *content;
@property(nonatomic, strong) UIStackView *footer;
@property(nonatomic, strong) UISegmentedControl *kindControl;
@property(nonatomic, strong) UIView *postForm;
@property(nonatomic, strong) UISegmentedControl *privacyControl;
@property(nonatomic, strong) UITextField *titleField;
@property(nonatomic, strong) UIButton *titleButton;
// The post's title follows the range until it's typed over; after that only the
// range in it does, which reads as titleRange now.
@property(nonatomic, assign) BOOL titleEdited;
@property(nonatomic, copy) NSString *titleRange;
@property(nonatomic, copy) NSString *detentBeforeTyping;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, assign) BOOL previewing;
@property(nonatomic, assign) CFTimeInterval playedAt;
// Where it plays from, until the player is seen there; below zero then. For a
// moment after a seek it still reports the time it had, which is the origin.
@property(nonatomic, assign) NSTimeInterval target;
@property(nonatomic, assign) NSTimeInterval origin;
// The player was seen going on by itself, whoever started it.
@property(nonatomic, assign) BOOL running;
// When it last was, or was told to: a preview that hasn't gone on for a while
// was stopped from outside, with YouTube's own button or by a call.
@property(nonatomic, assign) CFTimeInterval movedAt;
// It was stopped for a handle that is being moved.
@property(nonatomic, assign) BOOL held;
@property(nonatomic, assign) NSUInteger stops;
@property(nonatomic, assign) CFTimeInterval lastSeek;
@property(nonatomic, assign) NSTimeInterval lastTime;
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
    _target = -1.0;
    return self;
}

- (void)dealloc {
    [_timer invalidate];
    [_repeatTimer invalidate];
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
    heading.text = YTKACELocalized(@"Download or Post a Range");
    heading.adjustsFontSizeToFitWidth = YES;
    heading.minimumScaleFactor = 0.8;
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
    // As the bar is drawn, in every language.
    times.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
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
    self.timeline.windowChanged = ^{
        [weakSelf refreshScale];
    };
    if ([self live]) {
        self.timeline.scrubbed = ^(NSTimeInterval time, YTKACEClipScrub phase) {
            [weakSelf scrubbedTo:time phase:phase];
        };
    }
    // Room above the bar for the overview shown when zoomed in, and under it for
    // the playhead's knob.
    NSLayoutConstraint *timelineHeight = [self.timeline.heightAnchor
        constraintEqualToConstant:[self live] ? 62.0 + YTKACEClipKnobSize : 62.0];
    timelineHeight.priority = UILayoutPriorityRequired - 1;
    timelineHeight.active = YES;
    self.timeline.hidden = self.duration <= 0.0;
    UIView *scale = [self scaleRow];
    scale.hidden = self.timeline.hidden;

    // Fine moves for the selected handle, and the playing position. Held
    // down, they repeat.
    NSArray<NSArray *> *steps = @[@[@"−1", @(-1.0)], @[@"−0.1", @(-0.1)], @[@"+0.1", @(0.1)], @[@"+1", @(1.0)]];
    NSMutableArray<UIView *> *nudges = [NSMutableArray array];
    for (NSUInteger index = 0; index < steps.count; index++) {
        UIButton *nudge = [self smallButton:steps[index][0] action:@selector(nudgeTapped:) tag:(NSInteger)index];
        [nudge addTarget:self action:@selector(nudgeDown:) forControlEvents:UIControlEventTouchDown];
        [nudge addTarget:self action:@selector(stopNudgeRepeat) forControlEvents:UIControlEventTouchDragExit];
        [nudge addTarget:self action:@selector(nudgeEnded) forControlEvents:UIControlEventTouchUpOutside];
        [nudge addTarget:self action:@selector(nudgeCancelled) forControlEvents:UIControlEventTouchCancel];
        [nudges addObject:nudge];
    }
    self.nowButton = [self smallButton:YTKACELocalized(@"Current Position") action:@selector(nowTapped) tag:0];
    [nudges insertObject:self.nowButton atIndex:2];
    self.nowButton.hidden = ![self live];
    UIStackView *nudgeRow = [self row:nudges spacing:6.0];
    nudgeRow.distribution = UIStackViewDistributionFillProportionally;
    nudgeRow.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;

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

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:arranged];
    self.content = stack;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14.0;
    [stack setCustomSpacing:18.0 afterView:header];
    [stack setCustomSpacing:2.0 afterView:self.timeline];
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIScrollView *scroll = [YTKACEClipScrollView new];
    self.scroll = scroll;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    // The handles follow the finger from the first touch.
    scroll.delaysContentTouches = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [scroll addSubview:stack];
    [self.view addSubview:scroll];

    UIButtonConfiguration *previewConfiguration = UIButtonConfiguration.grayButtonConfiguration;
    previewConfiguration.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    previewConfiguration.imagePadding = 6.0;
    previewConfiguration.contentInsets = NSDirectionalEdgeInsetsMake(7.0, 8.0, 7.0, 8.0);
    previewConfiguration.titleLineBreakMode = NSLineBreakByTruncatingTail;
    UIFont *previewFont = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    previewConfiguration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *result = [attributes mutableCopy];
        result[NSFontAttributeName] = previewFont;
        return result;
    };
    self.previewButton = [UIButton buttonWithConfiguration:previewConfiguration primaryAction:nil];
    [self.previewButton addTarget:self action:@selector(previewTapped) forControlEvents:UIControlEventTouchUpInside];
    self.previewButton.hidden = ![self live];
    UIButtonConfiguration *downloadConfiguration = UIButtonConfiguration.filledButtonConfiguration;
    downloadConfiguration.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    downloadConfiguration.titleAlignment = UIButtonConfigurationTitleAlignmentCenter;
    downloadConfiguration.titleLineBreakMode = NSLineBreakByTruncatingTail;
    downloadConfiguration.subtitleLineBreakMode = NSLineBreakByTruncatingTail;
    downloadConfiguration.contentInsets = NSDirectionalEdgeInsetsMake(7.0, 8.0, 7.0, 8.0);
    self.downloadButton = [UIButton buttonWithConfiguration:downloadConfiguration primaryAction:nil];
    [self.downloadButton addTarget:self action:@selector(downloadTapped) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *actions = [self row:@[self.previewButton, self.downloadButton] spacing:10.0];
    actions.alignment = UIStackViewAlignmentFill;
    // A third of the row, or what either of its titles takes with the symbol and
    // the space around them: the one it has changes while it plays.
    CGFloat title = 0.0;
    for (NSString *name in @[YTKACELocalized(@"Preview"), YTKACELocalized(@"Stop")]) {
        const CGFloat width = [name sizeWithAttributes:@{NSFontAttributeName: previewFont}].width;
        title = MAX(title, width);
    }
    NSLayoutConstraint *previewMost = [self.previewButton.widthAnchor
        constraintLessThanOrEqualToAnchor:actions.widthAnchor multiplier:0.45];
    previewMost.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *previewLeast = [self.previewButton.widthAnchor
        constraintGreaterThanOrEqualToConstant:ceil(title) + 46.0];
    previewLeast.priority = UILayoutPriorityRequired - 2;
    NSLayoutConstraint *previewWidth = [self.previewButton.widthAnchor constraintEqualToAnchor:actions.widthAnchor
                                                                                    multiplier:0.34];
    previewWidth.priority = UILayoutPriorityRequired - 3;
    [NSLayoutConstraint activateConstraints:@[previewMost, previewLeast, previewWidth]];

    self.kindControl = [[UISegmentedControl alloc] initWithItems:@[YTKACELocalized(@"Video"),
                                                                   YTKACELocalized(@"Audio"),
                                                                   YTKACELocalized(@"Post to YouTube")]];
    self.kindControl.apportionsSegmentWidthsByContent = YES;
    self.kindControl.selectedSegmentIndex = 0;
    [self.kindControl addTarget:self action:@selector(kindChanged) forControlEvents:UIControlEventValueChanged];
    self.postForm = [self makePostForm];
    self.postForm.hidden = YES;
    self.footer = [[UIStackView alloc] initWithArrangedSubviews:@[self.kindControl, self.postForm, actions]];
    self.footer.axis = UILayoutConstraintAxisVertical;
    self.footer.spacing = 12.0;
    self.footer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.footer];
    UIView *line = [UIView new];
    line.backgroundColor = UIColor.separatorColor;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:line];
    // Above the keyboard while the title is typed. On a phone on its side that
    // may leave too little room, and the buttons then stay under the keyboard.
    NSLayoutConstraint *footerBottom = [self.footer.bottomAnchor
        constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-YTKACEClipSheetGap];
    footerBottom.priority = UILayoutPriorityRequired - 1;

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:line.topAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:YTKACEClipSheetTop],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor
                                           constant:-YTKACEClipSheetGap],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor
                                            constant:YTKACEClipSheetMargin],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor
                                             constant:-YTKACEClipSheetMargin],
        [line.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [line.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [line.heightAnchor constraintEqualToConstant:0.5],
        [self.footer.topAnchor constraintEqualToAnchor:line.bottomAnchor constant:YTKACEClipSheetGap],
        [self.footer.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:YTKACEClipSheetMargin],
        [self.footer.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-YTKACEClipSheetMargin],
        footerBottom,
        [actions.heightAnchor constraintEqualToConstant:54.0],
    ]];
    [self refresh];
}

// The post's privacy and title, there while Post to YouTube is picked. Both
// start from what Downloads has set, and what's changed here is for this post.
- (UIView *)makePostForm {
    UIFont *small = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    UILabel *privacyLabel = YTKACEClipLabel(small, UIColor.secondaryLabelColor);
    privacyLabel.text = YTKACELocalized(@"Privacy");
    [privacyLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [privacyLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                  forAxis:UILayoutConstraintAxisHorizontal];
    self.privacyControl = [[UISegmentedControl alloc] initWithItems:@[YTKACELocalized(@"Private"),
                                                                      YTKACELocalized(@"Unlisted"),
                                                                      YTKACELocalized(@"Public")]];
    self.privacyControl.selectedSegmentIndex = YTKACEClipDefaultPrivacy();
    [self.privacyControl addTarget:self action:@selector(refresh) forControlEvents:UIControlEventValueChanged];
    UIStackView *privacyRow = [self row:@[privacyLabel, self.privacyControl] spacing:12.0];

    UILabel *titleLabel = YTKACEClipLabel(small, UIColor.secondaryLabelColor);
    titleLabel.text = YTKACELocalized(@"Title");
    UIButtonConfiguration *configuration = UIButtonConfiguration.plainButtonConfiguration;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(0.0, 12.0, 0.0, 0.0);
    configuration.baseForegroundColor = UIColor.labelColor;
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *result = [attributes mutableCopy];
        result[NSFontAttributeName] = [UIFont systemFontOfSize:13.0];
        return result;
    };
    self.titleButton = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
    [self.titleButton addTarget:self action:@selector(titleButtonTapped)
               forControlEvents:UIControlEventTouchUpInside];
    [self.titleButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    // As tall as a finger needs for the button.
    UIStackView *titleRow = [self row:@[titleLabel, self.titleButton] spacing:12.0];
    titleRow.alignment = UIStackViewAlignmentFill;
    [titleRow.heightAnchor constraintEqualToConstant:30.0].active = YES;

    self.titleField = [UITextField new];
    self.titleField.font = [UIFont systemFontOfSize:15.0];
    // A long title gives way in the middle: the range is at its end.
    NSMutableParagraphStyle *titleStyle = [NSMutableParagraphStyle new];
    titleStyle.lineBreakMode = NSLineBreakByTruncatingMiddle;
    NSMutableDictionary<NSAttributedStringKey, id> *titleText =
        [self.titleField.defaultTextAttributes mutableCopy] ?: [NSMutableDictionary dictionary];
    titleText[NSParagraphStyleAttributeName] = titleStyle;
    self.titleField.defaultTextAttributes = titleText;
    self.titleField.backgroundColor = UIColor.tertiarySystemFillColor;
    self.titleField.layer.cornerRadius = 10.0;
    self.titleField.layer.cornerCurve = kCACornerCurveContinuous;
    self.titleField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 10.0, 1.0)];
    self.titleField.leftViewMode = UITextFieldViewModeAlways;
    self.titleField.rightView = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 10.0, 1.0)];
    self.titleField.rightViewMode = UITextFieldViewModeUnlessEditing;
    self.titleField.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.titleField.returnKeyType = UIReturnKeyDone;
    self.titleField.accessibilityLabel = titleLabel.text;
    self.titleField.delegate = self;
    [self.titleField addTarget:self action:@selector(titleChanged) forControlEvents:UIControlEventEditingChanged];
    [self.titleField.heightAnchor constraintEqualToConstant:40.0].active = YES;

    UIStackView *form = [[UIStackView alloc] initWithArrangedSubviews:@[privacyRow, titleRow, self.titleField]];
    form.axis = UILayoutConstraintAxisVertical;
    form.spacing = 10.0;
    [form setCustomSpacing:4.0 afterView:privacyRow];
    [form setCustomSpacing:0.0 afterView:titleRow];
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    NSString *channel = YTKACEAccountName();
    if (channel != nil) [notes addObject:[NSString stringWithFormat:YTKACELocalized(@"Posts to: %@"), channel]];
    if (self.postDropsEffects) {
        [notes addObject:YTKACELocalized(@"Posted with the original sound, without the pitch or effects.")];
    }
    if (notes.count != 0) {
        UILabel *note = YTKACEClipLabel([UIFont systemFontOfSize:12.0], UIColor.secondaryLabelColor);
        note.text = [notes componentsJoinedByString:@"\n"];
        note.numberOfLines = 0;
        [form addArrangedSubview:note];
    }
    return form;
}

// Under the bar: the times at its ends and the zoom button; while a handle is
// held, how to move it more finely instead of the button.
- (UIView *)scaleRow {
    UIFont *small = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    self.windowStartLabel = YTKACEClipLabel(small, UIColor.tertiaryLabelColor);
    self.durationLabel = YTKACEClipLabel(small, UIColor.tertiaryLabelColor);
    self.durationLabel.textAlignment = NSTextAlignmentRight;
    UIButtonConfiguration *configuration = UIButtonConfiguration.grayButtonConfiguration;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.imagePadding = 4.0;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(4.0, 10.0, 4.0, 10.0);
    configuration.preferredSymbolConfigurationForImage =
        [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold];
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *result = [attributes mutableCopy];
        result[NSFontAttributeName] = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        return result;
    };
    self.zoomButton = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
    [self.zoomButton addTarget:self action:@selector(zoomTapped) forControlEvents:UIControlEventTouchUpInside];
    self.hintLabel = YTKACEClipLabel([UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold],
                                     UIColor.secondaryLabelColor);
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.adjustsFontSizeToFitWidth = YES;
    self.hintLabel.minimumScaleFactor = 0.75;
    self.hintLabel.hidden = YES;
    // The hint gives way (it shrinks, then cuts) before the times at the ends.
    [self.hintLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                    forAxis:UILayoutConstraintAxisHorizontal];
    for (UILabel *label in @[self.windowStartLabel, self.durationLabel]) {
        [label setContentCompressionResistancePriority:UILayoutPriorityRequired
                                               forAxis:UILayoutConstraintAxisHorizontal];
    }
    UIView *row = [UIView new];
    for (UIView *view in @[self.windowStartLabel, self.durationLabel, self.zoomButton, self.hintLabel]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:view];
    }
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:30.0],
        [self.windowStartLabel.leftAnchor constraintEqualToAnchor:row.leftAnchor],
        [self.windowStartLabel.topAnchor constraintEqualToAnchor:row.topAnchor],
        [self.durationLabel.rightAnchor constraintEqualToAnchor:row.rightAnchor],
        [self.durationLabel.topAnchor constraintEqualToAnchor:row.topAnchor],
        [self.zoomButton.centerXAnchor constraintEqualToAnchor:row.centerXAnchor],
        [self.zoomButton.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [self.zoomButton.heightAnchor constraintLessThanOrEqualToAnchor:row.heightAnchor],
        [self.hintLabel.centerXAnchor constraintEqualToAnchor:row.centerXAnchor],
        [self.hintLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [self.hintLabel.leftAnchor constraintGreaterThanOrEqualToAnchor:self.windowStartLabel.rightAnchor
                                                               constant:8.0],
        [self.hintLabel.rightAnchor constraintLessThanOrEqualToAnchor:self.durationLabel.leftAnchor
                                                             constant:-8.0],
    ]];
    return row;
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

// The progress card and the library's mini player float over everything at the
// bottom of the screen, which is where the sheet keeps its choices.
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    YTKACEClipSheetVisible = YES;
    YTKACEClipSheetLive = [self live];
    YTKACEDownloadProgressView.sharedView.suppressed = YES;
    if (self.fitPlayer != nil) {
        self.fitPlayer(CGRectGetMinY(self.presentationController.frameOfPresentedViewInContainerView));
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    YTKACEClipSheetVisible = NO;
    YTKACEClipSheetLive = NO;
    YTKACEDownloadProgressView.sharedView.suppressed = NO;
    if (self.fitPlayer != nil) self.fitPlayer(0.0);
}

// The three privacies are equally wide, unless a language has one that needs
// more than a third.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UISegmentedControl *control = self.privacyControl;
    const NSUInteger count = control.numberOfSegments;
    const CGFloat width = CGRectGetWidth(control.bounds);
    if (count == 0 || width <= 0.0) return;
    NSDictionary *font = @{NSFontAttributeName: [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold]};
    BOOL crowded = NO;
    for (NSUInteger index = 0; index < count; index++) {
        NSString *name = [control titleForSegmentAtIndex:index];
        if ([name sizeWithAttributes:font].width + 16.0 > width / (CGFloat)count) crowded = YES;
    }
    if (control.apportionsSegmentWidthsByContent != crowded) {
        control.apportionsSegmentWidthsByContent = crowded;
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (![self live] || self.timer != nil) return;
    __weak YTKACEClipRangeController *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(__unused NSTimer *timer) {
        [weakSelf tick];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self tick];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
    [self stopNudgeRepeat];
    if (self.previewing && self.playback != nil) self.playback(NO);
    self.previewing = NO;
    self.stops++;
    [self refresh];
}

- (void)tick {
    if (self.currentTime == nil) return;
    NSTimeInterval now = self.currentTime();
    const BOOL here = isfinite(now);
    if (self.previewButton.enabled != here) self.previewButton.enabled = self.nowButton.enabled = here;
    if (!here) {
        // The player has gone on to another video, or an ad is on. A playhead
        // that is held stays until it's let go.
        if (self.timeline.dragging != 4) self.timeline.position = -1.0;
        self.running = NO;
        self.target = -1.0;
        if (!self.previewing) return;
        self.previewing = NO;
        [self refresh];
        return;
    }
    // The sheet's height follows what's chosen in it, and a finger.
    if (self.fitPlayer != nil) self.fitPlayer([self.view convertPoint:CGPointZero toView:nil].y);
    const NSTimeInterval last = self.lastTime;
    self.lastTime = now;
    // A leap is a seek, unless it's played from here and only this was late.
    self.running = now > last && (self.previewing || now - last < 1.0);
    if (self.running) self.movedAt = CACurrentMediaTime();
    // It isn't played to its very end, where the next video would take over; and
    // this only looks ten times a second.
    NSTimeInterval limit = INFINITY;
    const double rate = MAX(YTKACECurrentPlaybackRate(), 0.1);
    if (self.duration > 0.0 && !self.stillGoing && YTKACEClipRangeSheetHoldsVideo()) {
        limit = self.duration - YTKACEClipEndMargin - 0.3 * (MAX(rate, 1.0) - 1.0);
    }
    const NSInteger dragging = self.timeline.dragging;
    if (dragging >= 0 && dragging != 3 && !self.timeline.tapping && !self.previewing) {
        // The picture is a handle's by then, and the playhead goes with it.
        if (dragging != 4) self.timeline.position = now;
        return;
    }
    if (self.target >= 0.0) {
        const BOOL there = fabs(now - self.target) <= fabs(now - self.origin) ||
            fabs(self.origin - self.target) < 0.3;
        if (!there && CACurrentMediaTime() - self.playedAt < 8.0) return;
        self.target = -1.0;
        self.timeline.position = now;
        return;
    }
    self.timeline.position = now;
    if (!self.running) return;
    // Whoever started it, it stops where the range does, so that this is heard.
    // From beyond that it goes on, and so it does from where it was stopped, which
    // may be a little early.
    const NSTimeInterval end = last < self.end - MIN(0.05, 0.1 * rate) ? MIN(self.end, limit) : limit;
    const NSTimeInterval left = (end - now) / rate;
    if (left <= 0.0) {
        [self stopPlaying];
    } else if (left < 0.12) {
        const NSUInteger stops = ++self.stops;
        __weak YTKACEClipRangeController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (weakSelf.stops == stops) [weakSelf stopPlaying];
        });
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
    [self refreshScale];

    UIButtonConfiguration *preview = self.previewButton.configuration;
    preview.title = self.previewing ? YTKACELocalized(@"Stop") : YTKACELocalized(@"Preview");
    preview.image = [UIImage systemImageNamed:self.previewing ? @"stop.fill" : @"play.fill"];
    self.previewButton.configuration = preview;

    BOOL posting = [self posting];
    if (self.postForm.hidden == posting) self.postForm.hidden = !posting;
    NSString *action = self.kindControl.selectedSegmentIndex == YTKACEClipKindAudio
        ? YTKACELocalized(@"Download Audio") : YTKACELocalized(@"Download Video");
    NSString *extra = [NSString stringWithFormat:@"(%@)", length];
    if (posting) {
        [self refreshTitle];
        action = YTKACELocalized(@"Post to YouTube");
        // Who will see it, said once more on the button that posts it. The
        // length is already above, and both don't fit.
        NSInteger privacy = self.privacyControl.selectedSegmentIndex;
        extra = [@"· " stringByAppendingString:
            [self.privacyControl titleForSegmentAtIndex:(NSUInteger)MAX(privacy, 0)] ?: @""];
    }
    NSString *detail = [NSString stringWithFormat:@"%@〜%@ %@", YTKACEClipPreciseText(self.start),
                        YTKACEClipPreciseText(self.end), extra];
    UIButtonConfiguration *download = self.downloadButton.configuration;
    download.attributedTitle = [[NSAttributedString alloc]
        initWithString:action
            attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold]}];
    download.attributedSubtitle = [[NSAttributedString alloc]
        initWithString:detail
            attributes:@{NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:12.0
                                                                              weight:UIFontWeightMedium]}];
    self.downloadButton.configuration = download;
}

- (BOOL)posting {
    return self.kindControl.selectedSegmentIndex == YTKACEClipKindPost;
}

- (NSDictionary *)titleInfo {
    NSMutableDictionary *info = [self.postInfo mutableCopy] ?: [NSMutableDictionary dictionary];
    if (info[@"title"] == nil) info[@"title"] = self.videoTitle;
    info[@"start"] = @(self.start);
    info[@"end"] = @(self.end);
    return info;
}

- (NSString *)automaticTitle {
    return YTKACEClipAutomaticTitle([self titleInfo]);
}

// Left alone, the field shows the title the post will get, range included; it
// can be edited from there, and emptying it goes back to that title. In an
// edited one, the range it was given still follows the handles.
- (void)refreshTitle {
    NSString *automatic = [self automaticTitle];
    self.titleField.placeholder = automatic;
    if (!self.titleField.isFirstResponder) {
        NSString *range = YTKACEClipTitleRange([self titleInfo]) ?: @"";
        NSString *text = self.titleField.text ?: @"";
        if (!self.titleEdited) {
            self.titleField.text = automatic;
        } else if (self.titleRange.length != 0 && range.length != 0) {
            const NSRange old = [text rangeOfString:self.titleRange options:NSBackwardsSearch];
            if (old.length != 0) {
                self.titleField.text = [text stringByReplacingCharactersInRange:old withString:range];
            }
        }
        self.titleRange = range;
    }
    UIButtonConfiguration *configuration = self.titleButton.configuration;
    configuration.title = self.titleEdited ? YTKACELocalized(@"Use Automatic Title") : YTKACELocalized(@"Auto");
    self.titleButton.configuration = configuration;
    self.titleButton.enabled = self.titleEdited;
}

- (void)refreshScale {
    NSTimeInterval from = [self.timeline windowStart];
    self.windowStartLabel.text = YTKACEClipPreciseText(from);
    self.durationLabel.text = YTKACEClipPreciseText(from + [self.timeline windowLength]);
    BOOL zoomed = [self.timeline zoomed];
    UIButtonConfiguration *configuration = self.zoomButton.configuration;
    configuration.title = zoomed ? YTKACELocalized(@"Whole Video") : YTKACELocalized(@"Zoom In");
    configuration.image = [UIImage systemImageNamed:zoomed ? @"minus.magnifyingglass" : @"plus.magnifyingglass"];
    self.zoomButton.configuration = configuration;
    NSInteger dragging = self.timeline.dragging;
    // A touch that may still be a tap holds nothing yet.
    BOOL holding = dragging >= 0 && dragging != 3 && !self.timeline.tapping;
    self.zoomButton.hidden = holding || ![self.timeline canZoom];
    self.hintLabel.hidden = !holding;
    if (!holding) return;
    CGFloat scale = self.timeline.fineScale;
    if (scale >= 1.0) {
        self.hintLabel.text = YTKACELocalized(@"Move your finger up or down for finer steps");
        self.hintLabel.textColor = UIColor.secondaryLabelColor;
    } else {
        NSString *fraction = scale >= 0.5 ? @"1/2" : (scale >= 0.25 ? @"1/4" : @"1/10");
        self.hintLabel.text = [NSString stringWithFormat:YTKACELocalized(@"Finer ×%@"), fraction];
        self.hintLabel.textColor = self.view.tintColor;
    }
    if (dragging != 4) return;
    // Where it is, which nothing else says.
    NSString *place = YTKACEClipPreciseText(self.timeline.position);
    self.hintLabel.text = scale >= 1.0 ? place
        : [NSString stringWithFormat:@"%@ · %@", place, self.hintLabel.text];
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
    [self.timeline reveal:handle == 1 ? end : start];
}

// Answers where it went: never to the very end.
- (NSTimeInterval)seekPlayer:(NSTimeInterval)time {
    if (self.duration > 0.0) time = MIN(time, MAX(self.duration - YTKACEClipEndMargin, 0.0));
    self.seek(time);
    return time;
}

- (void)stopPlaying {
    self.stops++;
    self.target = -1.0;
    self.running = NO;
    if (self.playback != nil) self.playback(NO);
    if (!self.previewing) return;
    self.previewing = NO;
    [self refresh];
}

// As far as the end of the range, or on past it when it starts from there.
- (void)playFrom:(NSTimeInterval)time {
    // Nor once the sheet is going: nothing would stop it any more.
    if (self.seek == nil || self.playback == nil || self.currentTime == nil || self.timer == nil) return;
    const NSTimeInterval origin = self.currentTime();
    if (!isfinite(origin)) return;
    self.stops++;
    self.origin = origin;
    self.target = [self seekPlayer:time];
    self.playedAt = CACurrentMediaTime();
    self.movedAt = self.playedAt;
    self.lastSeek = self.playedAt;
    self.previewing = YES;
    self.timeline.position = self.target;
    self.playback(YES);
    [self refresh];
}

// The picture at a handle that is being moved, with the video standing still.
- (void)showHandle:(NSInteger)handle {
    if (self.seek == nil) return;
    if (!self.held || self.previewing) {
        self.held = YES;
        [self stopPlaying];
    }
    const CFTimeInterval now = CACurrentMediaTime();
    if (now - self.lastSeek < 0.12) return;
    self.lastSeek = now;
    [self seekPlayer:handle == 1 ? self.end : self.start];
}

// Once it's set, what the range starts with is heard, or what it ends with.
- (void)hearHandle:(NSInteger)handle {
    self.held = NO;
    [self playFrom:handle == 1 ? MAX(self.start, self.end - YTKACEClipTail) : self.start];
}

// The video stands still while the playhead is held. Let go, it plays from there:
// what's heard is what it was moved for.
- (void)scrubbedTo:(NSTimeInterval)time phase:(YTKACEClipScrub)phase {
    if (self.seek == nil) return;
    if (phase == YTKACEClipScrubBegan || phase == YTKACEClipScrubMoved) {
        if (phase == YTKACEClipScrubBegan || self.previewing) [self stopPlaying];
        [self refreshScale];
        const CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastSeek < 0.12) return;
        self.lastSeek = now;
        [self seekPlayer:time];
        return;
    }
    const BOOL here = self.currentTime != nil && isfinite(self.currentTime());
    if (phase == YTKACEClipScrubCancelled || self.timer == nil || !here) {
        self.target = -1.0;
        self.previewing = NO;
        [self refresh];
        return;
    }
    [self playFrom:time];
}

- (void)timelineChangedHandle:(NSInteger)handle finished:(BOOL)finished {
    self.activeHandle = self.timeline.activeHandle;
    self.start = self.timeline.start;
    self.end = self.timeline.end;
    [self refresh];
    if (finished) {
        [self hearHandle:handle];
    } else {
        [self showHandle:handle];
        // Taken out of the finger's hold, it stays quiet.
        if (self.timeline.dragging < 0) self.held = NO;
    }
}

#pragma mark Actions

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)timeTapped:(UIButton *)button {
    if (button.tag != self.activeHandle) {
        self.activeHandle = button.tag;
        [self refresh];
        [self.timeline reveal:self.activeHandle == 1 ? self.end : self.start];
        // While it plays it's left to, for Current Position to set this one.
        const BOOL stalled = self.target < 0.0 && CACurrentMediaTime() - self.movedAt > 1.0;
        if (!self.running && (!self.previewing || stalled)) [self hearHandle:self.activeHandle];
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
        [strongSelf hearHandle:handle];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)nudgeBy:(NSInteger)index {
    static const double steps[] = {-1.0, -0.1, 0.1, 1.0};
    if (index < 0 || index > 3) return;
    double step = steps[index];
    if (self.activeHandle == 0) [self setStart:self.start + step end:self.end moving:0];
    else [self setStart:self.start end:self.end + step moving:1];
}

// A press moves the handle once when let go; held down, it moves it again
// and again until let go.
- (void)nudgeDown:(UIButton *)button {
    [self.repeatTimer invalidate];
    self.repeatStep = button.tag;
    self.repeated = NO;
    self.repeatBegan = CACurrentMediaTime();
    __weak YTKACEClipRangeController *weakSelf = self;
    self.repeatTimer = [NSTimer timerWithTimeInterval:0.08 repeats:YES block:^(__unused NSTimer *timer) {
        [weakSelf nudgeRepeat];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.repeatTimer forMode:NSRunLoopCommonModes];
}

- (void)nudgeRepeat {
    if (CACurrentMediaTime() - self.repeatBegan < 0.45) return;
    self.repeated = YES;
    [self nudgeBy:self.repeatStep];
    [self showHandle:self.activeHandle];
}

- (void)stopNudgeRepeat {
    [self.repeatTimer invalidate];
    self.repeatTimer = nil;
}

- (void)nudgeTapped:(UIButton *)button {
    BOOL repeated = self.repeated;
    [self stopNudgeRepeat];
    self.repeated = NO;
    if (!repeated) [self nudgeBy:button.tag];
    [self hearHandle:self.activeHandle];
}

// Let go beside the button.
- (void)nudgeEnded {
    const BOOL repeated = self.repeated;
    [self stopNudgeRepeat];
    self.repeated = NO;
    if (repeated) [self hearHandle:self.activeHandle];
}

- (void)nudgeCancelled {
    [self stopNudgeRepeat];
    self.repeated = NO;
    self.held = NO;
}

- (void)zoomTapped {
    [UIView animateWithDuration:0.25 animations:^{
        if ([self.timeline zoomed]) [self.timeline showWholeVideo];
        else [self.timeline zoomAroundHandle:self.activeHandle];
        [self.timeline layoutIfNeeded];
    }];
    [[UISelectionFeedbackGenerator new] selectionChanged];
}

- (void)nowTapped {
    if (self.currentTime == nil) return;
    NSTimeInterval now = self.currentTime();
    if (!isfinite(now)) return;
    if (self.target >= 0.0) now = self.target;
    if (self.activeHandle == 0) {
        [self setStart:now end:self.end moving:0];
    } else {
        // It ends here, and so does what's heard.
        [self setStart:self.start end:now moving:1];
        [self stopPlaying];
    }
    [[UISelectionFeedbackGenerator new] selectionChanged];
}

- (void)lengthTapped:(UIButton *)button {
    const NSTimeInterval length = (NSTimeInterval)button.tag;
    // Too near the end of the video for it, the start moves back.
    const NSTimeInterval start = MIN(self.start, MAX([self maximumTime] - length, 0.0));
    const NSInteger handle = start < self.start ? 0 : 1;
    [self setStart:start end:start + length moving:0];
    self.activeHandle = handle;
    [self refresh];
    [self.timeline reveal:handle == 1 ? self.end : self.start];
    [self hearHandle:handle];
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
    [self hearHandle:0];
}

- (void)kindChanged {
    [self.view endEditing:YES];
    [self refresh];
    // The post's fields come and go, and the sheet's height with them.
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (@available(iOS 16.0, *)) {
        [sheet animateChanges:^{
            [sheet invalidateDetents];
        }];
    }
    // With the post's fields there may be less room for the timeline's part
    // than it takes: this shows that it scrolls.
    if (![self posting]) return;
    __weak UIScrollView *weakScroll = self.scroll;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakScroll flashScrollIndicators];
    });
}

- (void)titleChanged {
    NSString *text = self.titleField.text ?: @"";
    // Not while a word is still being converted by the Japanese keyboard.
    if (self.titleField.markedTextRange == nil && text.length > YTKACEClipTitleLength) {
        text = [text substringToIndex:
            [text rangeOfComposedCharacterSequenceAtIndex:YTKACEClipTitleLength].location];
        self.titleField.text = text;
    }
    self.titleEdited = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length != 0 &&
        ![text isEqualToString:[self automaticTitle]];
    [self refreshTitle];
}

- (void)titleButtonTapped {
    self.titleEdited = NO;
    [self.titleField resignFirstResponder];
    [self refreshTitle];
}

- (BOOL)textFieldShouldReturn:(UITextField *)field {
    [field resignFirstResponder];
    return NO;
}

// With the keyboard up the sheet needs its full height; it goes back after.
- (void)textFieldDidBeginEditing:(UITextField *)field {
    (void)field;
    UISheetPresentationController *sheet = self.sheetPresentationController;
    self.detentBeforeTyping = sheet.selectedDetentIdentifier;
    [sheet animateChanges:^{
        sheet.selectedDetentIdentifier = UISheetPresentationControllerDetentIdentifierLarge;
    }];
}

- (void)textFieldDidEndEditing:(UITextField *)field {
    if (!self.titleEdited) field.text = [self automaticTitle];
    [self refreshTitle];
    UISheetPresentationController *sheet = self.sheetPresentationController;
    NSString *before = self.detentBeforeTyping;
    [sheet animateChanges:^{
        sheet.selectedDetentIdentifier = before;
    }];
}

- (void)previewTapped {
    if (self.previewing) [self stopPlaying];
    else [self playFrom:self.start];
}

- (void)downloadTapped {
    [self.view endEditing:YES];
    // Rather than after all of it has been downloaded.
    if ([self posting] && YTKACEAccountSignedOut()) {
        YTKACEShowNotice(YTKACELocalized(@"Sign in to YouTube and play any video first."));
        return;
    }
    if (![self posting] || self.privacyControl.selectedSegmentIndex != YTKACEClipPrivacyPublic ||
        YTKACEClipDefaultPrivacy() == YTKACEClipPrivacyPublic) {
        [self startAndClose];
        return;
    }
    // Not what Downloads has set, and there for everyone the moment it's up.
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:YTKACELocalized(@"Post as Public?")
                         message:YTKACELocalized(@"Anyone can watch it as soon as it's posted.")
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak YTKACEClipRangeController *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                              style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Post to YouTube")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        [weakSelf startAndClose];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)startAndClose {
    // Once: a second tap while the sheet leaves would post it twice.
    self.downloadButton.enabled = NO;
    BOOL audio = self.kindControl.selectedSegmentIndex == YTKACEClipKindAudio;
    NSMutableDictionary *post = nil;
    if ([self posting]) {
        post = [@{
            @"postTitle": (self.titleEdited ? self.titleField.text : nil) ?: [self automaticTitle],
            @"privacy": @(MAX(self.privacyControl.selectedSegmentIndex, 0))
        } mutableCopy];
        // The channel it says it posts to: YouTube may be on another one by the
        // time the video is ready to go.
        NSString *channel = YTKACEAccountName();
        if (channel != nil) {
            post[@"accountName"] = channel;
            post[@"accountKey"] = YTKACEAccountKey();
        }
    }
    NSTimeInterval start = self.start;
    NSTimeInterval end = self.end;
    YTKACEClipRangeHandler handler = self.handler;
    [self.presentingViewController dismissViewControllerAnimated:YES completion:^{
        if (handler != nil) handler(start, end, audio, post);
    }];
}

// Tall enough for everything in it, up to what's free under the video of an
// iPhone held upright: about two thirds of the screen, and on all but the
// smallest a little more while the post's fields are there.
- (CGFloat)sheetHeightWithin:(CGFloat)maximum {
    CGFloat width = MAX(CGRectGetWidth(self.view.bounds) - YTKACEClipSheetMargin * 2.0, 240.0);
    CGFloat height = YTKACEClipSheetTop + YTKACEClipSheetGap * 3.0;
    for (UIView *view in @[self.content, self.footer]) {
        height += [view systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
                      withHorizontalFittingPriority:UILayoutPriorityRequired
                            verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    }
    const CGFloat share = [self posting] && maximum >= 700.0 ? 0.715 : 0.68;
    return MIN(ceil(height), floor(maximum * share));
}

- (void)presentFromViewController:(UIViewController *)presenter {
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (sheet != nil) {
        [self loadViewIfNeeded];
        UISheetPresentationControllerDetent *resting = UISheetPresentationControllerDetent.mediumDetent;
        NSString *restingIdentifier = UISheetPresentationControllerDetentIdentifierMedium;
        if (@available(iOS 16.0, *)) {
            __weak YTKACEClipRangeController *weakSelf = self;
            restingIdentifier = YTKACEClipSheetDetent;
            resting = [UISheetPresentationControllerDetent
                customDetentWithIdentifier:restingIdentifier
                                  resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
                // On its side a phone has no room under the video: full height.
                if (context.containerTraitCollection.verticalSizeClass == UIUserInterfaceSizeClassCompact) {
                    return UISheetPresentationControllerDetentInactive;
                }
                YTKACEClipRangeController *strongSelf = weakSelf;
                return strongSelf != nil ? [strongSelf sheetHeightWithin:context.maximumDetentValue]
                    : context.maximumDetentValue * 0.5;
            }];
        }
        sheet.detents = @[resting, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
        sheet.prefersScrollingExpandsWhenScrolledToEdge = NO;
        // The player above stays bright so the chosen frame can be seen.
        if ([self live]) sheet.largestUndimmedDetentIdentifier = restingIdentifier;
    }
    [presenter presentViewController:self animated:YES completion:nil];
}

@end

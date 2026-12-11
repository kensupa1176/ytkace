#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "../Downloads/YTKACEDownloadPlayerController.h"

#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>

// This YouTube only has the floating miniplayer. Two other styles are built
// on it: Small keeps it small in the bottom right; Bar puts a small video in
// the bottom left on a full-width bar with the title, the channel,
// play/pause and close, like the mini bar YouTube used to have.

static NSString *const YTKACEMiniplayerStyleKey = @"YTKACE.Preference.Player.MiniplayerStyle";
static const NSInteger YTKACEMiniplayerSmall = 1;
static const NSInteger YTKACEMiniplayerBar = 2;
static const CGFloat YTKACEBarMargin = 8.0;
static const CGFloat YTKACEBarPadding = 6.0;
static const CGFloat YTKACEBarVideoHeight = 56.0;

static NSInteger YTKACEMiniplayerStyle(void) {
    id value = YTKACEPreferenceObject(YTKACEMiniplayerStyleKey);
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : YTKACEMiniplayerBar;
}

static id YTKACEMiniplayerValue(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static double YTKACEMiniplayerDouble(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((double (*)(id, SEL))objc_msgSend)(object, selector) : 0.0;
}

// MARK: - Layout

static IMP YTKACEOrigClosestSnap;
static IMP YTKACEOrigMaxScale;
static IMP YTKACEOrigFarthestScale;
static IMP YTKACEOrigRestAtMax;
static IMP YTKACEOrigRestAtMaxImpl;
static IMP YTKACEOrigLayout;
static IMP YTKACEOrigResizeToMax;
static IMP YTKACEOrigLayerToMax;
static IMP YTKACEOrigWatchLayerToMax;

// A few lines per launch in the download log, to see what the miniplayer
// does on a phone.
static NSUInteger YTKACEMiniplayerLogs;

static void YTKACEMiniplayerNote(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void YTKACEMiniplayerNote(NSString *format, ...) {
    if (YTKACEMiniplayerLogs >= 40) return;
    YTKACEMiniplayerLogs += 1;
    va_list arguments;
    va_start(arguments, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    YTKACEDownloadLog(@"miniplayer", @"%@", line);
}

static long long YTKACEClosestSnap(id receiver, SEL selector, id input, CGRect frame, long long options) {
    typedef long long (*Closest)(id, SEL, id, CGRect, long long);
    NSInteger style = YTKACEMiniplayerStyle();
    if (style != YTKACEMiniplayerSmall && style != YTKACEMiniplayerBar) {
        return ((Closest)YTKACEOrigClosestSnap)(receiver, selector, input, frame, options);
    }
    // Wherever it was let go, ask YouTube for the spot nearest its corner.
    CGRect screen = UIScreen.mainScreen.bounds;
    CGFloat x = style == YTKACEMiniplayerBar ? CGRectGetMinX(screen) + 12.0
                                              : CGRectGetMaxX(screen) - CGRectGetWidth(frame) - 12.0;
    CGRect corner = CGRectMake(x, CGRectGetMaxY(screen) - CGRectGetHeight(frame) - 12.0,
                               CGRectGetWidth(frame), CGRectGetHeight(frame));
    return ((Closest)YTKACEOrigClosestSnap)(receiver, selector, input, corner, options);
}

static double YTKACEMaxScale(id receiver, SEL selector, id input) {
    double scale = ((double (*)(id, SEL, id))YTKACEOrigMaxScale)(receiver, selector, input);
    return YTKACEMiniplayerStyle() != 0 ? MIN(scale, 1.0) : scale;
}

static double YTKACEFarthestScale(id receiver, SEL selector, id input, CGRect frame) {
    double scale = ((double (*)(id, SEL, id, CGRect))YTKACEOrigFarthestScale)(receiver, selector, input, frame);
    return YTKACEMiniplayerStyle() != 0 ? MIN(scale, 1.0) : scale;
}

static BOOL YTKACERestAtMax(id receiver, SEL selector) {
    if (YTKACEMiniplayerStyle() != 0) return NO;
    return ((BOOL (*)(id, SEL))YTKACEOrigRestAtMax)(receiver, selector);
}

static BOOL YTKACERestAtMaxImpl(id receiver, SEL selector) {
    if (YTKACEMiniplayerStyle() != 0) return NO;
    return ((BOOL (*)(id, SEL))YTKACEOrigRestAtMaxImpl)(receiver, selector);
}

static BOOL YTKACEResizeToMax(id receiver, SEL selector) {
    if (YTKACEMiniplayerStyle() != 0) return NO;
    return ((BOOL (*)(id, SEL))YTKACEOrigResizeToMax)(receiver, selector);
}

static void YTKACELayerToMax(id receiver, SEL selector) {
    if (YTKACEMiniplayerStyle() != 0) return;
    ((void (*)(id, SEL))YTKACEOrigLayerToMax)(receiver, selector);
}

static void YTKACEWatchLayerToMax(id receiver, SEL selector) {
    if (YTKACEMiniplayerStyle() != 0) return;
    ((void (*)(id, SEL))YTKACEOrigWatchLayerToMax)(receiver, selector);
}

// YouTube's layout gives the miniplayer's frame. While a finger is on it
// (dragging, pinching, swiping it away) YouTube's own layout is kept.
static id YTKACEMiniplayerLayout(id receiver, SEL selector, id input) {
    id output = ((id (*)(id, SEL, id))YTKACEOrigLayout)(receiver, selector, input);
    NSInteger style = YTKACEMiniplayerStyle();
    if ((style != YTKACEMiniplayerSmall && style != YTKACEMiniplayerBar) || output == nil) return output;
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
    if (CGRectGetWidth(frame) <= 1.0 || CGRectGetHeight(frame) <= 1.0 || CGRectGetWidth(parent) <= 1.0) return output;
    double left = YTKACEMiniplayerDouble(input, @"appLeftOffset");
    double right = YTKACEMiniplayerDouble(input, @"appRightOffset");
    double bottom = YTKACEMiniplayerDouble(input, @"appBottomOffset");
    CGRect placed;
    if (style == YTKACEMiniplayerBar) {
        CGFloat height = YTKACEBarVideoHeight;
        CGFloat width = MIN(round(height * CGRectGetWidth(frame) / CGRectGetHeight(frame)),
                            round(CGRectGetWidth(parent) * 0.4));
        placed = CGRectMake(CGRectGetMinX(parent) + left + YTKACEBarMargin + YTKACEBarPadding,
                            CGRectGetMaxY(parent) - bottom - YTKACEBarMargin - YTKACEBarPadding - height,
                            width, height);
    } else {
        CGFloat width = MIN(CGRectGetWidth(frame), round(CGRectGetWidth(parent) * 0.46));
        CGFloat height = round(CGRectGetHeight(frame) * width / CGRectGetWidth(frame));
        placed = CGRectMake(CGRectGetMaxX(parent) - right - width - 10.0,
                            CGRectGetMaxY(parent) - bottom - height - 10.0, width, height);
    }
    YTKACEMiniplayerNote(@"layout style=%ld gesture=%lld parent=%@ youtube=%@ placed=%@", (long)style, gesture,
        NSStringFromCGRect(parent), NSStringFromCGRect(frame), NSStringFromCGRect(placed));
    double scale = YTKACEMiniplayerDouble(output, @"scale") * CGRectGetWidth(placed) / CGRectGetWidth(frame);
    SEL make = NSSelectorFromString(
        @"initWithMiniplayerFrame:scale:maxScale:dockedYPercentage:isAtMaxScale:restingControlsBarHeight:");
    if (![[output class] instancesRespondToSelector:make]) return output;
    id fresh = ((id (*)(id, SEL, CGRect, double, double, double, BOOL, double))objc_msgSend)(
        [[output class] alloc], make, placed, scale > 0.0 ? scale : 1.0,
        MIN(YTKACEMiniplayerDouble(output, @"maxScale"), MAX(scale, 1.0)),
        YTKACEMiniplayerDouble(output, @"dockedYPercentage"), NO,
        YTKACEMiniplayerDouble(output, @"restingControlsBarHeight"));
    return fresh ?: output;
}

// MARK: - The bar

@interface YTKACEMiniBarView : UIView
@property(nonatomic, strong) UIVisualEffectView *plate;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *channelLabel;
@property(nonatomic, strong) UIButton *playButton;
@property(nonatomic, strong) UIButton *closeButton;
@property(nonatomic, assign) CGFloat videoWidth;
@end

@implementation YTKACEMiniBarView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.25;
        self.layer.shadowRadius = 8.0;
        self.layer.shadowOffset = CGSizeMake(0.0, 2.0);
        _plate = [[UIVisualEffectView alloc] initWithEffect:
            [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
        _plate.layer.cornerRadius = 14.0;
        _plate.clipsToBounds = YES;
        _plate.userInteractionEnabled = NO;
        [self addSubview:_plate];
        _titleLabel = [UILabel new];
        _titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        _titleLabel.textColor = UIColor.labelColor;
        _titleLabel.numberOfLines = 1;
        [self addSubview:_titleLabel];
        _channelLabel = [UILabel new];
        _channelLabel.font = [UIFont systemFontOfSize:12.0];
        _channelLabel.textColor = UIColor.secondaryLabelColor;
        [self addSubview:_channelLabel];
        _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _playButton.tintColor = UIColor.labelColor;
        [self addSubview:_playButton];
        _closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _closeButton.tintColor = UIColor.labelColor;
        [_closeButton setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
        [self addSubview:_closeButton];
        UIImageSymbolConfiguration *symbols =
            [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightSemibold];
        [_playButton setPreferredSymbolConfiguration:symbols forImageInState:UIControlStateNormal];
        [_closeButton setPreferredSymbolConfiguration:symbols forImageInState:UIControlStateNormal];
        [self setPlaying:YES];
    }
    return self;
}

- (void)setPlaying:(BOOL)playing {
    [self.playButton setImage:[UIImage systemImageNamed:playing ? @"pause.fill" : @"play.fill"]
                     forState:UIControlStateNormal];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    self.plate.frame = bounds;
    CGFloat buttons = 44.0;
    self.closeButton.frame = CGRectMake(CGRectGetMaxX(bounds) - buttons - 4.0, 0.0, buttons, CGRectGetHeight(bounds));
    self.playButton.frame = CGRectOffset(self.closeButton.frame, -buttons, 0.0);
    CGFloat textX = self.videoWidth + YTKACEBarPadding * 2.0 + 6.0;
    CGFloat textWidth = MAX(0.0, CGRectGetMinX(self.playButton.frame) - textX - 4.0);
    CGFloat middle = CGRectGetMidY(bounds);
    self.titleLabel.frame = CGRectMake(textX, middle - 19.0, textWidth, 19.0);
    self.channelLabel.frame = CGRectMake(textX, middle + 1.0, textWidth, 16.0);
}

@end

@interface YTKACEMiniBarManager : NSObject
@property(nonatomic, weak) UIViewController *controller;
@property(nonatomic, weak) UIView *miniplayer;
@property(nonatomic, strong) YTKACEMiniBarView *bar;
@property(nonatomic, strong) CADisplayLink *link;
@property(nonatomic, assign) NSUInteger ticks;
@property(nonatomic, assign) BOOL lastShown;
@end

static IMP YTKACEOrigLayerHitTest;
static Class YTKACEHitTestClass;

static UIView *YTKACEMiniBarLayerHitTest(UIView *receiver, SEL selector, CGPoint point, UIEvent *event);

@implementation YTKACEMiniBarManager

+ (instancetype)sharedManager {
    static YTKACEMiniBarManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [YTKACEMiniBarManager new];
    });
    return manager;
}

- (void)attachController:(UIViewController *)controller {
    UIView *miniplayer = YTKACEMiniplayerValue(controller, @"watchFloatingMiniplayerView");
    if (miniplayer == nil || miniplayer.window == nil) {
        YTKACEMiniplayerNote(@"attach skipped miniplayer=%@ window=%d",
            miniplayer != nil ? NSStringFromClass(miniplayer.class) : @"nil", miniplayer.window != nil);
        return;
    }
    // The bar is as wide as the screen, so it goes in the first container
    // that is, under the branch holding the miniplayer.
    UIView *branch = miniplayer;
    UIView *host = miniplayer.superview;
    while (host != nil && CGRectGetWidth(host.bounds) < CGRectGetWidth(miniplayer.window.bounds) * 0.9) {
        branch = host;
        host = host.superview;
    }
    if (host == nil) return;
    self.controller = controller;
    self.miniplayer = miniplayer;
    if (self.bar == nil) {
        self.bar = [[YTKACEMiniBarView alloc] initWithFrame:CGRectZero];
        self.bar.alpha = 0.0;
        [self.bar.playButton addTarget:self action:@selector(playTapped) forControlEvents:UIControlEventTouchUpInside];
        [self.bar.closeButton addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
        [self.bar addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(expandTapped)]];
    }
    if (self.bar.superview != host) {
        NSMutableArray<NSString *> *chain = [NSMutableArray array];
        for (UIView *view = miniplayer; view != nil && chain.count < 8; view = view.superview) {
            [chain addObject:[NSString stringWithFormat:@"%@%@", NSStringFromClass(view.class),
                NSStringFromCGRect(view.frame)]];
        }
        YTKACEMiniplayerNote(@"attach host=%@ branch=%@ chain=%@", NSStringFromClass(host.class),
            NSStringFromClass(branch.class), [chain componentsJoinedByString:@" < "]);
        [host insertSubview:self.bar belowSubview:branch];
        // The bar sits beside the miniplayer in its layer, which may only
        // hand touches to the miniplayer.
        Class hostClass = host.class;
        if (YTKACEHitTestClass == Nil && hostClass != UIView.class) {
            YTKACEHitTestClass = hostClass;
            YTKACEInstallInstanceHook(NSStringFromClass(hostClass), @"hitTest:withEvent:",
                                      (IMP)YTKACEMiniBarLayerHitTest, &YTKACEOrigLayerHitTest);
        }
    } else if ([host.subviews indexOfObject:self.bar] > [host.subviews indexOfObject:branch]) {
        [host insertSubview:self.bar belowSubview:branch];
    }
    if (self.link == nil) {
        self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
        [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}

// The bar follows the miniplayer every frame: through drags, expanding and
// closing, it moves and fades with it.
- (void)tick {
    UIView *miniplayer = self.miniplayer;
    UIView *host = self.bar.superview;
    BOOL wanted = YTKACEMiniplayerStyle() == YTKACEMiniplayerBar;
    if (!wanted || miniplayer == nil || host == nil || miniplayer.window == nil) {
        self.bar.alpha = 0.0;
        if (miniplayer == nil || !wanted) {
            [self.link invalidate];
            self.link = nil;
        } else {
            self.link.preferredFramesPerSecond = 6;
        }
        return;
    }
    CGRect video = [miniplayer convertRect:miniplayer.bounds toView:host];
    BOOL small = CGRectGetWidth(video) < CGRectGetWidth(host.bounds) * 0.5;
    BOOL shown = small && !miniplayer.hidden && miniplayer.alpha > 0.05;
    if (shown != self.lastShown) {
        self.lastShown = shown;
        YTKACEMiniplayerNote(@"bar %@ video=%@ host=%@ alpha=%.2f", shown ? @"shown" : @"hidden",
            NSStringFromCGRect(video), NSStringFromCGRect(host.bounds), miniplayer.alpha);
    }
    CGFloat alpha = miniplayer.hidden ? 0.0 : miniplayer.alpha;
    self.bar.alpha = small ? alpha : 0.0;
    // Every frame while it shows; a few times a second while it waits.
    self.link.preferredFramesPerSecond = self.bar.alpha > 0.0 ? 0 : 6;
    if (!small) return;
    CGFloat rightEdge = CGRectGetMaxX(host.bounds) - host.safeAreaInsets.right - YTKACEBarMargin;
    CGRect frame = CGRectMake(CGRectGetMinX(video) - YTKACEBarPadding, CGRectGetMinY(video) - YTKACEBarPadding,
                              MAX(0.0, rightEdge - CGRectGetMinX(video) + YTKACEBarPadding),
                              CGRectGetHeight(video) + YTKACEBarPadding * 2.0);
    if (!CGRectEqualToRect(self.bar.frame, frame) || self.bar.videoWidth != CGRectGetWidth(video)) {
        self.bar.videoWidth = CGRectGetWidth(video);
        self.bar.frame = frame;
        [self.bar setNeedsLayout];
    }
    if (self.ticks++ % 20 != 0) return;
    // Now Playing describes downloaded media while one is loaded, not this video.
    if (YTKACEDownloadPlaybackSession.existingSession.currentURL == nil) {
        NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
        NSString *title = info[MPMediaItemPropertyTitle];
        NSString *artist = info[MPMediaItemPropertyArtist];
        self.bar.titleLabel.text = [title isKindOfClass:NSString.class] ? title : @"";
        self.bar.channelLabel.text = [artist isKindOfClass:NSString.class] ? artist : @"";
        [self.bar setPlaying:[info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue] > 0.0];
    }
    [self hideOwnButtonsIn:miniplayer depth:0];
}

// The bar has play/pause and close, so the round ones on the video go.
- (void)hideOwnButtonsIn:(UIView *)view depth:(NSUInteger)depth {
    if (depth > 6) return;
    for (UIView *subview in view.subviews) {
        NSString *name = NSStringFromClass(subview.class);
        if ([name containsString:@"FloatingMiniplayerActionButtonView"] ||
            [name containsString:@"FloatingMiniplayerCircularBackgroundView"] ||
            [name containsString:@"FloatingMiniplayerFrostedGlassCircularBackgroundView"]) {
            subview.alpha = 0.0;
            subview.userInteractionEnabled = NO;
            continue;
        }
        [self hideOwnButtonsIn:subview depth:depth + 1];
    }
}

- (void)send:(NSString *)name argument:(id)argument {
    UIViewController *controller = self.controller;
    SEL selector = NSSelectorFromString(name);
    YTKACEMiniplayerNote(@"bar action %@ controller=%@", name,
        controller != nil ? NSStringFromClass(controller.class) : @"nil");
    if (![controller respondsToSelector:selector]) return;
    if ([name hasSuffix:@":"]) {
        ((void (*)(id, SEL, id))objc_msgSend)(controller, selector, argument);
    } else {
        ((void (*)(id, SEL))objc_msgSend)(controller, selector);
    }
}

- (void)playTapped {
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    BOOL playing = [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue] > 0.0;
    UIViewController *controller = self.controller;
    if (playing) {
        [self send:@"pauseMiniplayer" argument:nil];
    } else {
        SEL play = NSSelectorFromString(@"playMiniplayerWithPlayerAttached:");
        if ([controller respondsToSelector:play]) ((void (*)(id, SEL, BOOL))objc_msgSend)(controller, play, YES);
    }
    [self.bar setPlaying:!playing];
}

- (void)closeTapped {
    [self send:@"miniplayerViewDidTapClose:" argument:self.miniplayer];
}

- (void)expandTapped {
    [self send:@"miniplayerViewDidTapExpand:" argument:self.miniplayer];
}

@end

static UIView *YTKACEMiniBarLayerHitTest(UIView *receiver, SEL selector, CGPoint point, UIEvent *event) {
    YTKACEMiniBarView *bar = YTKACEMiniBarManager.sharedManager.bar;
    if (bar.superview == receiver && bar.alpha > 0.05 && !bar.hidden) {
        CGPoint inner = [receiver convertPoint:point toView:bar];
        UIView *miniplayer = YTKACEMiniBarManager.sharedManager.miniplayer;
        BOOL onVideo = miniplayer != nil && [miniplayer pointInside:[receiver convertPoint:point toView:miniplayer]
                                                          withEvent:event];
        if (!onVideo && [bar pointInside:inner withEvent:event]) return [bar hitTest:inner withEvent:event] ?: bar;
    }
    return ((UIView *(*)(id, SEL, CGPoint, UIEvent *))YTKACEOrigLayerHitTest)(receiver, selector, point, event);
}

static IMP YTKACEOrigMiniplayerDidLayout;
static IMP YTKACEOrigActivateMiniBar;
// YouTube's floating miniplayer, in any style.
static __weak UIViewController *YTKACEFloatingMiniplayer;

void YTKACECloseYouTubeMiniplayer(void) {
    UIViewController *controller = YTKACEFloatingMiniplayer;
    UIView *miniplayer = YTKACEMiniplayerValue(controller, @"watchFloatingMiniplayerView");
    if (controller == nil || miniplayer == nil || miniplayer.window == nil ||
        miniplayer.hidden || miniplayer.alpha < 0.05) {
        return;
    }
    // Only the small one; never the watch page itself.
    CGRect frame = [miniplayer convertRect:miniplayer.bounds toView:nil];
    if (CGRectGetWidth(frame) >= CGRectGetWidth(miniplayer.window.bounds) * 0.75) return;
    SEL close = NSSelectorFromString(@"miniplayerViewDidTapClose:");
    if (![controller respondsToSelector:close]) return;
    YTKACEMiniplayerNote(@"closed for downloaded media");
    ((void (*)(id, SEL, id))objc_msgSend)(controller, close, miniplayer);
}

static void YTKACEActivateMiniBar(UIViewController *receiver, SEL selector, BOOL activate, BOOL fetch) {
    ((void (*)(id, SEL, BOOL, BOOL))YTKACEOrigActivateMiniBar)(receiver, selector, activate, fetch);
    YTKACEFloatingMiniplayer = receiver;
    YTKACEMiniplayerNote(@"activate=%d style=%ld", activate, (long)YTKACEMiniplayerStyle());
    if (YTKACEMiniplayerStyle() != YTKACEMiniplayerBar) return;
    __weak UIViewController *weakReceiver = receiver;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *controller = weakReceiver;
        if (controller != nil) [YTKACEMiniBarManager.sharedManager attachController:controller];
    });
}

static void YTKACEMiniplayerDidLayout(UIViewController *receiver, SEL selector) {
    if (YTKACEOrigMiniplayerDidLayout != NULL) {
        ((void (*)(id, SEL))YTKACEOrigMiniplayerDidLayout)(receiver, selector);
    }
    YTKACEFloatingMiniplayer = receiver;
    static BOOL noted;
    if (!noted) {
        noted = YES;
        YTKACEMiniplayerNote(@"controller layout %@ style=%ld", NSStringFromClass(receiver.class),
            (long)YTKACEMiniplayerStyle());
    }
    if (YTKACEMiniplayerStyle() == YTKACEMiniplayerBar) {
        [YTKACEMiniBarManager.sharedManager attachController:receiver];
    }
}

void YTKACEInstallClassicMiniplayer(void) {
    BOOL layout = YTKACEInstallClassHook(@"YTWatchMiniplayerLayoutUtils", @"layoutWithInput:",
        (IMP)YTKACEMiniplayerLayout, &YTKACEOrigLayout);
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
    YTKACEInstallInstanceHook(@"YTWatchTransition", @"shouldResizeMiniplayerToMaxSize",
        (IMP)YTKACEResizeToMax, &YTKACEOrigResizeToMax);
    YTKACEInstallInstanceHook(@"YTMiniplayerLayerView", @"setMiniplayerToMaxScale",
        (IMP)YTKACELayerToMax, &YTKACEOrigLayerToMax);
    YTKACEInstallInstanceHook(@"YTWatchLayerView", @"setMiniplayerToMaxScale",
        (IMP)YTKACEWatchLayerToMax, &YTKACEOrigWatchLayerToMax);
    BOOL didLayout = YTKACEInstallInstanceHook(@"YTWatchFloatingMiniplayerViewController", @"viewDidLayoutSubviews",
        (IMP)YTKACEMiniplayerDidLayout, &YTKACEOrigMiniplayerDidLayout);
    BOOL activate = YTKACEInstallInstanceHook(@"YTWatchFloatingMiniplayerViewController",
        @"activateMiniBar:shouldFetchPlayer:", (IMP)YTKACEActivateMiniBar, &YTKACEOrigActivateMiniBar);
    YTKACEDownloadLog(@"miniplayer", @"hooks layout=%d didLayout=%d activate=%d style=%ld",
        layout, didLayout, activate, (long)YTKACEMiniplayerStyle());
}

#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"

#import <UIKit/UIKit.h>

static NSString *const YTKACELaunchStyleKey = @"YTKACE.Preference.Appearance.LaunchStyle";

typedef NS_ENUM(NSInteger, YTKACELaunchStyle) {
    YTKACELaunchStyleYouTube = 0,
    YTKACELaunchStyleNeon,
    YTKACELaunchStyleZoom,
    YTKACELaunchStyleGlitch,
};

static UIWindow *YTKACELaunchWindow;
static CFTimeInterval YTKACELaunchStart;

NSInteger YTKACELaunchAnimationStyle(void) {
    NSInteger style = [YTKACEPreferenceObject(YTKACELaunchStyleKey) integerValue];
    return style >= YTKACELaunchStyleNeon && style <= YTKACELaunchStyleGlitch
        ? style : YTKACELaunchStyleYouTube;
}

static UIViewController *YTKACELaunchAppController(UIWindow *overlay) {
    UIWindow *appWindow = nil;
    for (UIWindow *window in overlay.windowScene.windows) {
        if (window == overlay || window.hidden || window.rootViewController == nil) continue;
        if (window.isKeyWindow) { appWindow = window; break; }
        if (appWindow == nil) appWindow = window;
    }
    UIViewController *controller = appWindow.rootViewController;
    while (controller.presentedViewController != nil &&
           !controller.presentedViewController.isBeingDismissed) {
        controller = controller.presentedViewController;
    }
    return controller;
}

@interface YTKACELaunchController : UIViewController
@end

@implementation YTKACELaunchController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIViewController *app = YTKACELaunchAppController(self.view.window);
    return app != nil ? app.supportedInterfaceOrientations : UIInterfaceOrientationMaskPortrait;
}
- (BOOL)shouldAutorotate {
    return NO;
}
@end

// Sits over the app while the animation plays; touches and the status bar
// stay with YouTube.
@interface YTKACELaunchOverlayWindow : UIWindow
@end

@implementation YTKACELaunchOverlayWindow
- (BOOL)_canAffectStatusBarAppearance {
    return NO;
}
- (BOOL)_canBecomeKeyWindow {
    return NO;
}
@end

static UIWindowScene *YTKACELaunchScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive ||
            scene.activationState == UISceneActivationStateForegroundInactive) {
            return (UIWindowScene *)scene;
        }
        if (fallback == nil) fallback = (UIWindowScene *)scene;
    }
    return fallback;
}

static UIColor *YTKACELaunchRed(void) {
    return [UIColor colorWithRed:1.0 green:0.0 blue:0.2 alpha:1.0];
}

static CGRect YTKACELogoRect(CGRect bounds, CGFloat scale) {
    CGFloat width = MIN(CGRectGetWidth(bounds), CGRectGetHeight(bounds)) * 0.34 * scale;
    CGFloat height = width * 0.7;
    return CGRectMake(CGRectGetMidX(bounds) - width / 2.0,
                      CGRectGetMidY(bounds) - height / 2.0, width, height);
}

static UIBezierPath *YTKACELogoBody(CGRect rect) {
    return [UIBezierPath bezierPathWithRoundedRect:rect
                                      cornerRadius:CGRectGetHeight(rect) * 0.28];
}

static UIBezierPath *YTKACELogoPlay(CGRect rect) {
    CGFloat height = CGRectGetHeight(rect) * 0.42;
    CGFloat width = height * 0.9;
    CGPoint center = CGPointMake(CGRectGetMidX(rect) + width * 0.08, CGRectGetMidY(rect));
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(center.x - width / 2.0, center.y - height / 2.0)];
    [path addLineToPoint:CGPointMake(center.x + width / 2.0, center.y)];
    [path addLineToPoint:CGPointMake(center.x - width / 2.0, center.y + height / 2.0)];
    [path closePath];
    return path;
}

static CAShapeLayer *YTKACEShape(CGRect frame, UIBezierPath *path, UIColor *fill) {
    CAShapeLayer *layer = [CAShapeLayer layer];
    layer.frame = frame;
    layer.path = path.CGPath;
    layer.fillColor = fill.CGColor;
    return layer;
}

static CALayer *YTKACEFullLayer(CGRect frame) {
    CALayer *layer = [CALayer layer];
    layer.frame = frame;
    return layer;
}

static id YTKACECG(UIColor *color) {
    return (__bridge id)color.CGColor;
}

// One keyframe track per layer and key path, from (seconds, value) pairs.
// The layer keeps the last value once the track ends.
static void YTKACETrack(CALayer *layer, NSString *keyPath,
                        NSArray<NSArray *> *frames, BOOL eased) {
    if (frames.count == 0) return;
    CFTimeInterval start = [frames.firstObject[0] doubleValue];
    CFTimeInterval end = [frames.lastObject[0] doubleValue];
    CFTimeInterval duration = MAX(0.01, end - start);
    NSMutableArray *values = [NSMutableArray array];
    NSMutableArray<NSNumber *> *times = [NSMutableArray array];
    NSMutableArray<CAMediaTimingFunction *> *curves = [NSMutableArray array];
    for (NSArray *frame in frames) {
        [times addObject:@(([frame[0] doubleValue] - start) / duration)];
        [values addObject:frame[1]];
        if (values.count > 1) {
            [curves addObject:[CAMediaTimingFunction functionWithName:eased
                ? kCAMediaTimingFunctionEaseInEaseOut : kCAMediaTimingFunctionLinear]];
        }
    }
    CAKeyframeAnimation *animation = [CAKeyframeAnimation animationWithKeyPath:keyPath];
    animation.values = values;
    animation.keyTimes = times;
    if (curves.count != 0) animation.timingFunctions = curves;
    animation.beginTime = YTKACELaunchStart + start;
    animation.duration = duration;
    animation.fillMode = kCAFillModeBackwards;
    [layer setValue:values.lastObject forKeyPath:keyPath];
    [layer addAnimation:animation forKey:keyPath];
}

static CFTimeInterval YTKACERunNeon(UIView *stage) {
    CGRect bounds = stage.bounds;
    CGRect logo = YTKACELogoRect(bounds, 1.0);
    UIColor *red = YTKACELaunchRed();
    stage.backgroundColor = UIColor.blackColor;

    CALayer *container = YTKACEFullLayer(bounds);
    [stage.layer addSublayer:container];

    CAShapeLayer *body = YTKACEShape(bounds, YTKACELogoBody(logo), UIColor.clearColor);
    body.strokeColor = red.CGColor;
    body.lineWidth = 4.0;
    body.lineCap = kCALineCapRound;
    body.shadowColor = red.CGColor;
    body.shadowOffset = CGSizeZero;
    body.shadowOpacity = 1.0;
    [container addSublayer:body];

    CAShapeLayer *play = YTKACEShape(bounds, YTKACELogoPlay(logo), UIColor.clearColor);
    play.strokeColor = UIColor.whiteColor.CGColor;
    play.lineWidth = 3.0;
    play.lineJoin = kCALineJoinRound;
    play.shadowColor = UIColor.whiteColor.CGColor;
    play.shadowOffset = CGSizeZero;
    play.shadowRadius = 8.0;
    play.shadowOpacity = 0.9;
    [container addSublayer:play];

    CGFloat radius = CGRectGetWidth(logo) * 0.62;
    UIBezierPath *circle = [UIBezierPath bezierPathWithArcCenter:
        CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds))
        radius:radius startAngle:0.0 endAngle:(CGFloat)(2.0 * M_PI) clockwise:YES];
    CAShapeLayer *ring = YTKACEShape(bounds, circle, UIColor.clearColor);
    ring.strokeColor = red.CGColor;
    ring.lineWidth = 3.0;
    ring.shadowColor = red.CGColor;
    ring.shadowOffset = CGSizeZero;
    ring.shadowRadius = 12.0;
    ring.shadowOpacity = 1.0;
    [container addSublayer:ring];

    CALayer *flash = YTKACEFullLayer(bounds);
    flash.backgroundColor = UIColor.whiteColor.CGColor;
    [stage.layer addSublayer:flash];

    YTKACETrack(body, @"strokeEnd", @[@[@0.0, @0.0], @[@0.55, @1.0]], YES);
    YTKACETrack(body, @"fillColor", @[@[@0.62, YTKACECG(UIColor.clearColor)],
                                      @[@0.78, YTKACECG(red)]], YES);
    YTKACETrack(body, @"shadowRadius", @[@[@0.0, @10.0], @[@0.62, @10.0],
                                         @[@0.8, @34.0], @[@1.1, @16.0]], YES);
    YTKACETrack(play, @"strokeEnd", @[@[@0.25, @0.0], @[@0.6, @1.0]], YES);
    YTKACETrack(play, @"fillColor", @[@[@0.62, YTKACECG(UIColor.clearColor)],
                                      @[@0.78, YTKACECG(UIColor.whiteColor)]], YES);
    YTKACETrack(ring, @"opacity", @[@[@0.0, @0.0], @[@0.66, @0.0], @[@0.7, @1.0],
                                    @[@1.25, @0.0]], NO);
    YTKACETrack(ring, @"transform.scale", @[@[@0.66, @0.7], @[@1.25, @2.8]], YES);
    YTKACETrack(flash, @"opacity", @[@[@0.0, @0.0], @[@0.66, @0.0], @[@0.7, @0.18],
                                     @[@0.95, @0.0]], NO);
    YTKACETrack(container, @"transform.scale", @[@[@0.0, @1.0], @[@1.12, @1.0],
                                                 @[@1.5, @7.0]], YES);
    YTKACETrack(stage.layer, @"opacity", @[@[@0.0, @1.0], @[@1.15, @1.0],
                                           @[@1.5, @0.0]], NO);
    return 1.5;
}

static id YTKACEHolePath(CGRect bounds, CGFloat scale) {
    UIBezierPath *path = [UIBezierPath bezierPathWithRect:bounds];
    [path appendPath:YTKACELogoBody(YTKACELogoRect(bounds, scale))];
    return CFBridgingRelease(CGPathCreateCopy(path.CGPath));
}

// The logo grows into a window onto the app, like a page opening through it.
static CFTimeInterval YTKACERunZoom(UIView *stage) {
    CGRect bounds = stage.bounds;
    CGRect logo = YTKACELogoRect(bounds, 1.0);
    BOOL dark = stage.traitCollection.userInterfaceStyle != UIUserInterfaceStyleLight;
    UIColor *background = dark ? [UIColor colorWithWhite:0.06 alpha:1.0] : UIColor.whiteColor;

    UIView *cover = [[UIView alloc] initWithFrame:bounds];
    cover.backgroundColor = background;
    [stage addSubview:cover];
    CAShapeLayer *mask = YTKACEShape(bounds, [UIBezierPath bezierPathWithRect:bounds],
                                     UIColor.blackColor);
    mask.fillRule = kCAFillRuleEvenOdd;
    cover.layer.mask = mask;

    CALayer *container = YTKACEFullLayer(bounds);
    [stage.layer addSublayer:container];
    CAShapeLayer *body = YTKACEShape(bounds, YTKACELogoBody(logo), YTKACELaunchRed());
    [container addSublayer:body];
    CAShapeLayer *play = YTKACEShape(bounds, YTKACELogoPlay(logo), UIColor.whiteColor);
    [container addSublayer:play];

    NSArray<NSArray<NSNumber *> *> *scales = @[
        @[@0.0, @0.55], @[@0.32, @1.08], @[@0.46, @1.0], @[@0.62, @1.0],
        @[@0.78, @0.86], @[@1.3, @32.0]
    ];
    NSMutableArray<NSArray *> *holes = [NSMutableArray array];
    for (NSArray<NSNumber *> *frame in scales) {
        [holes addObject:@[frame[0], YTKACEHolePath(bounds, (CGFloat)frame[1].doubleValue)]];
    }
    YTKACETrack(container, @"transform.scale", scales, YES);
    YTKACETrack(mask, @"path", holes, YES);
    YTKACETrack(container, @"opacity", @[@[@0.0, @0.0], @[@0.12, @1.0]], NO);
    YTKACETrack(body, @"opacity", @[@[@0.8, @1.0], @[@1.0, @0.0]], NO);
    YTKACETrack(play, @"opacity", @[@[@0.85, @1.0], @[@1.05, @0.0]], NO);
    return 1.3;
}

static CAShapeLayer *YTKACEGlitchCopy(CGRect bounds, CGRect logo, UIColor *color) {
    UIBezierPath *path = YTKACELogoBody(logo);
    [path appendPath:YTKACELogoPlay(logo)];
    CAShapeLayer *layer = YTKACEShape(bounds, path, color);
    layer.fillRule = kCAFillRuleEvenOdd;
    return layer;
}

static NSArray<NSArray *> *YTKACEJitter(NSArray<NSNumber *> *offsets, CFTimeInterval step) {
    NSMutableArray<NSArray *> *frames = [NSMutableArray array];
    for (NSUInteger index = 0; index < offsets.count; index++) {
        [frames addObject:@[@(index * step), offsets[index]]];
    }
    return frames;
}

static CFTimeInterval YTKACERunGlitch(UIView *stage) {
    CGRect bounds = stage.bounds;
    CGRect logo = YTKACELogoRect(bounds, 1.0);
    stage.backgroundColor = UIColor.blackColor;

    CALayer *container = YTKACEFullLayer(bounds);
    [stage.layer addSublayer:container];
    CAShapeLayer *cyan = YTKACEGlitchCopy(bounds, logo,
        [UIColor colorWithRed:0.0 green:0.9 blue:1.0 alpha:0.85]);
    CAShapeLayer *magenta = YTKACEGlitchCopy(bounds, logo,
        [UIColor colorWithRed:1.0 green:0.18 blue:0.58 alpha:0.85]);
    [container addSublayer:cyan];
    [container addSublayer:magenta];
    CALayer *face = YTKACEFullLayer(bounds);
    [face addSublayer:YTKACEShape(bounds, YTKACELogoBody(logo), YTKACELaunchRed())];
    [face addSublayer:YTKACEShape(bounds, YTKACELogoPlay(logo), UIColor.whiteColor)];
    [container addSublayer:face];

    NSArray<UIColor *> *sliceColors = @[UIColor.whiteColor,
        [UIColor colorWithRed:0.0 green:0.9 blue:1.0 alpha:1.0], YTKACELaunchRed()];
    NSArray<NSNumber *> *sliceRows = @[@0.22, @0.58, @0.8];
    for (NSUInteger index = 0; index < sliceColors.count; index++) {
        CGFloat height = 4.0 + 4.0 * index;
        CALayer *slice = YTKACEFullLayer(CGRectMake(
            CGRectGetMinX(logo) - 20.0,
            CGRectGetMinY(logo) + CGRectGetHeight(logo) * sliceRows[index].doubleValue,
            CGRectGetWidth(logo) + 40.0, height));
        slice.backgroundColor = sliceColors[index].CGColor;
        [container addSublayer:slice];
        CFTimeInterval offset = 0.07 * index;
        YTKACETrack(slice, @"opacity", @[@[@0.0, @0.0], @[@(0.1 + offset), @0.0],
            @[@(0.12 + offset), @0.9], @[@(0.18 + offset), @0.0], @[@(0.38 + offset), @0.0],
            @[@(0.4 + offset), @0.8], @[@(0.46 + offset), @0.0]], NO);
        YTKACETrack(slice, @"transform.translation.x",
            YTKACEJitter(index % 2 == 0 ? @[@0, @-30, @24, @-12, @36, @0]
                                        : @[@0, @28, @-20, @16, @-34, @0], 0.1), NO);
    }

    YTKACETrack(cyan, @"transform.translation.x", YTKACEJitter(
        @[@0, @-12, @9, @-16, @6, @-20, @14, @-8, @18, @-5, @11, @-14, @7, @-9,
          @12, @-6, @8, @-3, @0], 0.04), NO);
    YTKACETrack(magenta, @"transform.translation.x", YTKACEJitter(
        @[@0, @10, @-14, @8, @-18, @12, @-6, @16, @-10, @7, @-12, @5, @-15, @9,
          @-7, @4, @-5, @2, @0], 0.04), NO);
    YTKACETrack(cyan, @"opacity", @[@[@0.72, @1.0], @[@0.84, @0.0]], NO);
    YTKACETrack(magenta, @"opacity", @[@[@0.72, @1.0], @[@0.84, @0.0]], NO);
    YTKACETrack(face, @"transform.translation.x", YTKACEJitter(
        @[@0, @3, @-2, @4, @-5, @2, @0, @-3, @5, @-1, @2, @-4, @3, @0], 0.05), NO);
    YTKACETrack(face, @"opacity", @[@[@0.0, @0.0], @[@0.04, @1.0], @[@0.1, @0.35],
        @[@0.14, @1.0], @[@0.3, @0.6], @[@0.34, @1.0], @[@0.52, @0.45], @[@0.55, @1.0]], NO);

    CALayer *line = YTKACEFullLayer(CGRectMake(CGRectGetMinX(logo),
        CGRectGetMidY(bounds) - 1.5, CGRectGetWidth(logo), 3.0));
    line.backgroundColor = UIColor.whiteColor.CGColor;
    line.shadowColor = UIColor.whiteColor.CGColor;
    line.shadowOffset = CGSizeZero;
    line.shadowRadius = 8.0;
    line.shadowOpacity = 1.0;
    [stage.layer addSublayer:line];

    YTKACETrack(container, @"transform.scale.x", @[@[@0.0, @1.0], @[@0.78, @1.0],
        @[@0.86, @1.12], @[@1.0, @1.0]], YES);
    YTKACETrack(container, @"transform.scale.y", @[@[@0.0, @1.0], @[@0.78, @1.0],
        @[@0.86, @1.12], @[@1.0, @1.0], @[@1.14, @1.0], @[@1.24, @0.02]], YES);
    YTKACETrack(container, @"opacity", @[@[@1.2, @1.0], @[@1.26, @0.0]], NO);
    YTKACETrack(line, @"opacity", @[@[@0.0, @0.0], @[@1.2, @0.0], @[@1.24, @1.0],
        @[@1.42, @0.0]], NO);
    YTKACETrack(line, @"transform.scale.x", @[@[@1.24, @1.0], @[@1.42, @0.0]], YES);
    YTKACETrack(stage.layer, @"opacity", @[@[@0.0, @1.0], @[@1.3, @1.0],
        @[@1.5, @0.0]], NO);
    return 1.5;
}

static CFTimeInterval YTKACERunGentle(UIView *stage) {
    CGRect bounds = stage.bounds;
    CGRect logo = YTKACELogoRect(bounds, 1.0);
    stage.backgroundColor = UIColor.blackColor;
    CALayer *container = YTKACEFullLayer(bounds);
    [container addSublayer:YTKACEShape(bounds, YTKACELogoBody(logo), YTKACELaunchRed())];
    [container addSublayer:YTKACEShape(bounds, YTKACELogoPlay(logo), UIColor.whiteColor)];
    [stage.layer addSublayer:container];
    YTKACETrack(container, @"opacity", @[@[@0.0, @0.0], @[@0.2, @1.0]], NO);
    YTKACETrack(stage.layer, @"opacity", @[@[@0.0, @1.0], @[@0.8, @1.0],
                                           @[@1.1, @0.0]], NO);
    return 1.1;
}

static void YTKACEPlayLaunchAnimation(NSInteger style) {
    UIWindowScene *scene = YTKACELaunchScene();
    if (scene == nil) return;
    YTKACELaunchWindow.hidden = YES;
    UIWindow *window = [[YTKACELaunchOverlayWindow alloc] initWithWindowScene:scene];
    window.windowLevel = UIWindowLevelNormal + 10.0;
    window.userInteractionEnabled = NO;
    window.backgroundColor = UIColor.clearColor;
    YTKACELaunchController *controller = [YTKACELaunchController new];
    window.rootViewController = controller;
    window.hidden = NO;
    YTKACELaunchWindow = window;

    UIView *stage = [[UIView alloc] initWithFrame:window.bounds];
    stage.autoresizingMask = UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleHeight;
    [controller.view addSubview:stage];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    YTKACELaunchStart = CACurrentMediaTime() + 0.05;
    CFTimeInterval duration;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        duration = YTKACERunGentle(stage);
    } else if (style == YTKACELaunchStyleZoom) {
        duration = YTKACERunZoom(stage);
    } else if (style == YTKACELaunchStyleGlitch) {
        duration = YTKACERunGlitch(stage);
    } else {
        duration = YTKACERunNeon(stage);
    }
    [CATransaction commit];

    __weak UIWindow *weakWindow = window;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((duration + 0.1) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIWindow *finished = weakWindow;
        if (finished == nil) return;
        finished.hidden = YES;
        if (YTKACELaunchWindow == finished) YTKACELaunchWindow = nil;
    });
}

void YTKACEBeginLaunchAnimation(void) {
    static BOOL played;
    if (played) return;
    NSInteger style = YTKACELaunchAnimationStyle();
    if (style == YTKACELaunchStyleYouTube) return;
    played = YES;
    YTKACEPlayLaunchAnimation(style);
}

void YTKACEPreviewLaunchAnimation(void) {
    NSInteger style = YTKACELaunchAnimationStyle();
    if (style == YTKACELaunchStyleYouTube) {
        YTKACEShowNotice(YTKACELocalized(@"Pick a launch animation to preview."));
        return;
    }
    YTKACEPlayLaunchAnimation(style);
}

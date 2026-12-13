#import "BackgroundImage.h"
#import "BackgroundEditor.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#import <objc/runtime.h>

NSString * const YTKACEBackgroundImageKey = @"YTKACE.Preference.Appearance.BackgroundImage";
NSString * const YTKACEBackgroundFadeKey = @"YTKACE.Preference.Appearance.BackgroundImageFade";
NSString * const YTKACEBackgroundBlurKey = @"YTKACE.Preference.Appearance.BackgroundImageBlur";
NSString * const YTKACEBackgroundBackingKey = @"YTKACE.Preference.Appearance.BackgroundImageBacking";
NSString * const YTKACEBackgroundAnimateKey = @"YTKACE.Preference.Appearance.BackgroundAnimate";
NSString * const YTKACEBackgroundPauseWatchingKey = @"YTKACE.Preference.Appearance.BackgroundPauseWhileWatching";
// Set while the background is a moving one, so a backup restored without the
// movie (or from before them) doesn't pick up one left behind.
static NSString * const YTKACEBackgroundMovingKey = @"YTKACE.Preference.Appearance.BackgroundMoving";
// The part shown, as NSStringFromCGRect in 0...1 of the picture; and the
// seconds of the movie that loop, unset for all of it.
static NSString * const YTKACEBackgroundCropKey = @"YTKACE.Preference.Appearance.BackgroundCrop";
static NSString * const YTKACEBackgroundClipStartKey = @"YTKACE.Preference.Appearance.BackgroundClipStart";
static NSString * const YTKACEBackgroundClipEndKey = @"YTKACE.Preference.Appearance.BackgroundClipEnd";

static const void *YTKACERootBackdropAssociation = &YTKACERootBackdropAssociation;
static const void *YTKACEBackdropSkipAssociation = &YTKACEBackdropSkipAssociation;

static IMP OriginalAppViewDidLayout;
static IMP OriginalCollectionLayout;

// On/off is read once at launch: the palette colors YouTube already handed
// out can't be taken back, so switching needs a restart.
static BOOL YTKACEBackdropLaunchEnabled;
static CGFloat YTKACEBackdropBacking;
static UIImage *YTKACEBackdropImage;
static CGRect YTKACEBackdropCrop;
static double YTKACEBackdropBlur;
// The moving background: one player shared by every backdrop, and the
// movie's upright size (the poster's, while there's no movie).
static AVPlayer *YTKACEBackdropPlayer;
static CGSize YTKACEBackdropVideoSize;
static CMTime YTKACEBackdropLoopStart;
static id YTKACEBackdropLoopObserver;
static NSTimer *YTKACEBackdropPlaybackTimer;
static BOOL YTKACEBackdropAppActive = YES;
static BOOL YTKACEBackdropVideoReloadPending;
static NSHashTable *YTKACEBackdrops;
static NSUInteger YTKACEBackdropGeneration;
static NSMutableDictionary<NSString *, NSNumber *> *YTKACEAppClassCache;

static NSURL *YTKACEBackgroundImageURL(void) {
    return [YTKACEApplicationSupportDirectory()
        URLByAppendingPathComponent:@"Background.jpg"];
}

static BOOL YTKACEBackgroundImageStored(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:YTKACEBackgroundImageURL().path];
}

// Background.jpg is the movie's first frame then, shown until it plays and
// whenever it can't.
static NSURL *YTKACEBackgroundVideoURL(void) {
    return [YTKACEApplicationSupportDirectory()
        URLByAppendingPathComponent:@"Background.mov"];
}

static BOOL YTKACEBackgroundVideoStored(void) {
    return [YTKACEPreferenceObject(YTKACEBackgroundMovingKey) boolValue] &&
        [NSFileManager.defaultManager fileExistsAtPath:YTKACEBackgroundVideoURL().path];
}

static CGRect YTKACEStoredBackgroundCrop(void) {
    id value = YTKACEPreferenceObject(YTKACEBackgroundCropKey);
    return [value isKindOfClass:NSString.class] ? CGRectFromString(value) : CGRectZero;
}

static BOOL YTKACEBackgroundImageClearsColor(SEL selector) {
    if (!YTKACEBackdropLaunchEnabled) return NO;
    static SEL selectors[5];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        selectors[0] = sel_registerName("baseBackground");
        selectors[1] = sel_registerName("generalBackgroundA");
        selectors[2] = sel_registerName("brandBackgroundSolid");
        selectors[3] = sel_registerName("brandBackgroundPrimary");
        selectors[4] = sel_registerName("brandBackgroundSecondary");
    });
    for (size_t index = 0; index < sizeof(selectors) / sizeof(selectors[0]); index++) {
        if (selector == selectors[index]) return YES;
    }
    return NO;
}

// Buttons and cards in one chosen color each, so they sit evenly over a
// background picture instead of in YouTube's mix of greys.
static NSString *const YTKACESurfaceColorsKey = @"YTKACE.Preference.Appearance.SurfaceColors";
static BOOL YTKACESurfaceColorsOn;
static NSMutableDictionary<NSString *, NSValue *> *YTKACESurfaceOriginals;

static UIColor *YTKACEChosenColor(NSString *colorKey, NSString *opacityKey, UIColor *fallback) {
    UIColor *color = fallback;
    id value = YTKACEPreferenceObject(colorKey);
    if ([value isKindOfClass:NSString.class]) {
        NSString *hex = [value stringByReplacingOccurrencesOfString:@"#" withString:@""];
        unsigned int rgb = 0;
        if (hex.length == 6 && [[NSScanner scannerWithString:hex] scanHexInt:&rgb]) {
            color = [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                    green:((rgb >> 8) & 0xFF) / 255.0
                                     blue:(rgb & 0xFF) / 255.0 alpha:1.0];
        }
    }
    double percent = [YTKACEPreferenceObject(opacityKey) doubleValue];
    return [color colorWithAlphaComponent:(CGFloat)MAX(0.0, MIN(100.0, percent)) / 100.0];
}

// Button extras, set at launch: an outline, a blur of what's behind, and a
// gradient fill. The fill YTKACE hands out for buttons carries an alpha
// nothing else uses (or a pattern of its own), which is how a layer is
// recognised as a button when YouTube gives it that color.
static BOOL YTKACEButtonOutlineOn;
static BOOL YTKACEButtonFrostOn;
static CGFloat YTKACEButtonFrostRadius;
static UIColor *YTKACEButtonFill;
static UIColor *YTKACEButtonOutline;
static CGFloat YTKACEButtonMark[4];
static CGPatternRef YTKACEButtonPattern;
static IMP OriginalLayerSetBackgroundColor;
static const void *YTKACEDecoratedAssociation = &YTKACEDecoratedAssociation;

static UIImage *YTKACEGradientTile(UIColor *from, UIColor *to) {
    // From, to and back, so tiles meet without a seam on wide buttons.
    CGSize size = CGSizeMake(360.0, 44.0);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format]
        imageWithActions:^(UIGraphicsImageRendererContext *context) {
        NSArray *colors = @[(__bridge id)from.CGColor, (__bridge id)to.CGColor, (__bridge id)from.CGColor];
        CGFloat locations[3] = {0.0, 0.5, 1.0};
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locations);
        CGContextDrawLinearGradient(context.CGContext, gradient, CGPointZero,
                                    CGPointMake(size.width, 0.0), 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
    }];
}

static void YTKACEPrepareButtonFill(void) {
    UIColor *chosen = YTKACEChosenColor(@"YTKACE.Preference.Appearance.ButtonColor",
                                        @"YTKACE.Preference.Appearance.ButtonOpacity", UIColor.whiteColor);
    CGFloat red = 1.0, green = 1.0, blue = 1.0, alpha = 0.2;
    [chosen getRed:&red green:&green blue:&blue alpha:&alpha];
    CGFloat mark = alpha >= 0.99 ? alpha - 0.0013 : alpha + 0.0013;
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Appearance.ButtonGradient")) {
        UIColor *second = YTKACEChosenColor(@"YTKACE.Preference.Appearance.ButtonGradientColor",
                                            @"YTKACE.Preference.Appearance.ButtonOpacity", UIColor.whiteColor);
        YTKACEButtonFill = [UIColor colorWithPatternImage:YTKACEGradientTile(chosen, second)];
        YTKACEButtonPattern = CGPatternRetain(CGColorGetPattern(YTKACEButtonFill.CGColor));
    } else {
        YTKACEButtonFill = [UIColor colorWithRed:red green:green blue:blue alpha:mark];
        const CGFloat *components = CGColorGetComponents(YTKACEButtonFill.CGColor);
        size_t count = CGColorGetNumberOfComponents(YTKACEButtonFill.CGColor);
        for (size_t index = 0; index < 4 && index < count; index++) YTKACEButtonMark[index] = components[index];
    }
}

static UIColor *YTKACECurrentButtonFill(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        YTKACEPrepareButtonFill();
    });
    return YTKACEButtonFill;
}

static BOOL YTKACEIsButtonFill(CGColorRef color) {
    if (color == NULL) return NO;
    if (YTKACEButtonPattern != NULL) return CGColorGetPattern(color) == YTKACEButtonPattern;
    if (CGColorGetNumberOfComponents(color) != 4) return NO;
    const CGFloat *components = CGColorGetComponents(color);
    if (fabs(components[3] - YTKACEButtonMark[3]) > 0.0002) return NO;
    for (int index = 0; index < 3; index++) {
        if (fabs(components[index] - YTKACEButtonMark[index]) > 0.004) return NO;
    }
    return YES;
}

static void YTKACEDecorateButtonLayer(CALayer *layer) {
    if (objc_getAssociatedObject(layer, YTKACEDecoratedAssociation) != nil) return;
    objc_setAssociatedObject(layer, YTKACEDecoratedAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (YTKACEButtonOutlineOn) {
        layer.borderColor = YTKACEButtonOutline.CGColor;
        layer.borderWidth = 1.0;
    }
    Class backdropClass = NSClassFromString(@"CABackdropLayer");
    Class filterClass = NSClassFromString(@"CAFilter");
    if (!YTKACEButtonFrostOn || backdropClass == Nil || filterClass == Nil) return;
    id blur = ((id (*)(id, SEL, NSString *))objc_msgSend)(
        filterClass, NSSelectorFromString(@"filterWithType:"), @"gaussianBlur");
    if (blur == nil) return;
    [blur setValue:@(YTKACEButtonFrostRadius) forKey:@"inputRadius"];
    CALayer *backdrop = [backdropClass layer];
    [backdrop setValue:@[blur] forKey:@"filters"];
    [backdrop setValue:@0.5 forKey:@"scale"];
    // Oversized and clipped by the button, so it fits whatever size the
    // button takes later.
    backdrop.frame = CGRectMake(-1500.0, -1500.0, 3000.0, 3000.0);
    [layer insertSublayer:backdrop atIndex:0];
    layer.masksToBounds = YES;
}

static void YTKACELayerSetBackgroundColor(CALayer *layer, SEL selector, CGColorRef color) {
    ((void (*)(id, SEL, CGColorRef))OriginalLayerSetBackgroundColor)(layer, selector, color);
    if (YTKACEIsButtonFill(color)) YTKACEDecorateButtonLayer(layer);
}

static BOOL YTKACESelectorIn(SEL selector, NSArray<NSString *> *names) {
    return [names containsObject:NSStringFromSelector(selector)];
}

static UIColor *YTKACESurfaceColor(SEL selector) {
    if (!YTKACESurfaceColorsOn) return nil;
    if (YTKACESelectorIn(selector, @[@"tonalBackground", @"tonalBackgroundInverse",
                                     @"badgeChipBackground"])) {
        return YTKACECurrentButtonFill();
    }
    if (YTKACESelectorIn(selector, @[@"generalBackgroundB", @"generalBackgroundC", @"raisedBackground",
                                     @"surfaceContainer", @"brandSurfaceContainer",
                                     @"brandSurfaceContainerHigh", @"brandSurfaceContainerHighest"])) {
        return YTKACEChosenColor(@"YTKACE.Preference.Appearance.FrameColor",
                                 @"YTKACE.Preference.Appearance.FrameOpacity", UIColor.blackColor);
    }
    return nil;
}

UIColor *YTKACEBackgroundImageColor(SEL selector, UIColor *color) {
    UIColor *surface = YTKACESurfaceColor(selector);
    if (surface != nil) return surface;
    if (!YTKACEBackgroundImageClearsColor(selector)) return nil;
    CGFloat alpha = YTKACEBackdropBacking;
    if (alpha <= 0.001 || color == nil) return UIColor.clearColor;
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        UIColor *resolved = YTKACEOLEDActive(traits) ? UIColor.blackColor
            : [color resolvedColorWithTraitCollection:traits];
        return [resolved colorWithAlphaComponent:alpha];
    }];
}

static UIColor *YTKACEBackdropFadeColor(void) {
    double percent = [YTKACEPreferenceObject(YTKACEBackgroundFadeKey) doubleValue];
    CGFloat alpha = (CGFloat)MAX(0.0, MIN(90.0, percent)) / 100.0;
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:0.0 alpha:alpha]
            : [UIColor colorWithWhite:1.0 alpha:alpha];
    }];
}

@interface YTKACEBackdropView : UIView
@property(nonatomic, strong) UIImageView *imageView;
@property(nonatomic, strong) YTKACEPlayerView *playerView;
@property(nonatomic, strong) UIView *fadeView;
@property(nonatomic, assign) CGFloat videoBlur;
- (void)apply;
@end

@implementation YTKACEBackdropView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.clipsToBounds = YES;
        self.backgroundColor = UIColor.systemBackgroundColor;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth |
            UIViewAutoresizingFlexibleHeight;
        _imageView = [UIImageView new];
        _imageView.contentMode = UIViewContentModeScaleAspectFill;
        _imageView.clipsToBounds = YES;
        [self addSubview:_imageView];
        _playerView = [YTKACEPlayerView new];
        _playerView.userInteractionEnabled = NO;
        _playerView.hidden = YES;
        _playerView.playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        [self addSubview:_playerView];
        _fadeView = [UIView new];
        [self addSubview:_fadeView];
        [self apply];
        [YTKACEBackdrops addObject:self];
    }
    return self;
}

- (void)apply {
    self.imageView.image = YTKACEBackdropImage;
    if (self.playerView.player != YTKACEBackdropPlayer) self.playerView.player = YTKACEBackdropPlayer;
    self.playerView.hidden = YTKACEBackdropPlayer == nil;
    self.fadeView.backgroundColor = YTKACEBackdropFadeColor();
    [self setNeedsLayout];
}

// The picture's blur is drawn into it; the movie's is a layer filter, sized
// like the picture's (3% of its long side at full strength).
- (void)setVideoBlurRadius:(CGFloat)radius {
    if (fabs(radius - self.videoBlur) < 0.5) return;
    self.videoBlur = radius;
    CALayer *layer = self.playerView.layer;
    Class filterClass = NSClassFromString(@"CAFilter");
    id blur = radius >= 0.5 && filterClass != Nil
        ? ((id (*)(id, SEL, NSString *))objc_msgSend)(filterClass, NSSelectorFromString(@"filterWithType:"),
                                                      @"gaussianBlur")
        : nil;
    if (blur == nil) {
        [layer setValue:nil forKey:@"filters"];
        return;
    }
    [blur setValue:@(radius) forKey:@"inputRadius"];
    [layer setValue:@[blur] forKey:@"filters"];
}

// Every backdrop lines its picture up with the screen's height, so pages,
// sheets and the bars between them show one continuous image.
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    CGRect frame = bounds;
    UIWindow *window = self.window;
    if (window != nil) {
        CGPoint origin = [self convertPoint:CGPointZero toView:window];
        frame = CGRectMake(0.0, -origin.y, CGRectGetWidth(bounds),
                           MAX(CGRectGetHeight(window.bounds), CGRectGetHeight(bounds)));
    }
    CGSize media = YTKACEBackdropVideoSize;
    UIImage *image = YTKACEBackdropImage;
    if ((media.width < 1.0 || media.height < 1.0) && image != nil) {
        media = CGSizeMake(image.size.width * image.scale, image.size.height * image.scale);
    }
    CGRect mediaFrame = YTKACEBackgroundMediaFrame(frame, media, YTKACEBackdropCrop);
    self.imageView.frame = mediaFrame;
    if (!self.playerView.hidden) {
        CGFloat radius = (CGFloat)(MIN(100.0, MAX(0.0, YTKACEBackdropBlur)) / 100.0) * 0.03 *
            MAX(CGRectGetWidth(mediaFrame), CGRectGetHeight(mediaFrame));
        // A blurred layer fades at its edges; those are kept off the screen.
        self.playerView.frame = CGRectInset(mediaFrame, -radius * 2.0, -radius * 2.0);
        [self setVideoBlurRadius:radius];
    }
    self.fadeView.frame = bounds;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self setNeedsLayout];
}

@end

static void YTKACEApplyBackdrops(void) {
    for (YTKACEBackdropView *backdrop in YTKACEBackdrops.allObjects) {
        [backdrop apply];
    }
}

#pragma mark - Moving background

// Plays only while it's seen and worth the power: YouTube in front, Low Power
// Mode off, and (unless turned off) no video open over it.
static BOOL YTKACEBackdropShouldPlay(void) {
    if (YTKACEBackdropPlayer == nil || !YTKACEBackdropAppActive) return NO;
    if (NSProcessInfo.processInfo.lowPowerModeEnabled) return NO;
    if (YTKACEFeatureEnabled(YTKACEBackgroundPauseWatchingKey) && YTKACEYouTubeWatchExpanded()) return NO;
    return YES;
}

static void YTKACELoopBackdropVideo(void);

static void YTKACEUpdateBackdropPlayback(void) {
    AVPlayer *player = YTKACEBackdropPlayer;
    if (player == nil) return;
    if (!YTKACEBackdropShouldPlay()) {
        if (player.rate != 0.0f) [player pause];
        return;
    }
    if (player.rate != 0.0f) return;
    // Paused right at the end, playing on wouldn't loop.
    AVPlayerItem *item = player.currentItem;
    CMTime end = CMTIME_IS_NUMERIC(item.forwardPlaybackEndTime) ? item.forwardPlaybackEndTime : item.duration;
    if (CMTIME_IS_NUMERIC(end) &&
        CMTimeCompare(player.currentTime, CMTimeSubtract(end, CMTimeMake(1, 20))) >= 0) {
        YTKACELoopBackdropVideo();
        return;
    }
    [player play];
}

static void YTKACELoopBackdropVideo(void) {
    AVPlayer *player = YTKACEBackdropPlayer;
    // A seek with a completion handler throws until the item is ready.
    if (player.currentItem.status != AVPlayerItemStatusReadyToPlay) {
        [player seekToTime:YTKACEBackdropLoopStart toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
        if (YTKACEBackdropShouldPlay()) [player play];
        return;
    }
    [player seekToTime:YTKACEBackdropLoopStart
       toleranceBefore:kCMTimeZero
        toleranceAfter:kCMTimeZero
     completionHandler:^(BOOL finished) {
        // An interrupted seek is retried by the next check.
        if (!finished) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (player == YTKACEBackdropPlayer) YTKACEUpdateBackdropPlayback();
        });
    }];
}

static void YTKACEStopBackdropVideo(void) {
    if (YTKACEBackdropLoopObserver != nil) {
        [NSNotificationCenter.defaultCenter removeObserver:YTKACEBackdropLoopObserver];
        YTKACEBackdropLoopObserver = nil;
    }
    [YTKACEBackdropPlaybackTimer invalidate];
    YTKACEBackdropPlaybackTimer = nil;
    [YTKACEBackdropPlayer pause];
    YTKACEBackdropPlayer = nil;
    YTKACEBackdropVideoSize = CGSizeZero;
}

static void YTKACEReloadBackdropVideo(void) {
    YTKACEStopBackdropVideo();
    if (!YTKACEBackdropLaunchEnabled || !YTKACEFeatureEnabled(YTKACEBackgroundAnimateKey) ||
        !YTKACEBackgroundVideoStored()) {
        YTKACEApplyBackdrops();
        return;
    }
    NSURL *URL = YTKACEBackgroundVideoURL();
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:URL];
    double start = MAX(0.0, [YTKACEPreferenceObject(YTKACEBackgroundClipStartKey) doubleValue]);
    double end = [YTKACEPreferenceObject(YTKACEBackgroundClipEndKey) doubleValue];
    YTKACEBackdropLoopStart = CMTimeMakeWithSeconds(start, 600);
    if (end > start + 0.2) item.forwardPlaybackEndTime = CMTimeMakeWithSeconds(end, 600);
    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.muted = YES;
    player.allowsExternalPlayback = NO;
    player.preventsDisplaySleepDuringVideoPlayback = NO;
    player.automaticallyWaitsToMinimizeStalling = NO;
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    player.audiovisualBackgroundPlaybackPolicy = AVPlayerAudiovisualBackgroundPlaybackPolicyPauses;
    YTKACEBackdropPlayer = player;
    YTKACEBackdropVideoSize = YTKACEBackgroundVideoSize(URL);
    YTKACEBackdropLoopObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                    object:item
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        (void)note;
        YTKACELoopBackdropVideo();
    }];
    // Opening and closing a video has no notification to follow.
    YTKACEBackdropPlaybackTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                  repeats:YES
                                                                    block:^(NSTimer *timer) {
        (void)timer;
        YTKACEUpdateBackdropPlayback();
    }];
    YTKACEBackdropPlaybackTimer.tolerance = 0.5;
    YTKACELoopBackdropVideo();
    YTKACEApplyBackdrops();
}

// Settings arrive a few at a time; the movie is reloaded once after them.
static void YTKACEScheduleBackdropVideoReload(void) {
    if (YTKACEBackdropVideoReloadPending) return;
    YTKACEBackdropVideoReloadPending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        YTKACEBackdropVideoReloadPending = NO;
        YTKACEReloadBackdropVideo();
    });
}

static CIContext *YTKACEBackdropContext(void) {
    static CIContext *context;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        context = [CIContext contextWithOptions:nil];
    });
    return context;
}

static UIImage *YTKACERenderBackdropImage(double blur) {
    NSData *data = [NSData dataWithContentsOfURL:YTKACEBackgroundImageURL()];
    UIImage *image = data != nil ? [UIImage imageWithData:data] : nil;
    if (image == nil || image.CGImage == NULL) return nil;
    if (blur <= 0.0) return [image imageByPreparingForDisplay] ?: image;
    CIImage *input = [CIImage imageWithCGImage:image.CGImage];
    CGRect extent = input.extent;
    CGFloat radius = (CGFloat)(MIN(100.0, blur) / 100.0) * 0.03 *
        MAX(CGRectGetWidth(extent), CGRectGetHeight(extent));
    CIFilter *filter = [CIFilter filterWithName:@"CIGaussianBlur"];
    [filter setValue:[input imageByClampingToExtent] forKey:kCIInputImageKey];
    [filter setValue:@(radius) forKey:kCIInputRadiusKey];
    CIImage *output = [filter.outputImage imageByCroppingToRect:extent];
    if (output == nil) return image;
    CGImageRef blurred = [YTKACEBackdropContext() createCGImage:output fromRect:extent];
    if (blurred == NULL) return image;
    UIImage *result = [UIImage imageWithCGImage:blurred
                                          scale:image.scale
                                    orientation:UIImageOrientationUp];
    CGImageRelease(blurred);
    return result;
}

// Waits for the blur slider to settle before rendering.
static void YTKACEReloadBackdropImage(void) {
    NSUInteger generation = ++YTKACEBackdropGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != YTKACEBackdropGeneration) return;
        double blur = [YTKACEPreferenceObject(YTKACEBackgroundBlurKey) doubleValue];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            UIImage *image = YTKACERenderBackdropImage(blur);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != YTKACEBackdropGeneration) return;
                YTKACEBackdropImage = image;
                YTKACEApplyBackdrops();
            });
        });
    });
}

// Upright and at most 2400 pixels a side.
static UIImage *YTKACEPreparedBackgroundImage(UIImage *image) {
    CGFloat width = image.size.width * image.scale;
    CGFloat height = image.size.height * image.scale;
    if (width < 1.0 || height < 1.0) return nil;
    CGFloat factor = MIN(1.0, 2400.0 / MAX(width, height));
    CGSize target = CGSizeMake(floor(width * factor), floor(height * factor));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    return [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0.0, 0.0, target.width, target.height)];
    }];
}

static BOOL YTKACEStoreBackgroundImage(UIImage *image) {
    UIImage *upright = YTKACEPreparedBackgroundImage(image);
    NSData *data = upright != nil ? UIImageJPEGRepresentation(upright, 0.9) : nil;
    if (data == nil) return NO;
    NSURL *URL = YTKACEBackgroundImageURL();
    [NSFileManager.defaultManager createDirectoryAtURL:URL.URLByDeletingLastPathComponent
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];
    return [data writeToURL:URL options:NSDataWritingAtomic error:nil];
}

#pragma mark - Choosing

// What was picked waits here while it's framed; emptied for every pick.
static NSURL *YTKACEBackgroundWorkFolder(void) {
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"YTKACEBackground"]
                      isDirectory:YES];
}

static void YTKACEResetBackgroundWorkFolder(void) {
    NSURL *folder = YTKACEBackgroundWorkFolder();
    [NSFileManager.defaultManager removeItemAtURL:folder error:nil];
    [NSFileManager.defaultManager createDirectoryAtURL:folder
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];
}

// The picker's file is gone once its handler returns.
static NSURL *YTKACEKeepPickedFile(NSURL *URL, NSString *name) {
    if (URL == nil) return nil;
    NSURL *copy = [YTKACEBackgroundWorkFolder() URLByAppendingPathComponent:name];
    [NSFileManager.defaultManager removeItemAtURL:copy error:nil];
    return [NSFileManager.defaultManager copyItemAtURL:URL toURL:copy error:nil] ? copy : nil;
}

static UIView *YTKACEBackgroundBusyView;

static void YTKACESetBackgroundBusy(UIViewController *controller, BOOL busy) {
    [YTKACEBackgroundBusyView removeFromSuperview];
    YTKACEBackgroundBusyView = nil;
    UIView *host = controller.view.window ?: controller.view;
    if (busy && host != nil) {
        YTKACEBackgroundBusyView = YTKACEBackgroundShowBusy(host, YTKACELocalized(@"Loading…"));
    }
}

// The picker, or an alert, may still be on its way out.
static void YTKACEWhenPresentable(UIViewController *controller, NSUInteger attempt, dispatch_block_t block) {
    if (controller.presentedViewController != nil && attempt < 40) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YTKACEWhenPresentable(controller, attempt + 1, block);
        });
        return;
    }
    block();
}

static void YTKACEUseChosenBackground(CGRect crop, BOOL moving) {
    YTKACESetPreferenceObject(YTKACEBackgroundClipStartKey, nil);
    YTKACESetPreferenceObject(YTKACEBackgroundClipEndKey, nil);
    YTKACESetPreferenceObject(YTKACEBackgroundCropKey, NSStringFromCGRect(crop));
    YTKACESetPreference(YTKACEBackgroundMovingKey, moving);
    YTKACESetPreference(YTKACEBackgroundImageKey, YES);
    YTKACEBackdropCrop = crop;
    YTKACEReloadBackdropImage();
    YTKACEScheduleBackdropVideoReload();
}

static void YTKACEFramePickedImage(UIImage *image,
                                   UIViewController *controller,
                                   void (^completion)(BOOL needsRestart)) {
    YTKACEBackgroundEditorController *editor =
        [[YTKACEBackgroundEditorController alloc] initWithImage:image crop:CGRectZero];
    editor.done = ^(YTKACEBackgroundEditorController *framer, CGRect crop,
                    NSTimeInterval start, NSTimeInterval end) {
        (void)start;
        (void)end;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            BOOL stored = YTKACEStoreBackgroundImage(image);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!stored) {
                    YTKACEShowNotice(YTKACELocalized(@"Couldn't save the background."));
                    [framer finish:NO];
                    return;
                }
                [NSFileManager.defaultManager removeItemAtURL:YTKACEBackgroundVideoURL() error:nil];
                YTKACEUseChosenBackground(crop, NO);
                [framer finish:YES];
                YTKACEShowNotice(YTKACELocalized(@"Background image set."));
                if (completion != nil) completion(!YTKACEBackdropLaunchEnabled);
            });
        });
    };
    YTKACEWhenPresentable(controller, 0, ^{
        [editor presentFromViewController:controller];
    });
}

// The chosen seconds are saved as their own movie, without sound, and its
// first frame as the picture shown until it plays.
static void YTKACEFramePickedVideo(NSURL *movie,
                                   UIViewController *controller,
                                   void (^completion)(BOOL needsRestart)) {
    if (YTKACEBackgroundVideoDuration(movie) <= 0.0) {
        YTKACEShowNotice(YTKACELocalized(@"Couldn't load that video."));
        return;
    }
    YTKACEBackgroundEditorController *editor =
        [[YTKACEBackgroundEditorController alloc] initWithVideo:movie crop:CGRectZero start:0.0 end:0.0];
    editor.done = ^(YTKACEBackgroundEditorController *framer, CGRect crop,
                    NSTimeInterval start, NSTimeInterval end) {
        NSURL *clip = [YTKACEBackgroundWorkFolder() URLByAppendingPathComponent:@"Clip.mov"];
        YTKACEBackgroundExportClip(movie, start, end, clip, ^(BOOL saved) {
            if (!saved) {
                YTKACEShowNotice(YTKACELocalized(@"Couldn't save the background."));
                [framer finish:NO];
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                UIImage *poster = YTKACEBackgroundVideoFrame(clip, 0.0);
                BOOL moved = NO;
                if (poster != nil && YTKACEStoreBackgroundImage(poster)) {
                    NSURL *target = YTKACEBackgroundVideoURL();
                    [NSFileManager.defaultManager removeItemAtURL:target error:nil];
                    moved = [NSFileManager.defaultManager moveItemAtURL:clip toURL:target error:nil];
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!moved) {
                        YTKACEShowNotice(YTKACELocalized(@"Couldn't save the background."));
                        [framer finish:NO];
                        return;
                    }
                    YTKACEUseChosenBackground(crop, YES);
                    [framer finish:YES];
                    YTKACEShowNotice(YTKACELocalized(@"Background image set."));
                    if (completion != nil) completion(!YTKACEBackdropLaunchEnabled);
                });
            });
        });
    };
    YTKACEWhenPresentable(controller, 0, ^{
        [editor presentFromViewController:controller];
    });
}

static void YTKACELoadPickedStill(NSItemProvider *provider,
                                  UIViewController *controller,
                                  void (^completion)(BOOL needsRestart)) {
    if (![provider canLoadObjectOfClass:UIImage.class]) {
        YTKACEShowNotice(YTKACELocalized(@"Couldn't load that image."));
        return;
    }
    YTKACESetBackgroundBusy(controller, YES);
    [provider loadObjectOfClass:UIImage.class
              completionHandler:^(id<NSItemProviderReading> object,
                                  __unused NSError *error) {
        UIImage *image = [(id)object isKindOfClass:UIImage.class]
            ? YTKACEPreparedBackgroundImage((UIImage *)object) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACESetBackgroundBusy(controller, NO);
            if (image == nil) {
                YTKACEShowNotice(YTKACELocalized(@"Couldn't load that image."));
                return;
            }
            YTKACEFramePickedImage(image, controller, completion);
        });
    }];
}

static void YTKACELoadPickedMovie(NSItemProvider *provider,
                                  UIViewController *controller,
                                  void (^completion)(BOOL needsRestart)) {
    YTKACESetBackgroundBusy(controller, YES);
    [provider loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier
                                    completionHandler:^(NSURL *URL, __unused NSError *error) {
        NSString *extension = URL.pathExtension.length != 0 ? URL.pathExtension : @"mov";
        NSURL *movie = YTKACEKeepPickedFile(URL, [@"Picked" stringByAppendingPathExtension:extension]);
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACESetBackgroundBusy(controller, NO);
            if (movie == nil) {
                YTKACEShowNotice(YTKACELocalized(@"Couldn't load that video."));
                return;
            }
            YTKACEFramePickedVideo(movie, controller, completion);
        });
    }];
}

// A GIF plays as a movie made from its frames; one that doesn't move is a
// picture.
static void YTKACELoadPickedGIF(NSItemProvider *provider,
                                UIViewController *controller,
                                void (^completion)(BOOL needsRestart)) {
    YTKACESetBackgroundBusy(controller, YES);
    [provider loadFileRepresentationForTypeIdentifier:UTTypeGIF.identifier
                                    completionHandler:^(NSURL *URL, __unused NSError *error) {
        NSURL *gif = YTKACEKeepPickedFile(URL, @"Picked.gif");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gif == nil) {
                YTKACESetBackgroundBusy(controller, NO);
                YTKACEShowNotice(YTKACELocalized(@"Couldn't load that image."));
                return;
            }
            NSURL *movie = [YTKACEBackgroundWorkFolder() URLByAppendingPathComponent:@"Picked.mp4"];
            YTKACEBackgroundMovieFromGIF(gif, movie, ^(NSUInteger frames) {
                YTKACESetBackgroundBusy(controller, NO);
                if (frames >= 2) {
                    YTKACEFramePickedVideo(movie, controller, completion);
                } else {
                    YTKACELoadPickedStill(provider, controller, completion);
                }
            });
        });
    }];
}

static NSString *const YTKACELivePhotoBundleType = @"com.apple.live-photo-bundle";

static NSURL *YTKACEMovieInLivePhotoBundle(NSURL *bundle) {
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:bundle
                                                          includingPropertiesForKeys:nil
                                                                             options:0
                                                                               error:nil];
    for (NSURL *item in items) {
        NSString *extension = item.pathExtension.lowercaseString;
        if ([extension isEqualToString:@"mov"] || [extension isEqualToString:@"mp4"]) {
            return YTKACEKeepPickedFile(item, [@"Live" stringByAppendingPathExtension:extension]);
        }
    }
    return nil;
}

// A Live Photo's movie comes inside its bundle, or else is read from the
// Live Photo itself.
static void YTKACELoadLivePhotoMovie(NSItemProvider *provider,
                                     UIViewController *controller,
                                     void (^completion)(BOOL needsRestart)) {
    YTKACESetBackgroundBusy(controller, YES);
    void (^finish)(NSURL *) = ^(NSURL *movie) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACESetBackgroundBusy(controller, NO);
            if (movie == nil) {
                YTKACEShowNotice(YTKACELocalized(@"Couldn't load that video."));
                return;
            }
            YTKACEFramePickedVideo(movie, controller, completion);
        });
    };
    void (^fromLivePhoto)(void) = ^{
        if (![provider canLoadObjectOfClass:PHLivePhoto.class]) {
            finish(nil);
            return;
        }
        [provider loadObjectOfClass:PHLivePhoto.class
                  completionHandler:^(id<NSItemProviderReading> object, __unused NSError *error) {
            PHLivePhoto *live = [(id)object isKindOfClass:PHLivePhoto.class] ? (PHLivePhoto *)object : nil;
            NSArray<PHAssetResource *> *resources =
                live != nil ? [PHAssetResource assetResourcesForLivePhoto:live] : nil;
            PHAssetResource *pair = nil;
            for (PHAssetResource *resource in resources) {
                if (resource.type == PHAssetResourceTypePairedVideo) {
                    pair = resource;
                    break;
                }
            }
            if (pair == nil) {
                finish(nil);
                return;
            }
            NSURL *movie = [YTKACEBackgroundWorkFolder() URLByAppendingPathComponent:@"Live.mov"];
            [NSFileManager.defaultManager removeItemAtURL:movie error:nil];
            [PHAssetResourceManager.defaultManager writeDataForAssetResource:pair
                                                                      toFile:movie
                                                                     options:nil
                                                           completionHandler:^(NSError *failure) {
                finish(failure == nil ? movie : nil);
            }];
        }];
    };
    if (![provider hasItemConformingToTypeIdentifier:YTKACELivePhotoBundleType]) {
        fromLivePhoto();
        return;
    }
    [provider loadFileRepresentationForTypeIdentifier:YTKACELivePhotoBundleType
                                    completionHandler:^(NSURL *URL, __unused NSError *error) {
        NSURL *movie = URL != nil ? YTKACEMovieInLivePhotoBundle(URL) : nil;
        if (movie != nil) {
            finish(movie);
        } else {
            fromLivePhoto();
        }
    }];
}

// Most photos taken on an iPhone are Live Photos, so moving is asked.
static void YTKACEAskAboutLivePhoto(NSItemProvider *provider,
                                    UIViewController *controller,
                                    void (^completion)(BOOL needsRestart)) {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:YTKACELocalized(@"Live Photo")
                                            message:YTKACELocalized(@"Use it as a moving background, or as a still picture?")
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Moving")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        YTKACELoadLivePhotoMovie(provider, controller, completion);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Still Picture")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        YTKACELoadPickedStill(provider, controller, completion);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    YTKACEWhenPresentable(controller, 0, ^{
        [controller presentViewController:alert animated:YES completion:nil];
    });
}

static void YTKACELoadPickedBackground(NSItemProvider *provider,
                                       UIViewController *controller,
                                       void (^completion)(BOOL needsRestart)) {
    YTKACEResetBackgroundWorkFolder();
    if ([provider hasItemConformingToTypeIdentifier:YTKACELivePhotoBundleType] ||
        [provider canLoadObjectOfClass:PHLivePhoto.class]) {
        YTKACEAskAboutLivePhoto(provider, controller, completion);
    } else if ([provider hasItemConformingToTypeIdentifier:UTTypeGIF.identifier]) {
        YTKACELoadPickedGIF(provider, controller, completion);
    } else if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
        YTKACELoadPickedMovie(provider, controller, completion);
    } else {
        YTKACELoadPickedStill(provider, controller, completion);
    }
}

@interface YTKACEBackgroundPickerDelegate : NSObject <PHPickerViewControllerDelegate>
@property(nonatomic, weak) UIViewController *controller;
@property(nonatomic, copy) void (^completion)(BOOL needsRestart);
@end

static YTKACEBackgroundPickerDelegate *YTKACEBackgroundPicker;

@implementation YTKACEBackgroundPickerDelegate

- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    UIViewController *controller = self.controller;
    void (^completion)(BOOL) = self.completion;
    YTKACEBackgroundPicker = nil;
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (provider == nil || controller == nil) return;
    YTKACELoadPickedBackground(provider, controller, completion);
}

@end

void YTKACEPickBackgroundImage(UIViewController *controller,
                               void (^completion)(BOOL needsRestart)) {
    PHPickerConfiguration *configuration = [PHPickerConfiguration new];
    configuration.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[
        [PHPickerFilter imagesFilter], [PHPickerFilter livePhotosFilter], [PHPickerFilter videosFilter]
    ]];
    configuration.selectionLimit = 1;
    // GIFs stay GIFs instead of turning into still JPEGs.
    configuration.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    PHPickerViewController *picker =
        [[PHPickerViewController alloc] initWithConfiguration:configuration];
    YTKACEBackgroundPicker = [YTKACEBackgroundPickerDelegate new];
    YTKACEBackgroundPicker.controller = controller;
    YTKACEBackgroundPicker.completion = completion;
    picker.delegate = YTKACEBackgroundPicker;
    [controller presentViewController:picker animated:YES completion:nil];
}

void YTKACEAdjustBackground(UIViewController *controller) {
    if (!YTKACEBackgroundImageStored()) {
        YTKACEShowNotice(YTKACELocalized(@"No background image."));
        return;
    }
    CGRect crop = YTKACEStoredBackgroundCrop();
    YTKACEBackgroundEditorController *editor = nil;
    if (YTKACEBackgroundVideoStored()) {
        NSURL *video = YTKACEBackgroundVideoURL();
        editor = [[YTKACEBackgroundEditorController alloc]
            initWithVideo:video
                     crop:crop
                    start:[YTKACEPreferenceObject(YTKACEBackgroundClipStartKey) doubleValue]
                      end:[YTKACEPreferenceObject(YTKACEBackgroundClipEndKey) doubleValue]];
        editor.done = ^(YTKACEBackgroundEditorController *framer, CGRect chosen,
                        NSTimeInterval start, NSTimeInterval end) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                // The picture shown before the movie plays is where it starts.
                UIImage *poster = YTKACEBackgroundVideoFrame(video, start);
                if (poster != nil) YTKACEStoreBackgroundImage(poster);
                NSTimeInterval duration = YTKACEBackgroundVideoDuration(video);
                dispatch_async(dispatch_get_main_queue(), ^{
                    BOOL whole = start <= 0.05 && end >= duration - 0.05;
                    YTKACESetPreferenceObject(YTKACEBackgroundClipStartKey, whole ? nil : @(start));
                    YTKACESetPreferenceObject(YTKACEBackgroundClipEndKey, whole ? nil : @(end));
                    YTKACESetPreferenceObject(YTKACEBackgroundCropKey, NSStringFromCGRect(chosen));
                    YTKACEBackdropCrop = chosen;
                    YTKACEReloadBackdropImage();
                    YTKACEScheduleBackdropVideoReload();
                    [framer finish:YES];
                    YTKACEShowNotice(YTKACELocalized(@"Background adjusted."));
                });
            });
        };
    } else {
        UIImage *image = [UIImage imageWithContentsOfFile:YTKACEBackgroundImageURL().path];
        if (image == nil) {
            YTKACEShowNotice(YTKACELocalized(@"Couldn't load that image."));
            return;
        }
        editor = [[YTKACEBackgroundEditorController alloc] initWithImage:image crop:crop];
        editor.done = ^(YTKACEBackgroundEditorController *framer, CGRect chosen,
                        NSTimeInterval start, NSTimeInterval end) {
            (void)start;
            (void)end;
            YTKACESetPreferenceObject(YTKACEBackgroundCropKey, NSStringFromCGRect(chosen));
            YTKACEBackdropCrop = chosen;
            YTKACEApplyBackdrops();
            [framer finish:YES];
            YTKACEShowNotice(YTKACELocalized(@"Background adjusted."));
        };
    }
    [editor presentFromViewController:controller];
}

BOOL YTKACERemoveBackgroundImage(void) {
    if (!YTKACEBackgroundImageStored()) {
        YTKACEShowNotice(YTKACELocalized(@"No background image."));
        return NO;
    }
    [NSFileManager.defaultManager removeItemAtURL:YTKACEBackgroundImageURL() error:nil];
    [NSFileManager.defaultManager removeItemAtURL:YTKACEBackgroundVideoURL() error:nil];
    YTKACESetPreference(YTKACEBackgroundImageKey, NO);
    YTKACESetPreference(YTKACEBackgroundMovingKey, NO);
    YTKACESetPreferenceObject(YTKACEBackgroundCropKey, nil);
    YTKACESetPreferenceObject(YTKACEBackgroundClipStartKey, nil);
    YTKACESetPreferenceObject(YTKACEBackgroundClipEndKey, nil);
    YTKACEBackdropGeneration++;
    YTKACEBackdropImage = nil;
    YTKACEBackdropCrop = CGRectZero;
    YTKACEStopBackdropVideo();
    YTKACEApplyBackdrops();
    YTKACEShowNotice(YTKACELocalized(@"Background image removed."));
    return YTKACEBackdropLaunchEnabled;
}

static void YTKACEAppViewDidLayout(UIViewController *receiver, SEL selector) {
    if (OriginalAppViewDidLayout != NULL) {
        ((void (*)(id, SEL))OriginalAppViewDidLayout)(receiver, selector);
    }
    if (!YTKACEBackdropLaunchEnabled || !receiver.isViewLoaded) return;
    UIView *host = receiver.view;
    YTKACEBackdropView *backdrop = objc_getAssociatedObject(host, YTKACERootBackdropAssociation);
    if (backdrop == nil) {
        backdrop = [[YTKACEBackdropView alloc] initWithFrame:host.bounds];
        objc_setAssociatedObject(host, YTKACERootBackdropAssociation, backdrop,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (backdrop.superview != host) {
        [host insertSubview:backdrop atIndex:0];
    } else if (host.subviews.firstObject != backdrop) {
        [host sendSubviewToBack:backdrop];
    }
    if (!CGRectEqualToRect(backdrop.frame, host.bounds)) backdrop.frame = host.bounds;
}

static BOOL YTKACEClassFromApp(Class cls) {
    NSString *name = NSStringFromClass(cls);
    NSNumber *cached = YTKACEAppClassCache[name];
    if (cached != nil) return cached.boolValue;
    const char *image = class_getImageName(cls);
    NSString *path = image != NULL ? @(image) : @"";
    NSString *marker = [NSBundle.mainBundle.bundlePath.lastPathComponent
        stringByAppendingString:@"/"];
    BOOL fromApp = marker.length > 1 && [path containsString:marker];
    YTKACEAppClassCache[name] = @(fromApp);
    return fromApp;
}

// Page sized lists (feeds, the watch page list, comment sheets) get their own
// copy of the picture so they stay solid while sliding over other pages.
static void YTKACECollectionLayout(UICollectionView *receiver, SEL selector) {
    if (OriginalCollectionLayout != NULL) {
        ((void (*)(id, SEL))OriginalCollectionLayout)(receiver, selector);
    }
    if (!YTKACEBackdropLaunchEnabled) return;
    if (receiver.backgroundView != nil) return;
    UIWindow *window = receiver.window;
    if (window == nil) return;
    CGSize size = receiver.bounds.size;
    CGSize screen = window.bounds.size;
    if (size.width < screen.width * 0.9 || size.height < screen.height * 0.35) return;
    if (objc_getAssociatedObject(receiver, YTKACEBackdropSkipAssociation) != nil) return;
    if (!YTKACEClassFromApp(receiver.class) || YTKACEViewIsInsidePlayerOverlay(receiver)) {
        objc_setAssociatedObject(receiver, YTKACEBackdropSkipAssociation, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    receiver.backgroundView = [[YTKACEBackdropView alloc] initWithFrame:receiver.bounds];
}

// Palette colors OLED doesn't already hook; the rest reach
// YTKACEBackgroundImageColor through its hook.
static UIColor *YTKACESurfacePaletteColor(id receiver, SEL selector) {
    IMP original = NULL;
    [YTKACESurfaceOriginals[NSStringFromSelector(selector)] getValue:&original];
    UIColor *base = original != NULL ? ((UIColor *(*)(id, SEL))original)(receiver, selector) : nil;
    return YTKACESurfaceColor(selector) ?: base;
}

static void YTKACEInstallSurfaceColorHooks(void) {
    YTKACESurfaceColorsOn = YTKACEFeatureEnabled(YTKACESurfaceColorsKey);
    if (!YTKACESurfaceColorsOn) return;
    YTKACEButtonOutlineOn = YTKACEFeatureEnabled(@"YTKACE.Preference.Appearance.ButtonOutline");
    YTKACEButtonOutline = YTKACEChosenColor(@"YTKACE.Preference.Appearance.ButtonOutlineColor",
        @"YTKACE.Preference.Appearance.ButtonOutlineOpacity", UIColor.whiteColor);
    YTKACEButtonFrostOn = YTKACEFeatureEnabled(@"YTKACE.Preference.Appearance.ButtonFrost");
    double strength = [YTKACEPreferenceObject(@"YTKACE.Preference.Appearance.ButtonFrostStrength") doubleValue];
    YTKACEButtonFrostRadius = (CGFloat)(MAX(10.0, MIN(100.0, strength)) / 100.0 * 30.0);
    if (YTKACEButtonOutlineOn || YTKACEButtonFrostOn) {
        YTKACEInstallInstanceHook(@"CALayer", @"setBackgroundColor:",
                                  (IMP)YTKACELayerSetBackgroundColor, &OriginalLayerSetBackgroundColor);
    }
    YTKACESurfaceOriginals = [NSMutableDictionary dictionary];
    for (NSString *selector in @[@"tonalBackground", @"tonalBackgroundInverse",
                                 @"badgeChipBackground", @"surfaceContainer"]) {
        IMP original = NULL;
        if (YTKACEInstallInstanceHook(@"YTCommonColorPalette", selector,
                                      (IMP)YTKACESurfacePaletteColor, &original) && original != NULL) {
            YTKACESurfaceOriginals[selector] = [NSValue value:&original withObjCType:@encode(IMP)];
        }
    }
}

void YTKACEInstallBackgroundImageHooks(void) {
    YTKACEInstallSurfaceColorHooks();
    YTKACEBackdrops = [NSHashTable weakObjectsHashTable];
    YTKACEAppClassCache = [NSMutableDictionary dictionary];
    YTKACEBackdropLaunchEnabled = YTKACEFeatureEnabled(YTKACEBackgroundImageKey) &&
        YTKACEBackgroundImageStored();
    double backing = [YTKACEPreferenceObject(YTKACEBackgroundBackingKey) doubleValue];
    YTKACEBackdropBacking = (CGFloat)MAX(0.0, MIN(90.0, backing)) / 100.0;
    YTKACEBackdropCrop = YTKACEStoredBackgroundCrop();
    YTKACEBackdropBlur = [YTKACEPreferenceObject(YTKACEBackgroundBlurKey) doubleValue];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:YTKACEPreferencesDidChangeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        NSString *key = note.userInfo[@"key"];
        if ([key isEqualToString:YTKACEBackgroundFadeKey]) {
            YTKACEApplyBackdrops();
        } else if ([key isEqualToString:YTKACEBackgroundBlurKey]) {
            YTKACEBackdropBlur = [YTKACEPreferenceObject(YTKACEBackgroundBlurKey) doubleValue];
            YTKACEReloadBackdropImage();
        } else if ([key isEqualToString:YTKACEBackgroundCropKey]) {
            YTKACEBackdropCrop = YTKACEStoredBackgroundCrop();
            YTKACEApplyBackdrops();
        } else if ([key isEqualToString:YTKACEBackgroundAnimateKey] ||
                   [key isEqualToString:YTKACEBackgroundMovingKey] ||
                   [key isEqualToString:YTKACEBackgroundClipStartKey] ||
                   [key isEqualToString:YTKACEBackgroundClipEndKey]) {
            YTKACEScheduleBackdropVideoReload();
        } else if ([key isEqualToString:YTKACEBackgroundPauseWatchingKey]) {
            YTKACEUpdateBackdropPlayback();
        }
    }];
    if (!YTKACEBackdropLaunchEnabled) return;
    [center addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        (void)note;
        YTKACEBackdropAppActive = YES;
        YTKACEUpdateBackdropPlayback();
    }];
    [center addObserverForName:UIApplicationWillResignActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        (void)note;
        YTKACEBackdropAppActive = NO;
        YTKACEUpdateBackdropPlayback();
    }];
    [center addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        (void)note;
        YTKACEUpdateBackdropPlayback();
    }];
    YTKACEReloadBackdropImage();
    YTKACEScheduleBackdropVideoReload();
    YTKACEInstallInstanceHook(@"YTAppViewController",
                              @"viewDidLayoutSubviews",
                              (IMP)YTKACEAppViewDidLayout,
                              &OriginalAppViewDidLayout);
    YTKACEInstallInstanceHook(@"UICollectionView",
                              @"layoutSubviews",
                              (IMP)YTKACECollectionLayout,
                              &OriginalCollectionLayout);
}

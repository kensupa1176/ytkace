#import "BackgroundImage.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"

#import <CoreImage/CoreImage.h>
#import <PhotosUI/PhotosUI.h>
#import <objc/message.h>
#import <objc/runtime.h>

NSString * const YTKACEBackgroundImageKey = @"YTKACE.Preference.Appearance.BackgroundImage";
NSString * const YTKACEBackgroundFadeKey = @"YTKACE.Preference.Appearance.BackgroundImageFade";
NSString * const YTKACEBackgroundBlurKey = @"YTKACE.Preference.Appearance.BackgroundImageBlur";
NSString * const YTKACEBackgroundBackingKey = @"YTKACE.Preference.Appearance.BackgroundImageBacking";

static const void *YTKACERootBackdropAssociation = &YTKACERootBackdropAssociation;
static const void *YTKACEBackdropSkipAssociation = &YTKACEBackdropSkipAssociation;

static IMP OriginalAppViewDidLayout;
static IMP OriginalCollectionLayout;

// On/off is read once at launch: the palette colors YouTube already handed
// out can't be taken back, so switching needs a restart.
static BOOL YTKACEBackdropLaunchEnabled;
static CGFloat YTKACEBackdropBacking;
static UIImage *YTKACEBackdropImage;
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
@property(nonatomic, strong) UIView *fadeView;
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
        _fadeView = [UIView new];
        [self addSubview:_fadeView];
        [self apply];
        [YTKACEBackdrops addObject:self];
    }
    return self;
}

- (void)apply {
    self.imageView.image = YTKACEBackdropImage;
    self.fadeView.backgroundColor = YTKACEBackdropFadeColor();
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
    self.imageView.frame = frame;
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

static BOOL YTKACEStoreBackgroundImage(UIImage *image) {
    CGFloat width = image.size.width * image.scale;
    CGFloat height = image.size.height * image.scale;
    if (width < 1.0 || height < 1.0) return NO;
    CGFloat factor = MIN(1.0, 2400.0 / MAX(width, height));
    CGSize target = CGSizeMake(floor(width * factor), floor(height * factor));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    UIImage *upright = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0.0, 0.0, target.width, target.height)];
    }];
    NSData *data = UIImageJPEGRepresentation(upright, 0.9);
    if (data == nil) return NO;
    NSURL *URL = YTKACEBackgroundImageURL();
    [NSFileManager.defaultManager createDirectoryAtURL:URL.URLByDeletingLastPathComponent
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];
    return [data writeToURL:URL options:NSDataWritingAtomic error:nil];
}

@interface YTKACEBackgroundPickerDelegate : NSObject <PHPickerViewControllerDelegate>
@property(nonatomic, copy) void (^completion)(BOOL needsRestart);
@end

static YTKACEBackgroundPickerDelegate *YTKACEBackgroundPicker;

@implementation YTKACEBackgroundPickerDelegate

- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    void (^completion)(BOOL) = self.completion;
    YTKACEBackgroundPicker = nil;
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (provider == nil) return;
    if (![provider canLoadObjectOfClass:UIImage.class]) {
        YTKACEShowNotice(YTKACELocalized(@"Couldn't load that image."));
        return;
    }
    [provider loadObjectOfClass:UIImage.class
              completionHandler:^(id<NSItemProviderReading> object,
                                  __unused NSError *error) {
        UIImage *image = [(id)object isKindOfClass:UIImage.class] ? (UIImage *)object : nil;
        BOOL stored = image != nil && YTKACEStoreBackgroundImage(image);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!stored) {
                YTKACEShowNotice(YTKACELocalized(@"Couldn't load that image."));
                return;
            }
            YTKACESetPreference(YTKACEBackgroundImageKey, YES);
            YTKACEReloadBackdropImage();
            YTKACEShowNotice(YTKACELocalized(@"Background image set."));
            if (completion != nil) completion(!YTKACEBackdropLaunchEnabled);
        });
    }];
}

@end

void YTKACEPickBackgroundImage(UIViewController *controller,
                               void (^completion)(BOOL needsRestart)) {
    PHPickerConfiguration *configuration = [PHPickerConfiguration new];
    configuration.filter = [PHPickerFilter imagesFilter];
    configuration.selectionLimit = 1;
    PHPickerViewController *picker =
        [[PHPickerViewController alloc] initWithConfiguration:configuration];
    YTKACEBackgroundPicker = [YTKACEBackgroundPickerDelegate new];
    YTKACEBackgroundPicker.completion = completion;
    picker.delegate = YTKACEBackgroundPicker;
    [controller presentViewController:picker animated:YES completion:nil];
}

BOOL YTKACERemoveBackgroundImage(void) {
    if (!YTKACEBackgroundImageStored()) {
        YTKACEShowNotice(YTKACELocalized(@"No background image."));
        return NO;
    }
    [NSFileManager.defaultManager removeItemAtURL:YTKACEBackgroundImageURL() error:nil];
    YTKACESetPreference(YTKACEBackgroundImageKey, NO);
    YTKACEBackdropGeneration++;
    YTKACEBackdropImage = nil;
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
    [NSNotificationCenter.defaultCenter
        addObserverForName:YTKACEPreferencesDidChangeNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        NSString *key = note.userInfo[@"key"];
        if ([key isEqualToString:YTKACEBackgroundFadeKey]) {
            YTKACEApplyBackdrops();
        } else if ([key isEqualToString:YTKACEBackgroundBlurKey]) {
            YTKACEReloadBackdropImage();
        }
    }];
    if (!YTKACEBackdropLaunchEnabled) return;
    YTKACEReloadBackdropImage();
    YTKACEInstallInstanceHook(@"YTAppViewController",
                              @"viewDidLayoutSubviews",
                              (IMP)YTKACEAppViewDidLayout,
                              &OriginalAppViewDidLayout);
    YTKACEInstallInstanceHook(@"UICollectionView",
                              @"layoutSubviews",
                              (IMP)YTKACECollectionLayout,
                              &OriginalCollectionLayout);
}

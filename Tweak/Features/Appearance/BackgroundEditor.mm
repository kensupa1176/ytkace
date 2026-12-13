#import "BackgroundEditor.h"
#import "../../Runtime/Localization.h"
#import "../Downloads/ClipRangePicker.h"

#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>

// A moving background loops at most a minute.
static const NSTimeInterval YTKACEBackgroundClipLimit = 60.0;
static void *YTKACEEditorItemStatusContext = &YTKACEEditorItemStatusContext;

@implementation YTKACEPlayerView

+ (Class)layerClass {
    return AVPlayerLayer.class;
}

- (AVPlayerLayer *)playerLayer {
    return (AVPlayerLayer *)self.layer;
}

- (AVPlayer *)player {
    return self.playerLayer.player;
}

- (void)setPlayer:(AVPlayer *)player {
    self.playerLayer.player = player;
}

@end

#pragma mark - Media

static CGRect YTKACEUnitCrop(CGRect crop) {
    if (!isfinite(crop.origin.x) || !isfinite(crop.origin.y) || !isfinite(crop.size.width) ||
        !isfinite(crop.size.height) || crop.size.width <= 0.001 || crop.size.height <= 0.001) {
        return CGRectMake(0.0, 0.0, 1.0, 1.0);
    }
    CGFloat width = MIN(crop.size.width, 1.0);
    CGFloat height = MIN(crop.size.height, 1.0);
    return CGRectMake(MIN(MAX(crop.origin.x, 0.0), 1.0 - width),
                      MIN(MAX(crop.origin.y, 0.0), 1.0 - height), width, height);
}

CGRect YTKACEBackgroundMediaFrame(CGRect screen, CGSize media, CGRect crop) {
    if (media.width < 1.0 || media.height < 1.0 || CGRectIsEmpty(screen)) return screen;
    crop = YTKACEUnitCrop(crop);
    CGFloat scale = MAX(CGRectGetWidth(screen) / (crop.size.width * media.width),
                        CGRectGetHeight(screen) / (crop.size.height * media.height));
    CGFloat width = media.width * scale;
    CGFloat height = media.height * scale;
    CGRect frame = CGRectMake(CGRectGetMidX(screen) - CGRectGetMidX(crop) * width,
                              CGRectGetMidY(screen) - CGRectGetMidY(crop) * height, width, height);
    // The part only has the screen's shape when it was chosen on this screen;
    // otherwise the centered fill could leave a gap at an edge.
    frame.origin.x = MAX(MIN(frame.origin.x, CGRectGetMinX(screen)), CGRectGetMaxX(screen) - width);
    frame.origin.y = MAX(MIN(frame.origin.y, CGRectGetMinY(screen)), CGRectGetMaxY(screen) - height);
    return frame;
}

static AVAssetTrack *YTKACEVideoTrack(AVAsset *asset) {
    return [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
}

CGSize YTKACEBackgroundVideoSize(NSURL *video) {
    AVAssetTrack *track = YTKACEVideoTrack([AVURLAsset URLAssetWithURL:video options:nil]);
    if (track == nil) return CGSizeZero;
    CGSize natural = track.naturalSize;
    CGRect turned = CGRectApplyAffineTransform(CGRectMake(0.0, 0.0, natural.width, natural.height),
                                               track.preferredTransform);
    return CGSizeMake(fabs(CGRectGetWidth(turned)), fabs(CGRectGetHeight(turned)));
}

NSTimeInterval YTKACEBackgroundVideoDuration(NSURL *video) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:video options:nil];
    if (YTKACEVideoTrack(asset) == nil) return 0.0;
    double seconds = CMTimeGetSeconds(asset.duration);
    return isfinite(seconds) && seconds > 0.0 ? seconds : 0.0;
}

UIImage *YTKACEBackgroundVideoFrame(NSURL *video, NSTimeInterval time) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:video options:nil];
    AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    generator.maximumSize = CGSizeMake(2400.0, 2400.0);
    generator.requestedTimeToleranceBefore = kCMTimeZero;
    generator.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(0.2, 600);
    CGImageRef frame = [generator copyCGImageAtTime:CMTimeMakeWithSeconds(MAX(time, 0.0), 600)
                                         actualTime:NULL
                                              error:NULL];
    if (frame == NULL) return nil;
    UIImage *image = [UIImage imageWithCGImage:frame];
    CGImageRelease(frame);
    return image;
}

// Only the picture: the sound would be decoded for nothing and could take
// over YouTube's audio.
static AVAsset *YTKACEPictureOnlyAsset(NSURL *video) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:video options:nil];
    AVAssetTrack *track = YTKACEVideoTrack(asset);
    if (track == nil) return asset;
    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *picture =
        [composition addMutableTrackWithMediaType:AVMediaTypeVideo
                                 preferredTrackID:kCMPersistentTrackID_Invalid];
    CMTimeRange range = track.timeRange;
    if (picture == nil || ![picture insertTimeRange:range ofTrack:track atTime:range.start error:nil]) {
        return asset;
    }
    picture.preferredTransform = track.preferredTransform;
    return composition;
}

static NSTimeInterval YTKACEGIFFrameDelay(CGImageSourceRef source, size_t index) {
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
    NSDictionary *gif = properties[(__bridge NSString *)kCGImagePropertyGIFDictionary];
    double delay = [gif[(__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime] doubleValue];
    if (delay <= 0.0) delay = [gif[(__bridge NSString *)kCGImagePropertyGIFDelayTime] doubleValue];
    // As browsers do, a frame with next to no delay is shown for a tenth.
    return delay < 0.011 ? 0.1 : delay;
}

static NSUInteger YTKACEWriteGIFMovie(NSURL *gif, NSURL *output) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)gif, NULL);
    if (source == NULL) return 0;
    size_t count = CGImageSourceGetCount(source);
    NSDictionary *first = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    double sourceWidth = [first[(__bridge NSString *)kCGImagePropertyPixelWidth] doubleValue];
    double sourceHeight = [first[(__bridge NSString *)kCGImagePropertyPixelHeight] doubleValue];
    if (count < 2 || sourceWidth < 2.0 || sourceHeight < 2.0) {
        CFRelease(source);
        return count == 1 ? 1 : 0;
    }
    double factor = MIN(1.0, 1280.0 / MAX(sourceWidth, sourceHeight));
    size_t width = (size_t)MAX(16.0, floor(sourceWidth * factor / 2.0) * 2.0);
    size_t height = (size_t)MAX(16.0, floor(sourceHeight * factor / 2.0) * 2.0);

    [NSFileManager.defaultManager removeItemAtURL:output error:nil];
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:output fileType:AVFileTypeMPEG4 error:nil];
    NSDictionary *settings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(width),
        AVVideoHeightKey: @(height),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(MAX(1500000.0, (double)(width * height) * 6.0)),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        },
    };
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                   outputSettings:settings];
    input.expectsMediaDataInRealTime = NO;
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        (__bridge NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
    };
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                                                         sourcePixelBufferAttributes:attributes];
    if (writer == nil || ![writer canAddInput:input]) {
        CFRelease(source);
        return 0;
    }
    [writer addInput:input];
    if (![writer startWriting]) {
        CFRelease(source);
        return 0;
    }
    [writer startSessionAtSourceTime:kCMTimeZero];

    // Ticks of 1/600 s, added up as whole ticks so long GIFs don't drift.
    int64_t ticks = 0;
    NSUInteger written = 0;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    for (size_t index = 0; index < count && ticks < 120 * 600; index++) {
        int64_t length = MAX((int64_t)llround(YTKACEGIFFrameDelay(source, index) * 600.0), (int64_t)1);
        CGImageRef frame = CGImageSourceCreateImageAtIndex(source, index, NULL);
        if (frame == NULL) {
            ticks += length;
            continue;
        }
        while (!input.readyForMoreMediaData && writer.status == AVAssetWriterStatusWriting) {
            [NSThread sleepForTimeInterval:0.002];
        }
        CVPixelBufferRef buffer = NULL;
        CVPixelBufferPoolRef pool = adaptor.pixelBufferPool;
        if (writer.status != AVAssetWriterStatusWriting || pool == NULL ||
            CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &buffer) != kCVReturnSuccess) {
            CGImageRelease(frame);
            break;
        }
        CVPixelBufferLockBaseAddress(buffer, 0);
        CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer), width, height, 8,
                                                     CVPixelBufferGetBytesPerRow(buffer), space,
                                                     kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        BOOL drawn = context != NULL;
        if (drawn) {
            // Transparent parts show black, as the background's dark side.
            CGContextSetRGBFillColor(context, 0.0, 0.0, 0.0, 1.0);
            CGContextFillRect(context, CGRectMake(0.0, 0.0, width, height));
            CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
            CGContextDrawImage(context, CGRectMake(0.0, 0.0, width, height), frame);
            CGContextRelease(context);
        }
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        BOOL appended = drawn && [adaptor appendPixelBuffer:buffer
                                       withPresentationTime:CMTimeMake(ticks, 600)];
        CVPixelBufferRelease(buffer);
        CGImageRelease(frame);
        if (!appended) break;
        written++;
        ticks += length;
    }
    CGColorSpaceRelease(space);
    CFRelease(source);
    if (written < 2) {
        [writer cancelWriting];
        return 0;
    }
    [input markAsFinished];
    // The last frame lasts its own delay too.
    [writer endSessionAtSourceTime:CMTimeMake(ticks, 600)];
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(finished);
    }];
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    return writer.status == AVAssetWriterStatusCompleted ? written : 0;
}

void YTKACEBackgroundMovieFromGIF(NSURL *gif, NSURL *output, void (^completion)(NSUInteger frames)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSUInteger frames = YTKACEWriteGIFMovie(gif, output);
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(frames);
        });
    });
}

void YTKACEBackgroundExportClip(NSURL *video,
                                NSTimeInterval start,
                                NSTimeInterval end,
                                NSURL *output,
                                void (^completion)(BOOL saved)) {
    void (^finish)(BOOL) = ^(BOOL saved) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(saved);
        });
    };
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:video
                                            options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *track = YTKACEVideoTrack(asset);
    CMTimeRange range = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(MAX(start, 0.0), 600),
                                                  CMTimeMakeWithSeconds(MAX(end, start), 600));
    if (track != nil) range = CMTimeRangeGetIntersection(range, track.timeRange);
    if (track == nil || CMTimeGetSeconds(range.duration) < 0.1) {
        finish(NO);
        return;
    }
    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *picture =
        [composition addMutableTrackWithMediaType:AVMediaTypeVideo
                                 preferredTrackID:kCMPersistentTrackID_Invalid];
    if (picture == nil || ![picture insertTimeRange:range ofTrack:track atTime:kCMTimeZero error:nil]) {
        finish(NO);
        return;
    }
    picture.preferredTransform = track.preferredTransform;
    // HEVC where the phone can write it, for half the size.
    NSArray<NSString *> *presets = [AVAssetExportSession exportPresetsCompatibleWithAsset:composition];
    NSString *preset = [presets containsObject:AVAssetExportPresetHEVC1920x1080]
        ? AVAssetExportPresetHEVC1920x1080 : AVAssetExportPreset1920x1080;
    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:composition presetName:preset];
    if (session == nil) {
        finish(NO);
        return;
    }
    [NSFileManager.defaultManager removeItemAtURL:output error:nil];
    session.outputURL = output;
    session.outputFileType = AVFileTypeQuickTimeMovie;
    [session exportAsynchronouslyWithCompletionHandler:^{
        finish(session.status == AVAssetExportSessionStatusCompleted);
    }];
}

UIView *YTKACEBackgroundShowBusy(UIView *host, NSString *text) {
    UIView *cover = [[UIView alloc] initWithFrame:host.bounds];
    cover.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    cover.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    UIView *box = [UIView new];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    box.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.94];
    box.layer.cornerRadius = 16.0;
    box.layer.cornerCurve = kCACornerCurveContinuous;
    UIActivityIndicatorView *spinner =
        [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spinner.color = UIColor.whiteColor;
    [spinner startAnimating];
    UILabel *label = [UILabel new];
    label.text = text;
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 2;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[spinner, label]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12.0;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:stack];
    [cover addSubview:box];
    [NSLayoutConstraint activateConstraints:@[
        [box.centerXAnchor constraintEqualToAnchor:cover.centerXAnchor],
        [box.centerYAnchor constraintEqualToAnchor:cover.centerYAnchor],
        [box.widthAnchor constraintGreaterThanOrEqualToConstant:140.0],
        [box.widthAnchor constraintLessThanOrEqualToAnchor:cover.widthAnchor constant:-64.0],
        [stack.topAnchor constraintEqualToAnchor:box.topAnchor constant:22.0],
        [stack.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-18.0],
        [stack.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:20.0],
        [stack.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-20.0],
    ]];
    [host addSubview:cover];
    return cover;
}

#pragma mark - Editor

// Touches anywhere on the stage move the picture, not just inside the frame.
@interface YTKACEBackgroundStage : UIView
@property(nonatomic, weak) UIView *target;
@end

@implementation YTKACEBackgroundStage

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self && self.target != nil ? self.target : hit;
}

@end

@interface YTKACEBackgroundEditorController () <UIScrollViewDelegate>
@property(nonatomic, strong) UIImage *image;
@property(nonatomic, strong) NSURL *video;
@property(nonatomic, assign) CGSize mediaSize;
@property(nonatomic, assign) CGRect initialCrop;
@property(nonatomic, assign) CGSize screenSize;
@property(nonatomic, assign) NSTimeInterval duration;
@property(nonatomic, assign) NSTimeInterval start;
@property(nonatomic, assign) NSTimeInterval end;
@property(nonatomic, assign) BOOL framed;
@property(nonatomic, strong) YTKACEBackgroundStage *stage;
@property(nonatomic, strong) UIScrollView *scrollView;
@property(nonatomic, strong) UIView *mediaView;
@property(nonatomic, strong) CAShapeLayer *dimLayer;
@property(nonatomic, strong) UIView *outline;
@property(nonatomic, strong) UILabel *hintLabel;
@property(nonatomic, strong) UIView *panel;
@property(nonatomic, strong) UIButton *playButton;
@property(nonatomic, strong) UILabel *rangeLabel;
@property(nonatomic, strong) UILabel *lengthLabel;
@property(nonatomic, strong) YTKACEClipTimeline *timeline;
@property(nonatomic, strong) UIButton *zoomButton;
@property(nonatomic, strong) UILabel *fineLabel;
@property(nonatomic, strong) AVPlayer *player;
@property(nonatomic, strong) AVPlayerItem *item;
@property(nonatomic, strong) id timeObserver;
@property(nonatomic, assign) BOOL ready;
@property(nonatomic, assign) BOOL playing;
@property(nonatomic, assign) BOOL seeking;
@property(nonatomic, assign) NSTimeInterval pendingSeek;
@property(nonatomic, strong) UIView *busyView;
@end

@implementation YTKACEBackgroundEditorController

- (instancetype)initWithImage:(UIImage *)image crop:(CGRect)crop {
    self = [super initWithNibName:nil bundle:nil];
    if (self == nil) return nil;
    _image = image;
    _mediaSize = CGSizeMake(image.size.width * image.scale, image.size.height * image.scale);
    _initialCrop = crop;
    _pendingSeek = -1.0;
    return self;
}

- (instancetype)initWithVideo:(NSURL *)video
                         crop:(CGRect)crop
                        start:(NSTimeInterval)start
                          end:(NSTimeInterval)end {
    self = [super initWithNibName:nil bundle:nil];
    if (self == nil) return nil;
    _video = video;
    _mediaSize = YTKACEBackgroundVideoSize(video);
    _duration = YTKACEBackgroundVideoDuration(video);
    _initialCrop = crop;
    _pendingSeek = -1.0;
    NSTimeInterval limit = MIN(_duration, YTKACEBackgroundClipLimit);
    if (!(end > start) || start < 0.0 || end > _duration + 0.05) {
        start = 0.0;
        end = limit;
    }
    _start = start;
    _end = MIN(MIN(end, _duration), start + YTKACEBackgroundClipLimit);
    return self;
}

- (void)dealloc {
    [_item removeObserver:self forKeyPath:@"status" context:YTKACEEditorItemStatusContext];
    if (_timeObserver != nil) [_player removeTimeObserver:_timeObserver];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_player pause];
}

- (void)presentFromViewController:(UIViewController *)presenter {
    UIWindow *window = presenter.view.window;
    self.screenSize = window != nil ? window.bounds.size : UIScreen.mainScreen.bounds.size;
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:self];
    navigation.modalPresentationStyle = UIModalPresentationFullScreen;
    navigation.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
    [appearance configureWithOpaqueBackground];
    appearance.backgroundColor = UIColor.blackColor;
    appearance.shadowColor = nil;
    navigation.navigationBar.standardAppearance = appearance;
    navigation.navigationBar.scrollEdgeAppearance = appearance;
    navigation.navigationBar.compactAppearance = appearance;
    navigation.navigationBar.tintColor = UIColor.systemYellowColor;
    [presenter presentViewController:navigation animated:YES completion:nil];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

static UILabel *YTKACEEditorLabel(UIFont *font, UIColor *color) {
    UILabel *label = [UILabel new];
    label.font = font;
    label.textColor = color;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    return label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.title = YTKACELocalized(@"Adjust Visible Area");
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self
                                                      action:@selector(cancelTapped)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(doneTapped)];

    self.stage = [YTKACEBackgroundStage new];
    self.stage.clipsToBounds = YES;
    [self.view addSubview:self.stage];
    self.scrollView = [UIScrollView new];
    self.scrollView.delegate = self;
    self.scrollView.clipsToBounds = NO;
    self.scrollView.showsHorizontalScrollIndicator = NO;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.scrollView.alwaysBounceHorizontal = YES;
    self.scrollView.alwaysBounceVertical = YES;
    self.scrollView.minimumZoomScale = 1.0;
    self.scrollView.maximumZoomScale = 6.0;
    self.scrollView.decelerationRate = UIScrollViewDecelerationRateFast;
    [self.stage addSubview:self.scrollView];
    self.stage.target = self.scrollView;
    if (self.image != nil) {
        UIImageView *imageView = [[UIImageView alloc] initWithImage:self.image];
        imageView.contentMode = UIViewContentModeScaleAspectFill;
        self.mediaView = imageView;
    } else {
        YTKACEPlayerView *playerView = [YTKACEPlayerView new];
        playerView.playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        self.mediaView = playerView;
    }
    [self.scrollView addSubview:self.mediaView];
    UITapGestureRecognizer *reset = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                            action:@selector(resetFrame)];
    reset.numberOfTapsRequired = 2;
    [self.scrollView addGestureRecognizer:reset];

    // Dims what's outside the frame; the frame has the screen's corners.
    UIView *dim = [UIView new];
    dim.userInteractionEnabled = NO;
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.dimLayer = [CAShapeLayer layer];
    self.dimLayer.fillRule = kCAFillRuleEvenOdd;
    self.dimLayer.fillColor = [UIColor colorWithWhite:0.0 alpha:0.62].CGColor;
    [dim.layer addSublayer:self.dimLayer];
    [self.stage addSubview:dim];
    self.outline = [UIView new];
    self.outline.userInteractionEnabled = NO;
    self.outline.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.9].CGColor;
    self.outline.layer.borderWidth = 1.5;
    self.outline.layer.cornerCurve = kCACornerCurveContinuous;
    [self.stage addSubview:self.outline];

    self.hintLabel = YTKACEEditorLabel([UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium],
                                       [UIColor colorWithWhite:1.0 alpha:0.62]);
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.numberOfLines = 2;
    self.hintLabel.text = YTKACELocalized(@"Drag to move, pinch to zoom. Double-tap to show all of it.");
    [self.view addSubview:self.hintLabel];

    if (self.video != nil) [self buildTrimmer];
}

- (void)buildTrimmer {
    self.panel = [UIView new];
    [self.view addSubview:self.panel];
    UIButtonConfiguration *play = [UIButtonConfiguration plainButtonConfiguration];
    play.baseForegroundColor = UIColor.whiteColor;
    play.preferredSymbolConfigurationForImage =
        [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightSemibold];
    self.playButton = [UIButton buttonWithConfiguration:play primaryAction:nil];
    [self.playButton addTarget:self action:@selector(playTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.panel addSubview:self.playButton];
    self.rangeLabel = YTKACEEditorLabel([UIFont monospacedDigitSystemFontOfSize:16.0 weight:UIFontWeightSemibold],
                                        UIColor.whiteColor);
    [self.panel addSubview:self.rangeLabel];
    self.lengthLabel = YTKACEEditorLabel([UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightMedium],
                                         [UIColor colorWithWhite:1.0 alpha:0.62]);
    self.lengthLabel.textAlignment = NSTextAlignmentRight;
    [self.panel addSubview:self.lengthLabel];

    self.timeline = [YTKACEClipTimeline new];
    self.timeline.tintColor = UIColor.systemYellowColor;
    self.timeline.duration = self.duration;
    self.timeline.start = self.start;
    self.timeline.end = self.end;
    self.timeline.activeHandle = 0;
    __weak YTKACEBackgroundEditorController *weakSelf = self;
    self.timeline.changed = ^(NSInteger handle, BOOL finished) {
        [weakSelf timelineChangedHandle:handle finished:finished];
    };
    self.timeline.windowChanged = ^{
        [weakSelf refreshLabels];
    };
    [self.panel addSubview:self.timeline];

    UIButtonConfiguration *zoom = [UIButtonConfiguration grayButtonConfiguration];
    zoom.buttonSize = UIButtonConfigurationSizeSmall;
    zoom.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    zoom.baseForegroundColor = UIColor.whiteColor;
    self.zoomButton = [UIButton buttonWithConfiguration:zoom primaryAction:nil];
    [self.zoomButton addTarget:self action:@selector(zoomTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.panel addSubview:self.zoomButton];
    self.fineLabel = YTKACEEditorLabel([UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold],
                                       [UIColor colorWithWhite:1.0 alpha:0.62]);
    self.fineLabel.textAlignment = NSTextAlignmentCenter;
    self.fineLabel.hidden = YES;
    [self.panel addSubview:self.fineLabel];

    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:YTKACEPictureOnlyAsset(self.video)];
    self.item = item;
    // Seeking waits until the item is ready; it starts playing then.
    [item addObserver:self
           forKeyPath:@"status"
              options:NSKeyValueObservingOptionInitial | NSKeyValueObservingOptionNew
              context:YTKACEEditorItemStatusContext];
    self.player = [AVPlayer playerWithPlayerItem:item];
    self.player.muted = YES;
    self.player.allowsExternalPlayback = NO;
    self.player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    ((YTKACEPlayerView *)self.mediaView).player = self.player;
    self.timeObserver = [self.player addPeriodicTimeObserverForInterval:CMTimeMake(1, 30)
                                                                  queue:dispatch_get_main_queue()
                                                             usingBlock:^(CMTime time) {
        [weakSelf playerReached:CMTimeGetSeconds(time)];
    }];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(playerEnded:)
                                               name:AVPlayerItemDidPlayToEndTimeNotification
                                             object:item];
    self.playing = YES;
    [self refreshLabels];
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context != YTKACEEditorItemStatusContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    __weak YTKACEBackgroundEditorController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        YTKACEBackgroundEditorController *editor = weakSelf;
        if (editor == nil || editor.ready || editor.item.status != AVPlayerItemStatusReadyToPlay) return;
        editor.ready = YES;
        [editor restart];
    });
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat left = safe.left + 16.0;
    CGFloat width = MAX(CGRectGetWidth(bounds) - left - safe.right - 16.0, 1.0);
    CGFloat bottom = CGRectGetMaxY(bounds) - MAX(safe.bottom, 12.0) - 4.0;
    if (self.panel != nil) {
        CGFloat panelHeight = 36.0 + 6.0 + 62.0 + 6.0 + 30.0;
        self.panel.frame = CGRectMake(left, bottom - panelHeight, width, panelHeight);
        bottom = CGRectGetMinY(self.panel.frame) - 6.0;
        [self layoutTrimmer];
    }
    self.hintLabel.frame = CGRectMake(left, bottom - 36.0, width, 36.0);
    CGFloat top = safe.top + 8.0;
    self.stage.frame = CGRectMake(0.0, top, CGRectGetWidth(bounds), MAX(CGRectGetMinY(self.hintLabel.frame) - top, 1.0));

    // The frame has the screen's shape, turned the way the editor is.
    CGSize screen = self.screenSize;
    if (screen.width < 1.0 || screen.height < 1.0) screen = UIScreen.mainScreen.bounds.size;
    if ((CGRectGetWidth(bounds) > CGRectGetHeight(bounds)) != (screen.width > screen.height)) {
        screen = CGSizeMake(screen.height, screen.width);
    }
    CGRect area = CGRectInset(self.stage.bounds, 28.0, 12.0);
    CGFloat scale = MIN(CGRectGetWidth(area) / screen.width, CGRectGetHeight(area) / screen.height);
    CGSize size = CGSizeMake(floor(screen.width * scale), floor(screen.height * scale));
    if (size.width < 1.0 || size.height < 1.0) return;
    CGRect frame = CGRectMake(round(CGRectGetMidX(area) - size.width * 0.5),
                              round(CGRectGetMidY(area) - size.height * 0.5), size.width, size.height);
    BOOL resized = !CGSizeEqualToSize(self.scrollView.bounds.size, size);
    CGRect keep = self.framed ? [self currentCrop] : self.initialCrop;
    self.scrollView.frame = frame;
    if (resized) [self showCrop:keep];
    self.framed = YES;

    // Phones without a home button have round screen corners.
    CGFloat radius = self.view.window.safeAreaInsets.bottom > 0.0 ? size.width * 0.11 : 0.0;
    self.dimLayer.frame = self.stage.bounds;
    UIBezierPath *path = [UIBezierPath bezierPathWithRect:self.stage.bounds];
    [path appendPath:[UIBezierPath bezierPathWithRoundedRect:frame cornerRadius:radius]];
    self.dimLayer.path = path.CGPath;
    self.outline.frame = CGRectInset(frame, -1.5, -1.5);
    self.outline.layer.cornerRadius = radius > 0.0 ? radius + 1.5 : 0.0;
}

- (void)layoutTrimmer {
    CGFloat width = CGRectGetWidth(self.panel.bounds);
    self.playButton.frame = CGRectMake(-8.0, 0.0, 44.0, 36.0);
    self.rangeLabel.frame = CGRectMake(40.0, 0.0, width * 0.55 - 40.0, 36.0);
    self.lengthLabel.frame = CGRectMake(width * 0.55, 0.0, width * 0.45, 36.0);
    self.timeline.frame = CGRectMake(0.0, 42.0, width, 62.0);
    self.zoomButton.frame = CGRectMake(0.0, 110.0, width, 30.0);
    [self.zoomButton sizeToFit];
    CGRect zoom = self.zoomButton.frame;
    self.zoomButton.frame = CGRectMake(round((width - CGRectGetWidth(zoom)) * 0.5), 110.0,
                                       CGRectGetWidth(zoom), 30.0);
    self.fineLabel.frame = CGRectMake(0.0, 110.0, width, 30.0);
}

#pragma mark Framing

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    (void)scrollView;
    return self.mediaView;
}

// At zoom 1 the media just covers the frame; the part is shown by zooming in
// on it and scrolling it into the frame.
- (void)showCrop:(CGRect)crop {
    CGSize frame = self.scrollView.bounds.size;
    CGSize media = self.mediaSize;
    if (frame.width < 1.0 || media.width < 1.0 || media.height < 1.0) return;
    self.scrollView.zoomScale = 1.0;
    CGFloat base = MAX(frame.width / media.width, frame.height / media.height);
    CGSize content = CGSizeMake(media.width * base, media.height * base);
    self.mediaView.frame = CGRectMake(0.0, 0.0, content.width, content.height);
    self.scrollView.contentSize = content;
    crop = YTKACEUnitCrop(crop);
    CGFloat zoom = MAX(frame.width / (crop.size.width * content.width),
                       frame.height / (crop.size.height * content.height));
    self.scrollView.zoomScale = MIN(MAX(zoom, 1.0), self.scrollView.maximumZoomScale);
    zoom = self.scrollView.zoomScale;
    CGPoint offset = CGPointMake(CGRectGetMidX(crop) * content.width * zoom - frame.width * 0.5,
                                 CGRectGetMidY(crop) * content.height * zoom - frame.height * 0.5);
    offset.x = MIN(MAX(offset.x, 0.0), MAX(content.width * zoom - frame.width, 0.0));
    offset.y = MIN(MAX(offset.y, 0.0), MAX(content.height * zoom - frame.height, 0.0));
    self.scrollView.contentOffset = offset;
}

- (CGRect)currentCrop {
    CGSize content = self.mediaView.bounds.size;
    CGSize frame = self.scrollView.bounds.size;
    CGFloat zoom = self.scrollView.zoomScale;
    if (content.width < 1.0 || content.height < 1.0 || zoom <= 0.0) return self.initialCrop;
    CGPoint offset = self.scrollView.contentOffset;
    return YTKACEUnitCrop(CGRectMake(offset.x / zoom / content.width, offset.y / zoom / content.height,
                                     frame.width / zoom / content.width, frame.height / zoom / content.height));
}

- (void)resetFrame {
    [UIView animateWithDuration:0.3 animations:^{
        [self showCrop:CGRectZero];
    }];
}

#pragma mark Trimming

- (void)refreshLabels {
    if (self.timeline == nil) return;
    self.rangeLabel.text = [NSString stringWithFormat:@"%@ – %@", YTKACEClipPreciseText(self.start),
                            YTKACEClipPreciseText(self.end)];
    self.lengthLabel.text = [NSString stringWithFormat:YTKACELocalized(@"Length %@ (up to %@)"),
                             YTKACEClipPreciseText(self.end - self.start),
                             YTKACEClipPreciseText(YTKACEBackgroundClipLimit)];
    UIButtonConfiguration *play = self.playButton.configuration;
    play.image = [UIImage systemImageNamed:self.playing ? @"pause.fill" : @"play.fill"];
    self.playButton.configuration = play;
    UIButtonConfiguration *zoom = self.zoomButton.configuration;
    zoom.title = [self.timeline zoomed] ? YTKACELocalized(@"Whole Video") : YTKACELocalized(@"Zoom In");
    self.zoomButton.configuration = zoom;
    BOOL holding = self.timeline.dragging == 0 || self.timeline.dragging == 1;
    self.zoomButton.hidden = holding || ![self.timeline canZoom];
    self.fineLabel.hidden = !holding;
    CGFloat scale = self.timeline.fineScale;
    if (scale >= 1.0) {
        self.fineLabel.text = YTKACELocalized(@"Move your finger up or down for finer steps");
        self.fineLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    } else {
        NSString *fraction = scale >= 0.5 ? @"1/2" : (scale >= 0.25 ? @"1/4" : @"1/10");
        self.fineLabel.text = [NSString stringWithFormat:YTKACELocalized(@"Finer ×%@"), fraction];
        self.fineLabel.textColor = UIColor.systemYellowColor;
    }
    [self.view setNeedsLayout];
}

// A minute at most: the end that wasn't moved follows the one that was.
- (void)timelineChangedHandle:(NSInteger)handle finished:(BOOL)finished {
    NSTimeInterval start = self.timeline.start;
    NSTimeInterval end = self.timeline.end;
    if (end - start > YTKACEBackgroundClipLimit + 0.001) {
        if (handle == 1) start = end - YTKACEBackgroundClipLimit;
        else end = start + YTKACEBackgroundClipLimit;
        self.timeline.start = start;
        self.timeline.end = end;
        [self.timeline setNeedsLayout];
    }
    self.start = start;
    self.end = end;
    [self refreshLabels];
    if (handle < 0) return;
    if (!finished) {
        [self.player pause];
        [self seekTo:handle == 1 ? end : start];
    } else {
        [self restart];
    }
}

- (void)zoomTapped {
    if ([self.timeline zoomed]) [self.timeline showWholeVideo];
    else [self.timeline zoomAroundHandle:self.timeline.activeHandle];
    [self refreshLabels];
}

- (void)playTapped {
    self.playing = !self.playing;
    [self refreshLabels];
    if (!self.playing) {
        [self.player pause];
        return;
    }
    NSTimeInterval now = CMTimeGetSeconds(self.player.currentTime);
    if (!isfinite(now) || now < self.start || now >= self.end - 0.05) [self restart];
    else [self.player play];
}

// While a handle is held the frame under it shows; seeks wait for the one
// before so the picture keeps up with the finger.
- (void)seekTo:(NSTimeInterval)time {
    self.pendingSeek = time;
    if (!self.seeking) [self seekPending];
}

- (void)seekPending {
    if (self.pendingSeek < 0.0 || !self.ready) return;
    NSTimeInterval time = self.pendingSeek;
    self.pendingSeek = -1.0;
    self.seeking = YES;
    __weak YTKACEBackgroundEditorController *weakSelf = self;
    [self.player seekToTime:CMTimeMakeWithSeconds(time, 600)
            toleranceBefore:kCMTimeZero
             toleranceAfter:kCMTimeZero
          completionHandler:^(BOOL done) {
        (void)done;
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.seeking = NO;
            [weakSelf seekPending];
        });
    }];
}

// Plays the range from its start, when playing.
- (void)restart {
    if (self.player == nil || !self.ready) return;
    self.pendingSeek = -1.0;
    self.seeking = YES;
    __weak YTKACEBackgroundEditorController *weakSelf = self;
    [self.player seekToTime:CMTimeMakeWithSeconds(self.start, 600)
            toleranceBefore:kCMTimeZero
             toleranceAfter:kCMTimeZero
          completionHandler:^(BOOL done) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEBackgroundEditorController *editor = weakSelf;
            if (editor == nil) return;
            editor.seeking = NO;
            if (editor.pendingSeek >= 0.0) {
                [editor seekPending];
            } else if (done && editor.playing && editor.timeline.dragging < 0 && editor.busyView == nil) {
                [editor.player play];
            }
        });
    }];
}

- (void)playerReached:(NSTimeInterval)time {
    if (!isfinite(time)) return;
    self.timeline.position = time;
    if (self.playing && !self.seeking && self.timeline.dragging < 0 && time >= self.end - 0.02) {
        [self restart];
    }
}

- (void)playerEnded:(NSNotification *)note {
    (void)note;
    if (self.playing && !self.seeking) [self restart];
}

#pragma mark Finishing

- (void)cancelTapped {
    [self.player pause];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)doneTapped {
    [self.player pause];
    self.busyView = YTKACEBackgroundShowBusy(self.navigationController.view ?: self.view,
                                             YTKACELocalized(@"Saving…"));
    CGRect crop = [self currentCrop];
    if (self.done == nil) {
        [self finish:YES];
        return;
    }
    self.done(self, crop, self.video != nil ? self.start : 0.0, self.video != nil ? self.end : 0.0);
}

- (void)finish:(BOOL)saved {
    [self.busyView removeFromSuperview];
    self.busyView = nil;
    if (saved) {
        [self dismissViewControllerAnimated:YES completion:nil];
    } else if (self.playing) {
        [self restart];
    }
}

@end

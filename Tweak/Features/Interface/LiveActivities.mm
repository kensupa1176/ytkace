#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../Downloads/DownloadProgressView.h"
#import "../Downloads/DownloadCoordinator.h"
#import "../Downloads/DownloadLog.h"
#import "../Downloads/DownloadControl.h"
#import "../Downloads/YTKACEDownloadPlayerController.h"

#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>

// Lock Screen and Dynamic Island activities for download progress and the
// playing video. They're drawn by YTKACELiveActivity.appex and started
// through YTKACELiveActivity.dylib, both added to the IPA when they build.

static NSString *const YTKACELiveDownloadsKey = @"YTKACE.Preference.LiveActivity.Downloads";
static NSString *const YTKACELivePlayingKey = @"YTKACE.Preference.LiveActivity.NowPlaying";

static NSString *YTKACELiveBatchName;
static NSUInteger YTKACELiveBatchDone;
static NSUInteger YTKACELiveBatchTotal;
static BOOL YTKACELiveBatchActive;
static BOOL YTKACELiveDownloadShown;
static CFTimeInterval YTKACELiveLastDownloadPush;
static BOOL YTKACELiveDownloadQueued;

static NSString *YTKACELivePlayingTitle;
static BOOL YTKACELivePlayingState;
static NSDate *YTKACELivePlayingStart;
static BOOL YTKACELivePlayingShown;
static NSUInteger YTKACELivePlayingIdle;
static NSData *YTKACELivePlayingArt;
static NSString *YTKACELivePlayingChannel;

static NSString *YTKACELiveLoadError;

static Class YTKACELiveBridge(void) {
    static Class bridge;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *path = [NSBundle.mainBundle.privateFrameworksPath
            stringByAppendingPathComponent:@"YTKACELiveActivity.dylib"];
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
            YTKACELiveLoadError = @"YTKACELiveActivity.dylib is not in the app";
        } else if (dlopen(path.fileSystemRepresentation, RTLD_NOW) == NULL) {
            const char *error = dlerror();
            YTKACELiveLoadError = error != NULL ? @(error) : @"dlopen failed";
        }
        bridge = NSClassFromString(@"YTKACELiveActivityBridge");
        if (bridge == Nil && YTKACELiveLoadError == nil) {
            YTKACELiveLoadError = @"YTKACELiveActivityBridge class not found";
        }
        if (YTKACELiveLoadError != nil) {
            YTKACEDownloadLog(@"live-activity", @"bridge unavailable: %@", YTKACELiveLoadError);
        }
    });
    return bridge;
}

// Request failures land in the download log.
static void YTKACELiveLogError(Class bridge) {
    SEL getter = NSSelectorFromString(@"lastError");
    SEL setter = NSSelectorFromString(@"setLastError:");
    if (![bridge respondsToSelector:getter] || ![bridge respondsToSelector:setter]) return;
    NSString *error = ((NSString *(*)(id, SEL))objc_msgSend)(bridge, getter);
    if (error.length == 0) return;
    YTKACEDownloadLog(@"live-activity", @"request failed: %@", error);
    ((void (*)(id, SEL, NSString *))objc_msgSend)(bridge, setter, @"");
}

NSString *YTKACELiveActivityTestMessage(void) {
    Class bridge = YTKACELiveBridge();
    SEL selector = NSSelectorFromString(@"startTest");
    if (![bridge respondsToSelector:selector]) {
        return [NSString stringWithFormat:YTKACELocalized(@"The Live Activity part couldn't load (%@)."),
                YTKACELiveLoadError ?: @"?"];
    }
    NSString *result = ((NSString *(*)(id, SEL))objc_msgSend)(bridge, selector);
    if ([result isEqualToString:@"ok"]) {
        return YTKACELocalized(@"A test is showing for 15 seconds. Go to the Home Screen or lock your iPhone to see it.");
    }
    if ([result isEqualToString:@"disabled"]) {
        return YTKACELocalized(@"Live Activities are off for this app. Turn them on in iPhone Settings, under this app.");
    }
    YTKACEDownloadLog(@"live-activity", @"test failed: %@", result);
    return [NSString stringWithFormat:YTKACELocalized(@"iOS refused the Live Activity: %@"), result];
}

// The update that also takes the artwork, its colour and the channel.
static NSString *const YTKACELiveArtUpdate =
    @"updateKind:header:title:subtitle:progress:item:paused:skip:speed:done:total:finished:playing:start:end:art:tint:channel:";

// A bridge from before the artwork doesn't take it, so none is made for it.
static BOOL YTKACELiveTakesArt(void) {
    return [YTKACELiveBridge() respondsToSelector:NSSelectorFromString(YTKACELiveArtUpdate)];
}

// YES when the activity is up; a request iOS refused (say, from the
// background) is tried again on the next change. An older bridge gets the
// update without the artwork.
static BOOL YTKACELiveUpdate(NSString *kind, NSString *header, NSString *title, NSString *subtitle,
                             double progress, double item, BOOL paused, NSInteger skip, double speed,
                             NSInteger done, NSInteger total, BOOL finished, BOOL playing,
                             NSDate *start, NSDate *end, NSData *art, NSString *tint, NSString *channel) {
    Class bridge = YTKACELiveBridge();
    SEL withArt = NSSelectorFromString(YTKACELiveArtUpdate);
    SEL selector = NSSelectorFromString(
        @"updateKind:header:title:subtitle:progress:item:paused:skip:speed:done:total:finished:playing:start:end:");
    BOOL shown;
    if ([bridge respondsToSelector:withArt]) {
        shown = ((BOOL (*)(id, SEL, NSString *, NSString *, NSString *, NSString *, double, double,
                           BOOL, NSInteger, double, NSInteger, NSInteger, BOOL, BOOL, NSDate *,
                           NSDate *, NSData *, NSString *, NSString *))objc_msgSend)(
            bridge, withArt, kind, header ?: @"", title ?: @"", subtitle ?: @"", progress, item, paused,
            skip, speed, done, total, finished, playing, start, end, art, tint, channel);
    } else if ([bridge respondsToSelector:selector]) {
        shown = ((BOOL (*)(id, SEL, NSString *, NSString *, NSString *, NSString *, double, double,
                           BOOL, NSInteger, double, NSInteger, NSInteger, BOOL, BOOL, NSDate *,
                           NSDate *))objc_msgSend)(
            bridge, selector, kind, header ?: @"", title ?: @"", subtitle ?: @"", progress, item, paused,
            skip, speed, done, total, finished, playing, start, end);
    } else {
        return NO;
    }
    YTKACELiveLogError(bridge);
    return shown;
}

static void YTKACELiveEnd(NSString *kind, double after) {
    Class bridge = YTKACELiveBridge();
    SEL selector = NSSelectorFromString(@"endKind:after:");
    if (![bridge respondsToSelector:selector]) return;
    ((void (*)(id, SEL, NSString *, double))objc_msgSend)(bridge, selector, kind, after);
}

// Long text is cut short, an emoji or accent kept whole: the update has to
// fit in ActivityKit's 4 KB with the artwork.
static NSString *YTKACELiveClip(NSString *text, NSUInteger limit) {
    if (text.length <= limit) return text;
    NSRange last = [text rangeOfComposedCharacterSequenceAtIndex:limit - 1];
    NSString *head = [[text substringToIndex:last.location]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [head stringByAppendingString:@"…"];
}

// The channel under the title. YouTube's music channels are "Artist - Topic";
// the artist is what's wanted.
static NSString *YTKACELiveChannel(id artist) {
    if (![artist isKindOfClass:NSString.class]) return nil;
    NSString *channel = [artist stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (channel.length > 8 && [channel hasSuffix:@" - Topic"]) {
        channel = [channel substringToIndex:channel.length - 8];
    }
    return channel.length != 0 ? YTKACELiveClip(channel, 40) : nil;
}

static BOOL YTKACELiveSame(id one, id other) {
    return one == other || [one isEqual:other];
}

// The artwork goes on the activity as a small JPEG with a colour taken from
// it. ActivityKit takes 4 KB per update with the JPEG in base64, so it's kept
// under 1900 bytes. Each one is made once, off the main thread: the info is
// read every 2 seconds.
@interface YTKACELiveArtwork : NSObject
// What it was made from: the MPMediaItemArtwork, or a download's thumbnail.
@property(nonatomic, weak) id source;
// The title or download it's for.
@property(nonatomic, copy) NSString *key;
@property(nonatomic, weak) UIImage *image;
// The title or download `image` was made for.
@property(nonatomic, copy) NSString *imageKey;
@property(nonatomic, strong) NSData *data;
@property(nonatomic, copy) NSString *tint;
@property(nonatomic, assign) BOOL pending;
@property(nonatomic, assign) NSUInteger generation;
@end

@implementation YTKACELiveArtwork
@end

static YTKACELiveArtwork *YTKACELiveArtFor(NSString *kind) {
    static NSMutableDictionary<NSString *, YTKACELiveArtwork *> *artwork;
    if (artwork == nil) artwork = [NSMutableDictionary dictionary];
    if (artwork[kind] == nil) artwork[kind] = [YTKACELiveArtwork new];
    return artwork[kind];
}

static CGRect YTKACELiveFillRect(CGSize image, CGSize box) {
    CGFloat scale = MAX(box.width / image.width, box.height / image.height);
    CGSize size = CGSizeMake(image.width * scale, image.height * scale);
    return CGRectMake((box.width - size.width) / 2.0, (box.height - size.height) / 2.0,
                      size.width, size.height);
}

// ImageIO puts Exif and can put a colour profile (3 KB for sRGB) in the JPEG;
// drawn in sRGB, it shows the same without them.
static NSData *YTKACELiveStripJPEG(NSData *jpeg) {
    const uint8_t *bytes = (const uint8_t *)jpeg.bytes;
    NSUInteger length = jpeg.length;
    if (length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return jpeg;
    NSMutableData *stripped = [NSMutableData dataWithBytes:bytes length:2];
    NSUInteger offset = 2;
    // Marker segments, each with its length, up to the image data.
    while (offset + 4 <= length && bytes[offset] == 0xFF && bytes[offset + 1] != 0xDA) {
        uint8_t marker = bytes[offset + 1];
        if (marker == 0xFF || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD9)) return jpeg;
        NSUInteger size = 2 + (((NSUInteger)bytes[offset + 2] << 8) | bytes[offset + 3]);
        if (size < 4 || offset + size > length) return jpeg;
        // APP1 is Exif, APP2 the colour profile, COM a comment.
        if (marker != 0xE1 && marker != 0xE2 && marker != 0xFE) {
            [stripped appendBytes:bytes + offset length:size];
        }
        offset += size;
    }
    if (offset + 2 > length || bytes[offset] != 0xFF || bytes[offset + 1] != 0xDA) return jpeg;
    [stripped appendBytes:bytes + offset length:length - offset];
    return stripped;
}

static UIImage *YTKACELiveArtDraw(UIImage *image, CGSize size) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1.0;
    format.opaque = YES;
    // sRGB, so the JPEG needs no colour profile.
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    CGRect rect = YTKACELiveFillRect(image.size, size);
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format]
        imageWithActions:^(UIGraphicsImageRendererContext *context) {
        // Behind transparent artwork.
        [UIColor.blackColor setFill];
        [context fillRect:CGRectMake(0.0, 0.0, size.width, size.height)];
        CGContextSetInterpolationQuality(context.CGContext, kCGInterpolationHigh);
        [image drawInRect:rect];
    }];
}

// Filled into 16:9 (a song's square cover stays square), then the quality
// and after it the size go down until it fits.
static NSData *YTKACELiveArtJPEG(UIImage *image) {
    CGSize source = image.size;
    if (source.width < 1.0 || source.height < 1.0) return nil;
    BOOL square = fabs(source.width - source.height) <= MIN(source.width, source.height) * 0.04;
    static const CGFloat qualities[] = {0.72, 0.6, 0.5, 0.4, 0.3};
    for (NSInteger width = square ? 96 : 128; width >= 48; width -= 16) {
        CGSize size = CGSizeMake((CGFloat)width, (CGFloat)(square ? width : width * 9 / 16));
        UIImage *drawn = YTKACELiveArtDraw(image, size);
        for (size_t index = 0; index < sizeof(qualities) / sizeof(qualities[0]); index++) {
            NSData *jpeg = YTKACELiveStripJPEG(UIImageJPEGRepresentation(drawn, qualities[index]));
            if (jpeg.length != 0 && jpeg.length <= 1900) return jpeg;
        }
    }
    return nil;
}

static double YTKACELiveLinear(double channel) {
    return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4);
}

static double YTKACELiveLuminance(CGFloat red, CGFloat green, CGFloat blue) {
    return 0.2126 * YTKACELiveLinear(red) + 0.7152 * YTKACELiveLinear(green) +
        0.0722 * YTKACELiveLinear(blue);
}

// The colour for the activity's accents, as "RRGGBB": the artwork's average,
// leaning to its colourful parts so a dark frame or a grey sky doesn't wash
// it out, then made to read on the dark Lock Screen. nil for grey artwork,
// which leaves the activity's own colour.
static NSString *YTKACELiveArtTint(UIImage *image) {
    CGSize source = image.size;
    if (source.width < 1.0 || source.height < 1.0) return nil;
    const size_t width = 16, height = 9;
    uint8_t pixels[width * height * 4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, width * 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (context == NULL) return nil;
    CGContextTranslateCTM(context, 0.0, (CGFloat)height);
    CGContextScaleCTM(context, 1.0, -1.0);
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    UIGraphicsPushContext(context);
    [image drawInRect:YTKACELiveFillRect(source, CGSizeMake((CGFloat)width, (CGFloat)height))];
    UIGraphicsPopContext();
    CGContextRelease(context);
    double red = 0.0, green = 0.0, blue = 0.0, total = 0.0;
    for (size_t index = 0; index < width * height; index++) {
        const uint8_t *pixel = pixels + index * 4;
        if (pixel[3] < 32) continue;
        double opacity = pixel[3] / 255.0;
        double r = pixel[0] / 255.0 / opacity, g = pixel[1] / 255.0 / opacity, b = pixel[2] / 255.0 / opacity;
        double chroma = fmax(r, fmax(g, b)) - fmin(r, fmin(g, b));
        double weight = 0.1 + chroma * chroma * 4.0;
        red += r * weight;
        green += g * weight;
        blue += b * weight;
        total += weight;
    }
    if (total <= 0.0) return nil;
    CGFloat hue = 0.0, saturation = 0.0, brightness = 0.0, alpha = 0.0;
    UIColor *average = [UIColor colorWithRed:fmin(red / total, 1.0) green:fmin(green / total, 1.0)
                                        blue:fmin(blue / total, 1.0) alpha:1.0];
    if (![average getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha]) return nil;
    if (saturation < 0.08) return nil;
    // A faint colour a little stronger, a loud one a little softer.
    if (saturation < 0.35) saturation += (0.35 - saturation) * 0.5;
    saturation = MIN(saturation, 0.85);
    brightness = MIN(MAX(brightness, 0.6), 0.9);
    // Blues and purples stay dark even at full brightness; they're lightened
    // until they stand out from black (5:1).
    CGFloat r = 0.0, g = 0.0, b = 0.0;
    for (NSUInteger step = 0; step < 12; step++) {
        [[UIColor colorWithHue:hue saturation:saturation brightness:brightness alpha:1.0]
            getRed:&r green:&g blue:&b alpha:&alpha];
        if (YTKACELiveLuminance(r, g, b) >= 0.2 || saturation <= 0.2) break;
        saturation -= 0.06;
    }
    return [NSString stringWithFormat:@"%02lX%02lX%02lX",
            (unsigned long)lround(fmin(fmax(r, 0.0), 1.0) * 255.0),
            (unsigned long)lround(fmin(fmax(g, 0.0), 1.0) * 255.0),
            (unsigned long)lround(fmin(fmax(b, 0.0), 1.0) * 255.0)];
}

// YES once `art` holds what goes with `source` (nothing when there's no
// source). Otherwise it's made in the background and `ready` runs on the
// main queue when it's done.
static BOOL YTKACELiveArtReady(YTKACELiveArtwork *art, id source, NSString *key,
                               UIImage *(^load)(void), dispatch_block_t ready) {
    BOOL sameKey = [key isEqualToString:art.key];
    if (source != nil && source == art.source && sameKey) return !art.pending;
    UIImage *image = source != nil ? load() : nil;
    art.source = source;
    art.key = key;
    // Under a title it wasn't made for, it's the last video's until the app
    // sets the new one: nothing goes up, it's kept to know it by, and the
    // artwork is asked for again on the next poll, however it's wrapped.
    if (image != nil && image == art.image && ![key isEqualToString:art.imageKey]) {
        art.source = nil;
        art.generation += 1;
        art.data = nil;
        art.tint = nil;
        art.pending = NO;
        return YES;
    }
    // The same picture handed over again.
    if (image != nil && image == art.image && sameKey) return !art.pending;
    art.generation += 1;
    art.image = image;
    art.imageKey = key;
    art.data = nil;
    art.tint = nil;
    art.pending = image != nil;
    if (image == nil) return YES;
    NSUInteger generation = art.generation;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *data;
        NSString *tint;
        @autoreleasepool {
            data = YTKACELiveArtJPEG(image);
            tint = data != nil ? YTKACELiveArtTint(image) : nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (art.generation != generation) return;
            art.data = data;
            art.tint = tint;
            art.pending = NO;
            if (ready != nil) ready();
        });
    });
    return NO;
}

// Asked for at no more than 320 points across; most apps hand back what
// they have whatever the size.
static UIImage *YTKACELiveArtworkImage(MPMediaItemArtwork *artwork) {
    CGSize bounds = artwork.bounds.size;
    CGSize size = CGSizeMake(320.0, 180.0);
    if (bounds.width > 0.0 && bounds.height > 0.0) {
        CGFloat fit = MIN((CGFloat)1.0, (CGFloat)320.0 / MAX(bounds.width, bounds.height));
        size = CGSizeMake(round(bounds.width * fit), round(bounds.height * fit));
    }
    UIImage *image = [artwork imageWithSize:size];
    return [image isKindOfClass:UIImage.class] ? image : nil;
}

// A playlist's pace, from when it started, was resumed or was first looked at,
// and where it was then.
static NSTimeInterval YTKACELiveEtaStart;
static NSUInteger YTKACELiveEtaStartDone;
static double YTKACELiveEtaStartProgress;

// Each card's own: when it began to move and from where, and where it is.
@interface YTKACELivePace : NSObject
@property(nonatomic, assign) NSTimeInterval start;
@property(nonatomic, assign) double from;
@property(nonatomic, assign) double last;
// Goes on while downloads are paused.
@property(nonatomic, assign) BOOL separating;
@end

@implementation YTKACELivePace
@end

static NSMutableDictionary<NSString *, YTKACELivePace *> *YTKACELivePaces;

// As the cards change. One that waits for its turn is timed from when it moves,
// and one that goes back from there: a song is taken apart once it has been
// downloaded.
static void YTKACELiveNotePaces(void) {
    if (YTKACELivePaces == nil) YTKACELivePaces = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *present = [NSMutableSet set];
    for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        NSString *identifier = job[@"identifier"];
        const double progress = [job[@"progress"] doubleValue];
        [present addObject:identifier];
        YTKACELivePace *pace = YTKACELivePaces[identifier];
        if (pace == nil || pace.last <= 0.0 || progress < pace.last - 0.05) {
            pace = [YTKACELivePace new];
            pace.start = NSDate.timeIntervalSinceReferenceDate;
            pace.from = progress;
            YTKACELivePaces[identifier] = pace;
        }
        pace.last = progress;
        pace.separating = YTKACEStageIsSeparating(job[@"stage"]);
    }
    for (NSString *identifier in YTKACELivePaces.allKeys) {
        if (![present containsObject:identifier]) [YTKACELivePaces removeObjectForKey:identifier];
    }
}

// Time left from the pace so far, held back until there's enough to go on.
static NSTimeInterval YTKACELiveSecondsLeft(BOOL batch, NSString *job, NSUInteger done,
                                            NSUInteger total, double progress) {
    const NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    NSTimeInterval start = 0.0;
    double moved = 0.0;
    double span = 0.0;
    if (batch) {
        if (YTKACELiveEtaStart == 0.0) {
            YTKACELiveEtaStart = now;
            YTKACELiveEtaStartDone = done;
            YTKACELiveEtaStartProgress = progress;
        }
        start = YTKACELiveEtaStart;
        moved = (double)(done - MIN(YTKACELiveEtaStartDone, done)) + progress - YTKACELiveEtaStartProgress;
        span = (double)(total - MIN(YTKACELiveEtaStartDone, total)) - YTKACELiveEtaStartProgress;
    } else {
        YTKACELivePace *pace = YTKACELivePaces[job];
        // Sent, and YouTube makes the video of it: there's no telling how long.
        if (pace == nil || progress >= 1.0) return -1.0;
        start = pace.start;
        moved = progress - pace.from;
        span = 1.0 - pace.from;
    }
    const double fraction = span > 0.0 ? moved / span : 0.0;
    const NSTimeInterval elapsed = now - start;
    if (fraction < 0.03 || elapsed < 5.0) return -1.0;
    return MAX(0.0, elapsed / fraction - elapsed);
}

static NSString *YTKACELiveEstimate(BOOL batch, NSString *job, NSUInteger done,
                                    NSUInteger total, double progress) {
    NSTimeInterval left = YTKACELiveSecondsLeft(batch, job, done, total, progress);
    if (left < 0.0) return nil;
    NSString *remaining;
    if (left < 60.0) {
        remaining = YTKACELocalized(@"Less than a minute left");
    } else if (left < 3600.0) {
        remaining = [NSString stringWithFormat:YTKACELocalized(@"About %ld min left"),
                     (long)lround(left / 60.0)];
    } else {
        long minutes = lround(left / 60.0);
        remaining = [NSString stringWithFormat:YTKACELocalized(@"About %ld h %ld min left"),
                     minutes / 60, minutes % 60];
    }
    NSString *clock = [NSDateFormatter localizedStringFromDate:[NSDate dateWithTimeIntervalSinceNow:left]
                                                     dateStyle:NSDateFormatterNoStyle
                                                     timeStyle:NSDateFormatterShortStyle];
    return [NSString stringWithFormat:YTKACELocalized(@"%@ · Done around %@"), remaining, clock];
}

// How the downloads since the activity last finished came out, counted as
// each card turns complete, cancelled or failed. A failure counts while its
// card is up; retried or dismissed, it drops out.
static NSMutableDictionary<NSString *, NSString *> *YTKACELiveJobStates;
static NSMutableSet<NSString *> *YTKACELiveFailedJobs;
static NSUInteger YTKACELiveCompletedCount;
static NSUInteger YTKACELiveCancelledCount;
// Posts that went up. What they post was counted as it came down.
static NSUInteger YTKACELivePostedCount;

// A file of the library being taken apart isn't a download, and stands still
// while YouTube is away, which is when these are looked at.
static BOOL YTKACELiveIsDownload(NSDictionary *job) {
    return ![[job[@"identifier"] description] hasPrefix:@"stem-"];
}

static void YTKACELiveRecordOutcomes(void) {
    if (YTKACELiveJobStates == nil) {
        YTKACELiveJobStates = [NSMutableDictionary dictionary];
        YTKACELiveFailedJobs = [NSMutableSet set];
    }
    NSMutableSet<NSString *> *present = [NSMutableSet set];
    for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        NSString *identifier = job[@"identifier"];
        if (![identifier isKindOfClass:NSString.class]) continue;
        [present addObject:identifier];
        if (!YTKACELiveIsDownload(job)) continue;
        NSString *state = [job[@"failed"] boolValue] ? @"failed"
            : ([job[@"stage"] isEqual:YTKACELocalized(@"Cancelled")] ? @"cancelled"
            : ([job[@"stage"] isEqual:YTKACELocalized(@"Complete")] ? @"complete" : @"running"));
        if ([state isEqualToString:YTKACELiveJobStates[identifier]]) continue;
        YTKACELiveJobStates[identifier] = state;
        if ([state isEqualToString:@"failed"]) {
            [YTKACELiveFailedJobs addObject:identifier];
        } else if ([state isEqualToString:@"complete"]) {
            if ([identifier hasPrefix:@"upload-"]) YTKACELivePostedCount += 1;
            else YTKACELiveCompletedCount += 1;
        } else if ([state isEqualToString:@"cancelled"]) {
            YTKACELiveCancelledCount += 1;
        }
    }
    for (NSString *identifier in YTKACELiveJobStates.allKeys) {
        if ([present containsObject:identifier]) continue;
        [YTKACELiveJobStates removeObjectForKey:identifier];
        [YTKACELiveFailedJobs removeObject:identifier];
    }
}

// Cards still up keep their state, so they aren't counted again.
static void YTKACELiveResetOutcomes(void) {
    YTKACELiveCompletedCount = 0;
    YTKACELiveCancelledCount = 0;
    YTKACELivePostedCount = 0;
    [YTKACELiveFailedJobs removeAllObjects];
}

// The finished activity says what happened: saved, failed or cancelled.
static NSString *YTKACELiveOutcomeTitle(NSUInteger completed, NSUInteger failed,
                                        NSUInteger cancelled) {
    if (failed != 0) {
        if (completed != 0) {
            return [NSString stringWithFormat:YTKACELocalized(@"%lu downloaded, %lu failed"),
                    (unsigned long)completed, (unsigned long)failed];
        }
        return failed == 1 ? YTKACELocalized(@"Download failed")
            : [NSString stringWithFormat:YTKACELocalized(@"%lu failed"), (unsigned long)failed];
    }
    if (completed == 0 && cancelled != 0) return YTKACELocalized(@"Cancelled");
    return completed > 1
        ? [NSString stringWithFormat:YTKACELocalized(@"%lu videos downloaded"), (unsigned long)completed]
        : YTKACELocalized(@"Download complete");
}

// The first card that is still going, which the numbers are taken from; with
// `songs`, a file of the library being taken apart is one too. A playlist's
// numbers are its own: what is beside it is no part of it, nor is a video tried
// again from its card. A song that has come down and is being taken apart is for
// when there's nothing else.
static NSDictionary *YTKACELiveCurrentJob(BOOL batch, BOOL songs) {
    NSDictionary *apart = nil;
    for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        if (YTKACEJobIsOver(job)) continue;
        if (batch ? !YTKACEJobIsFromPlaylist(job[@"identifier"]) ||
                ![YTKACEDownloadCoordinator.sharedCoordinator jobReportsBack:job[@"identifier"]]
            : !songs && !YTKACELiveIsDownload(job)) continue;
        if (!YTKACEStageIsSeparating(job[@"stage"])) return job;
        if (apart == nil) apart = job;
    }
    return apart;
}

// The same as it's to be shown. A playlist lets a download beside it end before
// it goes on: for that long, `batch` becomes NO and it's that one.
static NSDictionary *YTKACELiveShownJob(BOOL *batch, BOOL songs) {
    NSDictionary *job = YTKACELiveCurrentJob(*batch, songs);
    if (job != nil || !*batch || YTKACEPlaylistDownloadIsHeld() ||
        YTKACEDownloadCoordinator.sharedCoordinator.activeJobCount == 0) return job;
    NSDictionary *beside = YTKACELiveCurrentJob(NO, NO);
    if (beside == nil || [beside[@"identifier"] hasPrefix:@"upload-"] ||
        YTKACEStageIsSeparating(beside[@"stage"])) return nil;
    *batch = NO;
    return beside;
}

static void YTKACEScheduleDownloadActivity(void);

static void YTKACEPushDownloadActivity(void) {
    YTKACELiveDownloadQueued = NO;
    YTKACELiveLastDownloadPush = CACurrentMediaTime();
    YTKACELiveRecordOutcomes();
    if (!YTKACEFeatureEnabled(YTKACELiveDownloadsKey)) {
        // Turned off with one up.
        if (YTKACELiveDownloadShown) YTKACELiveEnd(@"download", 0.0);
        YTKACELiveDownloadShown = NO;
        if (!YTKACELiveBatchActive) YTKACELiveBatchName = nil;
        YTKACELiveResetOutcomes();
        return;
    }
    const BOOL away = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
    BOOL batch = YTKACELiveBatchActive && YTKACELiveBatchTotal > 1;
    NSDictionary *current = YTKACELiveShownJob(&batch, NO);
    const NSUInteger completed = YTKACELiveCompletedCount;
    const NSUInteger posted = YTKACELivePostedCount;
    const NSUInteger failed = YTKACELiveFailedJobs.count;
    const NSUInteger cancelled = YTKACELiveCancelledCount;
    const NSUInteger ended = completed + failed + cancelled;
    // A song stands still until YouTube is opened. How the rest came out isn't
    // kept back for that.
    if (away && ended + posted != 0 && YTKACEStageIsSeparating(current[@"stage"])) current = nil;
    NSString *name = YTKACELiveClip(YTKACELiveBatchName.length != 0 ? YTKACELiveBatchName : YTKACEBrandName, 40);
    YTKACELiveArtwork *art = YTKACELiveArtFor(@"download");
    if (current == nil && !YTKACELiveBatchActive) {
        // The next one is about to start. Behind other apps iOS starts no new
        // activity, so this one stays up for it. Nothing was sent, so what comes
        // next needn't wait.
        if (YTKACELiveDownloadShown && (YTKACEPlaylistDownloadIsRunning() ||
                (YTKACEResumingDownloads() && !YTKACEResumedDownloadIsHeld()))) {
            YTKACELiveLastDownloadPush = 0.0;
            return;
        }
        YTKACELiveBatchName = nil;
        NSString *failedID = failed == 1 ? YTKACELiveFailedJobs.anyObject : nil;
        YTKACELiveResetOutcomes();
        if (!YTKACELiveDownloadShown) return;
        YTKACELiveDownloadShown = NO;
        YTKACELiveBatchTotal = 0;
        YTKACELiveEtaStart = 0.0;
        // Failed, and its card was closed before this came to say so.
        if (ended + posted == 0) {
            YTKACELiveEnd(@"download", 0.0);
            return;
        }
        // All there was to it is a post, and the clip it was made of.
        const BOOL post = failed == 0 ? posted != 0 && completed <= posted && cancelled == 0
            : completed <= 1 && [failedID hasPrefix:@"upload-"];
        NSString *title = !post ? YTKACELiveOutcomeTitle(completed, failed, cancelled)
            : failed != 0 ? YTKACELocalized(@"Couldn't post to YouTube.")
            : [NSString stringWithFormat:@"%@ · %@", YTKACELocalized(@"Post to YouTube"),
               YTKACELocalized(@"Complete")];
        // One failure's reason goes under the title, as on its card (that
        // card's, not an older failed card's still on screen).
        NSString *reason = @"";
        if (failedID != nil) {
            for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
                if (![job[@"identifier"] isEqual:failedID]) continue;
                NSString *detail = job[@"detail"];
                if ([detail isKindOfClass:NSString.class]) reason = detail;
                break;
            }
        }
        const NSUInteger done = post ? posted : completed;
        const NSUInteger total = MAX(post ? posted + failed : ended, (NSUInteger)1);
        // A single video keeps its thumbnail to the end, if the last one
        // shown was its own.
        NSString *artState = art.key != nil ? YTKACELiveJobStates[art.key] : nil;
        BOOL keepArt = total == 1 && artState != nil &&
            ![artState isEqualToString:@"running"] && (failedID == nil || [failedID isEqualToString:art.key]);
        YTKACELiveUpdate(@"download", name, title,
                         YTKACELiveClip(reason, 120), 1.0, -1.0, NO, 0, 0.0, (NSInteger)done,
                         (NSInteger)total, YES, NO, nil, nil, keepArt ? art.data : nil,
                         keepArt ? art.tint : nil, nil);
        YTKACELiveEnd(@"download", 8.0);
        return;
    }
    const BOOL held = current == nil && YTKACEPlaylistDownloadIsHeld();
    if (current == nil && !held) return;
    double progress = MAX(0.0, MIN(1.0, [current[@"progress"] doubleValue]));
    NSUInteger total = batch ? YTKACELiveBatchTotal : 1;
    NSUInteger done = batch ? MIN(YTKACELiveBatchDone, total) : 0;
    double overall = batch ? ((double)done + progress) / (double)total : progress;
    const BOOL post = [current[@"identifier"] hasPrefix:@"upload-"];
    NSString *header = batch
        ? [NSString stringWithFormat:@"%@ · %@", YTKACELocalized(@"Downloading"), name]
        : post ? YTKACELocalized(@"Uploading to YouTube") : YTKACELocalized(@"Downloading");
    NSString *stage = current[@"stage"];
    if (held) {
        // The video it waits with.
        NSUInteger place = 0;
        NSArray<NSDictionary *> *queue = YTKACECurrentPlaylistQueue(&place);
        if (place < queue.count) stage = YTKACELiveClip(queue[place][@"title"], 60);
    }
    // iOS lets neither of these go on behind other apps, nor is a playlist
    // waited with for ever.
    const BOOL separating = YTKACEStageIsSeparating(stage);
    const BOOL stands = away && (separating || (post && [stage isEqual:YTKACELocalized(@"Converting")]));
    const BOOL letGo = away && held && YTKACEPlaylistDownloadIsLetGo();
    NSString *reopen = stands || letGo ? YTKACELocalized(@"Continues once you open YouTube") : nil;
    const BOOL paused = YTKACEDownloadsPaused() && !separating && !YTKACEStageIsSettled(stage);
    NSString *eta = paused || held || separating || stands ? nil
        : YTKACELiveEstimate(batch, current[@"identifier"], done, total, progress);
    NSString *detail = paused ? YTKACELocalized(@"Paused") : stands ? reopen
        : (eta ?: ([stage length] != 0 ? stage : nil));
    NSString *subtitle = detail != nil
        ? [NSString stringWithFormat:@"%ld%% · %@", (long)(overall * 100.0), detail]
        : [NSString stringWithFormat:@"%ld%%", (long)(overall * 100.0)];
    // Only a thumbnail the card already has, never a new request. It's made
    // in the background and goes up with the next update.
    UIImage *thumbnail = [current[@"thumbnail"] isKindOfClass:UIImage.class] ? current[@"thumbnail"] : nil;
    if (!held && YTKACELiveTakesArt()) {
        YTKACELiveArtReady(art, thumbnail, current[@"identifier"], ^UIImage *(void) {
            return thumbnail;
        }, ^{
            YTKACEScheduleDownloadActivity();
        });
    }
    NSString *title = letGo ? reopen : held ? YTKACELocalized(@"Waiting for a connection")
        : YTKACELiveClip(current[@"title"], 90);
    if (YTKACELiveUpdate(@"download", header, title, subtitle, overall,
                         batch ? progress : -1.0, paused, 0, 0.0, (NSInteger)done,
                         (NSInteger)total, NO, NO, nil, nil, held ? nil : art.data,
                         held ? nil : art.tint, nil)) {
        YTKACELiveDownloadShown = YES;
    }
}

NSDictionary *YTKACEDownloadOverview(void) {
    BOOL batch = YTKACELiveBatchActive && YTKACELiveBatchTotal > 1;
    NSDictionary *current = YTKACELiveShownJob(&batch, YES);
    double progress = current != nil ? MAX(0.0, MIN(1.0, [current[@"progress"] doubleValue])) : 0.0;
    NSUInteger total = batch ? YTKACELiveBatchTotal : (current != nil ? 1 : 0);
    NSUInteger done = batch ? MIN(YTKACELiveBatchDone, total) : 0;
    double overall = batch ? ((double)done + progress) / (double)MAX(total, (NSUInteger)1) : progress;
    BOOL paused = YTKACEDownloadsPaused();
    NSTimeInterval left = current != nil && !paused
        ? YTKACELiveSecondsLeft(batch, current[@"identifier"], done, total, progress) : -1.0;
    NSMutableDictionary *overview = [@{
        @"batch": @(batch), @"done": @(done), @"total": @(total), @"progress": @(progress),
        @"overall": @(overall), @"paused": @(paused), @"left": @(left),
        @"name": YTKACELiveBatchName ?: @"", @"begun": @(YTKACECurrentPlaylistHasBegun())
    } mutableCopy];
    if (current != nil) overview[@"current"] = current;
    return overview;
}

// Progress moves many times a second; the activity takes at most one update
// every 1.5 seconds.
static void YTKACEScheduleDownloadActivity(void) {
    if (YTKACELiveDownloadQueued) return;
    CFTimeInterval wait = 1.5 - (CACurrentMediaTime() - YTKACELiveLastDownloadPush);
    if (wait <= 0.0) {
        YTKACEPushDownloadActivity();
        return;
    }
    YTKACELiveDownloadQueued = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        YTKACEPushDownloadActivity();
    });
}

void YTKACELiveActivityBatch(NSString *name, NSUInteger done, NSUInteger total, BOOL active) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // A new or resumed playlist times itself from here, and so does one
        // that has waited for another to end.
        if (active && (!YTKACELiveBatchActive || done < YTKACELiveBatchDone || total != YTKACELiveBatchTotal ||
                       ![(name ?: @"") isEqualToString:YTKACELiveBatchName ?: @""])) {
            YTKACELiveEtaStart = 0.0;
        }
        YTKACELiveBatchName = [name copy];
        YTKACELiveBatchDone = done;
        YTKACELiveBatchTotal = total;
        YTKACELiveBatchActive = active;
        YTKACEScheduleDownloadActivity();
    });
}

id YTKACESponsorActiveController(void);
void YTKACESetYouTubePlaybackRate(double rate);
double YTKACECurrentPlaybackRate(void);

static double YTKACELivePlayingSpeed;
static NSInteger YTKACELivePlayingSkip;

static NSInteger YTKACELiveSkipSeconds(void) {
    double seconds = [NSUserDefaults.standardUserDefaults
        doubleForKey:@"YTKACE.Preference.Playback.DoubleTapSeconds"];
    return seconds >= 1.0 ? (NSInteger)llround(seconds) : 10;
}

// The library player when it's what the Lock Screen shows, else YouTube's.
static YTKACEDownloadPlaybackSession *YTKACELiveLibrarySession(void) {
    YTKACEDownloadPlaybackSession *session = YTKACEDownloadPlaybackSession.existingSession;
    if (session.currentURL == nil) return nil;
    NSString *title = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo[MPMediaItemPropertyTitle];
    return [title isEqual:session.currentURL.lastPathComponent.stringByDeletingPathExtension] ? session : nil;
}

// A speed just set from the activity. YouTube's player reports the new rate
// a moment later, and showing what it reports meanwhile put the old speed back
// on the activity, so the chosen one is shown for a few seconds.
static double YTKACELivePendingSpeed;
static NSTimeInterval YTKACELivePendingUntil;
// What the speed was before tapping it took it back to 1x.
static double YTKACELiveSpeedBeforeReset;

static double YTKACELiveCurrentSpeed(void) {
    YTKACEDownloadPlaybackSession *session = YTKACELiveLibrarySession();
    double speed = session != nil ? session.playbackRate : YTKACECurrentPlaybackRate();
    if (speed < 0.25) speed = 1.0;
    if (YTKACELivePendingSpeed > 0.0) {
        if (NSDate.timeIntervalSinceReferenceDate < YTKACELivePendingUntil) return YTKACELivePendingSpeed;
        YTKACELivePendingSpeed = 0.0;
    }
    return speed;
}

// − and + step through the speeds YouTube's menu has; tapping the speed goes
// to 1x, and from 1x back to the speed before.
static double YTKACELiveNextSpeed(double current, NSString *action) {
    NSArray<NSNumber *> *speeds = @[@0.25, @0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0,
                                    @2.5, @3.0, @3.5, @4.0, @4.5, @5.0];
    if ([action isEqualToString:@"faster"]) {
        for (NSNumber *speed in speeds) {
            if (speed.doubleValue > current + 0.01) return speed.doubleValue;
        }
        return speeds.lastObject.doubleValue;
    }
    if ([action isEqualToString:@"slower"]) {
        for (NSNumber *speed in speeds.reverseObjectEnumerator) {
            if (speed.doubleValue < current - 0.01) return speed.doubleValue;
        }
        return speeds.firstObject.doubleValue;
    }
    if (fabs(current - 1.0) >= 0.01) {
        YTKACELiveSpeedBeforeReset = current;
        return 1.0;
    }
    return YTKACELiveSpeedBeforeReset >= 0.25 ? YTKACELiveSpeedBeforeReset : 1.5;
}

static void YTKACEPollNowPlaying(void);

static void YTKACELivePlaybackAction(NSString *action) {
    YTKACEDownloadPlaybackSession *session = YTKACELiveLibrarySession();
    id controller = YTKACESponsorActiveController();
    if ([action isEqualToString:@"back"] || [action isEqualToString:@"forward"]) {
        double step = (double)YTKACELiveSkipSeconds() * ([action isEqualToString:@"back"] ? -1.0 : 1.0);
        if (session != nil) {
            [session seekBy:step];
        } else {
            SEL timeSelector = NSSelectorFromString(@"currentVideoMediaTime");
            if (![controller respondsToSelector:timeSelector]) return;
            double target = MAX(0.0, ((double (*)(id, SEL))objc_msgSend)(controller, timeSelector) + step);
            SEL detailed = NSSelectorFromString(@"didSeekToTime:toleranceBefore:toleranceAfter:");
            SEL simple = NSSelectorFromString(@"seekToTime:");
            if ([controller respondsToSelector:detailed]) {
                ((void (*)(id, SEL, double, double, double))objc_msgSend)(controller, detailed, target, 0.0, 0.0);
            } else if ([controller respondsToSelector:simple]) {
                ((void (*)(id, SEL, double))objc_msgSend)(controller, simple, target);
            }
        }
    } else if ([action isEqualToString:@"toggle"]) {
        if (session != nil) {
            [session togglePlayback];
        } else {
            NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
            BOOL playing = [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue] > 0.0;
            SEL selector = NSSelectorFromString(playing ? @"pause" : @"play");
            if ([controller respondsToSelector:selector]) {
                ((void (*)(id, SEL))objc_msgSend)(controller, selector);
            }
        }
    } else if ([action isEqualToString:@"speed"] || [action isEqualToString:@"slower"] ||
               [action isEqualToString:@"faster"]) {
        double next = YTKACELiveNextSpeed(YTKACELiveCurrentSpeed(), action);
        if (session != nil) {
            session.playbackRate = (float)next;
        } else {
            YTKACESetYouTubePlaybackRate(next);
        }
        YTKACELivePendingSpeed = next;
        YTKACELivePendingUntil = NSDate.timeIntervalSinceReferenceDate + 2.5;
        // The new speed goes up now, not after the next poll.
        YTKACELivePlayingSpeed = -1.0;
        YTKACEPollNowPlaying();
    }
    YTKACEDownloadLog(@"live-activity", @"playback %@ library=%d", action, session != nil);
    // Show the change without waiting for the next poll.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        YTKACELivePlayingSpeed = -1.0;
        YTKACEPollNowPlaying();
    });
}

static void YTKACELivePlaybackReceived(__unused CFNotificationCenterRef center, __unused void *observer,
                                       CFNotificationName name, __unused const void *object,
                                       __unused CFDictionaryRef userInfo) {
    NSString *action = [(__bridge NSString *)name pathExtension];
    dispatch_async(dispatch_get_main_queue(), ^{
        YTKACELivePlaybackAction(action);
    });
}

static char YTKACELivePlaybackObserver;

static void YTKACEPollNowPlaying(void) {
    if (!YTKACEFeatureEnabled(YTKACELivePlayingKey)) {
        if (YTKACELivePlayingShown) YTKACELiveEnd(@"playing", 0.0);
        YTKACELivePlayingShown = NO;
        return;
    }
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    NSString *title = info[MPMediaItemPropertyTitle];
    if (![title isKindOfClass:NSString.class] || title.length == 0) {
        if (YTKACELivePlayingShown && ++YTKACELivePlayingIdle >= 5) {
            YTKACELiveEnd(@"playing", 0.0);
            YTKACELivePlayingShown = NO;
            YTKACELivePlayingTitle = nil;
        }
        return;
    }
    YTKACELivePlayingIdle = 0;
    // A new video's artwork is made before its update goes up, so the
    // activity doesn't come up without it and change a moment later.
    BOOL withArt = YTKACELiveTakesArt();
    YTKACELiveArtwork *art = YTKACELiveArtFor(@"playing");
    if (withArt) {
        MPMediaItemArtwork *artwork = info[MPMediaItemPropertyArtwork];
        if (![artwork isKindOfClass:MPMediaItemArtwork.class]) artwork = nil;
        if (!YTKACELiveArtReady(art, artwork, title, ^UIImage *(void) {
            return YTKACELiveArtworkImage(artwork);
        }, ^{
            YTKACEPollNowPlaying();
        })) return;
    }
    NSString *channel = YTKACELiveChannel(info[MPMediaItemPropertyArtist]);
    double rate = [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue];
    double elapsed = [info[MPNowPlayingInfoPropertyElapsedPlaybackTime] doubleValue];
    double duration = [info[MPMediaItemPropertyPlaybackDuration] doubleValue];
    BOOL playing = rate > 0.0;
    NSDate *start = playing && duration > 0.0
        ? [NSDate dateWithTimeIntervalSinceNow:-elapsed / rate] : nil;
    BOOL moved = (start == nil) != (YTKACELivePlayingStart == nil) ||
        (start != nil && fabs([start timeIntervalSinceDate:YTKACELivePlayingStart]) > 3.0);
    double speed = YTKACELiveCurrentSpeed();
    NSInteger skip = YTKACELiveSkipSeconds();
    if (YTKACELivePlayingShown && [title isEqualToString:YTKACELivePlayingTitle] &&
        playing == YTKACELivePlayingState && !moved &&
        fabs(speed - YTKACELivePlayingSpeed) < 0.01 && skip == YTKACELivePlayingSkip &&
        YTKACELiveSame(art.data, YTKACELivePlayingArt) && YTKACELiveSame(channel, YTKACELivePlayingChannel)) return;
    YTKACELivePlayingSpeed = speed;
    YTKACELivePlayingSkip = skip;
    YTKACELivePlayingTitle = [title copy];
    YTKACELivePlayingState = playing;
    YTKACELivePlayingStart = start;
    YTKACELivePlayingArt = art.data;
    YTKACELivePlayingChannel = channel;
    // The channel has its own line next to the artwork; an older activity
    // shows it in the header.
    NSString *header = !withArt && channel != nil
        ? [NSString stringWithFormat:@"%@ · %@", YTKACELocalized(@"Now Playing"), channel]
        : YTKACELocalized(@"Now Playing");
    NSDate *end = start != nil ? [start dateByAddingTimeInterval:duration / rate] : nil;
    YTKACELivePlayingShown = YTKACELiveUpdate(@"playing", header, YTKACELiveClip(title, 90), @"",
        duration > 0.0 ? elapsed / duration : 0.0, -1.0, NO, skip, speed, 0, 0, NO, playing, start, end,
        art.data, art.tint, channel);
}

void YTKACELiveActivityDownloadsStopped(void) {
    YTKACELiveEnd(@"download", 0.0);
    YTKACELiveRecordOutcomes();
    YTKACELiveResetOutcomes();
    YTKACELiveDownloadShown = NO;
    YTKACELiveBatchActive = NO;
    YTKACELiveBatchTotal = 0;
    YTKACELiveEtaStart = 0.0;
}

// How long something stood still, told once it goes on; 0 until then. `since`
// keeps when that began.
static NSTimeInterval YTKACELiveStood(BOOL still, NSTimeInterval *since) {
    const NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    if (still) {
        if (*since == 0.0) *since = now;
        return 0.0;
    }
    const NSTimeInterval stood = *since != 0.0 ? now - *since : 0.0;
    *since = 0.0;
    return stood;
}

// While downloads are paused, or a playlist waits for a connection, the time
// that goes by is no part of any pace. While it waits for a download beside it,
// it's no part of its own.
static void YTKACELiveNoteStandstill(void) {
    static NSTimeInterval stillSince;
    static NSTimeInterval besideSince;
    const BOOL still = YTKACEDownloadsPaused() || YTKACEPlaylistDownloadIsHeld();
    BOOL batch = YTKACELiveBatchActive && YTKACELiveBatchTotal > 1;
    const BOOL beside = batch && YTKACELiveShownJob(&batch, NO) != nil && !batch;
    const NSTimeInterval stood = YTKACELiveStood(still, &stillSince);
    const NSTimeInterval stoodBeside = YTKACELiveStood(beside && !still, &besideSince);
    if (stood + stoodBeside <= 0.0) return;
    // What began while it stood still begins now.
    const NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    if (YTKACELiveEtaStart > 0.0) {
        YTKACELiveEtaStart = MIN(now, YTKACELiveEtaStart + stood + stoodBeside);
    }
    for (YTKACELivePace *pace in YTKACELivePaces.allValues) {
        if (!pace.separating) pace.start = MIN(now, pace.start + stood);
    }
}

void YTKACEInstallLiveActivities(void) {
    // iOS runs the Live Activity's buttons in this process and looks their
    // code up in the bridge, so it's loaded from the start.
    YTKACELiveBridge();
    // Activities left by a YouTube that was closed while suspended go now;
    // closing it while it runs takes them down on the way out.
    YTKACELiveEnd(@"download", 0.0);
    YTKACELiveEnd(@"playing", 0.0);
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillTerminateNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(__unused NSNotification *note) {
        YTKACELiveEnd(@"download", 0.0);
        YTKACELiveEnd(@"playing", 0.0);
        // Ending goes over to iOS on another thread; give it a moment.
        [NSThread sleepForTimeInterval:0.8];
    }];
    NSString *prefix = [NSString stringWithFormat:@"%@.ytkace.playback.",
                        NSBundle.mainBundle.bundleIdentifier ?: @"com.google.ios.youtube"];
    for (NSString *action in @[@"back", @"forward", @"toggle", @"speed", @"slower", @"faster"]) {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            &YTKACELivePlaybackObserver, YTKACELivePlaybackReceived,
            (__bridge CFStringRef)[prefix stringByAppendingString:action], NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEDownloadsPauseDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        YTKACELiveNoteStandstill();
        YTKACEScheduleDownloadActivity();
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEDownloadJobsDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        // Outcomes are taken as the cards change; a held-back update may come
        // after a finished card has gone.
        YTKACELiveRecordOutcomes();
        YTKACELiveNotePaces();
        YTKACELiveNoteStandstill();
        YTKACEScheduleDownloadActivity();
    }];
    // Some of it goes on only while YouTube is open, which the activity says.
    for (NSNotificationName name in @[UIApplicationDidEnterBackgroundNotification,
                                      UIApplicationDidBecomeActiveNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *note) {
            if (!YTKACELiveDownloadShown) return;
            BOOL batch = YTKACELiveBatchActive && YTKACELiveBatchTotal > 1;
            // With only a song left, how the rest came out was seen in YouTube.
            if (YTKACEStageIsSeparating(YTKACELiveShownJob(&batch, NO)[@"stage"])) YTKACELiveResetOutcomes();
            YTKACEPushDownloadActivity();
        }];
    }
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(__unused NSTimer *timer) {
        YTKACEPollNowPlaying();
    }];
}

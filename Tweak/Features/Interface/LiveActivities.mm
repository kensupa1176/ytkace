#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../Downloads/DownloadProgressView.h"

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

static Class YTKACELiveBridge(void) {
    static Class bridge;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *path = [NSBundle.mainBundle.privateFrameworksPath
            stringByAppendingPathComponent:@"YTKACELiveActivity.dylib"];
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) {
            dlopen(path.fileSystemRepresentation, RTLD_NOW);
        }
        bridge = NSClassFromString(@"YTKACELiveActivityBridge");
    });
    return bridge;
}

static void YTKACELiveUpdate(NSString *kind, NSString *header, NSString *title, NSString *subtitle,
                             double progress, NSInteger done, NSInteger total, BOOL finished,
                             BOOL playing, NSDate *start, NSDate *end) {
    Class bridge = YTKACELiveBridge();
    SEL selector = NSSelectorFromString(
        @"updateKind:header:title:subtitle:progress:done:total:finished:playing:start:end:");
    if (![bridge respondsToSelector:selector]) return;
    ((void (*)(id, SEL, NSString *, NSString *, NSString *, NSString *, double, NSInteger, NSInteger,
               BOOL, BOOL, NSDate *, NSDate *))objc_msgSend)(
        bridge, selector, kind, header ?: @"", title ?: @"", subtitle ?: @"", progress, done, total,
        finished, playing, start, end);
}

static void YTKACELiveEnd(NSString *kind, double after) {
    Class bridge = YTKACELiveBridge();
    SEL selector = NSSelectorFromString(@"endKind:after:");
    if (![bridge respondsToSelector:selector]) return;
    ((void (*)(id, SEL, NSString *, double))objc_msgSend)(bridge, selector, kind, after);
}

static void YTKACEPushDownloadActivity(void) {
    YTKACELiveDownloadQueued = NO;
    YTKACELiveLastDownloadPush = CACurrentMediaTime();
    if (!YTKACEFeatureEnabled(YTKACELiveDownloadsKey)) return;
    NSDictionary *current = nil;
    for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        if (![job[@"failed"] boolValue] && [job[@"progress"] doubleValue] < 1.0) {
            current = job;
            break;
        }
    }
    BOOL batch = YTKACELiveBatchActive && YTKACELiveBatchTotal > 1;
    NSString *name = YTKACELiveBatchName.length != 0 ? YTKACELiveBatchName : @"YTKACE";
    if (current == nil && !YTKACELiveBatchActive) {
        if (!YTKACELiveDownloadShown) return;
        YTKACELiveDownloadShown = NO;
        NSUInteger total = MAX(YTKACELiveBatchTotal, (NSUInteger)1);
        NSString *title = total > 1
            ? [NSString stringWithFormat:YTKACELocalized(@"%lu videos downloaded"), (unsigned long)total]
            : YTKACELocalized(@"Download complete");
        YTKACELiveUpdate(@"download", name, title, @"", 1.0, (NSInteger)total, (NSInteger)total,
                         YES, NO, nil, nil);
        YTKACELiveEnd(@"download", 8.0);
        YTKACELiveBatchTotal = 0;
        return;
    }
    if (current == nil) return;
    double progress = MAX(0.0, MIN(1.0, [current[@"progress"] doubleValue]));
    NSUInteger total = batch ? YTKACELiveBatchTotal : 1;
    NSUInteger done = batch ? MIN(YTKACELiveBatchDone, total) : 0;
    double overall = batch ? ((double)done + progress) / (double)total : progress;
    NSString *header = batch
        ? [NSString stringWithFormat:@"%@ · %@", YTKACELocalized(@"Downloading"), name]
        : YTKACELocalized(@"Downloading");
    NSString *stage = current[@"stage"];
    NSString *subtitle = [stage length] != 0
        ? [NSString stringWithFormat:@"%ld%% · %@", (long)(progress * 100.0), stage]
        : [NSString stringWithFormat:@"%ld%%", (long)(progress * 100.0)];
    YTKACELiveUpdate(@"download", header, current[@"title"], subtitle, overall, (NSInteger)done,
                     (NSInteger)total, NO, NO, nil, nil);
    YTKACELiveDownloadShown = YES;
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
        YTKACELiveBatchName = [name copy];
        YTKACELiveBatchDone = done;
        YTKACELiveBatchTotal = total;
        YTKACELiveBatchActive = active;
        YTKACEScheduleDownloadActivity();
    });
}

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
    double rate = [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue];
    double elapsed = [info[MPNowPlayingInfoPropertyElapsedPlaybackTime] doubleValue];
    double duration = [info[MPMediaItemPropertyPlaybackDuration] doubleValue];
    BOOL playing = rate > 0.0;
    NSDate *start = playing && duration > 0.0
        ? [NSDate dateWithTimeIntervalSinceNow:-elapsed / rate] : nil;
    BOOL moved = (start == nil) != (YTKACELivePlayingStart == nil) ||
        (start != nil && fabs([start timeIntervalSinceDate:YTKACELivePlayingStart]) > 3.0);
    if (YTKACELivePlayingShown && [title isEqualToString:YTKACELivePlayingTitle] &&
        playing == YTKACELivePlayingState && !moved) return;
    YTKACELivePlayingTitle = [title copy];
    YTKACELivePlayingState = playing;
    YTKACELivePlayingStart = start;
    NSString *artist = info[MPMediaItemPropertyArtist];
    NSString *header = [artist isKindOfClass:NSString.class] && artist.length != 0
        ? [NSString stringWithFormat:@"%@ · %@", YTKACELocalized(@"Now Playing"), artist]
        : YTKACELocalized(@"Now Playing");
    NSDate *end = start != nil ? [start dateByAddingTimeInterval:duration / rate] : nil;
    YTKACELiveUpdate(@"playing", header, title, @"", duration > 0.0 ? elapsed / duration : 0.0,
                     0, 0, NO, playing, start, end);
    YTKACELivePlayingShown = YES;
}

void YTKACEInstallLiveActivities(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEDownloadJobsDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        YTKACEScheduleDownloadActivity();
    }];
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(__unused NSTimer *timer) {
        YTKACEPollNowPlaying();
    }];
}

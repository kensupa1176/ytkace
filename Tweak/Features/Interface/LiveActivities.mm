#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../Downloads/DownloadProgressView.h"
#import "../Downloads/DownloadLog.h"
#import "../Downloads/DownloadControl.h"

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

// YES when the activity is up; a request iOS refused (say, from the
// background) is tried again on the next change.
static BOOL YTKACELiveUpdate(NSString *kind, NSString *header, NSString *title, NSString *subtitle,
                             double progress, double item, BOOL paused, NSInteger done,
                             NSInteger total, BOOL finished, BOOL playing, NSDate *start,
                             NSDate *end) {
    Class bridge = YTKACELiveBridge();
    SEL selector = NSSelectorFromString(
        @"updateKind:header:title:subtitle:progress:item:paused:done:total:finished:playing:start:end:");
    if (![bridge respondsToSelector:selector]) return NO;
    BOOL shown = ((BOOL (*)(id, SEL, NSString *, NSString *, NSString *, NSString *, double, double,
                            BOOL, NSInteger, NSInteger, BOOL, BOOL, NSDate *, NSDate *))objc_msgSend)(
        bridge, selector, kind, header ?: @"", title ?: @"", subtitle ?: @"", progress, item, paused,
        done, total, finished, playing, start, end);
    YTKACELiveLogError(bridge);
    return shown;
}

static void YTKACELiveEnd(NSString *kind, double after) {
    Class bridge = YTKACELiveBridge();
    SEL selector = NSSelectorFromString(@"endKind:after:");
    if (![bridge respondsToSelector:selector]) return;
    ((void (*)(id, SEL, NSString *, double))objc_msgSend)(bridge, selector, kind, after);
}

static NSTimeInterval YTKACELiveEtaStart;
static NSUInteger YTKACELiveEtaStartDone;
static NSString *YTKACELiveEtaJob;

// Time left from the pace so far: a playlist from when it started (or
// resumed), a single download from when it began. Held back until there's
// enough to go on.
static NSString *YTKACELiveEstimate(BOOL batch, NSString *job, NSUInteger done,
                                    NSUInteger total, double progress) {
    NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    if (batch ? YTKACELiveEtaStart == 0.0 : ![job isEqual:YTKACELiveEtaJob]) {
        YTKACELiveEtaStart = now;
        YTKACELiveEtaStartDone = done;
        YTKACELiveEtaJob = batch ? nil : [job copy];
    }
    double span = batch ? (double)(total - MIN(YTKACELiveEtaStartDone, total)) : 1.0;
    double fraction = span > 0.0
        ? ((batch ? (double)(done - MIN(YTKACELiveEtaStartDone, done)) : 0.0) + progress) / span : 0.0;
    NSTimeInterval elapsed = now - YTKACELiveEtaStart;
    if (fraction < 0.03 || elapsed < 5.0) return nil;
    NSTimeInterval left = MAX(0.0, elapsed / fraction - elapsed);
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

static void YTKACEPushDownloadActivity(void) {
    YTKACELiveDownloadQueued = NO;
    YTKACELiveLastDownloadPush = CACurrentMediaTime();
    if (!YTKACEFeatureEnabled(YTKACELiveDownloadsKey)) return;
    NSDictionary *current = nil;
    for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        if (![job[@"failed"] boolValue] && [job[@"progress"] doubleValue] < 1.0 &&
            ![job[@"stage"] isEqual:YTKACELocalized(@"Cancelled")]) {
            current = job;
            break;
        }
    }
    BOOL batch = YTKACELiveBatchActive && YTKACELiveBatchTotal > 1;
    NSString *name = YTKACELiveBatchName.length != 0 ? YTKACELiveBatchName : YTKACEBrandName;
    if (current == nil && !YTKACELiveBatchActive) {
        if (!YTKACELiveDownloadShown) return;
        YTKACELiveDownloadShown = NO;
        NSUInteger total = MAX(YTKACELiveBatchTotal, (NSUInteger)1);
        NSString *title = total > 1
            ? [NSString stringWithFormat:YTKACELocalized(@"%lu videos downloaded"), (unsigned long)total]
            : YTKACELocalized(@"Download complete");
        YTKACELiveUpdate(@"download", name, title, @"", 1.0, -1.0, NO, (NSInteger)total, (NSInteger)total,
                         YES, NO, nil, nil);
        YTKACELiveEnd(@"download", 8.0);
        YTKACELiveBatchTotal = 0;
        YTKACELiveEtaStart = 0.0;
        YTKACELiveEtaJob = nil;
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
    BOOL paused = YTKACEDownloadsPaused();
    NSString *eta = paused ? nil : YTKACELiveEstimate(batch, current[@"identifier"], done, total, progress);
    NSString *detail = paused ? YTKACELocalized(@"Paused") : (eta ?: ([stage length] != 0 ? stage : nil));
    NSString *subtitle = detail != nil
        ? [NSString stringWithFormat:@"%ld%% · %@", (long)(overall * 100.0), detail]
        : [NSString stringWithFormat:@"%ld%%", (long)(overall * 100.0)];
    if (YTKACELiveUpdate(@"download", header, current[@"title"], subtitle, overall,
                         batch ? progress : -1.0, paused, (NSInteger)done,
                         (NSInteger)total, NO, NO, nil, nil)) {
        YTKACELiveDownloadShown = YES;
    }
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
        // A new or resumed playlist times itself from here.
        if (active && !YTKACELiveBatchActive) YTKACELiveEtaStart = 0.0;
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
    YTKACELivePlayingShown = YTKACELiveUpdate(@"playing", header, title, @"",
        duration > 0.0 ? elapsed / duration : 0.0, -1.0, NO, 0, 0, NO, playing, start, end);
}

void YTKACELiveActivityDownloadsStopped(void) {
    YTKACELiveEnd(@"download", 0.0);
    YTKACELiveDownloadShown = NO;
    YTKACELiveBatchActive = NO;
    YTKACELiveBatchTotal = 0;
    YTKACELiveEtaStart = 0.0;
    YTKACELiveEtaJob = nil;
}

// Time spent paused doesn't count toward the estimate.
static NSTimeInterval YTKACELivePauseStart;

void YTKACEInstallLiveActivities(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEDownloadsPauseDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
        if (YTKACEDownloadsPaused()) {
            YTKACELivePauseStart = now;
        } else if (YTKACELivePauseStart > 0.0) {
            if (YTKACELiveEtaStart > 0.0) YTKACELiveEtaStart += now - YTKACELivePauseStart;
            YTKACELivePauseStart = 0.0;
        }
        YTKACEScheduleDownloadActivity();
    }];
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

#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../Downloads/DownloadProgressView.h"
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
                             double progress, double item, BOOL paused, NSInteger skip, double speed,
                             NSInteger done, NSInteger total, BOOL finished, BOOL playing,
                             NSDate *start, NSDate *end) {
    Class bridge = YTKACELiveBridge();
    SEL selector = NSSelectorFromString(
        @"updateKind:header:title:subtitle:progress:item:paused:skip:speed:done:total:finished:playing:start:end:");
    if (![bridge respondsToSelector:selector]) return NO;
    BOOL shown = ((BOOL (*)(id, SEL, NSString *, NSString *, NSString *, NSString *, double, double,
                            BOOL, NSInteger, double, NSInteger, NSInteger, BOOL, BOOL, NSDate *,
                            NSDate *))objc_msgSend)(
        bridge, selector, kind, header ?: @"", title ?: @"", subtitle ?: @"", progress, item, paused,
        skip, speed, done, total, finished, playing, start, end);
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
static NSTimeInterval YTKACELiveSecondsLeft(BOOL batch, NSString *job, NSUInteger done,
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
        // A post of a saved clip isn't a download of its own.
        if ([identifier hasPrefix:@"upload-"]) continue;
        NSString *state = [job[@"failed"] boolValue] ? @"failed"
            : ([job[@"stage"] isEqual:YTKACELocalized(@"Cancelled")] ? @"cancelled"
            : ([job[@"stage"] isEqual:YTKACELocalized(@"Complete")] ? @"complete" : @"running"));
        if ([state isEqualToString:YTKACELiveJobStates[identifier]]) continue;
        YTKACELiveJobStates[identifier] = state;
        if ([state isEqualToString:@"failed"]) {
            [YTKACELiveFailedJobs addObject:identifier];
        } else if ([state isEqualToString:@"complete"]) {
            YTKACELiveCompletedCount += 1;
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

static void YTKACEPushDownloadActivity(void) {
    YTKACELiveDownloadQueued = NO;
    YTKACELiveLastDownloadPush = CACurrentMediaTime();
    YTKACELiveRecordOutcomes();
    if (!YTKACEFeatureEnabled(YTKACELiveDownloadsKey)) {
        YTKACELiveResetOutcomes();
        return;
    }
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
        NSUInteger completed = YTKACELiveCompletedCount;
        NSUInteger failed = YTKACELiveFailedJobs.count;
        NSUInteger cancelled = YTKACELiveCancelledCount;
        NSString *failedID = failed == 1 ? YTKACELiveFailedJobs.anyObject : nil;
        YTKACELiveResetOutcomes();
        if (!YTKACELiveDownloadShown) return;
        YTKACELiveDownloadShown = NO;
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
        NSUInteger ended = MAX(completed + failed + cancelled, (NSUInteger)1);
        YTKACELiveUpdate(@"download", name, YTKACELiveOutcomeTitle(completed, failed, cancelled), reason,
                         1.0, -1.0, NO, 0, 0.0, (NSInteger)completed, (NSInteger)ended, YES, NO, nil, nil);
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
                         batch ? progress : -1.0, paused, 0, 0.0, (NSInteger)done,
                         (NSInteger)total, NO, NO, nil, nil)) {
        YTKACELiveDownloadShown = YES;
    }
}

NSDictionary *YTKACEDownloadOverview(void) {
    NSDictionary *current = nil;
    for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        if (![job[@"failed"] boolValue] && [job[@"progress"] doubleValue] < 1.0 &&
            ![job[@"stage"] isEqual:YTKACELocalized(@"Cancelled")]) {
            current = job;
            break;
        }
    }
    BOOL batch = YTKACELiveBatchActive && YTKACELiveBatchTotal > 1;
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
        @"name": YTKACELiveBatchName ?: @""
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
        // A new or resumed playlist times itself from here.
        if (active && !YTKACELiveBatchActive) YTKACELiveEtaStart = 0.0;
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
        fabs(speed - YTKACELivePlayingSpeed) < 0.01 && skip == YTKACELivePlayingSkip) return;
    YTKACELivePlayingSpeed = speed;
    YTKACELivePlayingSkip = skip;
    YTKACELivePlayingTitle = [title copy];
    YTKACELivePlayingState = playing;
    YTKACELivePlayingStart = start;
    NSString *artist = info[MPMediaItemPropertyArtist];
    NSString *header = [artist isKindOfClass:NSString.class] && artist.length != 0
        ? [NSString stringWithFormat:@"%@ · %@", YTKACELocalized(@"Now Playing"), artist]
        : YTKACELocalized(@"Now Playing");
    NSDate *end = start != nil ? [start dateByAddingTimeInterval:duration / rate] : nil;
    YTKACELivePlayingShown = YTKACELiveUpdate(@"playing", header, title, @"",
        duration > 0.0 ? elapsed / duration : 0.0, -1.0, NO, skip, speed, 0, 0, NO, playing, start, end);
}

void YTKACELiveActivityDownloadsStopped(void) {
    YTKACELiveEnd(@"download", 0.0);
    YTKACELiveRecordOutcomes();
    YTKACELiveResetOutcomes();
    YTKACELiveDownloadShown = NO;
    YTKACELiveBatchActive = NO;
    YTKACELiveBatchTotal = 0;
    YTKACELiveEtaStart = 0.0;
    YTKACELiveEtaJob = nil;
}

// Time spent paused doesn't count toward the estimate.
static NSTimeInterval YTKACELivePauseStart;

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
        // Outcomes are taken as the cards change; a held-back update may come
        // after a finished card has gone.
        YTKACELiveRecordOutcomes();
        YTKACEScheduleDownloadActivity();
    }];
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(__unused NSTimer *timer) {
        YTKACEPollNowPlaying();
    }];
}

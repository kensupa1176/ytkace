#import "DownloadControl.h"
#import "ClipUploader.h"
#import "DownloadCoordinator.h"
#import "DownloadLog.h"
#import "DownloadProgressView.h"
#import "../../YTKACE.h"

#import <CoreFoundation/CoreFoundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <netinet/in.h>

// Pausing suspends every download request where it is and holds new ones;
// resuming lets them all go on. The Live Activity's buttons reach here through
// Darwin notifications named after the app, so two copies don't control each
// other.

NSString *const YTKACEDownloadsPauseDidChangeNotification = @"YTKACEDownloadsPauseDidChange";

static NSMutableSet<NSURLSessionTask *> *YTKACEDownloadTaskSet;
static BOOL YTKACEPaused;
static NSUInteger YTKACEPauseCount;

static NSMutableSet<NSURLSessionTask *> *YTKACEDownloadTasks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        YTKACEDownloadTaskSet = [NSMutableSet set];
    });
    return YTKACEDownloadTaskSet;
}

static void YTKACEDropFinishedTasks(NSMutableSet<NSURLSessionTask *> *tasks) {
    [tasks filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURLSessionTask *task,
                                                                     __unused NSDictionary *bindings) {
        return task.state != NSURLSessionTaskStateCompleted &&
            task.state != NSURLSessionTaskStateCanceling;
    }]];
}

BOOL YTKACEDownloadsPaused(void) {
    NSMutableSet *tasks = YTKACEDownloadTasks();
    @synchronized (tasks) {
        return YTKACEPaused;
    }
}

static NSUInteger YTKACECurrentPauseCount(void) {
    NSMutableSet *tasks = YTKACEDownloadTasks();
    @synchronized (tasks) {
        return YTKACEPauseCount;
    }
}

void YTKACEStartDownloadTask(NSURLSessionTask *task) {
    if (task == nil) return;
    NSMutableSet<NSURLSessionTask *> *tasks = YTKACEDownloadTasks();
    @synchronized (tasks) {
        YTKACEDropFinishedTasks(tasks);
        [tasks addObject:task];
        if (!YTKACEPaused) [task resume];
    }
}

BOOL YTKACEWaitForDownloadRequest(dispatch_semaphore_t done, NSTimeInterval timeout) {
    for (;;) {
        NSUInteger pauses = YTKACECurrentPauseCount();
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(timeout * NSEC_PER_SEC))) == 0) {
            return YES;
        }
        if (!YTKACEDownloadsPaused() && YTKACECurrentPauseCount() == pauses) return NO;
    }
}

static void YTKACESetDownloadsPaused(BOOL paused) {
    NSMutableSet<NSURLSessionTask *> *tasks = YTKACEDownloadTasks();
    @synchronized (tasks) {
        if (YTKACEPaused == paused) return;
        YTKACEPaused = paused;
        if (paused) YTKACEPauseCount += 1;
        YTKACEDropFinishedTasks(tasks);
        for (NSURLSessionTask *task in tasks) {
            if (paused && task.state == NSURLSessionTaskStateRunning) {
                [task suspend];
            } else if (!paused && task.state == NSURLSessionTaskStateSuspended) {
                [task resume];
            }
        }
        YTKACEDownloadLog(@"control", @"%@ requests=%lu", paused ? @"paused" : @"resumed",
            (unsigned long)tasks.count);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:YTKACEDownloadsPauseDidChangeNotification object:nil];
    });
}

void YTKACEPauseDownloads(void) {
    YTKACESetDownloadsPaused(YES);
}

void YTKACEResumeDownloads(void) {
    YTKACESetDownloadsPaused(NO);
}

void YTKACEStopAllDownloads(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        YTKACEDownloadLog(@"control", @"stop all");
        YTKACEStopPlaylistDownload();
        YTKACELiveActivityDownloadsStopped();
        [YTKACEDownloadCoordinator.sharedCoordinator cancelAllJobs];
        YTKACECancelClipUploads();
        NSMutableSet<NSURLSessionTask *> *tasks = YTKACEDownloadTasks();
        @synchronized (tasks) {
            for (NSURLSessionTask *task in tasks) [task cancel];
            [tasks removeAllObjects];
        }
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"YTKACE.Pending.Downloads"];
        YTKACESetDownloadsPaused(NO);
    });
}

BOOL YTKACEConnected(void) {
    // No name in it to look up, so this never has to wait for an answer.
    struct sockaddr_in anywhere = {};
    anywhere.sin_len = sizeof(anywhere);
    anywhere.sin_family = AF_INET;
    SCNetworkReachabilityRef reachability = SCNetworkReachabilityCreateWithAddress(
        NULL, (const struct sockaddr *)&anywhere);
    if (reachability == NULL) return YES;
    SCNetworkReachabilityFlags flags = 0;
    const BOOL known = SCNetworkReachabilityGetFlags(reachability, &flags);
    CFRelease(reachability);
    if (!known) return YES;
    if ((flags & kSCNetworkReachabilityFlagsReachable) == 0) return NO;
    // One that is made as soon as it's used, a VPN's or the phone's, is there.
    return (flags & kSCNetworkReachabilityFlagsConnectionRequired) == 0 ||
        (flags & kSCNetworkReachabilityFlagsIsWWAN) != 0 ||
        ((flags & (kSCNetworkReachabilityFlagsConnectionOnDemand |
                   kSCNetworkReachabilityFlagsConnectionOnTraffic)) != 0 &&
         (flags & kSCNetworkReachabilityFlagsInterventionRequired) == 0);
}

static char YTKACEDownloadControlObserver;

static void YTKACEDownloadControlReceived(__unused CFNotificationCenterRef center,
                                          __unused void *observer, CFNotificationName name,
                                          __unused const void *object,
                                          __unused CFDictionaryRef userInfo) {
    NSString *action = [(__bridge NSString *)name pathExtension];
    dispatch_async(dispatch_get_main_queue(), ^{
        YTKACEDownloadLog(@"control", @"live activity %@", action);
        if ([action isEqualToString:@"pause"]) {
            YTKACEPauseDownloads();
        } else if ([action isEqualToString:@"resume"]) {
            YTKACEResumeDownloads();
        } else if ([action isEqualToString:@"stop"]) {
            YTKACEStopAllDownloads();
        }
    });
}

void YTKACEInstallDownloadControls(void) {
    NSString *prefix = [NSString stringWithFormat:@"%@.ytkace.downloads.",
                        NSBundle.mainBundle.bundleIdentifier ?: @"com.google.ios.youtube"];
    for (NSString *action in @[@"pause", @"resume", @"stop"]) {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            &YTKACEDownloadControlObserver, YTKACEDownloadControlReceived,
            (__bridge CFStringRef)[prefix stringByAppendingString:action], NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    // A pause outlives nothing: once every download is gone, the next one
    // starts normally.
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEDownloadJobsDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        if (YTKACEDownloadsPaused() && !YTKACEPlaylistDownloadIsRunning() &&
            !YTKACEResumingDownloads() && !YTKACEClipUploadsActive() &&
            YTKACEDownloadCoordinator.sharedCoordinator.activeJobCount == 0) {
            YTKACEResumeDownloads();
        }
    }];
}

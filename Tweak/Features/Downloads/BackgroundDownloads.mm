#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "DownloadCoordinator.h"
#import "DownloadLog.h"
#import "DownloadProgressView.h"
#import "ClipUploader.h"

#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>

// iOS suspends YouTube a few seconds after it leaves the screen, which stops
// downloads. While one runs, silence plays (mixed with other apps' audio) so
// the app keeps running, the same way background playback does.

static NSString *const YTKACEKeepRunningKey = @"YTKACE.Preference.Downloads.KeepRunning";

static AVAudioPlayer *YTKACESilencePlayer;
static NSTimer *YTKACEKeepAliveTimer;
static UIBackgroundTaskIdentifier YTKACEKeepAliveTask = UIBackgroundTaskInvalid;
static AVAudioSessionCategory YTKACESavedCategory;
static AVAudioSessionMode YTKACESavedMode;
static AVAudioSessionCategoryOptions YTKACESavedOptions;
static BOOL YTKACEPlaylistDownloading;
// Since when the playlist has been without a connection; 0 with one. In the
// background, YouTube is kept awake for that so long and no longer.
static NSTimeInterval YTKACEPlaylistHeldSince;
static const NSTimeInterval YTKACEPlaylistHeldLimit = 10.0 * 60.0;

static void YTKACEBeginKeepAlive(void);

void YTKACESetPlaylistDownloadHeld(BOOL held) {
    if (held == YTKACEPlaylistDownloadIsHeld()) return;
    YTKACEPlaylistHeldSince = held ? NSDate.timeIntervalSinceReferenceDate : 0.0;
    // It had been let go, and something else kept YouTube awake until now.
    if (!held && UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
        YTKACEBeginKeepAlive();
    }
    // For what shows how it's going: there may be no card to tell it.
    [NSNotificationCenter.defaultCenter
        postNotificationName:YTKACEDownloadJobsDidChangeNotification object:nil];
}

BOOL YTKACEPlaylistDownloadIsHeld(void) {
    return YTKACEPlaylistHeldSince != 0.0;
}

BOOL YTKACEPlaylistDownloadIsLetGo(void) {
    return YTKACEPlaylistHeldSince != 0.0 &&
        NSDate.timeIntervalSinceReferenceDate - YTKACEPlaylistHeldSince >= YTKACEPlaylistHeldLimit;
}

void YTKACESetPlaylistDownloadRunning(BOOL running) {
    YTKACEPlaylistDownloading = running;
    if (running) return;
    YTKACESetPlaylistDownloadHeld(NO);
    // For what waits for the downloads to be over: the last of it may not have
    // had a card.
    [NSNotificationCenter.defaultCenter
        postNotificationName:YTKACEDownloadJobsDidChangeNotification object:nil];
}

BOOL YTKACEPlaylistDownloadIsRunning(void) {
    return YTKACEPlaylistDownloading;
}

static BOOL YTKACEDownloadsBusy(void) {
    const BOOL playlist = YTKACEPlaylistDownloading && !YTKACEPlaylistDownloadIsLetGo();
    // Between two that are taken up again there is a moment with none running.
    // Beside a playlist, it's the playlist that counts.
    const BOOL resuming = !YTKACEPlaylistDownloading && YTKACEResumingDownloads() &&
        !YTKACEResumedDownloadIsHeld();
    return playlist || resuming || YTKACEClipUploadsActive() ||
        YTKACEDownloadCoordinator.sharedCoordinator.activeJobCount != 0;
}

// YouTube's own audio already keeps the app running.
static BOOL YTKACEYouTubePlaying(void) {
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    return [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue] > 0.0 &&
        YTKACESilencePlayer == nil;
}

static NSData *YTKACESilenceWAV(void) {
    const uint32_t sampleRate = 8000;
    const uint32_t samples = sampleRate;
    const uint32_t dataSize = samples * 2;
    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
    uint32_t chunkSize = 36 + dataSize, formatSize = 16, byteRate = sampleRate * 2;
    uint16_t format = 1, channels = 1, blockAlign = 2, bits = 16;
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&chunkSize length:4];
    [wav appendBytes:"WAVEfmt " length:8];
    [wav appendBytes:&formatSize length:4];
    [wav appendBytes:&format length:2];
    [wav appendBytes:&channels length:2];
    [wav appendBytes:&sampleRate length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&blockAlign length:2];
    [wav appendBytes:&bits length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataSize length:4];
    [wav increaseLengthBy:dataSize];
    return wav;
}

static void YTKACEStartSilence(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    if (YTKACESilencePlayer != nil) {
        if (YTKACESilencePlayer.playing) return;
        // A call or an alarm has stopped it.
        [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault
                     options:AVAudioSessionCategoryOptionMixWithOthers error:nil];
        [session setActive:YES error:nil];
        [YTKACESilencePlayer play];
        return;
    }
    if (YTKACEYouTubePlaying()) return;
    YTKACESavedCategory = session.category;
    YTKACESavedMode = session.mode;
    YTKACESavedOptions = session.categoryOptions;
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionMixWithOthers
                   error:&error];
    [session setActive:YES error:nil];
    YTKACESilencePlayer = [[AVAudioPlayer alloc] initWithData:YTKACESilenceWAV() error:&error];
    YTKACESilencePlayer.numberOfLoops = -1;
    YTKACESilencePlayer.volume = 0.0;
    BOOL playing = [YTKACESilencePlayer play];
    YTKACEDownloadLog(@"background", @"keep running started=%d error=%@", playing,
                      error.localizedDescription ?: @"none");
}

static void YTKACEStopSilence(void) {
    if (YTKACESilencePlayer == nil) return;
    [YTKACESilencePlayer stop];
    YTKACESilencePlayer = nil;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    if ((session.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers) != 0 &&
        YTKACESavedCategory != nil) {
        [session setCategory:YTKACESavedCategory mode:YTKACESavedMode
                     options:YTKACESavedOptions error:nil];
    }
    if (!YTKACEYouTubePlaying()) {
        [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                     error:nil];
    }
    YTKACEDownloadLog(@"background", @"keep running stopped");
}

static void YTKACEEndKeepAlive(void) {
    [YTKACEKeepAliveTimer invalidate];
    YTKACEKeepAliveTimer = nil;
    YTKACEStopSilence();
    if (YTKACEKeepAliveTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:YTKACEKeepAliveTask];
        YTKACEKeepAliveTask = UIBackgroundTaskInvalid;
    }
}

static void YTKACECheckKeepAlive(void) {
    static BOOL waited;
    const BOOL away = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
    if (!away || !YTKACEDownloadsBusy()) {
        // The Live Activity stays as it is once YouTube sleeps, and shows an end
        // a moment later: it gets until the next look. That the playlist has been
        // let go, it has to be told.
        const BOOL waits = away && !waited;
        waited = waits;
        if (!waits) {
            YTKACEEndKeepAlive();
        } else if (YTKACEPlaylistDownloadIsLetGo()) {
            [NSNotificationCenter.defaultCenter
                postNotificationName:YTKACEDownloadJobsDidChangeNotification object:nil];
        }
        return;
    }
    waited = NO;
    if (YTKACEYouTubePlaying()) {
        YTKACEStopSilence();
    } else {
        YTKACEStartSilence();
    }
}

static void YTKACEBeginKeepAlive(void) {
    if (!YTKACEFeatureEnabled(YTKACEKeepRunningKey) || !YTKACEDownloadsBusy()) return;
    if (YTKACEKeepAliveTask == UIBackgroundTaskInvalid) {
        YTKACEKeepAliveTask = [UIApplication.sharedApplication
            beginBackgroundTaskWithName:@"YTKACE downloads" expirationHandler:^{
                if (YTKACEKeepAliveTask == UIBackgroundTaskInvalid) return;
                [UIApplication.sharedApplication endBackgroundTask:YTKACEKeepAliveTask];
                YTKACEKeepAliveTask = UIBackgroundTaskInvalid;
            }];
    }
    YTKACECheckKeepAlive();
    if (YTKACEKeepAliveTimer == nil) {
        YTKACEKeepAliveTimer = [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES
                                                                 block:^(__unused NSTimer *timer) {
            YTKACECheckKeepAlive();
        }];
    }
}

void YTKACEInstallBackgroundDownloads(void) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        YTKACEBeginKeepAlive();
    }];
    [center addObserverForName:UIApplicationWillEnterForegroundNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        YTKACEEndKeepAlive();
    }];
    [center addObserverForName:AVAudioSessionInterruptionNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        if ([note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] ==
                AVAudioSessionInterruptionTypeEnded && YTKACEKeepAliveTimer != nil) YTKACECheckKeepAlive();
    }];
}

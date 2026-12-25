#import "ClipUploader.h"
#import "DownloadControl.h"
#import "DownloadLog.h"
#import "DownloadProgressView.h"
#import "FFmpegMuxer.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Uploads go the way YouTube's own app uploads: the file to Scotty
// (upload.youtube.com), then upload/createvideo with the title, description
// and privacy, signed in as the account YouTube is using.

// How YouTube is asked for the video. First with one plain request that has all
// there is to say about it. The app's own requests can carry a proof that they
// come from the app, which that one hasn't got; so where it's turned down, the
// app's own part for it asks instead: with the title and the privacy put into
// its request, and if that isn't taken either, just as the app always asks, for
// a private draft that is given its title and privacy afterwards.
typedef NS_ENUM(NSInteger, YTKACEPostWay) {
    YTKACEPostWayPlain = 0,
    YTKACEPostWayApp,
    YTKACEPostWayAppDraft,
};

static NSString *const YTKACEClipPrivacyKey = @"YTKACE.Preference.Clips.Privacy";
static NSString *const YTKACEClipTitleKey = @"YTKACE.Preference.Clips.TitleTemplate";
static NSString *const YTKACEClipDescriptionKey = @"YTKACE.Preference.Clips.DescriptionTemplate";
static NSString *const YTKACEClipShortsTagKey = @"YTKACE.Preference.Clips.ShortsTag";

// The longest title YouTube takes.
static const NSUInteger YTKACEClipTitleLimit = 100;

// Hidden pictures at a file's start that are worth encoding it again for:
// more than one or two, which is as far as sound and picture can be apart
// without it showing.
static const NSTimeInterval YTKACEPostHiddenLimit = 0.05;
static const NSUInteger YTKACEPostEncodeTries = 5;

// What each post under way is at: the encoding or the request being made,
// NSNull between two, waiting for YouTube to be on the screen, or cancelled.
static NSString *const YTKACEPostWaiting = @"waiting";
static NSString *const YTKACEPostCancelled = @"cancelled";

static NSMutableDictionary<NSString *, id> *YTKACEPosts(void) {
    static NSMutableDictionary<NSString *, id> *posts;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        posts = [NSMutableDictionary dictionary];
    });
    return posts;
}

// Puts down what a post is at now. NO when it was cancelled: nothing more is to
// be done for it.
static BOOL YTKACEPostGoesOn(NSString *identifier, id work) {
    NSMutableDictionary<NSString *, id> *posts = YTKACEPosts();
    @synchronized (posts) {
        if ([YTKACEPostCancelled isEqual:posts[identifier]]) return NO;
        posts[identifier] = work ?: NSNull.null;
        return YES;
    }
}

BOOL YTKACECancelClipUpload(NSString *identifier) {
    if (![identifier hasPrefix:@"upload-"]) return NO;
    NSMutableDictionary<NSString *, id> *posts = YTKACEPosts();
    id work = nil;
    @synchronized (posts) {
        work = posts[identifier];
        if (work != nil) posts[identifier] = YTKACEPostCancelled;
    }
    YTKACEDownloadLog(identifier, @"post cancelled");
    // What's under way ends with an error and the post with it; between two,
    // the next one isn't started. Either way it ends in YTKACEFinishPost.
    if ([work isKindOfClass:AVAssetExportSession.class]) [(AVAssetExportSession *)work cancelExport];
    else if ([work respondsToSelector:@selector(cancel)]) [(NSURLSessionTask *)work cancel];
    return YES;
}

void YTKACECancelClipUploads(void) {
    NSMutableDictionary<NSString *, id> *posts = YTKACEPosts();
    NSArray<NSString *> *identifiers = nil;
    @synchronized (posts) {
        identifiers = posts.allKeys;
    }
    for (NSString *identifier in identifiers) YTKACECancelClipUpload(identifier);
}

NSTimeInterval YTKACEParseClipTime(NSString *text) {
    NSString *clean = [[text stringByReplacingOccurrencesOfString:@"：" withString:@":"]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (clean.length == 0) return -1.0;
    NSArray<NSString *> *parts = [clean componentsSeparatedByString:@":"];
    if (parts.count > 3) return -1.0;
    NSTimeInterval total = 0.0;
    for (NSString *part in parts) {
        NSScanner *scanner = [NSScanner scannerWithString:part];
        double value = 0.0;
        if (part.length == 0 || ![scanner scanDouble:&value] || !scanner.isAtEnd || value < 0.0) return -1.0;
        total = total * 60.0 + value;
    }
    return total;
}

NSString *YTKACEClipTimeText(NSTimeInterval seconds) {
    long total = lround(MAX(0.0, seconds));
    if (total >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", total / 3600, total / 60 % 60, total % 60];
    return [NSString stringWithFormat:@"%ld:%02ld", total / 60, total % 60];
}

BOOL YTKACEClipUploadsActive(void) {
    NSMutableDictionary<NSString *, id> *posts = YTKACEPosts();
    @synchronized (posts) {
        // One that waits for YouTube to be opened doesn't keep it running.
        for (id work in posts.allValues) {
            if (![YTKACEPostWaiting isEqual:work]) return YES;
        }
        return NO;
    }
}

static NSString *YTKACEFillTemplate(NSString *pattern, NSDictionary *info) {
    // The range sheet fills the title in again at every move of a handle.
    static NSDateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSDateFormatter new];
        // The year stays 2026 on an iPhone set to the Japanese calendar.
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"yyyy/MM/dd";
    });
    NSString *videoID = info[@"videoID"] ?: @"";
    NSDictionary<NSString *, NSString *> *values = @{
        @"{title}": info[@"title"] ?: @"",
        @"{channel}": info[@"author"] ?: @"",
        @"{url}": videoID.length != 0 ? [@"https://youtu.be/" stringByAppendingString:videoID] : @"",
        @"{start}": YTKACEClipTimeText([info[@"start"] doubleValue]),
        @"{end}": YTKACEClipTimeText([info[@"end"] doubleValue]),
        @"{date}": [formatter stringFromDate:NSDate.date]
    };
    NSString *text = pattern ?: @"";
    for (NSString *token in values) {
        text = [text stringByReplacingOccurrencesOfString:token withString:values[token]];
    }
    // The settings field is one line; <br> or \n starts a new one.
    text = [text stringByReplacingOccurrencesOfString:@"<br>" withString:@"\n"];
    return [text stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
}

// Never through the middle of an emoji: half of one can't be sent.
static NSString *YTKACETitleCut(NSString *title, NSUInteger limit) {
    if (title.length <= limit) return title;
    return [title substringToIndex:[title rangeOfComposedCharacterSequenceAtIndex:limit].location];
}

// One line, and without the two characters YouTube refuses in a title.
static NSString *YTKACETitleText(id value) {
    if (![value isKindOfClass:NSString.class]) return @"";
    NSString *text = [[(NSString *)value componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]
        componentsJoinedByString:@" "];
    text = [text stringByReplacingOccurrencesOfString:@"<" withString:@"＜"];
    text = [text stringByReplacingOccurrencesOfString:@">" withString:@"＞"];
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

static NSString *YTKACEClipTitlePattern(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *pattern = [defaults stringForKey:YTKACEClipTitleKey];
    // Emptied in the settings is the one it came with, as the row shows.
    return pattern.length != 0 ? pattern
        : [defaults volatileDomainForName:NSRegistrationDomain][YTKACEClipTitleKey];
}

NSString *YTKACEClipTitleRange(NSDictionary *info) {
    NSString *pattern = YTKACEClipTitlePattern();
    const NSRange start = [pattern rangeOfString:@"{start}"];
    const NSRange end = [pattern rangeOfString:@"{end}" options:NSBackwardsSearch];
    if (start.length == 0 || end.length == 0 || end.location < start.location) return nil;
    return YTKACETitleText(
        YTKACEFillTemplate([pattern substringWithRange:NSUnionRange(start, end)], info));
}

NSString *YTKACEClipAutomaticTitle(NSDictionary *info) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *pattern = YTKACEClipTitlePattern();
    NSString *title = YTKACETitleText(YTKACEFillTemplate(pattern, info));
    // Often there already: a Short's own title tends to have it.
    const BOOL tagged = [title rangeOfString:@"#Shorts" options:NSCaseInsensitiveSearch].location != NSNotFound;
    NSString *tag = [defaults boolForKey:YTKACEClipShortsTagKey] && !tagged ? @" #Shorts" : @"";
    const NSUInteger limit = YTKACEClipTitleLimit - tag.length;
    NSString *source = YTKACETitleText(info[@"title"]);
    if (title.length > limit) {
        // Too long: the video's title is what gives way, not the range after it.
        const NSUInteger over = title.length - limit + 1;
        if (source.length > over) {
            NSMutableDictionary *shorter = [info mutableCopy];
            shorter[@"title"] = [YTKACETitleCut(source, source.length - over) stringByAppendingString:@"…"];
            title = YTKACETitleText(YTKACEFillTemplate(pattern, shorter));
        }
    }
    if (title.length == 0) title = source.length != 0 ? source : YTKACELocalized(@"Clip");
    return [YTKACETitleCut(title, limit) stringByAppendingString:tag];
}

NSInteger YTKACEClipDefaultPrivacy(void) {
    return MIN(MAX([NSUserDefaults.standardUserDefaults integerForKey:YTKACEClipPrivacyKey], 0), 2);
}

static id YTKACEFindKey(id node, NSString *key, NSUInteger depth) {
    if (depth > 12) return nil;
    if ([node isKindOfClass:NSDictionary.class]) {
        id value = ((NSDictionary *)node)[key];
        if (value != nil) return value;
        for (id child in ((NSDictionary *)node).allValues) {
            id found = YTKACEFindKey(child, key, depth + 1);
            if (found != nil) return found;
        }
    } else if ([node isKindOfClass:NSArray.class]) {
        for (id child in (NSArray *)node) {
            id found = YTKACEFindKey(child, key, depth + 1);
            if (found != nil) return found;
        }
    }
    return nil;
}

@interface YTKACEClipUploadDelegate : NSObject <NSURLSessionTaskDelegate, NSURLSessionDataDelegate>
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, strong) NSMutableData *body;
@property(nonatomic, copy) void (^done)(NSData *body, NSHTTPURLResponse *response, NSError *error);
@end

@implementation YTKACEClipUploadDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
   didSendBodyData:(int64_t)bytesSent totalBytesSent:(int64_t)totalBytesSent
totalBytesExpectedToSend:(int64_t)totalBytesExpectedToSend {
    (void)session; (void)task; (void)bytesSent;
    if (totalBytesExpectedToSend <= 0) return;
    [YTKACEDownloadProgressView.sharedView updateJob:self.identifier
        stage:YTKACELocalized(@"Uploading to YouTube")
        progress:(double)totalBytesSent / (double)totalBytesExpectedToSend
        downloadedBytes:totalBytesSent totalBytes:totalBytesExpectedToSend];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    (void)session; (void)dataTask;
    if (self.body == nil) self.body = [NSMutableData data];
    [self.body appendData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    [session finishTasksAndInvalidate];
    NSHTTPURLResponse *response = [task.response isKindOfClass:NSHTTPURLResponse.class]
        ? (NSHTTPURLResponse *)task.response : nil;
    if (self.done != nil) self.done(self.body, response, error);
    self.done = nil;
}
@end

// One post, from the file to the video. How far it got stays with it, so that
// trying again goes on from there.
@interface YTKACEClipPost : NSObject
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, strong) NSURL *file;
@property(nonatomic, copy) NSDictionary *info;
@property(nonatomic, copy) NSDictionary<NSString *, id> *account;
// Our name for the upload, and YouTube's for the file once it has all of it.
@property(nonatomic, copy) NSString *uploadID;
@property(nonatomic, copy) NSString *resourceID;
@property(nonatomic, assign) YTKACEPostWay way;
// The draft YouTube made, while it has no title and privacy yet.
@property(nonatomic, copy) NSString *draftID;
// YouTube was asked for the video, and no answer said whether it made it.
@property(nonatomic, assign) BOOL unanswered;
// The same of the draft's title and privacy: it may be a video like any other
// by now, and public.
@property(nonatomic, assign) BOOL namingUnanswered;
// The app's part that is asking, which nothing else keeps, and a number for
// each time, so that an answer that comes too late is known as one.
@property(nonatomic, strong) id service;
@property(nonatomic, assign) NSUInteger round;
@end

@implementation YTKACEClipPost
@end

static void YTKACEStartPost(YTKACEClipPost *post);

static NSMutableURLRequest *YTKACEUploadRequest(NSString *url, NSDictionary<NSString *, id> *account) {
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"21.47.6";
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 60.0;
    YTKACESignRequest(request, account);
    [request setValue:[NSString stringWithFormat:
        @"com.google.ios.youtube/%@ (iPhone16,2; U; CPU iOS 18_6 like Mac OS X; en_US)", version]
        forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"5" forHTTPHeaderField:@"X-Youtube-Client-Name"];
    [request setValue:version forHTTPHeaderField:@"X-Youtube-Client-Version"];
    return request;
}

#pragma mark - Failing, and trying again

// Posts that failed, kept for their card's retry button.
static NSMutableDictionary<NSString *, YTKACEClipPost *> *YTKACEFailedPosts;
static BOOL YTKACEFailedPostPruneScheduled;

// A post whose card was dismissed can't be retried, so its file goes.
static void YTKACEPruneFailedPosts(void) {
    YTKACEFailedPostPruneScheduled = NO;
    if (YTKACEFailedPosts.count == 0) return;
    NSMutableSet<NSString *> *shown = [NSMutableSet set];
    for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        id identifier = job[@"identifier"];
        if ([identifier isKindOfClass:NSString.class]) [shown addObject:identifier];
    }
    for (NSString *identifier in YTKACEFailedPosts.allKeys) {
        if ([shown containsObject:identifier]) continue;
        YTKACEClipPost *post = YTKACEFailedPosts[identifier];
        [YTKACEFailedPosts removeObjectForKey:identifier];
        [NSFileManager.defaultManager removeItemAtURL:post.file error:nil];
        YTKACEDownloadLog(identifier, @"failed post dismissed");
    }
}

static void YTKACEKeepFailedPost(YTKACEClipPost *post) {
    if (YTKACEFailedPosts == nil) {
        YTKACEFailedPosts = [NSMutableDictionary dictionary];
        // Checked a moment after the cards change: retrying takes the card
        // down just before it posts again.
        [NSNotificationCenter.defaultCenter
            addObserverForName:YTKACEDownloadJobsDidChangeNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            if (YTKACEFailedPosts.count == 0 || YTKACEFailedPostPruneScheduled) return;
            YTKACEFailedPostPruneScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                YTKACEPruneFailedPosts();
            });
        }];
    }
    YTKACEFailedPosts[post.identifier] = post;
}

BOOL YTKACERetryClipUpload(NSString *identifier) {
    if (![identifier hasPrefix:@"upload-"]) return NO;
    YTKACEClipPost *post = YTKACEFailedPosts[identifier];
    [YTKACEFailedPosts removeObjectForKey:identifier];
    if (post == nil || ![NSFileManager.defaultManager fileExistsAtPath:post.file.path]) {
        YTKACEDownloadLog(identifier, @"retry post: file gone");
        YTKACEShowNotice(YTKACELocalized(@"The file to post is no longer there."));
        return YES;
    }
    YTKACEDownloadLog(identifier, @"retrying post sent=%d unanswered=%d way=%ld draft=%d", post.resourceID.length != 0,
                      post.unanswered, (long)post.way, post.draftID.length != 0);
    YTKACEStartPost(post);
    return YES;
}

// Why a post stopped, in words: what iOS says when it couldn't be sent, or what
// to do about YouTube turning it down. The step and the number, to look it up
// by, come last.
static NSString *YTKACEPostFailure(NSError *error, NSString *step, NSInteger status) {
    if (error != nil) return error.localizedDescription;
    NSString *where = [NSString stringWithFormat:@"%@ %ld", step, (long)status];
    NSString *why = nil;
    // The file went up with this same sign-in, so it isn't what's wrong after it.
    const BOOL creating = [step isEqualToString:@"createvideo"];
    if (status == 401 || (status == 403 && !creating)) {
        why = YTKACELocalized(@"YouTube didn't accept the sign-in. Play any video, then try again.");
    } else if (status == 429 || status >= 500) {
        why = YTKACELocalized(@"YouTube is busy. Wait a moment, then try again.");
    } else if (creating && status >= 400) {
        why = YTKACELocalized(@"YouTube didn't take it, whichever way it was asked. Its answer is in settings: Downloads, then Diagnostic Log.");
    }
    return why != nil ? [NSString stringWithFormat:@"%@ (%@)", why, where]
        : [NSString stringWithFormat:YTKACELocalized(@"YouTube turned it down (%@)."), where];
}

// It stays until it's closed: minutes may have gone by since anyone looked at
// the phone, and the card has room for the first few words only.
void YTKACESayAboutPost(NSString *title, NSString *message) {
    YTKACEWhenOnScreen(^{
        if (message.length != 0 && YTKACEShowYouTubeDialog(title, message)) return;
        YTKACEShowNotice(message.length != 0
            ? [NSString stringWithFormat:@"%@\n%@", title, message] : title);
    });
}

static void YTKACEFinishPost(YTKACEClipPost *post, NSString *videoID, NSString *failure) {
    NSString *identifier = post.identifier;
    NSMutableDictionary<NSString *, id> *posts = YTKACEPosts();
    BOOL cancelled = NO;
    @synchronized (posts) {
        cancelled = videoID.length == 0 && [YTKACEPostCancelled isEqual:posts[identifier]];
        [posts removeObjectForKey:identifier];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        // A failed post keeps its file for the card's retry button.
        BOOL kept = videoID.length == 0 && !cancelled &&
            [NSFileManager.defaultManager fileExistsAtPath:post.file.path];
        if (kept) {
            YTKACEKeepFailedPost(post);
        } else {
            [NSFileManager.defaultManager removeItemAtURL:post.file error:nil];
        }
        if (videoID.length != 0) {
            NSString *link = [@"https://youtu.be/" stringByAppendingString:videoID];
            YTKACEDownloadLog(identifier, @"uploaded video=%@", videoID);
            [YTKACEDownloadProgressView.sharedView finishJob:identifier success:YES
                message:YTKACELocalized(@"Complete")];
            // Away from the screen the link can't be copied, nor this be seen.
            YTKACEWhenOnScreen(^{
                UIPasteboard.generalPasteboard.string = link;
                YTKACEShowNotice(YTKACELocalized(@"Posted to YouTube. The link is copied."));
            });
        } else if (cancelled) {
            [YTKACEDownloadProgressView.sharedView finishJob:identifier success:NO
                message:YTKACELocalized(@"Cancelled")];
            // Too late to keep it off YouTube altogether, or maybe so.
            if (post.draftID.length != 0 && !post.namingUnanswered) {
                YTKACESayAboutPost(YTKACELocalized(@"Cancelled"), YTKACELocalized(
                    @"The video stays on YouTube as a private draft. You can delete it in YouTube Studio."));
            } else if (post.unanswered || post.namingUnanswered) {
                YTKACESayAboutPost(YTKACELocalized(@"Cancelled"), YTKACELocalized(
                    @"It may have been posted all the same. Look at your channel before you try again."));
            }
        } else {
            YTKACEDownloadLog(identifier, @"upload failed %@", failure ?: @"");
            [YTKACEDownloadProgressView.sharedView finishJob:identifier success:NO
                message:[failure stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
                    ?: YTKACELocalized(@"Failed")];
            YTKACESayAboutPost(YTKACELocalized(@"Couldn't post to YouTube."), failure);
        }
    });
}

#pragma mark - Making the file ready

// Encoding leaves out what can't be read here, without a word.
static BOOL YTKACECanEncode(AVAsset *asset) {
    BOOL pictures = NO;
    for (AVAssetTrack *track in asset.tracks) {
        const BOOL video = [track.mediaType isEqualToString:AVMediaTypeVideo];
        if (!video && ![track.mediaType isEqualToString:AVMediaTypeAudio]) continue;
        if (!track.decodable) return NO;
        pictures = pictures || video;
    }
    return pictures;
}

static BOOL YTKACEEncodedWhole(AVAsset *asset, NSURL *encoded) {
    AVURLAsset *result = [AVURLAsset assetWithURL:encoded];
    for (AVMediaType type in @[AVMediaTypeVideo, AVMediaTypeAudio]) {
        if ([asset tracksWithMediaType:type].count != 0 && [result tracksWithMediaType:type].count == 0) return NO;
    }
    return fabs(CMTimeGetSeconds(asset.duration) - CMTimeGetSeconds(result.duration)) < 1.0;
}

// A range that doesn't start on a keyframe is cut with the pictures from the
// keyframe on still in the file, hidden by an edit list. YouTube asks for files
// without one: where it isn't followed, those pictures show, and the sound runs
// ahead of them. So they are taken out of a post, which does mean encoding it.
// Where that can't be done, the file goes as it is.
static void YTKACETrimPost(YTKACEClipPost *post, NSUInteger attempt, dispatch_block_t then) {
    NSString *identifier = post.identifier;
    const NSTimeInterval hidden = [YTKACEFFmpegMuxer hiddenStartOfVideoURL:post.file];
    if (hidden < YTKACEPostHiddenLimit) {
        then();
        return;
    }
    AVURLAsset *asset = [AVURLAsset assetWithURL:post.file];
    AVAssetExportSession *exporter = nil;
    if (attempt < YTKACEPostEncodeTries && YTKACECanEncode(asset)) {
        const BOOL HDR = [[asset tracksWithMediaType:AVMediaTypeVideo].firstObject
            hasMediaCharacteristic:AVMediaCharacteristicContainsHDRVideo];
        exporter = [[AVAssetExportSession alloc] initWithAsset:asset
            presetName:HDR ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality];
    }
    if (exporter == nil) {
        YTKACEDownloadLog(identifier, @"post keeps %.2f s hidden, can't encode it", hidden);
        then();
        return;
    }
    NSURL *encoded = [post.file.URLByDeletingLastPathComponent URLByAppendingPathComponent:
        [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"mp4"]];
    exporter.outputURL = encoded;
    exporter.outputFileType = AVFileTypeMPEG4;
    exporter.shouldOptimizeForNetworkUse = YES;
    if (!YTKACEPostGoesOn(identifier, exporter)) {
        then();
        return;
    }
    const CFTimeInterval began = CACurrentMediaTime();
    dispatch_source_t watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(watch, DISPATCH_TIME_NOW, NSEC_PER_SEC / 4, NSEC_PER_SEC / 20);
    dispatch_source_set_event_handler(watch, ^{
        [YTKACEDownloadProgressView.sharedView updateJob:identifier stage:YTKACELocalized(@"Converting")
            progress:exporter.progress downloadedBytes:0 totalBytes:0];
    });
    dispatch_resume(watch);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        dispatch_source_cancel(watch);
        const BOOL whole = exporter.status == AVAssetExportSessionStatusCompleted &&
            YTKACEEncodedWhole(asset, encoded);
        YTKACEDownloadLog(identifier, @"post had %.2f s hidden, encoded=%d in %.1f s error=%@", hidden, whole,
            CACurrentMediaTime() - began, exporter.error.localizedDescription ?: @"none");
        if (whole) {
            [NSFileManager.defaultManager removeItemAtURL:post.file error:nil];
            post.file = encoded;
            then();
            return;
        }
        [NSFileManager.defaultManager removeItemAtURL:encoded error:nil];
        const BOOL interrupted = [exporter.error.domain isEqualToString:AVFoundationErrorDomain] &&
            exporter.error.code == AVErrorOperationInterrupted;
        dispatch_async(dispatch_get_main_queue(), ^{
            // iOS doesn't let an app that has left the screen encode: this
            // waits for it to be back, and starts over.
            const BOOL away = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
            const BOOL again = (interrupted || away) && YTKACEPostGoesOn(identifier, YTKACEPostWaiting);
            if (again) YTKACEDownloadLog(identifier, @"encoding waits for the screen away=%d", away);
            dispatch_block_t next = ^{
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    if (again) YTKACETrimPost(post, attempt + 1, then);
                    else then();
                });
            };
            if (again) YTKACEWhenOnScreen(next);
            else next();
        });
    }];
}

#pragma mark - Sending

// What YouTube calls the file it was sent, from the answer or its headers.
static NSString *YTKACEResourceID(NSHTTPURLResponse *response, NSData *body) {
    id json = body != nil ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
    id resource = YTKACEFindKey(json, @"scottyResourceId", 0);
    if ([resource isKindOfClass:NSDictionary.class]) resource = resource[@"id"];
    if (![resource isKindOfClass:NSString.class] || [resource length] == 0) {
        resource = [response valueForHTTPHeaderField:@"X-Goog-Upload-Header-Scotty-Resource-Id"];
    }
    return [resource length] != 0 ? resource : nil;
}

// Whether a request that ended with this never got to YouTube at all.
static BOOL YTKACENeverSent(NSError *error) {
    if (![error.domain isEqualToString:NSURLErrorDomain]) return NO;
    switch (error.code) {
        case NSURLErrorNotConnectedToInternet:
        case NSURLErrorDataNotAllowed:
        case NSURLErrorInternationalRoamingOff:
        case NSURLErrorCannotFindHost:
        case NSURLErrorDNSLookupFailed:
        case NSURLErrorCannotConnectToHost:
        case NSURLErrorSecureConnectionFailed:
            return YES;
        default:
            return NO;
    }
}

#pragma mark - Asking for the video

static NSString *YTKACEPostTitle(YTKACEClipPost *post) {
    NSString *title = YTKACETitleCut(YTKACETitleText(post.info[@"postTitle"]), YTKACEClipTitleLimit);
    return title.length != 0 ? title : YTKACEClipAutomaticTitle(post.info);
}

static NSString *YTKACEPostDescription(YTKACEClipPost *post) {
    NSString *text = YTKACEFillTemplate(
        [NSUserDefaults.standardUserDefaults stringForKey:YTKACEClipDescriptionKey], post.info);
    // Refused here too, as in a title.
    text = [text stringByReplacingOccurrencesOfString:@"<" withString:@"＜"];
    return [text stringByReplacingOccurrencesOfString:@">" withString:@"＞"];
}

// As the settings and the range sheet count them: 0 private, 1 unlisted, 2 public.
static NSInteger YTKACEPostPrivacy(YTKACEClipPost *post) {
    id chosen = post.info[@"privacy"];
    return [chosen isKindOfClass:NSNumber.class] ? [chosen integerValue] : YTKACEClipDefaultPrivacy();
}

// Why YouTube has the file and still made no video of it, by the numbers its
// app has for the reasons (YTIRegistrationFailureReason).
static NSString *YTKACERegistrationFailure(NSInteger reason) {
    switch (reason) {
        case 1:
            return YTKACELocalized(@"YouTube doesn't seem to take something in the title or the description. Open Download or Post a Range again and change the title; the description is under Clip Description on the Downloads page.");
        case 2:
            return YTKACELocalized(@"YouTube wants your email address confirmed first. Look for its email.");
        case 3: case 5: case 8: case 12:
            return YTKACELocalized(@"This channel can't post right now. YouTube Studio says why.");
        case 4:
            return YTKACELocalized(@"YouTube is busy. Wait a moment, then try again.");
        case 6:
            return YTKACELocalized(@"You've posted as many videos as YouTube takes for now. Try again tomorrow.");
        default:
            return [NSString stringWithFormat:YTKACELocalized(@"YouTube turned it down (%@)."),
                [NSString stringWithFormat:@"createvideo, reason %ld", (long)reason]];
    }
}

// The same numbers from an answer in JSON, which has names for them.
static NSInteger YTKACEReasonNumber(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [value integerValue];
    if (![value isKindOfClass:NSString.class]) return 0;
    NSArray<NSArray *> *names = @[
        @[@"METADATA", @1], @[@"EMAIL", @2], @[@"FORBIDDEN", @3], @[@"TRANSIENT", @4], @[@"ACCOUNT", @5],
        @[@"RATE_LIMIT", @6], @[@"DUPLICATE", @7], @[@"RESTRICTED", @8], @[@"UPLOADER_ACCESS", @12]
    ];
    for (NSArray *name in names) {
        if ([value containsString:name[0]]) return [name[1] integerValue];
    }
    return 0;
}

// An answer to createvideo, however it was asked for.
@interface YTKACEVideoAnswer : NSObject
@property(nonatomic, copy) NSString *videoID;
// YouTube answered that it couldn't make a video of the file.
@property(nonatomic, assign) BOOL unregistered;
@property(nonatomic, assign) NSInteger reason;
// The HTTP status, 0 when there was none, and what kept it from coming.
@property(nonatomic, assign) NSInteger status;
@property(nonatomic, strong) NSError *error;
// What YouTube said about it.
@property(nonatomic, copy) NSString *words;
@end

@implementation YTKACEVideoAnswer
@end

static void YTKACECreateVideo(YTKACEClipPost *post);
static void YTKACENameDraft(YTKACEClipPost *post);

// Whether the app's own part may get what a plain request was refused.
static BOOL YTKACEAsksAnotherWay(YTKACEClipPost *post, YTKACEVideoAnswer *answer) {
    if (post.way == YTKACEPostWayAppDraft) return NO;
    if (answer.unregistered) return answer.reason == 0;
    return answer.status >= 400 && answer.status < 500 && answer.status != 408 && answer.status != 429;
}

static void YTKACEVideoAnswered(YTKACEClipPost *post, YTKACEVideoAnswer *answer) {
    YTKACEDownloadLog(post.identifier, @"createvideo way=%ld status=%ld video=%d failed=%d reason=%ld said=%@",
        (long)post.way, (long)answer.status, answer.videoID.length != 0, answer.unregistered, (long)answer.reason,
        answer.words.length != 0 ? answer.words : (answer.error.localizedDescription ?: @"nothing"));
    if (answer.videoID.length != 0 && !answer.unregistered) {
        if (post.way == YTKACEPostWayAppDraft) {
            post.draftID = answer.videoID;
            YTKACENameDraft(post);
        } else {
            YTKACEFinishPost(post, answer.videoID, nil);
        }
        return;
    }
    if (YTKACEAsksAnotherWay(post, answer)) {
        if (!YTKACEPostGoesOn(post.identifier, nil)) {
            YTKACEFinishPost(post, nil, nil);
            return;
        }
        post.way = (YTKACEPostWay)(post.way + 1);
        YTKACECreateVideo(post);
        return;
    }
    NSString *failure = nil;
    if (answer.unregistered) {
        // A next try sends the file anew, under a name YouTube hasn't had.
        failure = YTKACERegistrationFailure(answer.reason);
        post.resourceID = nil;
        post.way = YTKACEPostWayPlain;
    } else if (answer.status < 300 || answer.status == 408 || answer.status >= 500) {
        // Trying again asks for this same file's video, and the same way, so as
        // not to post a second one: it may have been made without us being told.
        failure = YTKACEPostFailure(answer.error, @"createvideo", answer.status);
        // The app's part asks more than once by itself, and only tells how the
        // last one went.
        if (post.way != YTKACEPostWayPlain || !YTKACENeverSent(answer.error)) post.unanswered = YES;
    } else {
        // "title" and "description" are what its fields are called.
        NSString *words = answer.words.lowercaseString;
        failure = [words containsString:@"title"] || [words containsString:@"description"]
            ? YTKACERegistrationFailure(1) : YTKACEPostFailure(nil, @"createvideo", answer.status);
        if (answer.status != 429) {
            // Turned down for good: trying again starts from the file.
            if (answer.status != 401) post.resourceID = nil;
            post.way = YTKACEPostWayPlain;
        }
    }
    if (post.unanswered) {
        failure = [NSString stringWithFormat:@"%@\n%@", failure,
            YTKACELocalized(@"It may have been posted all the same. Look at your channel before you try again.")];
    }
    YTKACEFinishPost(post, nil, failure);
}

// As much of a text as a log line is for.
static NSString *YTKACELogText(NSString *text) {
    return YTKACETitleCut([text stringByReplacingOccurrencesOfString:@"\n" withString:@" "], 1500);
}

// What an answer says, without the some 4 KB about the app that it starts with.
static NSString *YTKACEAnswerWords(id json, NSData *data) {
    NSDictionary *error = [json isKindOfClass:NSDictionary.class] ? json[@"error"] : nil;
    if ([error isKindOfClass:NSDictionary.class]) {
        id details = error[@"details"];
        NSData *more = [NSJSONSerialization isValidJSONObject:details]
            ? [NSJSONSerialization dataWithJSONObject:details options:0 error:nil] : nil;
        return YTKACELogText([NSString stringWithFormat:@"%@ %@ %@", error[@"status"] ?: @"", error[@"message"] ?: @"",
            more != nil ? [[NSString alloc] initWithData:more encoding:NSUTF8StringEncoding] : @""]);
    }
    if (json != nil) {
        return [NSString stringWithFormat:@"%@ %@ %@", YTKACEFindKey(json, @"registrationStatus", 0) ?: @"-",
            YTKACEFindKey(json, @"failureReason", 0) ?: @"-", YTKACEFindKey(json, @"uploadStatus", 0) ?: @"-"];
    }
    return data != nil ? YTKACELogText([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]) : nil;
}

static void YTKACEAskPlainly(YTKACEClipPost *post) {
    const NSInteger privacy = YTKACEPostPrivacy(post);
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"21.47.6";
    NSMutableDictionary *context = [@{@"client": @{
        @"clientName": @"IOS", @"clientVersion": version, @"deviceMake": @"Apple",
        @"deviceModel": @"iPhone16,2", @"osName": @"iPhone", @"osVersion": @"18.6",
        @"hl": NSLocale.preferredLanguages.firstObject.length >= 2
            ? [NSLocale.preferredLanguages.firstObject substringToIndex:2] : @"ja",
        @"gl": @"JP"}} mutableCopy];
    if (post.account[@"user"] != nil) context[@"user"] = post.account[@"user"];
    NSDictionary *body = @{
        @"context": context,
        @"frontendUploadId": post.uploadID ?: @"",
        @"resourceId": @{@"scottyResourceId": @{@"id": post.resourceID ?: @""}},
        // An ordinary video, as the app's own requests say it.
        @"type": @1,
        @"initialMetadata": @{
            @"title": @{@"newTitle": YTKACEPostTitle(post)},
            @"description": @{@"newDescription": YTKACEPostDescription(post), @"shouldSegment": @YES},
            @"privacy": @{@"newPrivacy": privacy == 2 ? @"PUBLIC" : (privacy == 1 ? @"UNLISTED" : @"PRIVATE")},
            @"draftState": @{@"isDraft": @NO}
        }
    };
    NSMutableURLRequest *request = YTKACEUploadRequest(
        @"https://youtubei.googleapis.com/youtubei/v1/upload/createvideo?prettyPrint=false", post.account);
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        id json = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id videoID = YTKACEFindKey(json, @"videoId", 0);
        id status = YTKACEFindKey(json, @"registrationStatus", 0);
        YTKACEVideoAnswer *answer = [YTKACEVideoAnswer new];
        answer.videoID = [videoID isKindOfClass:NSString.class] ? videoID : nil;
        answer.unregistered = [status isKindOfClass:NSString.class]
            ? [status containsString:@"FAIL"] : [status isEqual:@2];
        answer.reason = YTKACEReasonNumber(YTKACEFindKey(json, @"failureReason", 0));
        answer.status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        answer.error = error;
        answer.words = YTKACEAnswerWords(json, data);
        YTKACEVideoAnswered(post, answer);
    }] resume];
}

#pragma mark - Asking with YouTube's own parts

// As YouTube 21.47.6 has them. They are only called while they still take what
// they are declared to here (YTKACEPartTakes).
@interface NSObject (YTKACEUploadParts)
- (instancetype)initWithAccountID:(id)accountID;
- (void)makeCreateVideoRequestWithFrontendID:(NSString *)frontendID
                                  uploadType:(int)type
                                  resourceID:(NSString *)resourceID
                            editInstructions:(id)edits
                                   clientVSI:(id)information
                         videoShortsCreation:(id)creation
                   liveHighlightCreationData:(id)highlight
                         createCommentParams:(NSString *)comment
                         directMessageUpload:(id)message
                               presumedShort:(BOOL)presumedShort
                          uploadMediaUseCase:(int)useCase
                           clientScreenNonce:(NSString *)nonce
                               callbackQueue:(dispatch_queue_t)queue
                                  completion:(void (^)(id response, NSError *error))completion;
- (void)makeMetadataUpdateRequest:(id)request
                    responseBlock:(void (^)(id response))answered
                       errorBlock:(void (^)(NSError *error))failed;
@end

static BOOL YTKACEPartTakes(Class part, SEL selector, const char *types) {
    Method method = part != Nil ? class_getInstanceMethod(part, selector) : NULL;
    const char *found = method != NULL ? method_getTypeEncoding(method) : NULL;
    return found != NULL && strcmp(found, types) == 0;
}

static id YTKACEPiece(id message, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [message respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(message, selector) : nil;
}

static int YTKACEPieceNumber(id message, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [message respondsToSelector:selector] ? ((int (*)(id, SEL))objc_msgSend)(message, selector) : 0;
}

static BOOL YTKACEPieceIs(id message, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [message respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(message, selector);
}

static void YTKACESetPiece(id message, NSString *name, NSString *value) {
    SEL selector = NSSelectorFromString(name);
    if ([message respondsToSelector:selector]) ((void (*)(id, SEL, id))objc_msgSend)(message, selector, value);
}

static void YTKACESetPieceNumber(id message, NSString *name, int value) {
    SEL selector = NSSelectorFromString(name);
    if ([message respondsToSelector:selector]) ((void (*)(id, SEL, int))objc_msgSend)(message, selector, value);
}

static NSString *YTKACEPieceText(id formatted) {
    id text = YTKACEPiece(formatted, @"stringWithFormattingRemoved");
    return [text isKindOfClass:NSString.class] ? text : nil;
}

// The app counts them private, public, unlisted (YTIPrivacyStatus), which is
// not the order they have here.
static int YTKACEAppPrivacy(YTKACEClipPost *post) {
    const NSInteger privacy = YTKACEPostPrivacy(post);
    return privacy == 2 ? 1 : (privacy == 1 ? 2 : 0);
}

// The posts the app's part is asking for, by the names of their uploads.
static NSMutableDictionary<NSString *, YTKACEClipPost *> *YTKACEAskedPosts(void) {
    static NSMutableDictionary<NSString *, YTKACEClipPost *> *posts;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        posts = [NSMutableDictionary dictionary];
    });
    return posts;
}

static IMP OriginalMakeCreateVideo;

// The app's request for a post, on its way out: a private draft without a name
// so far. One that isn't ours is left alone.
static void YTKACEMakeCreateVideo(id receiver, SEL selector, id request, id proof, id nonce, id queue, id completion) {
    id uploadID = YTKACEPiece(request, @"frontendUploadId");
    YTKACEClipPost *post = nil;
    if ([uploadID isKindOfClass:NSString.class]) {
        NSMutableDictionary<NSString *, YTKACEClipPost *> *posts = YTKACEAskedPosts();
        @synchronized (posts) {
            post = posts[uploadID];
        }
    }
    if (post != nil) {
        YTKACEDownloadLog(post.identifier, @"createvideo by the app proof=%d", proof != nil);
        if (post.way == YTKACEPostWayApp) {
            id start = YTKACEPiece(request, @"initialMetadata");
            YTKACESetPiece(YTKACEPiece(start, @"title"), @"setNewTitle:", YTKACEPostTitle(post));
            YTKACESetPiece(YTKACEPiece(start, @"description_p"), @"setNewDescription:", YTKACEPostDescription(post));
            YTKACESetPieceNumber(YTKACEPiece(start, @"privacy"), @"setNewPrivacy:", YTKACEAppPrivacy(post));
            id draft = YTKACEPiece(start, @"draftState");
            SEL setDraft = NSSelectorFromString(@"setIsDraft:");
            if ([draft respondsToSelector:setDraft]) ((void (*)(id, SEL, BOOL))objc_msgSend)(draft, setDraft, NO);
        }
    }
    ((void (*)(id, SEL, id, id, id, id, id))OriginalMakeCreateVideo)(
        receiver, selector, request, proof, nonce, queue, completion);
}

// What an error from the app's part is: an HTTP status, or no answer at all.
static YTKACEVideoAnswer *YTKACEAnswerFromError(NSError *error) {
    YTKACEVideoAnswer *answer = [YTKACEVideoAnswer new];
    NSError *cause = error;
    for (NSUInteger depth = 0; cause != nil && depth < 4; depth++) {
        if ([cause.domain isEqualToString:@"com.google.HTTPStatus"]) {
            answer.status = cause.code;
            break;
        }
        cause = cause.userInfo[NSUnderlyingErrorKey];
    }
    if (answer.status == 0) answer.error = error;
    id body = YTKACEPiece(cause ?: error, @"yt_dataAsString");
    answer.words = YTKACELogText([NSString stringWithFormat:@"%@ %ld %@ %@", error.domain, (long)error.code,
        YTKACEPieceText(YTKACEPiece(error, @"yt_formattedMessage")) ?: error.localizedDescription,
        [body isKindOfClass:NSString.class] ? body : @""]);
    return answer;
}

static YTKACEVideoAnswer *YTKACEAnswerFromApp(id response) {
    YTKACEVideoAnswer *answer = [YTKACEVideoAnswer new];
    answer.status = 200;
    id videoID = YTKACEPiece(response, @"videoId");
    answer.videoID = [videoID isKindOfClass:NSString.class] ? videoID : nil;
    id card = YTKACEPiece(YTKACEPiece(response, @"contents"), @"uploadFeedbackItemRenderer");
    id parts = YTKACEPiece(card, @"contentsArray");
    int status = 0;
    for (id part in [parts isKindOfClass:NSArray.class] ? parts : @[]) {
        if (!YTKACEPieceIs(part, @"hasVideoId")) continue;
        id registered = YTKACEPiece(part, @"videoId");
        status = YTKACEPieceNumber(registered, @"registrationStatus");
        answer.unregistered = status == 2;
        answer.reason = YTKACEPieceNumber(registered, @"failureReason");
        if (answer.unregistered) break;
    }
    answer.words = [NSString stringWithFormat:@"registration %d", status];
    return answer;
}

// Nothing here says that a part will ever answer, so it's given this long.
static const NSTimeInterval YTKACEPartLimit = 90.0;

// A number for asking once more. Whoever comes first with it, the answer or the
// clock, gets YES from YTKACETakeRound, and after that nobody. Main queue only.
static NSUInteger YTKACENewRound(YTKACEClipPost *post) {
    post.round += 1;
    return post.round;
}

static BOOL YTKACETakeRound(YTKACEClipPost *post, NSUInteger round) {
    if (post.round != round) return NO;
    post.round += 1;
    post.service = nil;
    return YES;
}

static NSError *YTKACENoAnswer(void) {
    return [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:@{
        NSLocalizedDescriptionKey: YTKACELocalized(@"YouTube didn't answer.")
    }];
}

static void YTKACEAskApp(YTKACEClipPost *post) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class part = NSClassFromString(@"YTUploadCreateVideoService");
        id accountID = post.account[@"accountID"];
        static dispatch_once_t onceToken;
        static BOOL ready;
        dispatch_once(&onceToken, ^{
            NSString *make = @"internalMakeCreateVideoRequest:attestationResponseData:clientScreenNonce:"
                @"callbackQueue:completion:";
            ready = YTKACEPartTakes(part, @selector(initWithAccountID:), "@24@0:8@16") &&
                YTKACEPartTakes(part, @selector(makeCreateVideoRequestWithFrontendID:uploadType:resourceID:
                    editInstructions:clientVSI:videoShortsCreation:liveHighlightCreationData:createCommentParams:
                    directMessageUpload:presumedShort:uploadMediaUseCase:clientScreenNonce:callbackQueue:completion:),
                    "v116@0:8@16i24@28@36@44@52@60@68@76B84i88@92@100@?108") &&
                YTKACEPartTakes(part, NSSelectorFromString(make), "v56@0:8@16@24@32@40@?48") &&
                YTKACEInstallInstanceHook(@"YTUploadCreateVideoService", make, (IMP)YTKACEMakeCreateVideo,
                                          &OriginalMakeCreateVideo);
        });
        YTKACEVideoAnswer *refused = [YTKACEVideoAnswer new];
        refused.status = 400;
        if (!ready || accountID == nil || post.uploadID.length == 0 || post.resourceID.length == 0) {
            // There is no draft to be had either.
            refused.words = [NSString stringWithFormat:@"the app's part can't ask ready=%d account=%d",
                ready, accountID != nil];
            post.way = YTKACEPostWayAppDraft;
            YTKACEVideoAnswered(post, refused);
            return;
        }
        NSMutableDictionary<NSString *, YTKACEClipPost *> *posts = YTKACEAskedPosts();
        NSString *uploadID = post.uploadID;
        const NSUInteger round = YTKACENewRound(post);
        void (^answered)(YTKACEVideoAnswer *) = ^(YTKACEVideoAnswer *answer) {
            if (!YTKACETakeRound(post, round)) return;
            @synchronized (posts) {
                [posts removeObjectForKey:uploadID];
            }
            YTKACEVideoAnswered(post, answer);
        };
        @synchronized (posts) {
            posts[uploadID] = post;
        }
        @try {
            post.service = [[part alloc] initWithAccountID:accountID];
            [post.service makeCreateVideoRequestWithFrontendID:uploadID uploadType:1 resourceID:post.resourceID
                editInstructions:nil clientVSI:nil videoShortsCreation:nil liveHighlightCreationData:nil
                createCommentParams:nil directMessageUpload:nil presumedShort:NO uploadMediaUseCase:0
                clientScreenNonce:nil callbackQueue:dispatch_get_main_queue()
                completion:^(id response, NSError *error) {
                YTKACEVideoAnswer *answer = response != nil ? YTKACEAnswerFromApp(response)
                    : YTKACEAnswerFromError(error);
                dispatch_async(dispatch_get_main_queue(), ^{
                    answered(answer);
                });
            }];
        } @catch (NSException *exception) {
            refused.words = [NSString stringWithFormat:@"%@ %@", exception.name, exception.reason];
            answered(refused);
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(YTKACEPartLimit * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YTKACEVideoAnswer *none = [YTKACEVideoAnswer new];
            none.error = YTKACENoAnswer();
            answered(none);
        });
    });
}

static void YTKACECreateVideo(YTKACEClipPost *post) {
    [YTKACEDownloadProgressView.sharedView updateJob:post.identifier
        stage:YTKACELocalized(@"Creating the video") progress:1.0 downloadedBytes:0 totalBytes:0];
    if (post.way == YTKACEPostWayPlain) YTKACEAskPlainly(post);
    else YTKACEAskApp(post);
}

// What YouTube didn't take of a draft's title, description and privacy, in its
// own words; nil when it took them all.
static NSString *YTKACEUpdateRefusal(id response) {
    id overall = YTKACEPiece(response, @"overallResult");
    const int code = YTKACEPieceNumber(overall, @"resultCode");
    if (code == 0) return nil;
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    NSString *said = YTKACEPieceText(YTKACEPiece(overall, @"errorMessage"));
    if (said.length != 0) [words addObject:said];
    for (NSString *name in @[@"title", @"description_p", @"privacy", @"draftState"]) {
        id result = YTKACEPiece(response, name);
        NSString *why = YTKACEPieceText(YTKACEPiece(result, @"errorMessage"));
        if (!YTKACEPieceIs(result, @"success") && why.length != 0 && ![words containsObject:why]) [words addObject:why];
    }
    return words.count != 0 ? [words componentsJoinedByString:@"\n"]
        : [NSString stringWithFormat:@"metadata_update, result %d", code];
}

// The draft's title, description and privacy, which also make it a video like
// any other. Until they are taken it stays a private draft.
static void YTKACENameDraft(YTKACEClipPost *post) {
    [YTKACEDownloadProgressView.sharedView updateJob:post.identifier
        stage:YTKACELocalized(@"Creating the video") progress:1.0 downloadedBytes:0 totalBytes:0];
    dispatch_async(dispatch_get_main_queue(), ^{
        // Cancelled by now, it's left the private draft it is.
        if (!YTKACEPostGoesOn(post.identifier, nil)) {
            YTKACEFinishPost(post, nil, nil);
            return;
        }
        const NSUInteger round = YTKACENewRound(post);
        void (^ended)(NSString *, BOOL) = ^(NSString *refusal, BOOL answered) {
            if (!YTKACETakeRound(post, round)) return;
            if (!answered) post.namingUnanswered = YES;
            YTKACEDownloadLog(post.identifier, @"draft named=%d said=%@", refusal == nil,
                YTKACELogText(refusal ?: @"nothing"));
            if (refusal == nil) {
                NSString *videoID = post.draftID;
                post.draftID = nil;
                YTKACEFinishPost(post, videoID, nil);
                return;
            }
            // A private draft is what it was, not surely what it still is.
            if (post.namingUnanswered) {
                YTKACEFinishPost(post, nil, [NSString stringWithFormat:@"%@\n%@", refusal, YTKACELocalized(
                    @"It may have been posted all the same. Look at your channel before you try again.")]);
                return;
            }
            YTKACEFinishPost(post, nil, [NSString stringWithFormat:@"%@\n%@", YTKACELocalized(
                @"The video is on YouTube as a private draft, but its title and privacy couldn't be set. Try again, or finish it in YouTube Studio."),
                refusal]);
        };
        Class part = NSClassFromString(@"YTSUpdateVideoMetadataServiceImpl");
        id update = [NSClassFromString(@"YTIMetadataUpdateRequest") new];
        id accountID = post.account[@"accountID"];
        if (update == nil || accountID == nil ||
            !YTKACEPartTakes(part, @selector(initWithAccountID:), "@24@0:8@16") ||
            !YTKACEPartTakes(part, @selector(makeMetadataUpdateRequest:responseBlock:errorBlock:),
                             "v40@0:8@16@?24@?32")) {
            ended(@"metadata_update", YES);
            return;
        }
        @try {
            YTKACESetPiece(update, @"setEncryptedVideoId:", post.draftID);
            id title = YTKACEPiece(update, @"title");
            YTKACESetPiece(title, @"setNewTitle:", YTKACEPostTitle(post));
            YTKACESetPieceNumber(title, @"setTitleOperation:", 1);
            id description = YTKACEPiece(update, @"description_p");
            YTKACESetPiece(description, @"setNewDescription:", YTKACEPostDescription(post));
            YTKACESetPieceNumber(description, @"setDescriptionOperation:", 1);
            YTKACESetPieceNumber(YTKACEPiece(update, @"privacyState"), @"setNewPrivacy:", YTKACEAppPrivacy(post));
            // Takes it out of the drafts.
            YTKACESetPieceNumber(YTKACEPiece(update, @"draftState"), @"setOperation:", 1);
            post.service = [[part alloc] initWithAccountID:accountID];
            [post.service makeMetadataUpdateRequest:update responseBlock:^(id response) {
                NSString *refusal = YTKACEUpdateRefusal(response);
                dispatch_async(dispatch_get_main_queue(), ^{
                    ended(refusal, YES);
                });
            } errorBlock:^(NSError *error) {
                NSString *said = YTKACEPieceText(YTKACEPiece(error, @"yt_formattedMessage"));
                NSString *refusal = said.length != 0 ? said : (error.localizedDescription ?: @"metadata_update");
                YTKACEVideoAnswer *answer = YTKACEAnswerFromError(error);
                YTKACEDownloadLog(post.identifier, @"metadata_update %@", answer.words);
                // Anything else may have come after YouTube had done it.
                const BOOL turnedDown = answer.status >= 400 && answer.status < 500 && answer.status != 408;
                dispatch_async(dispatch_get_main_queue(), ^{
                    ended(refusal, turnedDown);
                });
            }];
        } @catch (NSException *exception) {
            ended(exception.reason ?: @"metadata_update", YES);
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(YTKACEPartLimit * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ended(YTKACENoAnswer().localizedDescription, NO);
        });
    });
}

static void YTKACESendPost(YTKACEClipPost *post) {
    NSString *identifier = post.identifier;
    NSURL *file = post.file;
    [YTKACEDownloadProgressView.sharedView updateJob:identifier stage:YTKACELocalized(@"Uploading to YouTube")
        progress:0.0 downloadedBytes:0 totalBytes:0];
    NSNumber *size = [NSFileManager.defaultManager attributesOfItemAtPath:file.path error:nil][NSFileSize];
    NSString *mime = [file.pathExtension.lowercaseString isEqualToString:@"m4a"] ? @"audio/mp4" : @"video/mp4";
    // Spelled as the app's own are.
    post.uploadID = [NSString stringWithFormat:@"innertube_ios:%@:0:v=3,api=1", NSUUID.UUID.UUIDString.lowercaseString];
    NSMutableURLRequest *start = YTKACEUploadRequest(@"https://upload.youtube.com/upload/youtubei", post.account);
    [start setValue:@"resumable" forHTTPHeaderField:@"X-Goog-Upload-Protocol"];
    [start setValue:@"start" forHTTPHeaderField:@"X-Goog-Upload-Command"];
    [start setValue:size.stringValue ?: @"0" forHTTPHeaderField:@"X-Goog-Upload-Header-Content-Length"];
    [start setValue:mime forHTTPHeaderField:@"X-Goog-Upload-Header-Content-Type"];
    // Not the file's own name: that has the video's title in it, and a
    // header takes plain letters only.
    [start setValue:[NSString stringWithFormat:@"%@.%@", post.info[@"videoID"] ?: @"clip", file.pathExtension]
        forHTTPHeaderField:@"X-Goog-Upload-File-Name"];
    [start setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    start.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"frontendUploadId": post.uploadID}
                                                     options:0 error:nil];
    NSURLSessionTask *starting = [NSURLSession.sharedSession dataTaskWithRequest:start
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
        NSString *uploadURL = [http valueForHTTPHeaderField:@"X-Goog-Upload-URL"];
        NSString *promised = YTKACEResourceID(http, data);
        YTKACEDownloadLog(identifier, @"scotty start status=%ld url=%d resource=%d error=%@", (long)http.statusCode,
            uploadURL.length != 0, promised != nil, error.localizedDescription ?: @"none");
        if (uploadURL.length == 0) {
            YTKACEFinishPost(post, nil, YTKACEPostFailure(error, @"start", http.statusCode));
            return;
        }
        NSMutableURLRequest *put = YTKACEUploadRequest(uploadURL, post.account);
        put.timeoutInterval = 300.0;
        [put setValue:@"upload, finalize" forHTTPHeaderField:@"X-Goog-Upload-Command"];
        [put setValue:@"0" forHTTPHeaderField:@"X-Goog-Upload-Offset"];
        [put setValue:mime forHTTPHeaderField:@"Content-Type"];
        YTKACEClipUploadDelegate *delegate = [YTKACEClipUploadDelegate new];
        delegate.identifier = identifier;
        delegate.done = ^(NSData *body, NSHTTPURLResponse *result, NSError *failure) {
            const BOOL sent = failure == nil && result.statusCode >= 200 && result.statusCode < 300;
            NSString *resource = sent ? (YTKACEResourceID(result, body) ?: promised) : nil;
            YTKACEDownloadLog(identifier, @"scotty upload status=%ld resource=%d error=%@",
                (long)result.statusCode, resource != nil, failure.localizedDescription ?: @"none");
            if (resource == nil) {
                YTKACEFinishPost(post, nil, YTKACEPostFailure(failure, @"upload", result.statusCode));
                return;
            }
            post.resourceID = resource;
            if (!YTKACEPostGoesOn(identifier, nil)) {
                YTKACEFinishPost(post, nil, nil);
                return;
            }
            YTKACECreateVideo(post);
        };
        NSURLSession *session = [NSURLSession sessionWithConfiguration:
            NSURLSessionConfiguration.defaultSessionConfiguration delegate:delegate delegateQueue:nil];
        NSURLSessionTask *sending = [session uploadTaskWithRequest:put fromFile:file];
        if (!YTKACEPostGoesOn(identifier, sending)) {
            // Never started, so its delegate has nothing to report.
            delegate.done = nil;
            [session invalidateAndCancel];
            YTKACEFinishPost(post, nil, nil);
            return;
        }
        YTKACEStartDownloadTask(sending);
    }];
    if (!YTKACEPostGoesOn(identifier, starting)) {
        YTKACEFinishPost(post, nil, nil);
        return;
    }
    [starting resume];
}

// Signs a post in as the channel in use, or says what is in the way: nobody is
// signed in, or it was asked for with another channel, whose name was on the
// screen then.
static NSString *YTKACESignInPost(YTKACEClipPost *post) {
    NSDictionary<NSString *, id> *account = YTKACEAccountCredentials();
    if (account == nil) return YTKACELocalized(@"Sign in to YouTube and play any video first.");
    NSString *wanted = post.info[@"accountKey"];
    NSString *used = account[@"key"];
    if (wanted.length != 0 && used.length != 0 && ![used isEqualToString:wanted]) {
        return [NSString stringWithFormat:YTKACELocalized(
            @"This was to be posted to %@. Switch YouTube back to that channel, then try again."),
            post.info[@"accountName"]];
    }
    post.account = account;
    return nil;
}

static void YTKACEStartPost(YTKACEClipPost *post) {
    NSString *identifier = [@"upload-" stringByAppendingString:NSUUID.UUID.UUIDString];
    post.identifier = identifier;
    YTKACEPostGoesOn(identifier, nil);
    [YTKACEDownloadProgressView.sharedView beginJob:identifier
        title:[NSString stringWithFormat:@"%@ %@", YTKACELocalized(@"Posting"),
               post.info[@"postTitle"] ?: post.info[@"title"] ?: @""]
        thumbnailURL:post.info[@"thumbnailURL"]];
    [YTKACEDownloadProgressView.sharedView updateJob:identifier stage:YTKACELocalized(@"Uploading to YouTube")
        progress:0.0 downloadedBytes:0 totalBytes:0];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Before the file is made ready, which would be for nothing.
        NSString *refusal = YTKACESignInPost(post);
        // That can take a while too, with a card that can be cancelled.
        if (refusal != nil || !YTKACEPostGoesOn(identifier, nil)) {
            YTKACEFinishPost(post, nil, refusal);
            return;
        }
        // There is a video already; only its title and privacy are missing.
        if (post.draftID.length != 0) {
            YTKACENameDraft(post);
            return;
        }
        // All of it was sent the last time; only the video is missing.
        if (post.resourceID.length != 0) {
            YTKACECreateVideo(post);
            return;
        }
        YTKACETrimPost(post, 0, ^{
            if (!YTKACEPostGoesOn(identifier, nil)) {
                YTKACEFinishPost(post, nil, nil);
                return;
            }
            // Again: it may have taken longer than a sign-in lasts. With
            // YouTube on another channel by now, the one from before stays.
            YTKACESignInPost(post);
            YTKACESendPost(post);
        });
    });
}

void YTKACEUploadClip(NSURL *file, NSDictionary *info) {
    YTKACEClipPost *post = [YTKACEClipPost new];
    post.file = file;
    post.info = info ?: @{};
    YTKACEStartPost(post);
}

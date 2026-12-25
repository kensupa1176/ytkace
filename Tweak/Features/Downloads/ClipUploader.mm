#import "ClipUploader.h"
#import "DownloadControl.h"
#import "DownloadLog.h"
#import "DownloadProgressView.h"
#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"

#import <UIKit/UIKit.h>

// Uploads go the way YouTube's own app uploads: the file to Scotty
// (upload.youtube.com), then upload/createvideo with the title, description
// and privacy, signed in as the account YouTube is using.

static NSString *const YTKACEClipPrivacyKey = @"YTKACE.Preference.Clips.Privacy";
static NSString *const YTKACEClipTitleKey = @"YTKACE.Preference.Clips.TitleTemplate";
static NSString *const YTKACEClipDescriptionKey = @"YTKACE.Preference.Clips.DescriptionTemplate";
static NSString *const YTKACEClipShortsTagKey = @"YTKACE.Preference.Clips.ShortsTag";

// The longest title YouTube takes.
static const NSUInteger YTKACEClipTitleLimit = 100;

static NSInteger YTKACEClipUploadCount;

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
    return YTKACEClipUploadCount > 0;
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

NSString *YTKACEClipAutomaticTitle(NSDictionary *info) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *pattern = [defaults stringForKey:YTKACEClipTitleKey];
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

static NSMutableURLRequest *YTKACEUploadRequest(NSString *url, NSString *auth, NSString *pageID) {
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"21.47.6";
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 60.0;
    [request setValue:auth forHTTPHeaderField:@"Authorization"];
    [request setValue:[NSString stringWithFormat:
        @"com.google.ios.youtube/%@ (iPhone16,2; U; CPU iOS 18_6 like Mac OS X; en_US)", version]
        forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"5" forHTTPHeaderField:@"X-Youtube-Client-Name"];
    [request setValue:version forHTTPHeaderField:@"X-Youtube-Client-Version"];
    if (pageID.length != 0) [request setValue:pageID forHTTPHeaderField:@"X-Goog-PageId"];
    return request;
}

// Posts that failed, kept for their card's retry button: identifier → file,
// info and whether the file is a copy made for the post.
static NSMutableDictionary<NSString *, NSDictionary *> *YTKACEFailedClipUploads;
static BOOL YTKACEFailedClipPruneScheduled;

// A post whose card was dismissed can't be retried, so a copy made for it
// goes.
static void YTKACEPruneFailedClipUploads(void) {
    YTKACEFailedClipPruneScheduled = NO;
    if (YTKACEFailedClipUploads.count == 0) return;
    NSMutableSet<NSString *> *shown = [NSMutableSet set];
    for (NSDictionary *job in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        id identifier = job[@"identifier"];
        if ([identifier isKindOfClass:NSString.class]) [shown addObject:identifier];
    }
    for (NSString *identifier in YTKACEFailedClipUploads.allKeys) {
        if ([shown containsObject:identifier]) continue;
        NSDictionary *entry = YTKACEFailedClipUploads[identifier];
        [YTKACEFailedClipUploads removeObjectForKey:identifier];
        if ([entry[@"copy"] boolValue]) {
            [NSFileManager.defaultManager removeItemAtURL:entry[@"file"] error:nil];
        }
        YTKACEDownloadLog(identifier, @"failed post dismissed");
    }
}

static void YTKACEKeepFailedClipUpload(NSString *identifier, NSURL *file, NSDictionary *info,
                                       BOOL copy) {
    if (YTKACEFailedClipUploads == nil) {
        YTKACEFailedClipUploads = [NSMutableDictionary dictionary];
        // Checked a moment after the cards change: retrying takes the card
        // down just before it posts again.
        [NSNotificationCenter.defaultCenter
            addObserverForName:YTKACEDownloadJobsDidChangeNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            if (YTKACEFailedClipUploads.count == 0 || YTKACEFailedClipPruneScheduled) return;
            YTKACEFailedClipPruneScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                YTKACEPruneFailedClipUploads();
            });
        }];
    }
    YTKACEFailedClipUploads[identifier] = @{@"file": file, @"info": info ?: @{}, @"copy": @(copy)};
}

BOOL YTKACERetryClipUpload(NSString *identifier) {
    if (![identifier hasPrefix:@"upload-"]) return NO;
    NSDictionary *entry = YTKACEFailedClipUploads[identifier];
    [YTKACEFailedClipUploads removeObjectForKey:identifier];
    NSURL *file = entry[@"file"];
    if (file == nil || ![NSFileManager.defaultManager fileExistsAtPath:file.path]) {
        YTKACEDownloadLog(identifier, @"retry post: file gone");
        YTKACEShowNotice(YTKACELocalized(@"This clip is no longer available to post."));
        return YES;
    }
    YTKACEDownloadLog(identifier, @"retrying post");
    YTKACEUploadClip(file, entry[@"info"], [entry[@"copy"] boolValue]);
    return YES;
}

static void YTKACEFinishUpload(NSString *identifier, NSURL *file, BOOL deleteWhenDone,
                               NSDictionary *info, NSString *videoID, NSString *failure) {
    dispatch_async(dispatch_get_main_queue(), ^{
        YTKACEClipUploadCount = MAX(0, YTKACEClipUploadCount - 1);
        // A failed post keeps its file for the card's retry button.
        BOOL kept = videoID.length == 0 &&
            [NSFileManager.defaultManager fileExistsAtPath:file.path];
        if (kept) {
            YTKACEKeepFailedClipUpload(identifier, file, info, deleteWhenDone);
        } else if (deleteWhenDone) {
            [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        }
        if (videoID.length != 0) {
            NSString *link = [@"https://youtu.be/" stringByAppendingString:videoID];
            UIPasteboard.generalPasteboard.string = link;
            YTKACEDownloadLog(identifier, @"uploaded video=%@", videoID);
            [YTKACEDownloadProgressView.sharedView finishJob:identifier success:YES
                message:YTKACELocalized(@"Complete")];
            YTKACEShowNotice(YTKACELocalized(@"Posted to YouTube. The link is copied."));
        } else {
            YTKACEDownloadLog(identifier, @"upload failed %@", failure ?: @"");
            [YTKACEDownloadProgressView.sharedView finishJob:identifier success:NO
                message:failure ?: YTKACELocalized(@"Failed")];
            YTKACEShowNotice([NSString stringWithFormat:@"%@\n%@",
                YTKACELocalized(@"Couldn't post to YouTube."), failure ?: @""]);
        }
    });
}

static void YTKACECreateVideo(NSString *identifier, NSURL *file, BOOL deleteWhenDone, NSDictionary *info,
                              NSString *auth, NSString *pageID, NSString *uploadID, NSString *resourceID) {
    NSString *title = YTKACETitleCut(YTKACETitleText(info[@"postTitle"]), YTKACEClipTitleLimit);
    if (title.length == 0) title = YTKACEClipAutomaticTitle(info);
    NSString *description = YTKACEFillTemplate(
        [NSUserDefaults.standardUserDefaults stringForKey:YTKACEClipDescriptionKey], info);
    id chosen = info[@"privacy"];
    NSInteger privacy = [chosen isKindOfClass:NSNumber.class] ? [chosen integerValue] : YTKACEClipDefaultPrivacy();
    NSString *privacyName = privacy == 2 ? @"PUBLIC" : (privacy == 1 ? @"UNLISTED" : @"PRIVATE");
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"21.47.6";
    NSMutableDictionary *context = [@{@"client": @{
        @"clientName": @"IOS", @"clientVersion": version, @"deviceMake": @"Apple",
        @"deviceModel": @"iPhone16,2", @"osName": @"iPhone", @"osVersion": @"18.6",
        @"hl": NSLocale.preferredLanguages.firstObject.length >= 2
            ? [NSLocale.preferredLanguages.firstObject substringToIndex:2] : @"ja",
        @"gl": @"JP"}} mutableCopy];
    if (pageID.length != 0) context[@"user"] = @{@"onBehalfOfUser": pageID};
    NSDictionary *body = @{
        @"context": context,
        @"frontendUploadId": uploadID,
        @"resourceId": @{@"scottyResourceId": @{@"id": resourceID}},
        @"initialMetadata": @{
            @"title": @{@"newTitle": title},
            @"description": @{@"newDescription": description, @"shouldSegment": @YES},
            @"privacy": @{@"newPrivacy": privacyName},
            @"draftState": @{@"isDraft": @NO}
        }
    };
    NSMutableURLRequest *request = YTKACEUploadRequest(
        @"https://youtubei.googleapis.com/youtubei/v1/upload/createvideo?prettyPrint=false", auth, pageID);
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id json = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id videoID = YTKACEFindKey(json, @"videoId", 0);
        YTKACEDownloadLog(identifier, @"createvideo status=%ld privacy=%@ body=%@", (long)status, privacyName,
            data != nil ? [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN(data.length, 600))]
                                                 encoding:NSUTF8StringEncoding] : error.localizedDescription);
        YTKACEFinishUpload(identifier, file, deleteWhenDone, info,
            [videoID isKindOfClass:NSString.class] ? videoID : nil,
            [NSString stringWithFormat:@"createvideo %ld", (long)status]);
    }] resume];
}

void YTKACEUploadClip(NSURL *file, NSDictionary *info, BOOL deleteWhenDone) {
    NSString *identifier = [@"upload-" stringByAppendingString:NSUUID.UUID.UUIDString];
    YTKACEClipUploadCount += 1;
    [YTKACEDownloadProgressView.sharedView beginJob:identifier
        title:[NSString stringWithFormat:@"%@ %@", YTKACELocalized(@"Posting"),
               info[@"postTitle"] ?: info[@"title"] ?: @""]
        thumbnailURL:info[@"thumbnailURL"]];
    [YTKACEDownloadProgressView.sharedView updateJob:identifier stage:YTKACELocalized(@"Uploading to YouTube")
        progress:0.0 downloadedBytes:0 totalBytes:0];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *auth = YTKACEAccountAuthorization();
        NSString *pageID = YTKACEAccountPageID();
        if (auth.length == 0) {
            YTKACEFinishUpload(identifier, file, deleteWhenDone, info, nil,
                YTKACELocalized(@"Sign in to YouTube and play any video first."));
            return;
        }
        NSNumber *size = [NSFileManager.defaultManager attributesOfItemAtPath:file.path error:nil][NSFileSize];
        NSString *uploadID = [NSString stringWithFormat:@"innertube_ios:%@:0", NSUUID.UUID.UUIDString];
        NSString *mime = [file.pathExtension.lowercaseString isEqualToString:@"m4a"] ? @"audio/mp4" : @"video/mp4";
        NSMutableURLRequest *start = YTKACEUploadRequest(@"https://upload.youtube.com/upload/youtubei", auth, pageID);
        [start setValue:@"resumable" forHTTPHeaderField:@"X-Goog-Upload-Protocol"];
        [start setValue:@"start" forHTTPHeaderField:@"X-Goog-Upload-Command"];
        [start setValue:size.stringValue ?: @"0" forHTTPHeaderField:@"X-Goog-Upload-Header-Content-Length"];
        [start setValue:mime forHTTPHeaderField:@"X-Goog-Upload-Header-Content-Type"];
        [start setValue:file.lastPathComponent forHTTPHeaderField:@"X-Goog-Upload-File-Name"];
        [start setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        start.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"frontendUploadId": uploadID} options:0 error:nil];
        [[NSURLSession.sharedSession dataTaskWithRequest:start
            completionHandler:^(__unused NSData *data, NSURLResponse *response, NSError *error) {
            NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
            NSString *uploadURL = [http valueForHTTPHeaderField:@"X-Goog-Upload-URL"];
            YTKACEDownloadLog(identifier, @"scotty start status=%ld url=%d error=%@", (long)http.statusCode,
                uploadURL.length != 0, error.localizedDescription ?: @"none");
            if (uploadURL.length == 0) {
                YTKACEFinishUpload(identifier, file, deleteWhenDone, info, nil,
                    [NSString stringWithFormat:@"upload start %ld", (long)http.statusCode]);
                return;
            }
            NSMutableURLRequest *put = YTKACEUploadRequest(uploadURL, auth, pageID);
            put.timeoutInterval = 300.0;
            [put setValue:@"upload, finalize" forHTTPHeaderField:@"X-Goog-Upload-Command"];
            [put setValue:@"0" forHTTPHeaderField:@"X-Goog-Upload-Offset"];
            [put setValue:mime forHTTPHeaderField:@"Content-Type"];
            YTKACEClipUploadDelegate *delegate = [YTKACEClipUploadDelegate new];
            delegate.identifier = identifier;
            delegate.done = ^(NSData *body, NSHTTPURLResponse *result, NSError *failure) {
                id json = body != nil ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
                id resource = YTKACEFindKey(json, @"scottyResourceId", 0);
                if ([resource isKindOfClass:NSDictionary.class]) resource = resource[@"id"];
                YTKACEDownloadLog(identifier, @"scotty upload status=%ld resource=%d error=%@",
                    (long)result.statusCode, [resource isKindOfClass:NSString.class],
                    failure.localizedDescription ?: @"none");
                if (![resource isKindOfClass:NSString.class] || [resource length] == 0) {
                    YTKACEFinishUpload(identifier, file, deleteWhenDone, info, nil,
                        [NSString stringWithFormat:@"upload %ld", (long)result.statusCode]);
                    return;
                }
                [YTKACEDownloadProgressView.sharedView updateJob:identifier
                    stage:YTKACELocalized(@"Creating the video") progress:1.0 downloadedBytes:0 totalBytes:0];
                YTKACECreateVideo(identifier, file, deleteWhenDone, info, auth, pageID, uploadID, resource);
            };
            NSURLSession *session = [NSURLSession sessionWithConfiguration:
                NSURLSessionConfiguration.defaultSessionConfiguration delegate:delegate delegateQueue:nil];
            YTKACEStartDownloadTask([session uploadTaskWithRequest:put fromFile:file]);
        }] resume];
    });
}

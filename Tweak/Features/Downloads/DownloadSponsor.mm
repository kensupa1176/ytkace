#import "DownloadSponsor.h"
#import "../../Runtime/Preferences.h"
#import "../SponsorBlock/SponsorClient.h"
#import "../SponsorBlock/SponsorPreferences.h"

#import <sys/xattr.h>

static const char *YTKACESponsorAttribute = "com.ytkace.sponsorblock";

NSNotificationName const YTKACEDownloadInfoDidChangeNotification =
    @"YTKACEDownloadInfoDidChangeNotification";

static NSArray<NSString *> *YTKACEAllSponsorCategories(void) {
    NSMutableArray<NSString *> *categories = [NSMutableArray array];
    for (NSDictionary *definition in YTKACESponsorCategoryDefinitions()) {
        if ([definition[@"id"] isKindOfClass:NSString.class]) {
            [categories addObject:definition[@"id"]];
        }
    }
    return categories;
}

static NSDictionary *YTKACEReadSponsorRecord(NSURL *fileURL) {
    const char *path = fileURL.fileSystemRepresentation;
    if (path == NULL) return nil;
    ssize_t length = getxattr(path, YTKACESponsorAttribute, NULL, 0, 0, 0);
    if (length <= 0 || length > 256 * 1024) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)length];
    if (getxattr(path, YTKACESponsorAttribute, data.mutableBytes,
                 (size_t)length, 0, 0) != length) {
        return nil;
    }
    id record = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [record isKindOfClass:NSDictionary.class] ? record : nil;
}

static void YTKACEWriteSponsorRecord(NSURL *fileURL, NSString *videoID,
                                     NSString *author, NSArray *segments,
                                     NSArray<NSNumber *> *clip, double speed) {
    const char *path = fileURL.fileSystemRepresentation;
    if (path == NULL || videoID.length == 0) return;
    NSMutableDictionary *record = [@{@"id": videoID, @"segments": segments ?: @[]} mutableCopy];
    if (author.length != 0) record[@"author"] = author;
    // A Download a Range file: the part of the video it holds, in seconds.
    if (clip.count == 2) record[@"clip"] = clip;
    // A sped-up or slowed file: its times are the video's divided by this.
    if (speed != 1.0) record[@"speed"] = @(speed);
    NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
    if (data.length == 0) return;
    setxattr(path, YTKACESponsorAttribute, data.bytes, data.length, 0, 0);
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:YTKACEDownloadInfoDidChangeNotification object:fileURL];
    });
}

void YTKACECopyDownloadInfo(NSURL *source, NSURL *destination) {
    NSDictionary *record = YTKACEReadSponsorRecord(source);
    const char *path = destination.fileSystemRepresentation;
    if (record == nil || path == NULL) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
    if (data.length != 0) setxattr(path, YTKACESponsorAttribute, data.bytes, data.length, 0, 0);
}

static NSArray *YTKACEValidSegments(id value) {
    if (![value isKindOfClass:NSArray.class]) return @[];
    NSMutableArray *segments = [NSMutableArray array];
    for (id item in (NSArray *)value) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        id start = item[@"start"];
        id end = item[@"end"];
        id category = item[@"category"];
        if (![start isKindOfClass:NSNumber.class] || ![end isKindOfClass:NSNumber.class] ||
            ![category isKindOfClass:NSString.class] ||
            [end doubleValue] <= [start doubleValue]) {
            continue;
        }
        [segments addObject:@{@"start": start, @"end": end, @"category": category}];
    }
    return segments;
}

// The record's range, when the file holds only part of the video.
static NSArray<NSNumber *> *YTKACESponsorRecordClip(NSDictionary *record) {
    NSArray *clip = [record[@"clip"] isKindOfClass:NSArray.class] ? record[@"clip"] : nil;
    if (clip.count != 2 || ![clip[0] isKindOfClass:NSNumber.class] ||
        ![clip[1] isKindOfClass:NSNumber.class] || [clip[1] doubleValue] <= [clip[0] doubleValue]) {
        return nil;
    }
    return clip;
}

// A speed other than 1, or 1 for anything that isn't one.
static double YTKACEValidSponsorSpeed(double speed) {
    return isfinite(speed) && speed > 0.0 && fabs(speed - 1.0) > 1e-6 ? speed : 1.0;
}

// The record's speed: 1 unless the file was sped up or slowed when saved.
static double YTKACESponsorRecordSpeed(NSDictionary *record) {
    id value = record[@"speed"];
    return YTKACEValidSponsorSpeed([value isKindOfClass:NSNumber.class]
        ? [value doubleValue] : 1.0);
}

// Segments in the file's own time: for a range, those inside it, moved so
// the range starts at zero; for a sped-up or slowed file, divided by its speed.
static NSArray *YTKACESegmentsForFile(id segments, NSArray<NSNumber *> *clip, double speed) {
    NSArray *valid = YTKACEValidSegments(segments);
    if (clip == nil && speed == 1.0) return valid;
    double start = clip != nil ? clip[0].doubleValue : 0.0;
    double end = clip != nil ? clip[1].doubleValue : INFINITY;
    NSMutableArray *moved = [NSMutableArray array];
    for (NSDictionary *segment in valid) {
        double from = [segment[@"start"] doubleValue];
        double to = [segment[@"end"] doubleValue];
        if (to <= start || from >= end) continue;
        [moved addObject:@{@"start": @((MAX(from, start) - start) / speed),
                           @"end": @((MIN(to, end) - start) / speed),
                           @"category": segment[@"category"]}];
    }
    return moved;
}

void YTKACEAttachSponsorSegments(NSURL *fileURL, NSString *videoID, NSString *author) {
    YTKACEAttachClipSponsorSegments(fileURL, videoID, author, 0.0, 0.0);
}

void YTKACEAttachClipSponsorSegments(NSURL *fileURL, NSString *videoID, NSString *author,
                                     NSTimeInterval clipStart, NSTimeInterval clipEnd) {
    YTKACEAttachEffectSponsorSegments(fileURL, videoID, author, clipStart, clipEnd, 1.0);
}

void YTKACEAttachEffectSponsorSegments(NSURL *fileURL, NSString *videoID, NSString *author,
                                       NSTimeInterval clipStart, NSTimeInterval clipEnd,
                                       double speed) {
    if (fileURL == nil || videoID.length == 0) return;
    NSURL *target = fileURL.copy;
    NSString *channel = author.copy;
    NSArray<NSNumber *> *clip = clipEnd > clipStart ? @[@(clipStart), @(clipEnd)] : nil;
    const double fileSpeed = YTKACEValidSponsorSpeed(speed);
    YTKACEWriteSponsorRecord(target, videoID, channel, @[], clip, fileSpeed);
    if (!YTKACESponsorBlockEnabled()) return;
    [YTKACESponsorClient.sharedClient segmentsForVideoID:videoID
        categories:YTKACEAllSponsorCategories()
        completion:^(NSArray<NSDictionary<NSString *, id> *> *segments) {
            YTKACEWriteSponsorRecord(target, videoID, channel, segments, clip, fileSpeed);
        }];
}

NSString *YTKACEStoredChannelName(NSURL *fileURL) {
    if (fileURL == nil) return nil;
    id author = YTKACEReadSponsorRecord(fileURL)[@"author"];
    return [author isKindOfClass:NSString.class] && [author length] != 0 ? author : nil;
}

NSString *YTKACEStoredVideoID(NSURL *fileURL) {
    if (fileURL == nil) return nil;
    id videoID = YTKACEReadSponsorRecord(fileURL)[@"id"];
    return [videoID isKindOfClass:NSString.class] && [videoID length] != 0 ? videoID : nil;
}

double YTKACEStoredFileSpeed(NSURL *fileURL) {
    return fileURL == nil ? 1.0 : YTKACESponsorRecordSpeed(YTKACEReadSponsorRecord(fileURL));
}

NSArray<NSDictionary<NSString *, id> *> *YTKACEStoredSponsorSegments(NSURL *fileURL) {
    if (fileURL == nil) return @[];
    NSDictionary *record = YTKACEReadSponsorRecord(fileURL);
    return YTKACESegmentsForFile(record[@"segments"], YTKACESponsorRecordClip(record),
                                 YTKACESponsorRecordSpeed(record));
}

void YTKACERefreshSponsorSegments(
    NSURL *fileURL, void (^completion)(NSArray<NSDictionary<NSString *, id> *> *segments)) {
    NSDictionary *record = fileURL == nil ? nil : YTKACEReadSponsorRecord(fileURL);
    NSString *videoID = [record[@"id"] isKindOfClass:NSString.class] ? record[@"id"] : nil;
    NSString *author = [record[@"author"] isKindOfClass:NSString.class] ? record[@"author"] : nil;
    NSArray<NSNumber *> *clip = YTKACESponsorRecordClip(record);
    const double speed = YTKACESponsorRecordSpeed(record);
    if (videoID.length == 0 || !YTKACESponsorBlockEnabled()) return;
    NSURL *target = fileURL.copy;
    [YTKACESponsorClient.sharedClient segmentsForVideoID:videoID
        categories:YTKACEAllSponsorCategories()
        completion:^(NSArray<NSDictionary<NSString *, id> *> *segments) {
            if (segments.count == 0) return;
            YTKACEWriteSponsorRecord(target, videoID, author, segments, clip, speed);
            completion(YTKACESegmentsForFile(segments, clip, speed));
        }];
}

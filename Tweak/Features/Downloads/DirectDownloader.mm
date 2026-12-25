#import "DirectDownloader.h"
#import "StreamResolver.h"
#import "DownloadLog.h"
#import "DownloadControl.h"
#import "../../Runtime/Preferences.h"

#import <objc/message.h>

NSString * const YTKACEDownloadMethodKey = @"YTKACE.Preference.Downloads.Method";

static NSString * const YTKACEDirectUserAgent =
    @"Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 "
     "(KHTML, like Gecko) Version/26.0 Safari/605.1.15";
static NSString * const YTKACEDirectVisitorKey = @"YTKACE.Cache.DirectVisitor";
static const NSTimeInterval YTKACEDirectVisitorLifetime = 7.0 * 24.0 * 60.0 * 60.0;
static const int64_t YTKACEDirectChunkSize = 8 * 1024 * 1024;
static const NSInteger YTKACEDirectChunkAttempts = 4;

static NSInteger YTKACEDownloadMethod(void) {
    id stored = YTKACEPreferenceObject(YTKACEDownloadMethodKey);
    if ([stored respondsToSelector:@selector(integerValue)]) return [stored integerValue];
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Downloads.TVClient") ? 2 : 0;
}

BOOL YTKACEDirectDownloadsEnabled(void) {
    return YTKACEDownloadMethod() == 1;
}

BOOL YTKACETVDownloadsEnabled(void) {
    return YTKACEDownloadMethod() == 2;
}

@interface YTKACEDirectTask ()
@property(atomic, assign) BOOL cancelled;
@property(atomic, strong) NSURLSessionTask *currentTask;
@end

@implementation YTKACEDirectTask
- (void)cancel {
    self.cancelled = YES;
    [self.currentTask cancel];
}
@end

static NSError *YTKACEDirectError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"YTKACEDirect" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSDictionary *YTKACEDirectContext(NSString *visitor) {
    NSMutableDictionary *client = [@{
        @"clientName": @"VISIONOS", @"clientVersion": @"1.02",
        @"osName": @"visionOS", @"osVersion": @"26.5.23O471",
        @"deviceMake": @"Apple", @"deviceModel": @"RealityDevice17,1",
        @"userAgent": YTKACEDirectUserAgent,
        @"hl": @"en", @"gl": @"US"} mutableCopy];
    if (visitor.length != 0) client[@"visitorData"] = visitor;
    return @{@"client": client};
}

static NSData *YTKACEDirectFetch(NSURLRequest *request, YTKACEDirectTask *task,
                                 NSInteger *status, NSError **error) {
    __block NSData *result = nil;
    __block NSInteger code = 0;
    __block NSError *failure = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *dataTask = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *taskError) {
            result = data;
            failure = taskError;
            code = [response isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            dispatch_semaphore_signal(done);
        }];
    task.currentTask = dataTask;
    YTKACEStartDownloadTask(dataTask);
    if (!YTKACEWaitForDownloadRequest(done, 90.0)) {
        [dataTask cancel];
        failure = YTKACEDirectError(2, @"request timed out");
    }
    task.currentTask = nil;
    if (status != NULL) *status = code;
    if (error != NULL) *error = failure;
    return result;
}

@interface YTKACEDirectChunkReceiver : NSObject <NSURLSessionDataDelegate>
@property(nonatomic, strong) NSMutableData *data;
@property(nonatomic, assign) NSInteger status;
@property(nonatomic, strong) NSError *error;
@property(nonatomic, strong) dispatch_semaphore_t done;
@property(nonatomic, copy) void (^received)(int64_t bytes);
@property(nonatomic, assign) CFAbsoluteTime lastReport;
@end

@implementation YTKACEDirectChunkReceiver

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    (void)dataTask;
    self.status = [response isKindOfClass:NSHTTPURLResponse.class]
        ? ((NSHTTPURLResponse *)response).statusCode : 0;
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    (void)session;
    (void)dataTask;
    [self.data appendData:data];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.received != nil && now - self.lastReport >= 0.1) {
        self.lastReport = now;
        self.received((int64_t)self.data.length);
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    self.error = error;
    dispatch_semaphore_signal(self.done);
}

@end

static NSData *YTKACEDirectFetchChunk(NSURLRequest *request, YTKACEDirectTask *task,
                                      void (^received)(int64_t bytes),
                                      NSInteger *status, NSError **error) {
    YTKACEDirectChunkReceiver *receiver = [YTKACEDirectChunkReceiver new];
    receiver.data = [NSMutableData data];
    receiver.done = dispatch_semaphore_create(0);
    receiver.received = received;
    NSURLSessionDataTask *dataTask = [NSURLSession.sharedSession dataTaskWithRequest:request];
    dataTask.delegate = receiver;
    task.currentTask = dataTask;
    YTKACEStartDownloadTask(dataTask);
    if (!YTKACEWaitForDownloadRequest(receiver.done, 90.0)) {
        [dataTask cancel];
        receiver.error = YTKACEDirectError(2, @"request timed out");
    }
    task.currentTask = nil;
    if (status != NULL) *status = receiver.status;
    if (error != NULL) *error = receiver.error;
    return receiver.error == nil ? receiver.data : nil;
}

static NSMutableURLRequest *YTKACEDirectAPIRequest(NSString *path, NSDictionary *body,
                                                   NSString *visitor) {
    NSURL *URL = [NSURL URLWithString:
        [@"https://youtubei.googleapis.com/youtubei/v1/" stringByAppendingString:path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:YTKACEDirectUserAgent forHTTPHeaderField:@"User-Agent"];
    if (visitor.length != 0) [request setValue:visitor forHTTPHeaderField:@"X-Goog-Visitor-Id"];
    return request;
}

static NSString *YTKACEDirectVisitor(BOOL refresh, YTKACEDirectTask *task) {
    NSDictionary *cached = YTKACEPreferenceObject(YTKACEDirectVisitorKey);
    if (!refresh && [cached isKindOfClass:NSDictionary.class]) {
        NSString *value = cached[@"id"];
        NSNumber *time = cached[@"time"];
        if ([value isKindOfClass:NSString.class] && value.length != 0 &&
            [time isKindOfClass:NSNumber.class] &&
            NSDate.date.timeIntervalSince1970 - time.doubleValue < YTKACEDirectVisitorLifetime) {
            return value;
        }
    }
    NSString *visitor = nil;
    for (NSInteger attempt = 0; attempt < 3 && visitor.length == 0 && !task.cancelled; attempt++) {
        if (attempt > 0) [NSThread sleepForTimeInterval:0.4];
        NSData *data = YTKACEDirectFetch(YTKACEDirectAPIRequest(
            @"guide?prettyPrint=false&fields=responseContext.visitorData",
            @{@"context": YTKACEDirectContext(nil)}, nil), task, NULL, NULL);
        id json = data.length != 0 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id value = [json isKindOfClass:NSDictionary.class] ? json[@"responseContext"][@"visitorData"] : nil;
        visitor = [value isKindOfClass:NSString.class] ? value : nil;
    }
    if (visitor.length == 0) return nil;
    YTKACESetPreferenceObject(YTKACEDirectVisitorKey,
        @{@"id": visitor, @"time": @(NSDate.date.timeIntervalSince1970)});
    return visitor;
}

static NSArray<YTKACEStreamOption *> *YTKACEDirectOptions(NSString *videoID, YTKACEDirectTask *task,
                                                          NSString **reason) {
    Class responseClass = NSClassFromString(@"YTIPlayerResponse");
    SEL initSelector = NSSelectorFromString(@"initWithData:error:");
    if (responseClass == Nil || ![responseClass instancesRespondToSelector:initSelector]) {
        if (reason != NULL) *reason = @"player response class unavailable";
        return @[];
    }
    for (NSInteger attempt = 0; attempt < 2 && !task.cancelled; attempt++) {
        NSString *visitor = YTKACEDirectVisitor(attempt > 0, task);
        NSDictionary *body = @{@"context": YTKACEDirectContext(visitor), @"videoId": videoID,
                               @"contentCheckOk": @YES, @"racyCheckOk": @YES};
        NSInteger status = 0;
        NSData *proto = YTKACEDirectFetch(
            YTKACEDirectAPIRequest(@"player?alt=proto", body, visitor), task, &status, NULL);
        id response = proto.length != 0
            ? ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
                [responseClass alloc], initSelector, proto, NULL) : nil;
        NSMutableArray<YTKACEStreamOption *> *options = [NSMutableArray array];
        for (YTKACEStreamOption *option in [YTKACEStreamResolver optionsFromPlayerResponse:response]) {
            if (option.URL != nil && option.adaptive) [options addObject:option];
        }
        if (options.count != 0) return options;
        id playability = [response valueForKey:@"playabilityStatus"];
        if (reason != NULL) {
            *reason = [NSString stringWithFormat:@"no direct formats http=%ld reason=%@",
                (long)status, [playability valueForKey:@"reason"] ?: @"none"];
        }
    }
    return @[];
}

static NSString *YTKACEDirectCodec(YTKACEStreamOption *option) {
    NSString *mime = option.mimeType ?: @"";
    NSRange codecs = [mime rangeOfString:@"codecs=\""];
    if (codecs.location == NSNotFound) return mime;
    NSString *rest = [mime substringFromIndex:NSMaxRange(codecs)];
    NSRange dot = [rest rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@".\""]];
    NSString *family = dot.location == NSNotFound ? rest : [rest substringToIndex:dot.location];
    NSString *container = [mime componentsSeparatedByString:@";"].firstObject ?: @"";
    return [NSString stringWithFormat:@"%@|%@", container, family];
}

static YTKACEStreamOption *YTKACEDirectMatch(NSArray<YTKACEStreamOption *> *options,
                                             YTKACEStreamOption *wanted, BOOL audio) {
    NSMutableArray<YTKACEStreamOption *> *pool = [NSMutableArray array];
    for (YTKACEStreamOption *option in options) {
        if (option.audioOnly == audio) [pool addObject:option];
    }
    if (pool.count == 0) return nil;
    if (wanted == nil) return pool.firstObject;
    BOOL wantsTrack = audio && wanted.audioTrackID.length != 0;
    for (YTKACEStreamOption *option in pool) {
        if (option.itag == wanted.itag && option.isStableVolume == wanted.isStableVolume &&
            (!wantsTrack || [option.audioTrackID isEqualToString:wanted.audioTrackID])) {
            return option;
        }
    }
    for (YTKACEStreamOption *option in pool) {
        if (option.itag == wanted.itag) return option;
    }
    NSString *codec = YTKACEDirectCodec(wanted);
    for (YTKACEStreamOption *option in pool) {
        if (![YTKACEDirectCodec(option) isEqualToString:codec]) continue;
        if (audio) {
            if (!wantsTrack || [option.audioTrackID isEqualToString:wanted.audioTrackID]) return option;
        } else if (option.height == wanted.height) {
            return option;
        }
    }
    return nil;
}

// Download a Range finds its bytes from the file's own index: the sidx box of
// an MP4, the Cues of a WebM. Each entry is the byte offset where a piece
// starts and its time in milliseconds; the last entry is where the media ends.
typedef NS_ENUM(NSInteger, YTKACEDirectIndexResult) {
    YTKACEDirectIndexFound,
    YTKACEDirectIndexNeedsMore,
    YTKACEDirectIndexUnavailable
};

static uint64_t YTKACEDirectBigEndian(const uint8_t *bytes, NSUInteger count) {
    uint64_t value = 0;
    for (NSUInteger i = 0; i < count; i++) value = (value << 8) | bytes[i];
    return value;
}

static YTKACEDirectIndexResult YTKACEDirectMP4Index(NSData *head, int64_t total,
                                                    int64_t *initEnd,
                                                    NSArray<NSArray<NSNumber *> *> **entries,
                                                    int64_t *needed) {
    const uint8_t *bytes = (const uint8_t *)head.bytes;
    uint64_t length = head.length;
    uint64_t position = 0;
    int64_t moovEnd = -1;
    for (;;) {
        if (position + 16 > length) {
            *needed = (int64_t)position + 64 * 1024;
            return YTKACEDirectIndexNeedsMore;
        }
        uint64_t size = YTKACEDirectBigEndian(bytes + position, 4);
        const uint8_t *type = bytes + position + 4;
        uint64_t headerSize = 8;
        if (size == 1) {
            size = YTKACEDirectBigEndian(bytes + position + 8, 8);
            headerSize = 16;
        }
        if (size < headerSize) return YTKACEDirectIndexUnavailable;
        if (memcmp(type, "moov", 4) == 0) moovEnd = (int64_t)(position + size);
        if (memcmp(type, "moof", 4) == 0 || memcmp(type, "mdat", 4) == 0) {
            return YTKACEDirectIndexUnavailable;
        }
        if (memcmp(type, "sidx", 4) != 0) {
            position += size;
            continue;
        }
        if (moovEnd < 0) return YTKACEDirectIndexUnavailable;
        if (position + size > length) {
            *needed = (int64_t)(position + size);
            return YTKACEDirectIndexNeedsMore;
        }
        const uint8_t *box = bytes + position + headerSize;
        uint64_t boxLength = size - headerSize;
        uint8_t version = box[0];
        uint64_t cursor = 8;
        if (boxLength < 32) return YTKACEDirectIndexUnavailable;
        uint64_t timescale = YTKACEDirectBigEndian(box + cursor, 4);
        cursor += 4;
        uint64_t time = 0, firstOffset = 0;
        if (version == 0) {
            time = YTKACEDirectBigEndian(box + cursor, 4);
            firstOffset = YTKACEDirectBigEndian(box + cursor + 4, 4);
            cursor += 8;
        } else {
            time = YTKACEDirectBigEndian(box + cursor, 8);
            firstOffset = YTKACEDirectBigEndian(box + cursor + 8, 8);
            cursor += 16;
        }
        cursor += 2;
        uint64_t count = YTKACEDirectBigEndian(box + cursor, 2);
        cursor += 2;
        if (timescale == 0 || count == 0 || cursor + count * 12 > boxLength) {
            return YTKACEDirectIndexUnavailable;
        }
        uint64_t offset = position + size + firstOffset;
        NSMutableArray<NSArray<NSNumber *> *> *list = [NSMutableArray array];
        for (uint64_t i = 0; i < count; i++, cursor += 12) {
            uint64_t reference = YTKACEDirectBigEndian(box + cursor, 4);
            // A reference to another sidx; YouTube's files don't nest them.
            if (reference & 0x80000000ULL) return YTKACEDirectIndexUnavailable;
            [list addObject:@[@(offset), @((int64_t)(time * 1000 / timescale))]];
            offset += reference & 0x7FFFFFFFULL;
            time += YTKACEDirectBigEndian(box + cursor + 4, 4);
        }
        [list addObject:@[@(total > 0 ? MIN((int64_t)offset, total) : (int64_t)offset),
                          @((int64_t)(time * 1000 / timescale))]];
        *initEnd = moovEnd;
        *entries = list;
        return YTKACEDirectIndexFound;
    }
}

static BOOL YTKACEEBMLRead(const uint8_t *bytes, uint64_t length, uint64_t *position,
                           BOOL keepMarker, uint64_t *value, BOOL *unknown) {
    if (*position >= length) return NO;
    uint8_t first = bytes[*position];
    NSUInteger width = 1;
    while (width <= 8 && (first & (0x80 >> (width - 1))) == 0) width++;
    if (width > 8 || *position + width > length) return NO;
    uint64_t result = keepMarker ? first : (first & (0xFF >> width));
    BOOL allOnes = (first & (0xFF >> width)) == (0xFF >> width);
    for (NSUInteger i = 1; i < width; i++) {
        uint8_t byte = bytes[*position + i];
        result = (result << 8) | byte;
        if (byte != 0xFF) allOnes = NO;
    }
    *position += width;
    *value = result;
    if (unknown != NULL) *unknown = allOnes;
    return YES;
}

static YTKACEDirectIndexResult YTKACEDirectWebMIndex(NSData *head, int64_t total,
                                                     int64_t *initEnd,
                                                     NSArray<NSArray<NSNumber *> *> **entries,
                                                     int64_t *needed) {
    const uint8_t *bytes = (const uint8_t *)head.bytes;
    uint64_t length = head.length;
    uint64_t position = 0, identifier = 0, size = 0;
    BOOL unknown = NO;
    *needed = (int64_t)length + 256 * 1024;
    if (!YTKACEEBMLRead(bytes, length, &position, YES, &identifier, NULL) ||
        identifier != 0x1A45DFA3 ||
        !YTKACEEBMLRead(bytes, length, &position, NO, &size, NULL)) {
        return YTKACEDirectIndexUnavailable;
    }
    position += size;
    if (!YTKACEEBMLRead(bytes, length, &position, YES, &identifier, NULL) ||
        !YTKACEEBMLRead(bytes, length, &position, NO, &size, &unknown)) {
        return YTKACEDirectIndexNeedsMore;
    }
    if (identifier != 0x18538067) return YTKACEDirectIndexUnavailable;
    uint64_t segmentStart = position;
    uint64_t scale = 1000000;
    int64_t mediaStart = -1;
    for (;;) {
        uint64_t elementStart = position;
        if (!YTKACEEBMLRead(bytes, length, &position, YES, &identifier, NULL) ||
            !YTKACEEBMLRead(bytes, length, &position, NO, &size, &unknown)) {
            return YTKACEDirectIndexNeedsMore;
        }
        // Clusters before any Cues: the index sits at the end, out of reach.
        if (identifier == 0x1F43B675) return YTKACEDirectIndexUnavailable;
        BOOL info = identifier == 0x1549A966;
        BOOL cues = identifier == 0x1C53BB6B;
        if (unknown) return YTKACEDirectIndexUnavailable;
        if (!info && !cues) {
            position += size;
            continue;
        }
        if (position + size > length) {
            *needed = (int64_t)(position + size);
            return YTKACEDirectIndexNeedsMore;
        }
        uint64_t end = position + size;
        if (info) {
            while (position < end) {
                uint64_t child = 0, childSize = 0;
                if (!YTKACEEBMLRead(bytes, end, &position, YES, &child, NULL) ||
                    !YTKACEEBMLRead(bytes, end, &position, NO, &childSize, NULL)) break;
                if (child == 0x2AD7B1 && childSize <= 8 && position + childSize <= end) {
                    scale = YTKACEDirectBigEndian(bytes + position, (NSUInteger)childSize);
                }
                position += childSize;
            }
            position = end;
            continue;
        }
        mediaStart = (int64_t)elementStart;
        NSMutableArray<NSArray<NSNumber *> *> *list = [NSMutableArray array];
        while (position < end) {
            uint64_t point = 0, pointSize = 0;
            if (!YTKACEEBMLRead(bytes, end, &position, YES, &point, NULL) ||
                !YTKACEEBMLRead(bytes, end, &position, NO, &pointSize, NULL)) break;
            uint64_t pointEnd = MIN(position + pointSize, end);
            if (point != 0xBB) {
                position = pointEnd;
                continue;
            }
            uint64_t cueTime = 0, cluster = UINT64_MAX;
            while (position < pointEnd) {
                uint64_t child = 0, childSize = 0;
                if (!YTKACEEBMLRead(bytes, pointEnd, &position, YES, &child, NULL) ||
                    !YTKACEEBMLRead(bytes, pointEnd, &position, NO, &childSize, NULL)) break;
                uint64_t childEnd = MIN(position + childSize, pointEnd);
                if (child == 0xB3 && childSize <= 8) {
                    cueTime = YTKACEDirectBigEndian(bytes + position, (NSUInteger)childSize);
                } else if (child == 0xB7) {
                    while (position < childEnd) {
                        uint64_t field = 0, fieldSize = 0;
                        if (!YTKACEEBMLRead(bytes, childEnd, &position, YES, &field, NULL) ||
                            !YTKACEEBMLRead(bytes, childEnd, &position, NO, &fieldSize, NULL)) break;
                        if (field == 0xF1 && fieldSize <= 8 && cluster == UINT64_MAX) {
                            cluster = YTKACEDirectBigEndian(bytes + position, (NSUInteger)fieldSize);
                        }
                        position += fieldSize;
                    }
                }
                position = childEnd;
            }
            position = pointEnd;
            if (cluster == UINT64_MAX) continue;
            [list addObject:@[@((int64_t)(segmentStart + cluster)),
                              @((int64_t)(cueTime * scale / 1000000))]];
        }
        if (list.count == 0 || total <= 0) return YTKACEDirectIndexUnavailable;
        [list addObject:@[@(total), @(INT64_MAX)]];
        *initEnd = mediaStart;
        *entries = list;
        return YTKACEDirectIndexFound;
    }
}

@interface YTKACEDirectJob : NSObject
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, strong) YTKACEDirectTask *task;
@property(nonatomic, copy) NSArray<YTKACEStreamOption *> *options;
@end

@implementation YTKACEDirectJob

- (BOOL)refreshOptions {
    NSString *reason = nil;
    NSArray *options = YTKACEDirectOptions(self.videoID, self.task, &reason);
    if (options.count == 0) {
        YTKACEDownloadLog(self.identifier, @"direct refresh failed %@", reason ?: @"");
        return NO;
    }
    self.options = options;
    return YES;
}

// One ranged request, retried, with the link renewed when it has expired.
- (NSData *)fetchFrom:(int64_t)from
                   to:(int64_t)to
               option:(YTKACEStreamOption *__strong *)current
                audio:(BOOL)audio
                exact:(BOOL)exact
             received:(void (^)(int64_t bytes))received
                error:(NSError **)error {
    NSInteger status = 0;
    for (NSInteger attempt = 0; attempt < YTKACEDirectChunkAttempts; attempt++) {
        if (self.task.cancelled) break;
        if (attempt > 0) [NSThread sleepForTimeInterval:0.6 * attempt];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:(*current).URL];
        [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", from, to]
            forHTTPHeaderField:@"Range"];
        [request setValue:YTKACEDirectUserAgent forHTTPHeaderField:@"User-Agent"];
        request.timeoutInterval = 45.0;
        NSError *fetchError = nil;
        NSData *data = YTKACEDirectFetchChunk(request, self.task, received, &status, &fetchError);
        BOOL ok = (status == 206 || status == 200) && data.length != 0 &&
            (!exact || (int64_t)data.length == to - from + 1);
        if (ok) return data;
        YTKACEDownloadLog(self.identifier, @"direct chunk retry itag=%ld offset=%lld http=%ld error=%@",
            (long)(*current).itag, from, (long)status, fetchError.localizedDescription ?: @"none");
        if ((status == 403 || status == 410 || attempt == 1) && [self refreshOptions]) {
            YTKACEStreamOption *renewed = YTKACEDirectMatch(self.options, *current, audio);
            if (renewed != nil) *current = renewed;
        }
    }
    if (error != NULL) {
        *error = self.task.cancelled
            ? [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]
            : YTKACEDirectError(3, [NSString stringWithFormat:
                @"chunk failed at %lld http=%ld", from, (long)status]);
    }
    return nil;
}

// Bytes from up to limit (exclusive; 0 when the size is unknown) in chunks,
// appended to the file. Progress counts from base.
- (BOOL)appendFrom:(int64_t)from
             limit:(int64_t)limit
            option:(YTKACEStreamOption *__strong *)current
             audio:(BOOL)audio
            handle:(NSFileHandle *)handle
              base:(int64_t)base
          progress:(void (^)(int64_t bytes))progress
             error:(NSError **)error {
    int64_t offset = from;
    for (;;) {
        if (self.task.cancelled) {
            if (error != NULL) *error = [NSError errorWithDomain:NSURLErrorDomain
                code:NSURLErrorCancelled userInfo:nil];
            return NO;
        }
        int64_t end = limit > 0 ? MIN(offset + YTKACEDirectChunkSize, limit) - 1
                                : offset + YTKACEDirectChunkSize - 1;
        int64_t chunkStart = offset;
        NSData *chunk = [self fetchFrom:offset to:end option:current audio:audio exact:limit > 0
            received:^(int64_t bytes) {
                if (progress != nil) progress(base + chunkStart - from + bytes);
            } error:error];
        if (chunk == nil) return NO;
        // A full disk comes back as the write's error, not an exception.
        if (![handle writeData:chunk error:error]) return NO;
        offset += (int64_t)chunk.length;
        if (progress != nil) progress(base + offset - from);
        if (limit > 0 ? offset >= limit : (int64_t)chunk.length < YTKACEDirectChunkSize) return YES;
    }
}

- (BOOL)downloadOption:(YTKACEStreamOption *)option
                 audio:(BOOL)audio
                toFile:(NSURL *)file
              progress:(void (^)(int64_t bytes))progress
                 error:(NSError **)error {
    [NSFileManager.defaultManager createFileAtPath:file.path contents:nil attributes:nil];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:file error:error];
    if (handle == nil) return NO;
    YTKACEStreamOption *current = option;
    int64_t total = MAX((int64_t)current.contentLength, 0);
    BOOL finished = [self appendFrom:0 limit:total option:&current audio:audio handle:handle
                                base:0 progress:progress error:error];
    [handle closeFile];
    return finished;
}

// Download a Range: the header, then only the pieces that cover the range.
// Without a usable index the whole stream comes down, and the merge still cuts.
- (BOOL)downloadOption:(YTKACEStreamOption *)option
                 audio:(BOOL)audio
                toFile:(NSURL *)file
             startTime:(int64_t)startTime
               endTime:(int64_t)endTime
               planned:(void (^)(int64_t bytes))planned
              progress:(void (^)(int64_t bytes))progress
                 error:(NSError **)error {
    YTKACEStreamOption *current = option;
    int64_t total = MAX((int64_t)current.contentLength, 0);
    BOOL webm = [current.mimeType containsString:@"webm"];
    NSMutableData *head = [NSMutableData data];
    NSArray<NSArray<NSNumber *> *> *entries = nil;
    int64_t initEnd = 0;
    int64_t wanted = 128 * 1024;
    for (NSInteger round = 0; round < 6 && entries == nil; round++) {
        if (total > 0) wanted = MIN(wanted, total);
        if ((int64_t)head.length < wanted) {
            NSData *more = [self fetchFrom:(int64_t)head.length to:wanted - 1 option:&current
                audio:audio exact:NO received:nil error:error];
            if (more == nil) return NO;
            [head appendData:more];
        }
        int64_t needed = 0;
        YTKACEDirectIndexResult result = webm
            ? YTKACEDirectWebMIndex(head, total, &initEnd, &entries, &needed)
            : YTKACEDirectMP4Index(head, total, &initEnd, &entries, &needed);
        if (result == YTKACEDirectIndexUnavailable) break;
        if (result == YTKACEDirectIndexNeedsMore) {
            entries = nil;
            if (needed <= (int64_t)head.length || needed > 8 * 1024 * 1024 ||
                (total > 0 && (int64_t)head.length >= total)) break;
            wanted = needed;
        }
    }
    if (entries.count < 2 || initEnd <= 0 || initEnd > (int64_t)head.length) {
        YTKACEDownloadLog(self.identifier, @"direct range index unavailable itag=%ld, whole stream",
            (long)current.itag);
        if (planned != nil) planned(total);
        return [self downloadOption:current audio:audio toFile:file progress:progress error:error];
    }
    NSUInteger first = 0;
    for (NSUInteger i = 0; i + 1 < entries.count; i++) {
        if (entries[i][1].longLongValue <= startTime) first = i;
    }
    NSUInteger last = entries.count - 1;
    for (NSUInteger i = first + 1; i < entries.count; i++) {
        if (entries[i][1].longLongValue >= endTime) {
            last = i;
            break;
        }
    }
    int64_t from = entries[first][0].longLongValue;
    int64_t limit = entries[last][0].longLongValue;
    if (limit <= from) {
        if (planned != nil) planned(total);
        return [self downloadOption:current audio:audio toFile:file progress:progress error:error];
    }
    YTKACEDownloadLog(self.identifier, @"direct range itag=%ld header=%lld bytes=%lld-%lld of %lld",
        (long)current.itag, initEnd, from, limit, total);
    if (planned != nil) planned(initEnd + limit - from);
    [NSFileManager.defaultManager createFileAtPath:file.path contents:nil attributes:nil];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:file error:error];
    if (handle == nil) return NO;
    if (![handle writeData:[head subdataWithRange:NSMakeRange(0, (NSUInteger)initEnd)]
                     error:error]) {
        [handle closeFile];
        return NO;
    }
    if (progress != nil) progress(initEnd);
    BOOL finished = [self appendFrom:from limit:limit option:&current audio:audio handle:handle
                                base:initEnd progress:progress error:error];
    [handle closeFile];
    return finished;
}

@end

@implementation YTKACEDirectDownloader

+ (void)fetchOptionsForVideoID:(NSString *)videoID
                    completion:(void (^)(NSArray<YTKACEStreamOption *> *options))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *reason = nil;
        NSArray *options = videoID.length == 0 ? @[] :
            YTKACEDirectOptions(videoID, [YTKACEDirectTask new], &reason);
        YTKACEDownloadLog(@"direct", @"formats video=%@ count=%lu %@", videoID,
            (unsigned long)options.count, reason ?: @"");
        dispatch_async(dispatch_get_main_queue(), ^{ completion(options); });
    });
}

+ (NSString *)codecNameForOption:(YTKACEStreamOption *)option {
    NSString *mime = option.mimeType.lowercaseString ?: @"";
    if ([mime containsString:@"avc1"]) return @"H.264";
    if ([mime containsString:@"av01"]) return @"AV1";
    if ([mime containsString:@"vp9"] || [mime containsString:@"vp09"]) return @"VP9";
    if ([mime containsString:@"opus"]) return @"Opus";
    if ([mime containsString:@"mp4a"]) return @"AAC";
    return [mime componentsSeparatedByString:@";"].firstObject ?: @"";
}

+ (YTKACEDirectTask *)downloadVideoID:(NSString *)videoID
                          videoOption:(YTKACEStreamOption *)videoOption
                          audioOption:(YTKACEStreamOption *)audioOption
                            audioOnly:(BOOL)audioOnly
                           identifier:(NSString *)identifier
                             progress:(YTKACESABRProgress)progress
                           completion:(YTKACESABRCompletion)completion {
    return [self downloadVideoID:videoID videoOption:videoOption audioOption:audioOption
        audioOnly:audioOnly identifier:identifier startTime:0.0 endTime:0.0
        progress:progress completion:completion];
}

+ (YTKACEDirectTask *)downloadVideoID:(NSString *)videoID
                          videoOption:(YTKACEStreamOption *)videoOption
                          audioOption:(YTKACEStreamOption *)audioOption
                            audioOnly:(BOOL)audioOnly
                           identifier:(NSString *)identifier
                            startTime:(NSTimeInterval)startTime
                              endTime:(NSTimeInterval)endTime
                             progress:(YTKACESABRProgress)progress
                           completion:(YTKACESABRCompletion)completion {
    BOOL ranged = endTime > startTime;
    int64_t rangeStart = (int64_t)llround(MAX(startTime, 0.0) * 1000.0);
    int64_t rangeEnd = (int64_t)llround(MAX(endTime, 0.0) * 1000.0);
    YTKACEDirectTask *task = [YTKACEDirectTask new];
    YTKACEDirectJob *job = [YTKACEDirectJob new];
    job.videoID = videoID;
    job.identifier = identifier;
    job.task = task;
    void (^finish)(NSURL *, NSURL *, NSError *) = ^(NSURL *video, NSURL *audio, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(video, audio, error); });
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (videoID.length == 0) {
            finish(nil, nil, YTKACEDirectError(1, @"missing video id"));
            return;
        }
        if (![job refreshOptions]) {
            finish(nil, nil, YTKACEDirectError(1, @"no direct formats"));
            return;
        }
        YTKACEStreamOption *video = audioOnly ? nil : YTKACEDirectMatch(job.options, videoOption, NO);
        YTKACEStreamOption *audio = YTKACEDirectMatch(job.options, audioOption, YES);
        if (audio == nil || (!audioOnly && video == nil)) {
            finish(nil, nil, YTKACEDirectError(4, @"selected format not offered directly"));
            return;
        }
        YTKACEDownloadLog(identifier, @"direct start video=%ld audio=%ld",
            (long)video.itag, (long)audio.itag);
        NSURL *directory = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:[NSString stringWithFormat:@"YTKACE-%@",
                NSUUID.UUID.UUIDString] isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:directory
            withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *(^extension)(YTKACEStreamOption *) = ^NSString *(YTKACEStreamOption *option) {
            return [option.mimeType containsString:@"webm"] ? @"webm" :
                ([option.mimeType hasPrefix:@"audio/"] ? @"m4a" : @"mp4");
        };
        NSURL *videoURL = video == nil ? nil : [directory URLByAppendingPathComponent:
            [@"video." stringByAppendingString:extension(video)]];
        NSURL *audioURL = [directory URLByAppendingPathComponent:
            [@"audio." stringByAppendingString:extension(audio)]];
        __block int64_t videoBytes = 0;
        __block int64_t audioBytes = 0;
        __block int64_t videoTotal = MAX((int64_t)video.contentLength, 1);
        __block int64_t audioTotal = MAX((int64_t)audio.contentLength, 1);
        void (^report)(NSInteger) = ^(NSInteger phase) {
            if (progress == nil) return;
            double audioProgress = MIN(1.0, (double)audioBytes / (double)audioTotal);
            double videoProgress = MIN(1.0, (double)videoBytes / (double)videoTotal);
            int64_t a = audioBytes, v = videoBytes;
            dispatch_async(dispatch_get_main_queue(), ^{
                progress(audioProgress, videoProgress, a, v, phase);
            });
        };
        BOOL (^fetch)(YTKACEStreamOption *, BOOL, NSURL *, NSError **) =
            ^BOOL(YTKACEStreamOption *option, BOOL isAudio, NSURL *file, NSError **fetchError) {
            void (^received)(int64_t) = ^(int64_t bytes) {
                if (isAudio) audioBytes = bytes; else videoBytes = bytes;
                report(isAudio ? 1 : 0);
            };
            if (!ranged) {
                return [job downloadOption:option audio:isAudio toFile:file
                                  progress:received error:fetchError];
            }
            return [job downloadOption:option audio:isAudio toFile:file
                startTime:rangeStart endTime:rangeEnd planned:^(int64_t bytes) {
                    if (isAudio) audioTotal = MAX(bytes, (int64_t)1);
                    else videoTotal = MAX(bytes, (int64_t)1);
                } progress:received error:fetchError];
        };
        NSError *error = nil;
        if (video != nil && !fetch(video, NO, videoURL, &error)) {
            [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
            YTKACEDownloadLog(identifier, @"direct video failed %@", error.localizedDescription);
            finish(nil, nil, error);
            return;
        }
        if (!fetch(audio, YES, audioURL, &error)) {
            [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
            YTKACEDownloadLog(identifier, @"direct audio failed %@", error.localizedDescription);
            finish(nil, nil, error);
            return;
        }
        YTKACEDownloadLog(identifier, @"direct complete video=%lld audio=%lld",
            videoBytes, audioBytes);
        finish(videoURL, audioURL, nil);
    });
    return task;
}

@end

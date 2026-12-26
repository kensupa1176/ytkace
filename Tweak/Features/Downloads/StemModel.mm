#import "StemModel.h"
#import "DownloadLog.h"
#import "StemSeparator.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"

#import <CommonCrypto/CommonDigest.h>
#import <errno.h>

static NSString *const YTKACEStemFileName = @"SCNet_int8.bin";
static const int64_t YTKACEStemFileSize = 10901648;
static NSString *const YTKACEStemFileDigest =   // SHA-256
    @"0657e22b44ae6a6b8ab6e963ef82231fa26e8aab912cea01f41ad292a7193cd4";

// The stem-model branch of this project's repository, by the commit, which
// can't change under the sum above. A CDN hands it out; GitHub itself, which
// soon has enough of one address, is for when that doesn't answer.
static NSString *const YTKACEStemSources[] = {
    @"https://cdn.jsdelivr.net/gh/kensupa1176/ytkace@cb548d101c8318a427aec6e5c86137b21a2ae9d4",
    @"https://raw.githubusercontent.com/kensupa1176/ytkace/cb548d101c8318a427aec6e5c86137b21a2ae9d4",
};

#pragma mark - Where it lives

static NSURL *YTKACEStemFolder(void) {
    return [YTKACEApplicationSupportDirectory() URLByAppendingPathComponent:@"Models"
                                                               isDirectory:YES];
}

static NSURL *YTKACEStemFile(void) {
    return [YTKACEStemFolder() URLByAppendingPathComponent:YTKACEStemFileName isDirectory:NO];
}

// It can always be had again, so it has no business in an iCloud backup.
static void YTKACEStemExcludeFromBackup(NSURL *item) {
    NSError *error = nil;
    if (![item setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&error]) {
        YTKACEDebugLog(@"stem", @"backup exclusion failed for %@ error=%@",
            item.lastPathComponent, error.localizedDescription ?: @"unknown");
    }
}

// A full disk, however it came back: from the file system or wrapped inside
// another error.
static BOOL YTKACEStemOutOfSpace(NSError *error) {
    for (NSUInteger depth = 0; error != nil && depth < 8; depth++) {
        if ([error.domain isEqualToString:NSPOSIXErrorDomain] && error.code == ENOSPC) return YES;
        if ([error.domain isEqualToString:NSCocoaErrorDomain] &&
            error.code == NSFileWriteOutOfSpaceError) return YES;
        id underlying = error.userInfo[NSUnderlyingErrorKey];
        error = [underlying isKindOfClass:NSError.class] ? (NSError *)underlying : nil;
    }
    return NO;
}

// The file's contents if they are what they should be. Mapped, so its megabytes
// don't count as this app's memory.
static NSData *YTKACEStemContents(NSURL *file) {
    NSData *data = [NSData dataWithContentsOfURL:file options:NSDataReadingMappedAlways error:nil];
    if ((int64_t)data.length != YTKACEStemFileSize) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (size_t index = 0; index < sizeof(digest); index++) {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return [hex isEqualToString:YTKACEStemFileDigest] ? data : nil;
}

#pragma mark - Fetching

// Brings the file down to `destination`, and answers what went wrong or nil.
static NSError *YTKACEStemDownload(NSURL *source, NSURL *destination,
                                   void (^fetching)(int64_t bytes, int64_t total),
                                   BOOL (^cancelled)(void)) {
    NSURLSessionConfiguration *configuration =
        NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = 30.0;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *failure = nil;
    NSURLSessionDownloadTask *task = [session downloadTaskWithURL:source
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
            const NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSError *problem = error;
            if (problem == nil && status != 200) {
                problem = [NSError errorWithDomain:@"YTKACEStem" code:status userInfo:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)status]
                }];
            }
            // It's only there until this block returns.
            NSError *moveError = nil;
            if (problem == nil && ![NSFileManager.defaultManager moveItemAtURL:location
                    toURL:destination error:&moveError]) problem = moveError;
            failure = problem;
            dispatch_semaphore_signal(done);
        }];
    [task resume];
    [session finishTasksAndInvalidate];
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
               (int64_t)(0.2 * NSEC_PER_SEC))) != 0) {
        if (cancelled != nil && cancelled()) [task cancel];
        if (fetching == nil) continue;
        const int64_t down = MIN(task.countOfBytesReceived, YTKACEStemFileSize);
        dispatch_async(dispatch_get_main_queue(), ^{ fetching(down, YTKACEStemFileSize); });
    }
    return failure;
}

static BOOL YTKACEStemFetch(void (^fetching)(int64_t bytes, int64_t total),
                            BOOL (^cancelled)(void), NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *folder = YTKACEStemFolder();
    // The models of earlier versions, and what came down of this one before the
    // app was closed.
    [manager removeItemAtURL:folder error:nil];
    if (![manager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil
                                 error:error]) return NO;
    YTKACEStemExcludeFromBackup(folder);
    NSURL *partial = [folder URLByAppendingPathComponent:@"partial" isDirectory:NO];
    for (NSString *source : YTKACEStemSources) {
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSError *failure = YTKACEStemDownload([NSURL URLWithString:
            [NSString stringWithFormat:@"%@/%@", source, YTKACEStemFileName]], partial, fetching,
            cancelled);
        if (failure == nil && YTKACEStemContents(partial) == nil) {
            failure = [NSError errorWithDomain:@"YTKACEStem" code:0 userInfo:@{
                NSLocalizedDescriptionKey: @"it isn't the file it should be"
            }];
        }
        if (failure == nil && [manager moveItemAtURL:partial toURL:YTKACEStemFile()
                                               error:&failure]) {
            YTKACEDownloadLog(@"stem", @"weights fetched in %.1fs from %@",
                CFAbsoluteTimeGetCurrent() - started, source);
            return YES;
        }
        [manager removeItemAtURL:partial error:nil];
        *error = failure;
        if (cancelled != nil && cancelled()) break;
        YTKACEDownloadLog(@"stem", @"weights not fetched from %@: %@ %ld %@", source,
            failure.domain, (long)failure.code, failure.localizedDescription ?: @"unknown");
    }
    return NO;
}

NSData *YTKACEStemWeights(void (^fetching)(int64_t bytes, int64_t total),
                          BOOL (^cancelled)(void), NSString **message) {
    NSError *error = nil;
    NSData *data = YTKACEStemContents(YTKACEStemFile());
    if (data == nil && YTKACEStemFetch(fetching, cancelled, &error)) {
        data = YTKACEStemContents(YTKACEStemFile());
    }
    if (data != nil || (cancelled != nil && cancelled())) return data;
    *message = YTKACEStemOutOfSpace(error)
        ? YTKACELocalized(@"There isn't enough free space to get ready. Free up some space, then try again.")
        : [error.domain isEqualToString:NSURLErrorDomain]
            ? YTKACELocalized(@"Check your connection and try again.")
            : YTKACELocalized(@"The audio tools could not be loaded.");
    return nil;
}

#pragma mark - What StemSeparator.h promises

BOOL YTKACEStemModelReady(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:YTKACEStemFile().path];
}

unsigned long long YTKACEPurgeStemModel(void) {
    if (YTKACEStemSeparationRunning()) return 0;
    NSFileManager *manager = NSFileManager.defaultManager;
    unsigned long long total = 0;
    for (NSURL *item in [manager enumeratorAtURL:YTKACEStemFolder()
                      includingPropertiesForKeys:@[NSURLTotalFileAllocatedSizeKey]
                                         options:0 errorHandler:nil]) {
        NSNumber *size = nil;
        [item getResourceValue:&size forKey:NSURLTotalFileAllocatedSizeKey error:nil];
        total += size.unsignedLongLongValue;
    }
    return [manager removeItemAtURL:YTKACEStemFolder() error:nil] ? total : 0;
}

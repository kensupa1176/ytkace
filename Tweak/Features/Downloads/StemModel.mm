#import "StemModel.h"
#import "DownloadLog.h"
#import "StemSeparator.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"

#import <CommonCrypto/CommonDigest.h>
#import <errno.h>

static NSString *const YTKACEStemPackageName = @"SCNet_int8.mlpackage";
static NSString *const YTKACEStemCompiledName = @"SCNet_int8.mlmodelc";

// The stem-model branch of this project's repository, by the commit, which
// can't change under the sums below. The second hands out the same commit, for
// when the first doesn't answer.
static NSString *const YTKACEStemSources[] = {
    @"https://raw.githubusercontent.com/kensupa1176/ytkace/22ad053a5e23787c64b5c2293b698a50ed120963",
    @"https://cdn.jsdelivr.net/gh/kensupa1176/ytkace@22ad053a5e23787c64b5c2293b698a50ed120963",
};

// What the package is made of. A .mlpackage is a folder, so its files come down
// one by one.
typedef struct {
    const char *path;
    int64_t bytes;
    const char *digest;     // SHA-256
} YTKACEStemFile;

static const YTKACEStemFile YTKACEStemFiles[] = {
    { "Manifest.json", 617,
      "ec12c22b1fde29a7427e665c223d9f69fa5987f7759d6b61cf1d4a19a41d5dea" },
    { "Data/com.apple.CoreML/model.mlmodel", 381513,
      "5ee0e9a754123d067e6dfa654e51bc816509c789cbc31adc7dea043a3b653b3b" },
    { "Data/com.apple.CoreML/weights/weight.bin", 12454208,
      "a9c181a16028618c05a212eed6897941a93540c3ef4b0e670cedc0ca209b843b" },
};

#pragma mark - Where the files live

static NSURL *YTKACEStemModelsDirectory(void) {
    return [YTKACEApplicationSupportDirectory() URLByAppendingPathComponent:@"Models"
                                                               isDirectory:YES];
}

static NSURL *YTKACEStemPackageURL(void) {
    return [YTKACEStemModelsDirectory() URLByAppendingPathComponent:YTKACEStemPackageName
                                                        isDirectory:YES];
}

static NSURL *YTKACEStemCompiledURL(void) {
    return [YTKACEStemModelsDirectory() URLByAppendingPathComponent:YTKACEStemCompiledName
                                                        isDirectory:YES];
}

// Both folders are put in place with a rename, which either happens or doesn't,
// so finding one there is enough to know it is whole.
static BOOL YTKACEStemExists(NSURL *folder) {
    BOOL directory = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:folder.path
                                              isDirectory:&directory] && directory;
}

// It can always be had again, so it has no business in an iCloud backup.
static void YTKACEStemExcludeFromBackup(NSURL *item) {
    NSError *error = nil;
    if (![item setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&error]) {
        YTKACEDebugLog(@"stem", @"backup exclusion failed for %@ error=%@",
            item.lastPathComponent, error.localizedDescription ?: @"unknown");
    }
}

// What nothing reads any more: the models of earlier versions, and what came
// down of this one before the app was closed.
static void YTKACEStemSweepOldModels(void) {
    NSFileManager *manager = NSFileManager.defaultManager;
    for (NSURL *item in [manager contentsOfDirectoryAtURL:YTKACEStemModelsDirectory()
                               includingPropertiesForKeys:nil options:0 error:nil]) {
        if ([@[YTKACEStemPackageName, YTKACEStemCompiledName]
                containsObject:item.lastPathComponent]) continue;
        YTKACEDownloadLog(@"stem", @"removing the previous model %@", item.lastPathComponent);
        [manager removeItemAtURL:item error:nil];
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

#pragma mark - Fetching

// Mapped, so its megabytes don't count as this app's memory.
static BOOL YTKACEStemMatches(NSURL *file, const char *wanted) {
    NSData *data = [NSData dataWithContentsOfURL:file options:NSDataReadingMappedAlways error:nil];
    if (data.length == 0) return NO;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (size_t index = 0; index < sizeof(digest); index++) {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return [hex isEqualToString:@(wanted)];
}

// Brings one file down to `destination`, and answers what went wrong or nil.
static NSError *YTKACEStemDownload(NSURLSession *session, NSURL *source, NSURL *destination,
                                   void (^received)(int64_t bytes), BOOL (^cancelled)(void)) {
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
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
               (int64_t)(0.2 * NSEC_PER_SEC))) != 0) {
        if (cancelled != nil && cancelled()) [task cancel];
        received(task.countOfBytesReceived);
    }
    return failure;
}

// Brings all of the package down to `folder`, and answers what went wrong or
// nil.
static NSError *YTKACEStemFetchFrom(NSString *source, NSURL *folder,
                                    void (^fetching)(int64_t bytes, int64_t total),
                                    BOOL (^cancelled)(void)) {
    int64_t total = 0;
    for (const YTKACEStemFile &file : YTKACEStemFiles) total += file.bytes;
    NSURLSessionConfiguration *configuration =
        NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = 30.0;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    NSError *failure = nil;
    int64_t before = 0;
    for (const YTKACEStemFile &file : YTKACEStemFiles) {
        NSString *path = @(file.path);
        NSURL *destination = [folder URLByAppendingPathComponent:path];
        if (![NSFileManager.defaultManager
                createDirectoryAtURL:destination.URLByDeletingLastPathComponent
         withIntermediateDirectories:YES attributes:nil error:&failure]) break;
        const int64_t held = before;
        const int64_t size = file.bytes;
        failure = YTKACEStemDownload(session, [NSURL URLWithString:
            [NSString stringWithFormat:@"%@/%@/%@", source, YTKACEStemPackageName, path]],
            destination, ^(int64_t bytes) {
            if (fetching == nil) return;
            const int64_t down = held + MIN(bytes, size);
            dispatch_async(dispatch_get_main_queue(), ^{ fetching(down, total); });
        }, cancelled);
        if (failure == nil && !YTKACEStemMatches(destination, file.digest)) {
            failure = [NSError errorWithDomain:@"YTKACEStem" code:0 userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"%@ isn't the file it should be", path]
            }];
        }
        if (failure != nil) break;
        before += size;
    }
    [session finishTasksAndInvalidate];
    return failure;
}

static BOOL YTKACEStemFetch(void (^fetching)(int64_t bytes, int64_t total),
                            BOOL (^cancelled)(void), NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *partial = [YTKACEStemModelsDirectory() URLByAppendingPathComponent:@"partial"
                                                                  isDirectory:YES];
    for (NSString *source : YTKACEStemSources) {
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSError *failure = YTKACEStemFetchFrom(source, partial, fetching, cancelled);
        YTKACEStemExcludeFromBackup(YTKACEStemModelsDirectory());
        if (failure == nil && [manager moveItemAtURL:partial toURL:YTKACEStemPackageURL()
                                               error:&failure]) {
            YTKACEDownloadLog(@"stem", @"model fetched in %.1fs from %@",
                CFAbsoluteTimeGetCurrent() - started, source);
            return YES;
        }
        [manager removeItemAtURL:partial error:nil];
        *error = failure;
        if (cancelled != nil && cancelled()) break;
        YTKACEDownloadLog(@"stem", @"model not fetched from %@: %@ %ld %@", source,
            failure.domain, (long)failure.code, failure.localizedDescription ?: @"unknown");
    }
    return NO;
}

#pragma mark - Compiling and loading

static BOOL YTKACEStemCompile(NSError **error) {
    const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSFileManager *manager = NSFileManager.defaultManager;
    NSError *failure = nil;
    // The synchronous call is the right one here: this is a background queue
    // already, and the reason for a failure comes straight back. The pragma
    // keeps the build at zero warnings whichever SDK it is compiled against,
    // since newer ones put a real version on its deprecation.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSURL *built = [MLModel compileModelAtURL:YTKACEStemPackageURL() error:&failure];
#pragma clang diagnostic pop
    // The compiler leaves its work somewhere temporary, so it is moved to be
    // kept.
    if (built != nil && ![manager moveItemAtURL:built toURL:YTKACEStemCompiledURL()
                                          error:&failure]) {
        [manager removeItemAtURL:built error:nil];
        built = nil;
    }
    if (built == nil) {
        YTKACEDownloadLog(@"stem", @"model not compiled: %@",
            failure.localizedDescription ?: @"unknown");
        *error = failure;
        return NO;
    }
    YTKACEDownloadLog(@"stem", @"model compiled in %.1fs", CFAbsoluteTimeGetCurrent() - started);
    return YES;
}

MLModel *YTKACELoadStemModel(MLComputeUnits units,
                             void (^fetching)(int64_t bytes, int64_t total),
                             BOOL (^cancelled)(void), NSString **message) {
    NSFileManager *manager = NSFileManager.defaultManager;
    MLModelConfiguration *configuration = [MLModelConfiguration new];
    configuration.computeUnits = units;
    NSError *error = nil;
    // Twice: one that was compiled under an earlier iOS may not load any more,
    // and is made again.
    for (NSUInteger attempt = 0; attempt < 2; attempt++) {
        if (!YTKACEStemExists(YTKACEStemCompiledURL())) {
            YTKACEStemSweepOldModels();
            if (!YTKACEStemExists(YTKACEStemPackageURL()) &&
                !YTKACEStemFetch(fetching, cancelled, &error)) break;
            if (!YTKACEStemCompile(&error)) {
                [manager removeItemAtURL:YTKACEStemPackageURL() error:nil];
                break;
            }
        }
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        error = nil;
        MLModel *model = [MLModel modelWithContentsOfURL:YTKACEStemCompiledURL()
                                           configuration:configuration error:&error];
        if (model != nil) {
            YTKACEDownloadLog(@"stem", @"model loaded units=%ld in %.1fs", (long)units,
                CFAbsoluteTimeGetCurrent() - started);
            // Nothing reads the package again once it is compiled.
            [manager removeItemAtURL:YTKACEStemPackageURL() error:nil];
            return model;
        }
        YTKACEDownloadLog(@"stem", @"model load failed units=%ld %@ %ld %@", (long)units,
            error.domain, (long)error.code, error.localizedDescription ?: @"unknown");
        // The GPU may not take one that is whole. The CPU does, so only what
        // that can't load is made again.
        if (units != MLComputeUnitsCPUOnly) break;
        [manager removeItemAtURL:YTKACEStemCompiledURL() error:nil];
    }
    if (cancelled != nil && cancelled()) return nil;
    *message = YTKACEStemOutOfSpace(error)
        ? YTKACELocalized(@"There isn't enough free space to get ready. Free up some space, then try again.")
        : [error.domain isEqualToString:NSURLErrorDomain]
            ? YTKACELocalized(@"Check your connection and try again.")
            : YTKACELocalized(@"The audio tools could not be loaded.");
    return nil;
}

#pragma mark - What StemSeparator.h promises

BOOL YTKACEStemModelReady(void) {
    return YTKACEStemSeparationAvailable() && YTKACEStemExists(YTKACEStemCompiledURL());
}

unsigned long long YTKACEPurgeStemModel(void) {
    if (YTKACEStemSeparationRunning()) return 0;
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *models = YTKACEStemModelsDirectory();
    unsigned long long total = 0;
    for (NSURL *item in [manager enumeratorAtURL:models
                      includingPropertiesForKeys:@[NSURLTotalFileAllocatedSizeKey]
                                         options:0 errorHandler:nil]) {
        NSNumber *size = nil;
        [item getResourceValue:&size forKey:NSURLTotalFileAllocatedSizeKey error:nil];
        total += size.unsignedLongLongValue;
    }
    return [manager removeItemAtURL:models error:nil] ? total : 0;
}

#import "StemModel.h"
#import "StemSeparator.h"
#import "DownloadLog.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"

#import <CommonCrypto/CommonDigest.h>
#import <CoreML/CoreML.h>
#import <errno.h>

// A .mlpackage is a directory, so there is no one file to fetch: the three
// files below come down one at a time and the directory is built around them.
static NSString * const YTKACEStemPackageName = @"UVR-MDX-NET-Inst_HQ_3.mlpackage";
static NSString * const YTKACEStemCompiledName = @"UVR-MDX-NET-Inst_HQ_3.mlmodelc";
// Pinned to the commit the digests below were taken from rather than to main.
// The digests are fixed in this file, so a branch that moves under them would
// turn every fetch from then on into "the download was damaged", for ever and
// on every device. A commit cannot move, so the two always agree.
static NSString * const YTKACEStemRepositoryBase =
    @"https://huggingface.co/gyoom/UVR-MDX-CoreML/resolve/"
    @"aa27ab16896fdb298cdb73cceb76c950e7580c00/";

typedef struct {
    const char *path;           // inside the package, and inside the URL
    unsigned long long bytes;
    const char *digest;         // SHA-256, lower case hex
} YTKACEStemModelFile;

// The sizes are the ones the repository's own file list reports. The two
// digests for the large files are the ones it reports as well (those two are
// stored with Git LFS, whose object id is the SHA-256 of the contents); the
// digest for the small Manifest.json was taken from the file as it is served,
// because Git's own hash for it is a SHA-1 over a different set of bytes.
// Checking size and digest together catches a truncated download and also a
// sign-in or error page that arrived with a 200.
static const YTKACEStemModelFile YTKACEStemModelFiles[] = {
    {"Manifest.json", 617ULL,
     "6d4940ef8e0f2f1de2bc83ff675548206af160c66ee44f25fcdda19dcd000d38"},
    {"Data/com.apple.CoreML/model.mlmodel", 115669ULL,
     "fe4055846ccddb4a04765feb20ec7fe6530624383323782a91d125f760f05ac4"},
    {"Data/com.apple.CoreML/weights/weight.bin", 33377792ULL,
     "0a687c627a66e8dc3dc6947e31d35526164f234757208624506ff2aaf47bd1a5"},
};
static const size_t YTKACEStemModelFileCount =
    sizeof(YTKACEStemModelFiles) / sizeof(YTKACEStemModelFiles[0]);

// The wait is nearly all download; compiling is seconds. Leaving the last
// tenth of the bar for it keeps it from sitting at 100% with work to go.
static const double YTKACEStemDownloadShare = 0.9;

// Room for the package, for the copy the compiler writes beside it, and some
// slack. A disk that fills up halfway through leaves a damaged file and no
// clear reason for it.
static const unsigned long long YTKACEStemSpaceFactor = 3;

#pragma mark - Where the files live

static NSURL *YTKACEStemModelsDirectory(void) {
    return [YTKACEApplicationSupportDirectory() URLByAppendingPathComponent:@"Models"
                                                               isDirectory:YES];
}

static NSURL *YTKACEStemCompiledURL(void) {
    return [YTKACEStemModelsDirectory() URLByAppendingPathComponent:YTKACEStemCompiledName
                                                        isDirectory:YES];
}

static NSURL *YTKACEStemPackageURL(void) {
    return [YTKACEStemModelsDirectory() URLByAppendingPathComponent:YTKACEStemPackageName
                                                        isDirectory:YES];
}

// The name the package is built under. Only a whole package is ever renamed to
// the real name, so a fetch that dies halfway can never be mistaken for a
// finished one.
static NSURL *YTKACEStemPartialURL(void) {
    return [YTKACEStemModelsDirectory()
        URLByAppendingPathComponent:[YTKACEStemPackageName stringByAppendingString:@".partial"]
                        isDirectory:YES];
}

// The compiled directory is put in place with a rename, which either happens
// or doesn't, so finding it there is enough to know it is whole.
static BOOL YTKACEStemCompiledExists(void) {
    BOOL directory = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:YTKACEStemCompiledURL().path
                                             isDirectory:&directory] && directory;
}

// The model's inputs and outputs are fp16, which Core ML only hands out from
// iOS 16 on, so below that there is nothing here worth fetching.
static BOOL YTKACEStemModelRunnable(void) {
    if (@available(iOS 16.0, *)) return YES;
    return NO;
}

// The model can always be fetched again, so it has no business in an iCloud
// backup. The flag goes on the folder and covers what is inside it, the same
// way the Downloads folder is handled in Preferences.mm.
static void YTKACEStemExcludeFromBackup(NSURL *item) {
    NSNumber *current = nil;
    [item getResourceValue:&current forKey:NSURLIsExcludedFromBackupKey error:nil];
    if (current.boolValue) return;
    NSError *error = nil;
    if (![item setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&error]) {
        YTKACEDebugLog(@"stem", @"backup exclusion failed for %@ error=%@",
            item.lastPathComponent, error.localizedDescription ?: @"unknown");
    }
}

// What something takes up, counted the way the downloads purge counts it.
static unsigned long long YTKACEStemBytesAt(NSURL *root) {
    NSFileManager *manager = NSFileManager.defaultManager;
    BOOL directory = NO;
    if (![manager fileExistsAtPath:root.path isDirectory:&directory]) return 0;
    if (!directory) {
        NSNumber *size = nil;
        [root getResourceValue:&size forKey:NSURLTotalFileAllocatedSizeKey error:nil];
        return size.unsignedLongLongValue;
    }
    unsigned long long total = 0;
    NSDirectoryEnumerator<NSURL *> *items =
        [manager enumeratorAtURL:root
      includingPropertiesForKeys:@[NSURLTotalFileAllocatedSizeKey]
                         options:0
                    errorHandler:nil];
    for (NSURL *item in items) {
        NSNumber *size = nil;
        [item getResourceValue:&size forKey:NSURLTotalFileAllocatedSizeKey error:nil];
        total += size.unsignedLongLongValue;
    }
    return total;
}

#pragma mark - What went wrong, in one line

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

static NSString *YTKACEStemNoSpaceMessage(void) {
    return YTKACELocalized(@"Not enough free space for the audio tools");
}

static NSString *YTKACEStemNotPreparedMessage(void) {
    return YTKACELocalized(@"The audio tools couldn't be set up on this iPhone.");
}

// Low Data Mode is turned down by the session on purpose, and a plain "check
// your connection" would send the user hunting for a fault that isn't there.
static NSString *YTKACEStemNetworkMessage(NSError *error) {
    NSNumber *reason = error.userInfo[NSURLErrorNetworkUnavailableReasonKey];
    if ([reason isKindOfClass:NSNumber.class] &&
        reason.integerValue == NSURLErrorNetworkUnavailableReasonConstrained) {
        return YTKACELocalized(
            @"Low Data Mode is stopping the download. Turn it off and try again.");
    }
    return YTKACELocalized(
        @"The audio tools couldn't be downloaded. Check the connection and try again.");
}

#pragma mark - The single flight, and everyone riding on it

typedef void (^YTKACEStemProgressBlock)(double fraction);
typedef void (^YTKACEStemCompletionBlock)(BOOL ready, NSString *_Nullable error);

static NSLock *YTKACEStemLock(void) {
    static NSLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSLock new]; });
    return lock;
}

// All three below belong to the lock above.
static BOOL YTKACEStemFetching;
static NSMutableArray *YTKACEStemProgressBlocks;
static NSMutableArray *YTKACEStemCompletionBlocks;

// Progress and completion are promised on the main queue, and a later caller
// rides on the fetch already running, so each report goes to everyone at once.
static void YTKACEStemReportProgress(double fraction) {
    NSLock *lock = YTKACEStemLock();
    [lock lock];
    NSArray *blocks = [YTKACEStemProgressBlocks copy];
    [lock unlock];
    if (blocks.count == 0) return;
    double clamped = fraction < 0.0 ? 0.0 : (fraction > 1.0 ? 1.0 : fraction);
    dispatch_async(dispatch_get_main_queue(), ^{
        for (YTKACEStemProgressBlock block in blocks) block(clamped);
    });
}

// The end of the fetch for every caller at once. Clearing the state here, and
// only here, is what lets the next call start a fresh fetch.
static void YTKACEStemFinish(BOOL ready, NSString *message) {
    NSLock *lock = YTKACEStemLock();
    [lock lock];
    NSArray *blocks = [YTKACEStemCompletionBlocks copy];
    YTKACEStemProgressBlocks = nil;
    YTKACEStemCompletionBlocks = nil;
    YTKACEStemFetching = NO;
    [lock unlock];
    YTKACEDownloadLog(@"stem", @"model fetch %@ %@", ready ? @"ready" : @"failed",
        message ?: @"");
    if (blocks.count == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (YTKACEStemCompletionBlock block in blocks) block(ready, message);
    });
}

#pragma mark - Fetching one file

// One file of the package. The task's temporary file is thrown away the moment
// the delegate method returns, so the move into place happens inside it.
@interface YTKACEStemFetchReceiver : NSObject <NSURLSessionDownloadDelegate>
@property(nonatomic, strong) NSURL *destination;
@property(nonatomic, strong) NSError *failure;
@property(nonatomic, assign) NSInteger status;
@property(nonatomic, strong) dispatch_semaphore_t done;
@property(nonatomic, copy) void (^wrote)(int64_t bytes);
@property(nonatomic, assign) CFAbsoluteTime lastReport;
@end

@implementation YTKACEStemFetchReceiver

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    (void)session;
    (void)downloadTask;
    (void)bytesWritten;
    // The expected total is the repository's, and the bar is drawn from the
    // sizes this file already knows, so it is of no use here.
    (void)totalBytesExpectedToWrite;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.wrote == nil || now - self.lastReport < 0.1) return;
    self.lastReport = now;
    self.wrote(totalBytesWritten);
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    (void)session;
    NSHTTPURLResponse *response = [downloadTask.response isKindOfClass:NSHTTPURLResponse.class]
        ? (NSHTTPURLResponse *)downloadTask.response : nil;
    self.status = response != nil ? response.statusCode : 0;
    // Anything but a 200 arrives as a perfectly readable file, so it has to be
    // turned away here rather than later.
    if (self.status != 200) return;
    NSFileManager *manager = NSFileManager.defaultManager;
    NSError *error = nil;
    if (![manager createDirectoryAtURL:self.destination.URLByDeletingLastPathComponent
           withIntermediateDirectories:YES attributes:nil error:&error]) {
        self.failure = error;
        return;
    }
    [manager removeItemAtURL:self.destination error:nil];
    if (![manager moveItemAtURL:location toURL:self.destination error:&error]) {
        self.failure = error;
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    // A failed move was already recorded above; this call carries no error of
    // its own in that case, so it must not clear it.
    if (error != nil) self.failure = error;
    dispatch_semaphore_signal(self.done);
}

@end

// One file, straight into place inside the part-built package. This blocks the
// calling queue; the session answers on its own queue, so the wait is safe, and
// timeoutIntervalForResource is what guarantees it ends.
static BOOL YTKACEStemFetchFile(NSURLSession *session,
                                YTKACEStemFetchReceiver *receiver,
                                NSString *relative,
                                NSURL *destination,
                                void (^wrote)(int64_t bytes),
                                NSError **error) {
    NSURL *URL = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@/%@",
        YTKACEStemRepositoryBase, YTKACEStemPackageName, relative]];
    receiver.destination = destination;
    receiver.failure = nil;
    receiver.status = 0;
    receiver.wrote = wrote;
    receiver.lastReport = 0.0;
    receiver.done = dispatch_semaphore_create(0);
    NSURLSessionDownloadTask *task = [session downloadTaskWithURL:URL];
    // Started here rather than through YTKACEStartDownloadTask: paused
    // downloads would hold this one back for ever, and the user is waiting in
    // front of a bar for a feature, not queueing a video.
    [task resume];
    dispatch_semaphore_wait(receiver.done, DISPATCH_TIME_FOREVER);
    if (receiver.failure != nil) {
        if (error != NULL) *error = receiver.failure;
        return NO;
    }
    if (receiver.status != 200) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorBadServerResponse
                                     userInfo:@{NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"%@ http=%ld", relative, (long)receiver.status]}];
        }
        return NO;
    }
    return YES;
}

#pragma mark - Checking what came down

// SHA-256 of a file, a megabyte at a time. Hashing a mapped 32 MB file would
// pull all of it into this process at once, and a memory kill here takes
// YouTube down with it.
static NSString *YTKACEStemDigest(NSURL *file) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
    if (handle == nil) return nil;
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    // A pool a chunk, so the megabytes are handed back as they are read instead
    // of piling up until this whole function returns; 32 MB held at once inside
    // YouTube is the thing reading in chunks is here to avoid.
    for (;;) @autoreleasepool {
        NSData *chunk = [handle readDataUpToLength:1024 * 1024 error:nil];
        if (chunk.length == 0) break;
        CC_SHA256_Update(&context, chunk.bytes, (CC_LONG)chunk.length);
    }
    [handle closeAndReturnError:nil];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (size_t i = 0; i < sizeof(digest); i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

// Every file the right length and the right contents. Checked before the
// package is renamed into place, because a short or swapped file compiles
// perfectly well and then quietly turns the song into noise.
static BOOL YTKACEStemVerify(NSURL *package) {
    for (size_t i = 0; i < YTKACEStemModelFileCount; i++) {
        const YTKACEStemModelFile *file = &YTKACEStemModelFiles[i];
        NSString *relative = [NSString stringWithUTF8String:file->path];
        NSURL *item = [NSURL fileURLWithPath:
            [package.path stringByAppendingPathComponent:relative]];
        NSNumber *size = nil;
        [item getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        NSString *digest = YTKACEStemDigest(item);
        if (size.unsignedLongLongValue == file->bytes &&
            [digest isEqualToString:[NSString stringWithUTF8String:file->digest]]) {
            continue;
        }
        YTKACEDebugLog(@"stem", @"damaged %@ bytes=%llu want=%llu sha=%@ want=%s",
            relative, size.unsignedLongLongValue, file->bytes, digest ?: @"none",
            file->digest);
        return NO;
    }
    return YES;
}

#pragma mark - The fetch itself

// Fetch the three files under a part-built name, check them, rename the folder
// into place, compile it, and keep only the compiled form.
static void YTKACEStemRunFetch(void) {
    // A fetch can be asked for in the gap between the check at the door and
    // this queue picking the work up, so ask once more before downloading
    // 32 MB that is already there.
    if (YTKACEStemCompiledExists()) {
        YTKACEStemReportProgress(1.0);
        YTKACEStemFinish(YES, nil);
        return;
    }
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *models = YTKACEStemModelsDirectory();
    NSURL *partial = YTKACEStemPartialURL();
    NSURL *package = YTKACEStemPackageURL();
    NSURL *compiled = YTKACEStemCompiledURL();
    unsigned long long total = YTKACEStemModelBytes();

    NSError *error = nil;
    if (![manager createDirectoryAtURL:models withIntermediateDirectories:YES
                            attributes:nil error:&error]) {
        YTKACEDebugLog(@"stem", @"models folder failed %@",
            error.localizedDescription ?: @"unknown");
        YTKACEStemFinish(NO, YTKACEStemOutOfSpace(error) ? YTKACEStemNoSpaceMessage()
                                                         : YTKACEStemNotPreparedMessage());
        return;
    }
    YTKACEStemExcludeFromBackup(models);

    NSNumber *available = nil;
    [models getResourceValue:&available
                      forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                       error:nil];
    unsigned long long needed = total * YTKACEStemSpaceFactor;
    if (available != nil && available.longLongValue < (long long)needed) {
        YTKACEDebugLog(@"stem", @"not enough space free=%lld needed=%llu",
            available.longLongValue, needed);
        YTKACEStemFinish(NO, YTKACEStemNoSpaceMessage());
        return;
    }

    // Whatever an earlier fetch left behind is worth nothing; start clean.
    [manager removeItemAtURL:partial error:nil];
    [manager removeItemAtURL:package error:nil];

    NSURLSessionConfiguration *configuration =
        NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = 60.0;
    configuration.timeoutIntervalForResource = 1800.0;
    // The user is watching a bar, so a network that never comes back should
    // say so rather than be waited on.
    configuration.waitsForConnectivity = NO;
    // 32 MB over cellular is about what a few minutes of video costs, which
    // this build downloads without asking, and refusing it would look like a
    // broken feature to anyone away from Wi-Fi. Low Data Mode is the one
    // exception: there the user has asked for large transfers to be held back,
    // so that is obeyed and said out loud instead of worked around.
    configuration.allowsCellularAccess = YES;
    configuration.allowsExpensiveNetworkAccess = YES;
    configuration.allowsConstrainedNetworkAccess = NO;
    YTKACEStemFetchReceiver *receiver = [YTKACEStemFetchReceiver new];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration
                                                          delegate:receiver
                                                     delegateQueue:nil];

    unsigned long long fetched = 0;
    BOOL ok = YES;
    NSString *message = nil;
    for (size_t i = 0; i < YTKACEStemModelFileCount; i++) {
        const YTKACEStemModelFile *file = &YTKACEStemModelFiles[i];
        NSString *relative = [NSString stringWithUTF8String:file->path];
        NSURL *destination = [NSURL fileURLWithPath:
            [partial.path stringByAppendingPathComponent:relative]];
        unsigned long long base = fetched;
        NSError *fetchError = nil;
        ok = YTKACEStemFetchFile(session, receiver, relative, destination, ^(int64_t bytes) {
            unsigned long long seen = base + (bytes > 0 ? (unsigned long long)bytes : 0ULL);
            YTKACEStemReportProgress((double)seen / (double)total * YTKACEStemDownloadShare);
        }, &fetchError);
        if (!ok) {
            YTKACEDebugLog(@"stem", @"fetch failed %@ error=%@", relative,
                fetchError.localizedDescription ?: @"unknown");
            message = YTKACEStemOutOfSpace(fetchError) ? YTKACEStemNoSpaceMessage()
                                                       : YTKACEStemNetworkMessage(fetchError);
            break;
        }
        fetched += file->bytes;
        YTKACEStemReportProgress((double)fetched / (double)total * YTKACEStemDownloadShare);
    }
    [session finishTasksAndInvalidate];

    if (ok && !YTKACEStemVerify(partial)) {
        ok = NO;
        message = YTKACELocalized(@"The download was damaged. Try again.");
    }
    if (ok && ![manager moveItemAtURL:partial toURL:package error:&error]) {
        YTKACEDebugLog(@"stem", @"package move failed %@",
            error.localizedDescription ?: @"unknown");
        ok = NO;
        message = YTKACEStemOutOfSpace(error) ? YTKACEStemNoSpaceMessage()
                                              : YTKACEStemNotPreparedMessage();
    }
    if (!ok) {
        [manager removeItemAtURL:partial error:nil];
        [manager removeItemAtURL:package error:nil];
        YTKACEStemFinish(NO, message);
        return;
    }

    YTKACEStemReportProgress(YTKACEStemDownloadShare);
    YTKACEDebugLog(@"stem", @"compiling %@", YTKACEStemPackageName);
    // The synchronous call is the right one here: this is already a background
    // queue and the reason for a failure comes straight back. The pragma keeps
    // the build at zero warnings whichever SDK it is compiled against, since
    // newer ones put a real version on its deprecation.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSURL *built = [MLModel compileModelAtURL:package error:&error];
#pragma clang diagnostic pop
    if (built == nil) {
        YTKACEDebugLog(@"stem", @"compile failed %@",
            error.localizedDescription ?: @"unknown");
        [manager removeItemAtURL:package error:nil];
        YTKACEStemFinish(NO, YTKACEStemOutOfSpace(error) ? YTKACEStemNoSpaceMessage()
                                                         : YTKACEStemNotPreparedMessage());
        return;
    }

    // The compiler leaves its work somewhere temporary that is cleared out
    // from under us, so it has to be moved to be kept.
    [manager removeItemAtURL:compiled error:nil];
    if (![manager moveItemAtURL:built toURL:compiled error:&error]) {
        YTKACEDebugLog(@"stem", @"compiled move failed %@",
            error.localizedDescription ?: @"unknown");
        [manager removeItemAtURL:built error:nil];
        [manager removeItemAtURL:package error:nil];
        YTKACEStemFinish(NO, YTKACEStemOutOfSpace(error) ? YTKACEStemNoSpaceMessage()
                                                         : YTKACEStemNotPreparedMessage());
        return;
    }
    YTKACEStemExcludeFromBackup(compiled);

    // The package is 32 MB that nothing reads again: the separator only ever
    // opens the compiled folder. Keeping it as a spare would double the cost
    // of the one thing this feature asks for, and getting it back is the same
    // single download, so it goes.
    [manager removeItemAtURL:package error:nil];
    YTKACEDebugLog(@"stem", @"compiled bytes=%llu", YTKACEStemBytesAt(compiled));
    YTKACEStemReportProgress(1.0);
    YTKACEStemFinish(YES, nil);
}

#pragma mark - What StemSeparator.h promises

BOOL YTKACEStemModelReady(void) {
    return YTKACEStemModelRunnable() && YTKACEStemCompiledExists();
}

unsigned long long YTKACEStemModelBytes(void) {
    unsigned long long total = 0;
    for (size_t i = 0; i < YTKACEStemModelFileCount; i++) {
        total += YTKACEStemModelFiles[i].bytes;
    }
    return total;
}

void YTKACEFetchStemModel(void (^_Nullable progress)(double fraction),
                          void (^_Nullable completion)(BOOL ready,
                                                       NSString *_Nullable error)) {
    if (!YTKACEStemModelRunnable()) {
        if (completion == nil) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(NO, YTKACELocalized(@"Separating audio needs iOS 16 or later."));
        });
        return;
    }
    if (YTKACEStemCompiledExists()) {
        // Answer on the main queue even though the answer was already known, so
        // a caller never sees completion run before its own call returns.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (progress != nil) progress(1.0);
            if (completion != nil) completion(YES, nil);
        });
        return;
    }
    NSLock *lock = YTKACEStemLock();
    [lock lock];
    if (YTKACEStemProgressBlocks == nil) YTKACEStemProgressBlocks = [NSMutableArray array];
    if (YTKACEStemCompletionBlocks == nil) YTKACEStemCompletionBlocks = [NSMutableArray array];
    if (progress != nil) [YTKACEStemProgressBlocks addObject:[progress copy]];
    if (completion != nil) [YTKACEStemCompletionBlocks addObject:[completion copy]];
    BOOL running = YTKACEStemFetching;
    YTKACEStemFetching = YES;
    [lock unlock];
    if (running) {
        // Joining the fetch in flight. Starting a second one would pull the
        // same 32 MB into the same folder twice and have the two fight over it.
        YTKACEDebugLog(@"stem", @"model fetch joined");
        return;
    }
    YTKACEDownloadLog(@"stem", @"model fetch start bytes=%llu", YTKACEStemModelBytes());
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        YTKACEStemRunFetch();
    });
}

BOOL YTKACERemoveStemModel(void) {
    NSLock *lock = YTKACEStemLock();
    [lock lock];
    BOOL running = YTKACEStemFetching;
    [lock unlock];
    // Pulling the files out from under a running fetch would leave half a
    // package behind and no way to tell afterwards what happened.
    if (running) {
        YTKACEDebugLog(@"stem", @"model remove refused, fetch running");
        return NO;
    }
    NSFileManager *manager = NSFileManager.defaultManager;
    BOOL gone = YES;
    for (NSURL *item in @[YTKACEStemCompiledURL(), YTKACEStemPackageURL(),
                          YTKACEStemPartialURL()]) {
        [manager removeItemAtURL:item error:nil];
        if ([manager fileExistsAtPath:item.path]) gone = NO;
    }
    YTKACEDownloadLog(@"stem", @"model removed=%d", gone);
    return gone;
}

#pragma mark - What StemModel.h adds

NSURL *_Nullable YTKACEStemModelURL(void) {
    if (!YTKACEStemModelRunnable() || !YTKACEStemCompiledExists()) return nil;
    return YTKACEStemCompiledURL();
}

BOOL YTKACEStemModelFetchRunning(void) {
    NSLock *lock = YTKACEStemLock();
    [lock lock];
    BOOL running = YTKACEStemFetching;
    [lock unlock];
    return running;
}

unsigned long long YTKACEStemModelDiskBytes(void) {
    return YTKACEStemBytesAt(YTKACEStemCompiledURL()) +
           YTKACEStemBytesAt(YTKACEStemPackageURL()) +
           YTKACEStemBytesAt(YTKACEStemPartialURL());
}

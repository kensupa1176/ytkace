#import "StemModel.h"
#import "StemSeparator.h"
#import "DownloadLog.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"

#import <CommonCrypto/CommonDigest.h>
#import <CoreML/CoreML.h>
#import <errno.h>

// Which of the two conversions to fetch. Off is the light one, which is half
// the download and the one every device should want; on is the exact one, for
// the devices where the light one is said to come back silent.
static NSString * const YTKACEStemExactKey =
    @"YTKACE.Preference.Downloads.StemModelExact";

// A .mlpackage is a directory, so there is no one file to fetch: the three
// files a package is made of come down one at a time and the directory is
// built around them.
static const size_t YTKACEStemModelFileCount = 3;

typedef struct {
    const char *path;           // inside the package, and inside the URL
    unsigned long long bytes;
    const char *digest;         // SHA-256, lower case hex
} YTKACEStemModelFile;

// One precision: what it is called in the repository and on the disk, and the
// three files to fetch. The package name is used on both sides on purpose, so
// a folder in Models says which conversion it holds.
typedef struct {
    const char *package;        // the .mlpackage, in the repository and here
    const char *compiled;       // what the compiled form is called here
    YTKACEStemModelFile files[YTKACEStemModelFileCount];
} YTKACEStemModelVariant;

// Pinned to the commit the digests below were taken from rather than to main.
// The digests are fixed in this file, so a branch that moves under them would
// turn every fetch from then on into "the download was damaged", for ever and
// on every device. A commit cannot move, so the two always agree.
static NSString * const YTKACEStemRepositoryBase =
    @"https://huggingface.co/simopa71/preso-stems/resolve/"
    @"018240cb92332d708a3f83cee6d19b77494543fb/";

// The sizes are the ones the repository's own file list reports. The digests
// for the two large files are the ones it reports as well (those are stored
// with Git LFS, whose object id is the SHA-256 of the contents); the digest
// for the small Manifest.json was taken from the file as it is served, because
// Git's own hash for it is a SHA-1 over a different set of bytes. The two
// manifests differ, so they are listed per precision rather than shared.
// Checking size and digest together catches a truncated download and also a
// sign-in or error page that arrived with a 200.
static const YTKACEStemModelVariant YTKACEStemModelVariants[] = {
    // Float16, about 23 MB. The default.
    {
        "SCNet_fp16.mlpackage", "SCNet_fp16.mlmodelc",
        {
            {"Manifest.json", 617ULL,
             "ea2a3402c75c1b7f65c1e37549cac425fb511f0e606223a882ab0322337181fc"},
            {"Data/com.apple.CoreML/model.mlmodel", 401753ULL,
             "5c0c56b072edcef232d6bfd78655e4c53c1b22c4b9a59c2afd6bd3f423b28811"},
            {"Data/com.apple.CoreML/weights/weight.bin", 22631328ULL,
             "2d349210f43c1db1c9f50194956fa877e777fbc3b2b53a21011c5ddbbab5de54"},
        },
    },
    // Float32, about 45 MB. Only for the devices the light one fails on.
    {
        "SCNet_fp32.mlpackage", "SCNet_fp32.mlmodelc",
        {
            {"Manifest.json", 617ULL,
             "ec12c22b1fde29a7427e665c223d9f69fa5987f7759d6b61cf1d4a19a41d5dea"},
            {"Data/com.apple.CoreML/model.mlmodel", 362137ULL,
             "1a96b1efe357797abca675f0d854924a6056b7cc8785ebe4725febd9aae124d0"},
            {"Data/com.apple.CoreML/weights/weight.bin", 45238400ULL,
             "19068667fcbdb502673e9b15a3887170303b4c5aac99550dc923ad11f794cd37"},
        },
    },
};
static const size_t YTKACEStemLightIndex = 0;
static const size_t YTKACEStemExactIndex = 1;
static const size_t YTKACEStemModelVariantCount =
    sizeof(YTKACEStemModelVariants) / sizeof(YTKACEStemModelVariants[0]);

// What the model this feature used to run on left behind: UVR-MDX-NET-Inst_HQ_3,
// 32 MB of it. Nothing reads it any more, so it is swept out rather than left
// sitting on the disk of everyone who fetched it before the change.
static NSString * const YTKACEStemLegacyNames[] = {
    @"UVR-MDX-NET-Inst_HQ_3.mlmodelc",
    @"UVR-MDX-NET-Inst_HQ_3.mlpackage",
    @"UVR-MDX-NET-Inst_HQ_3.mlpackage.partial",
};
static const size_t YTKACEStemLegacyNameCount =
    sizeof(YTKACEStemLegacyNames) / sizeof(YTKACEStemLegacyNames[0]);

// The wait is nearly all download; compiling is seconds. Leaving the last
// tenth of the bar for it keeps it from sitting at 100% with work to go.
static const double YTKACEStemDownloadShare = 0.9;

// Room for the package, for the copy the compiler writes beside it, and some
// slack. A disk that fills up halfway through leaves a damaged file and no
// clear reason for it.
static const unsigned long long YTKACEStemSpaceFactor = 3;

#pragma mark - Which precision

static const YTKACEStemModelVariant *YTKACEStemVariantAt(size_t index) {
    return &YTKACEStemModelVariants[index];
}

// Asked for fresh every time: the setting can change between any two calls.
static size_t YTKACEStemChosenIndex(void) {
    return YTKACEStemModelUsesExact() ? YTKACEStemExactIndex : YTKACEStemLightIndex;
}

// The precision that is not the given one. There are two, so "the other" is
// the whole of the rest.
static size_t YTKACEStemOtherIndex(size_t index) {
    return index == YTKACEStemExactIndex ? YTKACEStemLightIndex : YTKACEStemExactIndex;
}

static const YTKACEStemModelVariant *YTKACEStemChosenVariant(void) {
    return YTKACEStemVariantAt(YTKACEStemChosenIndex());
}

#pragma mark - Where the files live

static NSURL *YTKACEStemModelsDirectory(void) {
    return [YTKACEApplicationSupportDirectory() URLByAppendingPathComponent:@"Models"
                                                               isDirectory:YES];
}

static NSURL *YTKACEStemCompiledURLFor(const YTKACEStemModelVariant *variant) {
    NSString *name = [NSString stringWithUTF8String:variant->compiled];
    return [YTKACEStemModelsDirectory() URLByAppendingPathComponent:name
                                                        isDirectory:YES];
}

static NSURL *YTKACEStemPackageURLFor(const YTKACEStemModelVariant *variant) {
    NSString *name = [NSString stringWithUTF8String:variant->package];
    return [YTKACEStemModelsDirectory() URLByAppendingPathComponent:name
                                                        isDirectory:YES];
}

// The name the package is built under. Only a whole package is ever renamed to
// the real name, so a fetch that dies halfway can never be mistaken for a
// finished one.
static NSURL *YTKACEStemPartialURLFor(const YTKACEStemModelVariant *variant) {
    NSString *name = [[NSString stringWithUTF8String:variant->package]
        stringByAppendingString:@".partial"];
    return [YTKACEStemModelsDirectory() URLByAppendingPathComponent:name
                                                        isDirectory:YES];
}

// Everything one precision can have on the disk, in the order a delete wants:
// the compiled model first, because that is the one the separator opens.
static NSArray<NSURL *> *YTKACEStemItemsFor(const YTKACEStemModelVariant *variant) {
    return @[YTKACEStemCompiledURLFor(variant), YTKACEStemPackageURLFor(variant),
             YTKACEStemPartialURLFor(variant)];
}

// The compiled directory is put in place with a rename, which either happens
// or doesn't, so finding it there is enough to know it is whole.
static BOOL YTKACEStemCompiledExistsFor(const YTKACEStemModelVariant *variant) {
    BOOL directory = NO;
    return [NSFileManager.defaultManager
        fileExistsAtPath:YTKACEStemCompiledURLFor(variant).path
             isDirectory:&directory] && directory;
}

// The model is specification version 8, which Core ML only reads from iOS 16
// on, so below that there is nothing here worth fetching. True of both
// precisions: the exact one is no way around the requirement.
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

// Everything one precision left on the disk. Used when the setting is flipped
// and again before a fetch, so only the chosen precision is ever kept: two of
// these side by side are 68 MB for a feature that needs one of them.
static void YTKACEStemDiscardVariant(const YTKACEStemModelVariant *variant) {
    NSFileManager *manager = NSFileManager.defaultManager;
    for (NSURL *item in YTKACEStemItemsFor(variant)) {
        if (![manager fileExistsAtPath:item.path]) continue;
        YTKACEDownloadLog(@"stem", @"discarding %@", item.lastPathComponent);
        [manager removeItemAtURL:item error:nil];
    }
}

// The old model's leftovers, once per launch and off the main thread: this is
// reached from the settings page and the download list, both of which ask on
// the main thread, and a handful of unlink() calls have no business there.
static void YTKACEStemSweepLegacy(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSFileManager *manager = NSFileManager.defaultManager;
            NSURL *models = YTKACEStemModelsDirectory();
            for (size_t i = 0; i < YTKACEStemLegacyNameCount; i++) {
                NSURL *item = [models URLByAppendingPathComponent:YTKACEStemLegacyNames[i]
                                                      isDirectory:YES];
                if (![manager fileExistsAtPath:item.path]) continue;
                YTKACEDownloadLog(@"stem", @"removing the previous model %@",
                    YTKACEStemLegacyNames[i]);
                [manager removeItemAtURL:item error:nil];
            }
        });
    });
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

static BOOL YTKACEStemFetchInFlight(void) {
    NSLock *lock = YTKACEStemLock();
    [lock lock];
    BOOL running = YTKACEStemFetching;
    [lock unlock];
    return running;
}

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
                                NSString *package,
                                NSString *relative,
                                NSURL *destination,
                                void (^wrote)(int64_t bytes),
                                NSError **error) {
    NSURL *URL = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@/%@",
        YTKACEStemRepositoryBase, package, relative]];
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

// SHA-256 of a file, a megabyte at a time. Hashing a mapped 45 MB file would
// pull all of it into this process at once, and a memory kill here takes
// YouTube down with it.
static NSString *YTKACEStemDigest(NSURL *file) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
    if (handle == nil) return nil;
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    // A pool a chunk, so the megabytes are handed back as they are read instead
    // of piling up until this whole function returns; tens of megabytes held at
    // once inside YouTube is the thing reading in chunks is here to avoid.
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

// Every file the right length and the right contents, for the precision being
// fetched. Checked before the package is renamed into place, because a short
// or swapped file compiles perfectly well and then quietly turns the song into
// noise. The digests also tell the two precisions apart, so a package built
// from the wrong half of the repository is turned away here too.
static BOOL YTKACEStemVerify(const YTKACEStemModelVariant *variant, NSURL *package) {
    for (size_t i = 0; i < YTKACEStemModelFileCount; i++) {
        const YTKACEStemModelFile *file = &variant->files[i];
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

// How much the chosen precision costs to download.
static unsigned long long YTKACEStemBytesFor(const YTKACEStemModelVariant *variant) {
    unsigned long long total = 0;
    for (size_t i = 0; i < YTKACEStemModelFileCount; i++) {
        total += variant->files[i].bytes;
    }
    return total;
}

// Fetch the three files under a part-built name, check them, rename the folder
// into place, compile it, and keep only the compiled form.
static void YTKACEStemRunFetch(void) {
    // Read once and carried through: the setting could be flipped while this
    // runs, and a fetch that changed target halfway would leave half of each
    // precision behind.
    const size_t chosen = YTKACEStemChosenIndex();
    const YTKACEStemModelVariant *variant = YTKACEStemVariantAt(chosen);
    // A fetch can be asked for in the gap between the check at the door and
    // this queue picking the work up, so ask once more before downloading
    // tens of megabytes that are already there.
    if (YTKACEStemCompiledExistsFor(variant)) {
        YTKACEStemReportProgress(1.0);
        YTKACEStemFinish(YES, nil);
        return;
    }
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *models = YTKACEStemModelsDirectory();
    NSURL *partial = YTKACEStemPartialURLFor(variant);
    NSURL *package = YTKACEStemPackageURLFor(variant);
    NSURL *compiled = YTKACEStemCompiledURLFor(variant);
    NSString *packageName = [NSString stringWithUTF8String:variant->package];
    unsigned long long total = YTKACEStemBytesFor(variant);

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

    // The precision that was left behind goes before the space is counted, not
    // after: on a full disk its 23 or 45 MB is exactly what makes room for this
    // one. Flipping the setting clears it too, but not while a fetch is in
    // flight, so this is the second half of that.
    YTKACEStemDiscardVariant(YTKACEStemVariantAt(YTKACEStemOtherIndex(chosen)));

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
    // 23 MB over cellular is about what a couple of minutes of video costs,
    // which this build downloads without asking, and refusing it would look
    // like a broken feature to anyone away from Wi-Fi. Low Data Mode is the one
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
        const YTKACEStemModelFile *file = &variant->files[i];
        NSString *relative = [NSString stringWithUTF8String:file->path];
        NSURL *destination = [NSURL fileURLWithPath:
            [partial.path stringByAppendingPathComponent:relative]];
        unsigned long long base = fetched;
        NSError *fetchError = nil;
        ok = YTKACEStemFetchFile(session, receiver, packageName, relative, destination,
                                 ^(int64_t bytes) {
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

    if (ok && !YTKACEStemVerify(variant, partial)) {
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
    YTKACEDebugLog(@"stem", @"compiling %@", packageName);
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

    // The package is the whole download again and nothing reads it twice: the
    // separator only ever opens the compiled folder. Keeping it as a spare
    // would double the cost of the one thing this feature asks for, and getting
    // it back is the same single download, so it goes.
    [manager removeItemAtURL:package error:nil];
    YTKACEDebugLog(@"stem", @"compiled bytes=%llu", YTKACEStemBytesAt(compiled));

    // The switch can be flipped while all of the above runs. What came down is
    // whole, but it is no longer the precision YTKACEStemModelURL answers with,
    // so saying "ready" here would send every caller waiting on this fetch to a
    // model that is not on the disk. Go round again for the one now chosen
    // instead: the flight is still open, so nobody is answered twice and no
    // second fetch can start, and the top of this function throws away the
    // precision just built.
    if (YTKACEStemChosenIndex() != chosen) {
        YTKACEDebugLog(@"stem", @"precision changed while fetching, starting over");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            YTKACEStemRunFetch();
        });
        return;
    }
    YTKACEStemReportProgress(1.0);
    YTKACEStemFinish(YES, nil);
}

#pragma mark - What StemSeparator.h promises

BOOL YTKACEStemModelReady(void) {
    YTKACEStemSweepLegacy();
    return YTKACEStemModelRunnable() && YTKACEStemCompiledExistsFor(YTKACEStemChosenVariant());
}

unsigned long long YTKACEStemModelBytes(void) {
    return YTKACEStemBytesFor(YTKACEStemChosenVariant());
}

BOOL YTKACEStemModelUsesExact(void) {
    // Read straight out of the defaults rather than through
    // YTKACEFeatureEnabled, which answers NO while the master switch is off:
    // which file is on the disk has nothing to do with that switch, and
    // answering wrongly would hand the separator the other precision's model.
    // Unset reads NO, which is the light conversion, the wanted default.
    return [NSUserDefaults.standardUserDefaults boolForKey:YTKACEStemExactKey];
}

void YTKACESetStemModelUsesExact(BOOL exact) {
    if (YTKACEStemModelUsesExact() == exact) return;
    YTKACESetPreference(YTKACEStemExactKey, exact);
    YTKACEDownloadLog(@"stem", @"model precision exact=%d", exact);
    if (YTKACEStemFetchInFlight()) {
        // A fetch in flight is still writing the files of the precision being
        // left; pulling them out from under it would leave a half-package and
        // no way to tell afterwards what happened. YTKACEStemRunFetch clears
        // them instead, before the next download starts.
        YTKACEDebugLog(@"stem", @"stale model kept, fetch running");
        return;
    }
    // The precision just left is tens of megabytes of a model nothing will
    // open again, so it goes now and the next fetch brings the other one.
    YTKACEStemDiscardVariant(YTKACEStemVariantAt(
        exact ? YTKACEStemLightIndex : YTKACEStemExactIndex));
}

void YTKACEFetchStemModel(void (^_Nullable progress)(double fraction),
                          void (^_Nullable completion)(BOOL ready,
                                                       NSString *_Nullable error)) {
    YTKACEStemSweepLegacy();
    if (!YTKACEStemModelRunnable()) {
        if (completion == nil) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(NO, YTKACELocalized(@"Separating audio needs iOS 16 or later."));
        });
        return;
    }
    if (YTKACEStemCompiledExistsFor(YTKACEStemChosenVariant())) {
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
        // same tens of megabytes into the same folder twice and have the two
        // fight over it.
        YTKACEDebugLog(@"stem", @"model fetch joined");
        return;
    }
    YTKACEDownloadLog(@"stem", @"model fetch start bytes=%llu exact=%d",
        YTKACEStemModelBytes(), YTKACEStemModelUsesExact());
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        YTKACEStemRunFetch();
    });
}

BOOL YTKACERemoveStemModel(void) {
    YTKACEStemSweepLegacy();
    // Pulling the files out from under a running fetch would leave half a
    // package behind and no way to tell afterwards what happened.
    if (YTKACEStemFetchInFlight()) {
        YTKACEDebugLog(@"stem", @"model remove refused, fetch running");
        return NO;
    }
    NSFileManager *manager = NSFileManager.defaultManager;
    BOOL gone = YES;
    // Both precisions, not only the chosen one: this is the row that frees the
    // space, and anything left under the other name is just as much of it.
    for (size_t i = 0; i < YTKACEStemModelVariantCount; i++) {
        for (NSURL *item in YTKACEStemItemsFor(YTKACEStemVariantAt(i))) {
            [manager removeItemAtURL:item error:nil];
            if ([manager fileExistsAtPath:item.path]) gone = NO;
        }
    }
    YTKACEDownloadLog(@"stem", @"model removed=%d", gone);
    return gone;
}

#pragma mark - What StemModel.h adds

NSURL *_Nullable YTKACEStemModelURL(void) {
    if (!YTKACEStemModelRunnable()) return nil;
    const YTKACEStemModelVariant *variant = YTKACEStemChosenVariant();
    if (!YTKACEStemCompiledExistsFor(variant)) return nil;
    return YTKACEStemCompiledURLFor(variant);
}

BOOL YTKACEStemModelFetchRunning(void) {
    return YTKACEStemFetchInFlight();
}

unsigned long long YTKACEStemModelDiskBytes(void) {
    YTKACEStemSweepLegacy();
    unsigned long long total = 0;
    for (size_t i = 0; i < YTKACEStemModelVariantCount; i++) {
        for (NSURL *item in YTKACEStemItemsFor(YTKACEStemVariantAt(i))) {
            total += YTKACEStemBytesAt(item);
        }
    }
    return total;
}

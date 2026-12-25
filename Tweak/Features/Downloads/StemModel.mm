#import "StemModel.h"
#import "DownloadLog.h"
#import "StemSeparator.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Assets.h"

#import <errno.h>

static NSString *const YTKACEStemPackageName = @"SCNet_fp32.mlpackage";
static NSString *const YTKACEStemCompiledName = @"SCNet_fp32.mlmodelc";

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
    NSString *root = YTKACEAssetsBundle().bundlePath;
    if (root.length == 0) return nil;
    NSString *path = [[root stringByAppendingPathComponent:@"Stem"]
        stringByAppendingPathComponent:YTKACEStemPackageName];
    return [NSFileManager.defaultManager fileExistsAtPath:path]
        ? [NSURL fileURLWithPath:path isDirectory:YES] : nil;
}

// The compiled folder is put in place with a rename, which either happens or
// doesn't, so finding it there is enough to know it is whole.
static BOOL YTKACEStemCompiledExists(void) {
    BOOL directory = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:YTKACEStemCompiledURL().path
                                              isDirectory:&directory] && directory;
}

// It can always be compiled again, so it has no business in an iCloud backup.
static void YTKACEStemExcludeFromBackup(NSURL *item) {
    NSError *error = nil;
    if (![item setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&error]) {
        YTKACEDebugLog(@"stem", @"backup exclusion failed for %@ error=%@",
            item.lastPathComponent, error.localizedDescription ?: @"unknown");
    }
}

// What earlier versions fetched into the folder and nothing reads any more:
// other models, and packages that were compiled already.
static void YTKACEStemSweepOldModels(void) {
    NSFileManager *manager = NSFileManager.defaultManager;
    for (NSURL *item in [manager contentsOfDirectoryAtURL:YTKACEStemModelsDirectory()
                               includingPropertiesForKeys:nil options:0 error:nil]) {
        if ([item.lastPathComponent isEqualToString:YTKACEStemCompiledName]) continue;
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

#pragma mark - Compiling and loading

static NSURL *YTKACEStemBuild(NSURL *package, NSError **error) {
    // The synchronous call is the right one here: this is a background queue
    // already, and the reason for a failure comes straight back. The pragma
    // keeps the build at zero warnings whichever SDK it is compiled against,
    // since newer ones put a real version on its deprecation.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [MLModel compileModelAtURL:package error:error];
#pragma clang diagnostic pop
}

static BOOL YTKACEStemCompile(NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    YTKACEStemSweepOldModels();
    NSURL *package = YTKACEStemPackageURL();
    if (package == nil) {
        YTKACEDownloadLog(@"stem", @"the model isn't in %@",
            YTKACEAssetsBundle().bundlePath ?: @"the bundle, which isn't there");
        return NO;
    }
    const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSError *failure = nil;
    NSURL *built = YTKACEStemBuild(package, &failure);
    if (built == nil && !YTKACEStemOutOfSpace(failure)) {
        // An app can't write in its own folder. In case the compiler wants to,
        // it is given a copy where it can.
        YTKACEDownloadLog(@"stem", @"compile in place failed: %@",
            failure.localizedDescription ?: @"unknown");
        NSURL *scratch = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:[@"YTKACE-model-"
                stringByAppendingString:NSUUID.UUID.UUIDString] isDirectory:YES];
        NSURL *copy = [scratch URLByAppendingPathComponent:YTKACEStemPackageName isDirectory:YES];
        failure = nil;
        if ([manager createDirectoryAtURL:scratch withIntermediateDirectories:YES
                               attributes:nil error:&failure] &&
            [manager copyItemAtURL:package toURL:copy error:&failure]) {
            built = YTKACEStemBuild(copy, &failure);
        }
        [manager removeItemAtURL:scratch error:nil];
    }
    // The compiler leaves its work somewhere temporary, so it is moved to be
    // kept.
    NSURL *models = YTKACEStemModelsDirectory();
    NSURL *compiled = YTKACEStemCompiledURL();
    BOOL kept = NO;
    if (built != nil) {
        [manager createDirectoryAtURL:models withIntermediateDirectories:YES
                           attributes:nil error:nil];
        [manager removeItemAtURL:compiled error:nil];
        kept = [manager moveItemAtURL:built toURL:compiled error:&failure];
        if (!kept) [manager removeItemAtURL:built error:nil];
    }
    if (kept) {
        YTKACEStemExcludeFromBackup(models);
        YTKACEDownloadLog(@"stem", @"model compiled in %.1fs",
            CFAbsoluteTimeGetCurrent() - started);
    } else {
        YTKACEDownloadLog(@"stem", @"model not compiled: %@",
            failure.localizedDescription ?: @"unknown");
        *error = failure;
    }
    return kept;
}

MLModel *YTKACELoadStemModel(MLComputeUnits units, NSString **message) {
    MLModelConfiguration *configuration = [MLModelConfiguration new];
    configuration.computeUnits = units;
    NSError *error = nil;
    // Twice: one that was compiled under an earlier iOS may not load any more,
    // and is made again.
    for (NSUInteger attempt = 0; attempt < 2; attempt++) {
        if (!YTKACEStemCompiledExists() && !YTKACEStemCompile(&error)) break;
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        error = nil;
        MLModel *model = [MLModel modelWithContentsOfURL:YTKACEStemCompiledURL()
                                           configuration:configuration error:&error];
        if (model != nil) {
            YTKACEDownloadLog(@"stem", @"model loaded units=%ld in %.1fs", (long)units,
                CFAbsoluteTimeGetCurrent() - started);
            return model;
        }
        YTKACEDownloadLog(@"stem", @"model load failed units=%ld %@ %ld %@", (long)units,
            error.domain, (long)error.code, error.localizedDescription ?: @"unknown");
        [NSFileManager.defaultManager removeItemAtURL:YTKACEStemCompiledURL() error:nil];
    }
    *message = YTKACEStemOutOfSpace(error)
        ? YTKACELocalized(@"There isn't enough free space to get ready. Free up some space, then try again.")
        : YTKACELocalized(@"The audio tools could not be loaded.");
    return nil;
}

#pragma mark - What StemSeparator.h promises

BOOL YTKACEStemModelReady(void) {
    return YTKACEStemSeparationAvailable() && YTKACEStemCompiledExists();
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

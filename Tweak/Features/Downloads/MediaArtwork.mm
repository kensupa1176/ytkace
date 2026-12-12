#import "MediaArtwork.h"

#import <AVFoundation/AVFoundation.h>
#import <sys/stat.h>

NSData *YTKACEMediaArtworkData(NSURL *URL) {
    NSURL *base = URL.URLByDeletingPathExtension;
    for (NSString *extension in @[@"jpg", @"png"]) {
        NSData *data = [NSData dataWithContentsOfURL:
            [base URLByAppendingPathExtension:extension]];
        if (data.length != 0) return data;
    }
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:URL options:nil];
    NSArray<AVMetadataItem *> *items = [AVMetadataItem
        metadataItemsFromArray:asset.commonMetadata
        filteredByIdentifier:AVMetadataCommonIdentifierArtwork];
    id value = items.firstObject.value;
    if ([value isKindOfClass:NSData.class]) return value;
    if ([value respondsToSelector:@selector(dataValue)]) return [value dataValue];
    return nil;
}

// Decoded artwork stays in memory, so the player screens, the mini player
// and the Lock Screen don't read and decode the file on every refresh.
static NSCache *YTKACEArtworkCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.totalCostLimit = 48 * 1024 * 1024;
    });
    return cache;
}

// The sizes and times of the files the artwork can come from. A thumbnail
// that's added or replaced changes it, and the artwork is read again.
static NSString *YTKACEArtworkStamp(NSURL *URL) {
    NSURL *base = URL.URLByDeletingPathExtension;
    NSMutableString *stamp = [NSMutableString string];
    for (NSURL *candidate in @[[base URLByAppendingPathExtension:@"jpg"],
                               [base URLByAppendingPathExtension:@"png"], URL]) {
        const char *path = candidate.fileSystemRepresentation;
        struct stat info;
        if (path != NULL && stat(path, &info) == 0) {
            [stamp appendFormat:@"%lld.%ld:%lld|", (long long)info.st_mtimespec.tv_sec,
                (long)info.st_mtimespec.tv_nsec, (long long)info.st_size];
        } else {
            [stamp appendString:@"-|"];
        }
    }
    return stamp;
}

UIImage *YTKACEMediaArtworkImage(NSURL *URL) {
    NSString *key = URL.isFileURL ? URL.path : nil;
    if (key.length == 0) {
        NSData *data = YTKACEMediaArtworkData(URL);
        return data.length == 0 ? nil : [UIImage imageWithData:data];
    }
    NSString *stamp = YTKACEArtworkStamp(URL);
    NSArray *cached = [YTKACEArtworkCache() objectForKey:key];
    if (cached.count == 2 && [cached[0] isEqual:stamp]) {
        id image = cached[1];
        return [image isKindOfClass:UIImage.class] ? image : nil;
    }
    NSData *data = YTKACEMediaArtworkData(URL);
    UIImage *image = data.length == 0 ? nil : [UIImage imageWithData:data];
    // Files without artwork are remembered too, so they aren't searched again.
    CGFloat pixels = image == nil ? 0.0
        : image.size.width * image.size.height * image.scale * image.scale;
    NSUInteger cost = (NSUInteger)MAX((CGFloat)1.0, pixels * 4.0);
    id entry = image != nil ? (id)image : (id)NSNull.null;
    [YTKACEArtworkCache() setObject:@[stamp, entry] forKey:key cost:cost];
    return image;
}

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const YTKACEDownloadInfoDidChangeNotification;

FOUNDATION_EXPORT void YTKACEAttachSponsorSegments(NSURL *fileURL, NSString *videoID,
                                                 NSString * _Nullable author);
// For a Download a Range file, the segments are kept moved to its own time.
FOUNDATION_EXPORT void YTKACEAttachClipSponsorSegments(NSURL *fileURL, NSString *videoID,
                                                     NSString * _Nullable author,
                                                     NSTimeInterval clipStart,
                                                     NSTimeInterval clipEnd);
FOUNDATION_EXPORT NSString * _Nullable YTKACEStoredChannelName(NSURL *fileURL);
FOUNDATION_EXPORT NSArray<NSDictionary<NSString *, id> *> *YTKACEStoredSponsorSegments(NSURL *fileURL);
FOUNDATION_EXPORT void YTKACERefreshSponsorSegments(
    NSURL *fileURL, void (^completion)(NSArray<NSDictionary<NSString *, id> *> *segments));

NS_ASSUME_NONNULL_END

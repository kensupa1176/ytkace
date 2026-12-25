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
// For a file saved sped up or slowed (Pitch in the download menu), its times
// are the video's divided by speed; the segments are kept that way too.
FOUNDATION_EXPORT void YTKACEAttachEffectSponsorSegments(NSURL *fileURL, NSString *videoID,
                                                       NSString * _Nullable author,
                                                       NSTimeInterval clipStart,
                                                       NSTimeInterval clipEnd,
                                                       double speed);
// For a file made out of another one in the library: the same video, channel
// and segments. A file without any leaves the new one without them too.
FOUNDATION_EXPORT void YTKACECopyDownloadInfo(NSURL *source, NSURL *destination);
FOUNDATION_EXPORT NSString * _Nullable YTKACEStoredChannelName(NSURL *fileURL);
// The video a downloaded file came from, which is what tells the files in a
// playlist's folder and the playlist itself apart. nil for a file saved
// before YTKACE wrote the attribute, or imported by hand.
FOUNDATION_EXPORT NSString * _Nullable YTKACEStoredVideoID(NSURL *fileURL);
// How fast the file was saved to play: 1 at the video's own speed.
FOUNDATION_EXPORT double YTKACEStoredFileSpeed(NSURL *fileURL);
FOUNDATION_EXPORT NSArray<NSDictionary<NSString *, id> *> *YTKACEStoredSponsorSegments(NSURL *fileURL);
FOUNDATION_EXPORT void YTKACERefreshSponsorSegments(
    NSURL *fileURL, void (^completion)(NSArray<NSDictionary<NSString *, id> *> *segments));

NS_ASSUME_NONNULL_END

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Posted on the main queue when downloads pause or resume.
FOUNDATION_EXPORT NSString *const YTKACEDownloadsPauseDidChangeNotification;

FOUNDATION_EXPORT BOOL YTKACEDownloadsPaused(void);
// Starts a download request, or holds it until downloads resume.
FOUNDATION_EXPORT void YTKACEStartDownloadTask(NSURLSessionTask *task);
// Like dispatch_semaphore_wait with a timeout, except that time spent paused
// doesn't count. NO when it timed out.
FOUNDATION_EXPORT BOOL YTKACEWaitForDownloadRequest(dispatch_semaphore_t done, NSTimeInterval timeout);
FOUNDATION_EXPORT void YTKACEPauseDownloads(void);
FOUNDATION_EXPORT void YTKACEResumeDownloads(void);
// Cancels every download and the playlist queue, and forgets them for resume.
FOUNDATION_EXPORT void YTKACEStopAllDownloads(void);
// Whether there is a connection at all, over Wi-Fi or cellular.
FOUNDATION_EXPORT BOOL YTKACEConnected(void);

NS_ASSUME_NONNULL_END

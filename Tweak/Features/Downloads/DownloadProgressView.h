#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^YTKACEDownloadCancelHandler)(NSString *identifier);

FOUNDATION_EXPORT NSNotificationName const YTKACEDownloadJobsDidChangeNotification;

// Whether a card's stage is about taking a song apart, which has nothing coming
// down to pause.
FOUNDATION_EXPORT BOOL YTKACEStageIsSeparating(NSString *stage);
// Whether it's past being cancelled: over, or a post YouTube is making, which
// can't be taken back.
FOUNDATION_EXPORT BOOL YTKACEStageIsSettled(NSString *stage);
// Whether one of `jobSnapshot` has ended: complete, cancelled or failed.
FOUNDATION_EXPORT BOOL YTKACEJobIsOver(NSDictionary *job);

@interface YTKACEDownloadProgressView : NSObject
+ (instancetype)sharedView;
@property(nonatomic, copy, nullable) YTKACEDownloadCancelHandler cancelHandler;
@property(nonatomic, copy, nullable) YTKACEDownloadCancelHandler retryHandler;
@property(nonatomic, assign) BOOL suppressed;
- (NSArray<NSDictionary *> *)jobSnapshot;
- (void)cancelOrDismissJob:(NSString *)identifier;
- (void)retryJob:(NSString *)identifier;
- (void)beginJob:(NSString *)identifier
           title:(NSString *)title
    thumbnailURL:(nullable NSURL *)thumbnailURL;
- (void)updateJob:(NSString *)identifier
            stage:(NSString *)stage
         progress:(double)progress
  downloadedBytes:(int64_t)downloadedBytes
       totalBytes:(int64_t)totalBytes;
// `message` goes behind the outcome, unless it only repeats it.
- (void)finishJob:(NSString *)identifier
          success:(BOOL)success
          message:(NSString *)message;
@end

NS_ASSUME_NONNULL_END

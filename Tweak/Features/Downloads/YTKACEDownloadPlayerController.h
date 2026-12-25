#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT CGFloat YTKACEDownloadProgressRatio(NSURL *URL);
FOUNDATION_EXPORT void YTKACEForgetDownloadPosition(NSURL *URL);
FOUNDATION_EXPORT UIView *YTKACELibraryVideoView(void);

@class AVPlayer;
@class AVPlayerLayer;

extern NSNotificationName const YTKACEDownloadPlaybackDidChangeNotification;
extern NSNotificationName const YTKACEDownloadPlaybackDidStopNotification;
extern NSNotificationName const YTKACEDownloadSponsorDidSkipNotification;
extern NSNotificationName const YTKACEDownloadSponsorPromptNotification;
extern NSNotificationName const YTKACELibraryPiPDidChangeNotification;
extern NSNotificationName const YTKACELibraryFullPlayerWillShowNotification;
extern NSNotificationName const YTKACELibraryFullPlayerWillHideNotification;

@interface YTKACEDownloadPlaybackSession : NSObject

+ (instancetype)sharedSession;
+ (nullable instancetype)existingSession;

@property(nonatomic, strong, readonly) AVPlayer *player;
@property(nonatomic, copy, readonly, nullable) NSURL *currentURL;
@property(nonatomic, copy, readonly) NSArray<NSURL *> *playlist;
@property(nonatomic, assign, readonly) NSInteger currentIndex;
@property(nonatomic, assign) BOOL autoplayEnabled;
@property(nonatomic, assign) BOOL gesturesEnabled;
@property(nonatomic, assign) BOOL repeatEnabled;
@property(nonatomic, assign) BOOL pauseAtEnd;
@property(nonatomic, assign) float playbackRate;
// Semitones, −12...+12. Saved for the next launch and heard at once on the
// file that's playing (the PiP window too, as it's the same player).
@property(nonatomic, assign) double pitch;
@property(nonatomic, copy, readonly) NSArray<NSDictionary<NSString *, id> *> *sponsorSegments;
@property(nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *promptedSegment;
// The sleep timer belongs to the session, not to a player screen, so any
// screen opened later shows the one that's running and can turn it off.
@property(nonatomic, assign, readonly) NSInteger sleepMinutes;
@property(nonatomic, copy, readonly, nullable) NSDate *sleepDate;

- (void)startSleepTimerWithMinutes:(NSInteger)minutes;
- (void)loadURL:(NSURL *)URL
       playlist:(NSArray<NSURL *> *)playlist
          index:(NSInteger)index;
- (void)updatePlaylist:(NSArray<NSURL *> *)playlist;
- (void)play;
- (void)pause;
- (void)togglePlayback;
- (void)seekBy:(NSTimeInterval)seconds;
- (void)playNext;
- (void)playPrevious;
- (void)stop;
- (void)skipSegment:(NSDictionary<NSString *, id> *)segment;
- (void)seekToTime:(NSTimeInterval)seconds;

@end

// The library's saved pitch, for players outside the session (the system
// player).
FOUNDATION_EXPORT double YTKACEStoredLibraryPitch(void);
// The pitch choices for `session`, as a YouTube sheet. `changed` runs after
// one is picked.
FOUNDATION_EXPORT void YTKACEPresentLibraryPitchMenu(UIViewController *presenter,
                                                     UIView *sourceView,
                                                     YTKACEDownloadPlaybackSession *session,
                                                     dispatch_block_t _Nullable changed);
// The same for its speed.
FOUNDATION_EXPORT void YTKACEPresentLibrarySpeedMenu(UIViewController *presenter,
                                                     UIView *sourceView,
                                                     YTKACEDownloadPlaybackSession *session,
                                                     dispatch_block_t _Nullable changed);

@interface YTKACELibraryPiP : NSObject

+ (instancetype)sharedPiP;

@property(nonatomic, assign, readonly) BOOL active;
@property(nonatomic, assign) BOOL automatic;
@property(nonatomic, copy, nullable) void (^restoreHandler)(UIView * _Nullable owner);

- (void)useLayer:(AVPlayerLayer *)layer owner:(UIView *)owner;
- (BOOL)isUsingLayer:(AVPlayerLayer *)layer;
- (void)silenceOtherControllers;
- (void)start;
- (void)stop;

@end

@interface YTKACEDownloadPlayerController : UIViewController

- (instancetype)initWithSession:(YTKACEDownloadPlaybackSession *)session;
@property(nonatomic, copy, nullable) dispatch_block_t minimizeHandler;
@property(nonatomic, assign) CGRect sourceFrame;

@end

NS_ASSUME_NONNULL_END

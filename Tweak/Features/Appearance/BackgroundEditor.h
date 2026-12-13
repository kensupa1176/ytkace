#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

// A view whose layer is an AVPlayerLayer.
@interface YTKACEPlayerView : UIView
@property(nonatomic, strong, nullable) AVPlayer *player;
@property(nonatomic, readonly) AVPlayerLayer *playerLayer;
@end

// Where a background is framed: a screen-shaped window over the picture or
// video, moved and pinched to pick the part that fills the screen. For a
// video a trimmer below picks up to a minute to loop, and plays it.
@interface YTKACEBackgroundEditorController : UIViewController
- (instancetype)initWithImage:(UIImage *)image crop:(CGRect)crop;
- (instancetype)initWithVideo:(NSURL *)video
                         crop:(CGRect)crop
                        start:(NSTimeInterval)start
                          end:(NSTimeInterval)end;
// Done was tapped. `crop` is the part shown, in 0...1 of the picture; start
// and end are 0 for a picture. The editor stays up, busy, until `finish:`.
@property(nonatomic, copy, nullable) void (^done)(YTKACEBackgroundEditorController *editor,
                                                  CGRect crop,
                                                  NSTimeInterval start,
                                                  NSTimeInterval end);
- (void)presentFromViewController:(UIViewController *)presenter;
// YES closes the editor; NO lets the range be changed and tried again.
- (void)finish:(BOOL)saved;
@end

// Where `media` (any size, only its shape counts) goes so the part `crop`
// (0...1; CGRectZero for all of it) covers `screen`, centered on it.
FOUNDATION_EXPORT CGRect YTKACEBackgroundMediaFrame(CGRect screen, CGSize media, CGRect crop);
// The video's size as it's meant to be seen, turned upright.
FOUNDATION_EXPORT CGSize YTKACEBackgroundVideoSize(NSURL *video);
FOUNDATION_EXPORT NSTimeInterval YTKACEBackgroundVideoDuration(NSURL *video);
// An upright frame of the video, at most 2400 pixels a side.
FOUNDATION_EXPORT UIImage *_Nullable YTKACEBackgroundVideoFrame(NSURL *video, NSTimeInterval time);
// Writes an animated GIF out as a movie, keeping each frame's timing. The
// completion runs on the main queue with the frames written: 1 for a GIF
// that doesn't move (nothing is written then) and 0 when it failed.
FOUNDATION_EXPORT void YTKACEBackgroundMovieFromGIF(NSURL *gif,
                                                    NSURL *output,
                                                    void (^completion)(NSUInteger frames));
// start...end of the video as a QuickTime movie without sound, at most
// 1920x1080. The completion runs on the main queue.
FOUNDATION_EXPORT void YTKACEBackgroundExportClip(NSURL *video,
                                                  NSTimeInterval start,
                                                  NSTimeInterval end,
                                                  NSURL *output,
                                                  void (^completion)(BOOL saved));
// A dimmed cover with a spinner and `text` over `host`; remove it to hide.
FOUNDATION_EXPORT UIView *YTKACEBackgroundShowBusy(UIView *host, NSString *text);

NS_ASSUME_NONNULL_END

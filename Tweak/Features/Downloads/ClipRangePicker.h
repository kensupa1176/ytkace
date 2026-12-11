#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^YTKACEClipRangeHandler)(NSTimeInterval start, NSTimeInterval end,
                                       BOOL audioOnly, BOOL upload);

// Download a Range: a sheet with the video's timeline. Two handles mark the
// start and end; when the video is the one playing, moving them seeks the
// player above the sheet so the frame shows, and the range can be previewed.
@interface YTKACEClipRangeController : UIViewController
- (instancetype)initWithTitle:(NSString *)title
                     duration:(NSTimeInterval)duration
                        start:(NSTimeInterval)start
                          end:(NSTimeInterval)end
                      handler:(YTKACEClipRangeHandler)handler;
// Chapters as {start, end, title}.
@property(nonatomic, copy, nullable) NSArray<NSDictionary *> *chapters;
// Set only when the video is the one playing.
@property(nonatomic, copy, nullable) NSTimeInterval (^currentTime)(void);
@property(nonatomic, copy, nullable) void (^seek)(NSTimeInterval time);
@property(nonatomic, copy, nullable) void (^playback)(BOOL play);
- (void)presentFromViewController:(UIViewController *)presenter;
@end

// 1:23, or 1:23.4 when the time isn't on a whole second.
FOUNDATION_EXPORT NSString *YTKACEClipPreciseText(NSTimeInterval seconds);

NS_ASSUME_NONNULL_END

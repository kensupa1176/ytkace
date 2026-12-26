#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// post is nil unless the range is to be posted to YouTube; then it holds the
// post's postTitle and privacy, as YTKACEUploadClip takes them.
typedef void (^YTKACEClipRangeHandler)(NSTimeInterval start, NSTimeInterval end,
                                       BOOL audioOnly, NSDictionary *_Nullable post);

typedef NS_ENUM(NSInteger, YTKACEClipScrub) {
    YTKACEClipScrubBegan = 0,
    YTKACEClipScrubMoved,
    YTKACEClipScrubEnded,
    // The finger was taken away from it, by a call or the sheet going.
    YTKACEClipScrubCancelled,
};

// The range sheet's trimmer bar, also used where a background clip is chosen.
// Set start and end, then setNeedsLayout; `changed` follows the handles.
@interface YTKACEClipTimeline : UIControl
@property(nonatomic, assign) NSTimeInterval duration;
@property(nonatomic, assign) NSTimeInterval start;
@property(nonatomic, assign) NSTimeInterval end;
// Where the playhead is drawn; below zero hides it.
@property(nonatomic, assign) NSTimeInterval position;
@property(nonatomic, assign) NSInteger activeHandle;
@property(nonatomic, copy, nullable) NSArray<NSNumber *> *chapterStarts;
@property(nonatomic, copy, nullable) void (^changed)(NSInteger handle, BOOL finished);
@property(nonatomic, copy, nullable) void (^windowChanged)(void);
// Set, the playhead can be moved as well: by the knob under it, by its line, or
// with a tap inside the range. The bar then needs 16 points more for the knob.
@property(nonatomic, copy, nullable) void (^scrubbed)(NSTimeInterval time, YTKACEClipScrub phase);
// 0 start handle, 1 end handle, 2 the whole range, 3 the zoomed part (on the
// overview), 4 the playhead; -1 when nothing is held.
@property(nonatomic, assign) NSInteger dragging;
// How much slower than the finger a held handle moves: 1, 0.5, 0.25 or 0.1.
@property(nonatomic, assign) CGFloat fineScale;
- (BOOL)zoomed;
- (BOOL)canZoom;
- (NSTimeInterval)windowStart;
- (NSTimeInterval)windowLength;
- (void)zoomAroundHandle:(NSInteger)handle;
- (void)showWholeVideo;
- (void)reveal:(NSTimeInterval)time;
@end

// Download a Range: a sheet with the video's timeline. Two handles mark the
// start and end; when the video is the one playing, moving them seeks the
// player above the sheet so the frame shows, and the range can be previewed. The
// playhead between them can be moved to hear what is where.
// The range is saved as a video or as audio, or posted to YouTube with the
// privacy and title chosen in the sheet.
@interface YTKACEClipRangeController : UIViewController
- (instancetype)initWithTitle:(NSString *)title
                     duration:(NSTimeInterval)duration
                        start:(NSTimeInterval)start
                          end:(NSTimeInterval)end
                      handler:(YTKACEClipRangeHandler)handler;
// Chapters as {start, end, title}.
@property(nonatomic, copy, nullable) NSArray<NSDictionary *> *chapters;
// The video's title, author and videoID, which a post's own title is made from.
@property(nonatomic, copy, nullable) NSDictionary *postInfo;
// A pitch or an effect is set for the download; a post goes up without it.
@property(nonatomic, assign) BOOL postDropsEffects;
// A stream that's still going on: the end it has now is just where it has got
// to, and it plays on past that.
@property(nonatomic, assign) BOOL stillGoing;
// Set only when the video is the one playing. The time isn't a number while the
// player has another one, which the other two then leave alone.
@property(nonatomic, copy, nullable) NSTimeInterval (^currentTime)(void);
@property(nonatomic, copy, nullable) void (^seek)(NSTimeInterval time);
@property(nonatomic, copy, nullable) void (^playback)(BOOL play);
// Told where the sheet begins in the window, for the whole picture to stay in
// sight above it; zero once the sheet is gone.
@property(nonatomic, copy, nullable) void (^fitPlayer)(CGFloat top);
- (void)presentFromViewController:(UIViewController *)presenter;
@end

// The sheet is on the screen. What floats over YouTube makes way for it.
FOUNDATION_EXPORT BOOL YTKACEClipRangeSheetVisible(void);
// And is for the video that's playing: nothing else moves that one, or goes on to
// the next, while the sheet is looked at.
FOUNDATION_EXPORT BOOL YTKACEClipRangeSheetHoldsVideo(void);
// 1:23, or 1:23.4 when the time isn't on a whole second.
FOUNDATION_EXPORT NSString *YTKACEClipPreciseText(NSTimeInterval seconds);

NS_ASSUME_NONNULL_END

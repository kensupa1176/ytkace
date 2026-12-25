#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class UIView;
@class UIWindow;

// YouTube's own window. A dialog comes up in a window of its own and takes the
// keys while it's there; this one stays the same.
FOUNDATION_EXPORT UIWindow *_Nullable YTKACEMainWindow(void);
// Runs `block` once a dialog nobody asked for wouldn't be in the way: YouTube is
// in front, nothing is playing full size, no Short is on the screen, nothing is
// being typed and no other sheet or dialog is open. Until then it waits.
FOUNDATION_EXPORT void YTKACEWhenOutOfTheWay(dispatch_block_t block);

FOUNDATION_EXPORT void YTKACEShowNotice(NSString *message);
FOUNDATION_EXPORT BOOL YTKACEApplyGlassBackground(UIView *view, BOOL dark);
FOUNDATION_EXPORT BOOL YTKACEShowYouTubeDialog(NSString *title,
                                                NSString *message);
FOUNDATION_EXPORT BOOL YTKACEShowYouTubeConfirmation(
    NSString *title,
    NSString *message,
    NSString *actionTitle,
    dispatch_block_t action
);
// The same, with something to do when it's turned down.
FOUNDATION_EXPORT BOOL YTKACEShowYouTubeQuestion(
    NSString *title,
    NSString *message,
    NSString *actionTitle,
    dispatch_block_t action,
    dispatch_block_t _Nullable cancelled
);

NS_ASSUME_NONNULL_END

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Keeps the whole picture in sight while the range sheet is up: half of a tall
// video would be behind it, and most of a Short.
@interface YTKACEClipPlayerFit : NSObject
// top is where the sheet begins in the window.
- (void)fitAbove:(CGFloat)top;
- (void)restore;
@end

FOUNDATION_EXPORT void YTKACEInstallClipPlayerFitHooks(void);

NS_ASSUME_NONNULL_END

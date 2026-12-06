#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const YTKACEBackgroundImageKey;
FOUNDATION_EXPORT NSString * const YTKACEBackgroundFadeKey;
FOUNDATION_EXPORT NSString * const YTKACEBackgroundBlurKey;

// Palette colors that turn see-through so the picture shows behind pages.
FOUNDATION_EXPORT BOOL YTKACEBackgroundImageClearsColor(SEL selector);
FOUNDATION_EXPORT void YTKACEPickBackgroundImage(UIViewController *controller,
                                                 void (^completion)(BOOL needsRestart));
// Returns YES when YouTube needs a restart to drop the picture.
FOUNDATION_EXPORT BOOL YTKACERemoveBackgroundImage(void);

NS_ASSUME_NONNULL_END

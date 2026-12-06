#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const YTKACEBackgroundImageKey;
FOUNDATION_EXPORT NSString * const YTKACEBackgroundFadeKey;
FOUNDATION_EXPORT NSString * const YTKACEBackgroundBlurKey;
FOUNDATION_EXPORT NSString * const YTKACEBackgroundBackingKey;

// Palette colors that turn see-through so the picture shows behind pages.
// Nil when the picture is off or the color isn't one of them; otherwise
// `color` faded to the Text Backing amount, so text keeps a tint under it.
FOUNDATION_EXPORT UIColor *_Nullable YTKACEBackgroundImageColor(SEL selector,
                                                                UIColor *_Nullable color);
FOUNDATION_EXPORT void YTKACEPickBackgroundImage(UIViewController *controller,
                                                 void (^completion)(BOOL needsRestart));
// Returns YES when YouTube needs a restart to drop the picture.
FOUNDATION_EXPORT BOOL YTKACERemoveBackgroundImage(void);

NS_ASSUME_NONNULL_END

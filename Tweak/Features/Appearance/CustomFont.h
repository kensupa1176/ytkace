#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const YTKACEFontFamilyKey;
FOUNDATION_EXPORT NSString * const YTKACEFontScaleKey;

FOUNDATION_EXPORT NSArray<NSString *> *YTKACEImportedFontFamilies(void);
FOUNDATION_EXPORT void YTKACEImportFontFile(UIViewController *controller,
                                            void (^completion)(void));
FOUNDATION_EXPORT void YTKACEPickInstalledFont(UIViewController *controller,
                                               void (^completion)(void));

NS_ASSUME_NONNULL_END

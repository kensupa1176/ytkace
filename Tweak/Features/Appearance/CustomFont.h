#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const YTKACEFontFamilyKey;
FOUNDATION_EXPORT NSString * const YTKACEFontScaleKey;

FOUNDATION_EXPORT NSArray<NSString *> *YTKACEImportedFontFamilies(void);
FOUNDATION_EXPORT void YTKACEImportFontFile(UIViewController *controller,
                                            void (^completion)(void));
FOUNDATION_EXPORT void YTKACEPickInstalledFont(UIViewController *controller,
                                               void (^completion)(void));
// A list of the fonts, each shown in its own face.
FOUNDATION_EXPORT UIViewController *YTKACEMakeFontChoiceController(NSString *title,
    NSArray<NSString *> *titles, NSArray<NSString *> *values, dispatch_block_t changed);

NS_ASSUME_NONNULL_END

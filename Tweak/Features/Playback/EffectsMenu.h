#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// The player's Audio button and the sheet it opens. Only what people reach for
// while watching is here (the two preset lists, how much the volume is evened
// out, quieter vocals and the clipping guard); the dials stay in Settings.

FOUNDATION_EXPORT NSString *const YTKACEEffectsButtonKey;  // BOOL, the Audio overlay button

// The player's Audio button.
FOUNDATION_EXPORT void YTKACEInstallEffectsControls(void);

// The effects sheet. A nil view shows it over the top screen.
FOUNDATION_EXPORT void YTKACEPresentEffectsSheet(UIView *_Nullable sourceView);

// The preset names in English, low to high, matching the stored 0, 1, 2...
// The settings page's pickers and the sheet share them, so both lists say the
// same thing. They are keys: show them through YTKACELocalized.
FOUNDATION_EXPORT NSArray<NSString *> *YTKACEEqualizerPresetNames(void);
FOUNDATION_EXPORT NSArray<NSString *> *YTKACEReverbPresetNames(void);
FOUNDATION_EXPORT NSArray<NSString *> *YTKACELevellerNames(void);

NS_ASSUME_NONNULL_END

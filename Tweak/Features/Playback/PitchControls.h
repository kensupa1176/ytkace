#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// The player's − pitch + buttons and the pitch sheet.
FOUNDATION_EXPORT void YTKACEInstallPitchControls(void);

// The pitch sheet: a semitone ruler with the usual amounts under it, Pitch
// Follows Speed and Reset. Opens from the pitch button, YouTube's settings
// sheet or anywhere else; a nil view shows it over the top screen. Where
// YouTube's sheet won't take a view as a row, the presets are listed instead.
FOUNDATION_EXPORT void YTKACEPresentPitchSheet(UIView *_Nullable sourceView);

// YTKACEPitchText, kept left to right in right-to-left languages.
FOUNDATION_EXPORT NSString *YTKACEPitchLabel(double semitones);
// A choice's title in lists: "Original" for 0, else YTKACEPitchLabel.
FOUNDATION_EXPORT NSString *YTKACEPitchChoiceTitle(double semitones);
// The presets, plus `current` in its place when it isn't one, low to high.
FOUNDATION_EXPORT NSArray<NSNumber *> *YTKACEPitchChoices(double current);

// For YouTube's settings sheet (the one with Playback speed): the actions with
// a Pitch row added at the end. Any other menu's actions come back unchanged.
FOUNDATION_EXPORT id _Nullable YTKACEPitchAppendMenuAction(id _Nullable renderers, id _Nullable actions,
                                                           UIView *_Nullable view);

NS_ASSUME_NONNULL_END

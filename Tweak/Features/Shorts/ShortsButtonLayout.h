#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Where each Shorts side button sits: YouTube's column on the right, a
// column on the left, a row under the top bar, or hidden. Hidden follows the
// Remove toggles on the Shorts page.
FOUNDATION_EXPORT NSString *const YTKACEShortsZoneRight;
FOUNDATION_EXPORT NSString *const YTKACEShortsZoneLeft;
FOUNDATION_EXPORT NSString *const YTKACEShortsZoneTop;
FOUNDATION_EXPORT NSString *const YTKACEShortsZoneHidden;

FOUNDATION_EXPORT NSArray<NSString *> *YTKACEShortsButtonIDs(void);
FOUNDATION_EXPORT NSString *YTKACEShortsButtonSymbol(NSString *identifier);
FOUNDATION_EXPORT BOOL YTKACEShortsButtonsCustomized(void);
// Every button in exactly one zone, in order.
FOUNDATION_EXPORT NSDictionary<NSString *, NSArray<NSString *> *> *YTKACEShortsButtonZones(void);
// Nil puts everything back in YouTube's column.
FOUNDATION_EXPORT void YTKACESetShortsButtonZones(
    NSDictionary<NSString *, NSArray<NSString *> *> *_Nullable zones);

NS_ASSUME_NONNULL_END

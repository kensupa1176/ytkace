#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSArray<NSDictionary *> *YTKACEFilterSettings(NSString *query);
FOUNDATION_EXPORT void YTKACEPresentSettingsSearchOverlay(UIViewController *host);
FOUNDATION_EXPORT NSArray<NSArray<NSDictionary *> *> *YTKACESearchResultSections(
    NSString *query, NSArray<NSString *> *_Nullable *_Nullable sectionTitles);
FOUNDATION_EXPORT void YTKACEOpenSettingsRecord(NSDictionary *record,
                                                UIViewController *presenter);

// Recent searches, newest first. Typing on from a saved search replaces it
// instead of adding every step.
FOUNDATION_EXPORT NSArray<NSString *> *YTKACESettingsSearchHistory(void);
FOUNDATION_EXPORT void YTKACERememberSettingsSearch(NSString *query);
// The list shown while the search field is empty; `select` gets the tapped
// search. Empty history leaves it hidden.
FOUNDATION_EXPORT UITableView *YTKACEMakeSearchHistoryView(void (^select)(NSString *query));
FOUNDATION_EXPORT void YTKACEReloadSearchHistoryView(UITableView *view);

NS_ASSUME_NONNULL_END

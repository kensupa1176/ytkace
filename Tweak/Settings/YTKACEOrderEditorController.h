#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Drag rows to set an order, saved under `key` as an array of ids.
// Each item: id, title (English, localized here).
@interface YTKACEOrderEditorController : UITableViewController
- (instancetype)initWithTitle:(NSString *)title
                          key:(NSString *)key
                        items:(NSArray<NSDictionary *> *)items
                       footer:(nullable NSString *)footer;
@end

// The saved order with any missing ids added at the end, in `items` order.
FOUNDATION_EXPORT NSArray<NSString *> *YTKACEResolvedOrder(NSString *key,
                                                           NSArray<NSString *> *ids);

NS_ASSUME_NONNULL_END

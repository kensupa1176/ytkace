#import "YTKACEOrderEditorController.h"
#import "YTKACERootOptionsController.h"
#import "../Runtime/Preferences.h"
#import "../Runtime/Localization.h"

NSArray<NSString *> *YTKACEResolvedOrder(NSString *key, NSArray<NSString *> *ids) {
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    id stored = YTKACEPreferenceObject(key);
    for (id identifier in [stored isKindOfClass:NSArray.class] ? stored : @[]) {
        if ([identifier isKindOfClass:NSString.class] && [ids containsObject:identifier] &&
            ![order containsObject:identifier]) {
            [order addObject:identifier];
        }
    }
    for (NSString *identifier in ids) {
        if (![order containsObject:identifier]) [order addObject:identifier];
    }
    return order;
}

@implementation YTKACEOrderEditorController {
    NSString *_key;
    NSArray<NSDictionary *> *_items;
    NSString *_footer;
    NSMutableArray<NSString *> *_order;
}

- (instancetype)initWithTitle:(NSString *)title
                          key:(NSString *)key
                        items:(NSArray<NSDictionary *> *)items
                       footer:(NSString *)footer {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = YTKACELocalized(title);
        _key = [key copy];
        _items = [items copy];
        _footer = [footer copy];
        NSMutableArray<NSString *> *ids = [NSMutableArray array];
        for (NSDictionary *item in items) [ids addObject:item[@"id"]];
        _order = [YTKACEResolvedOrder(key, ids) mutableCopy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = 48.0;
    [self setEditing:YES animated:NO];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:YTKACELocalized(@"Reset")
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(reset)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:NO];
    YTKACEApplyAppearance(self);
    self.tableView.backgroundColor = YTKACEInterfaceBackgroundColor(self.traitCollection);
}

- (void)reset {
    YTKACESetPreferenceObject(_key, nil);
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (NSDictionary *item in _items) [ids addObject:item[@"id"]];
    _order = ids;
    [self.tableView reloadData];
}

- (NSString *)titleForIdentifier:(NSString *)identifier {
    for (NSDictionary *item in _items) {
        if ([item[@"id"] isEqualToString:identifier]) return YTKACELocalized(item[@"title"]);
    }
    return identifier;
}

- (NSInteger)tableView:(__unused UITableView *)tableView
 numberOfRowsInSection:(__unused NSInteger)section {
    return (NSInteger)_order.count;
}

- (NSString *)tableView:(__unused UITableView *)tableView
    titleForFooterInSection:(__unused NSInteger)section {
    return _footer.length != 0 ? YTKACELocalized(_footer) : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"YTKACEOrderItem"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:@"YTKACEOrderItem"];
    }
    cell.textLabel.text = [self titleForIdentifier:_order[(NSUInteger)indexPath.row]];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (UITableViewCellEditingStyle)tableView:(__unused UITableView *)tableView
           editingStyleForRowAtIndexPath:(__unused NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(__unused UITableView *)tableView
    shouldIndentWhileEditingRowAtIndexPath:(__unused NSIndexPath *)indexPath {
    return NO;
}

- (BOOL)tableView:(__unused UITableView *)tableView
    canMoveRowAtIndexPath:(__unused NSIndexPath *)indexPath {
    return YES;
}

- (void)tableView:(__unused UITableView *)tableView
    moveRowAtIndexPath:(NSIndexPath *)source
           toIndexPath:(NSIndexPath *)destination {
    NSString *identifier = _order[(NSUInteger)source.row];
    [_order removeObjectAtIndex:(NSUInteger)source.row];
    [_order insertObject:identifier atIndex:(NSUInteger)destination.row];
    YTKACESetPreferenceObject(_key, [_order copy]);
}

@end

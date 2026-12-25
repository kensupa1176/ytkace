#import "YTKACESettingsSearch.h"
#import "YTKACESettingsPages.h"
#import "../Runtime/Localization.h"
#import "../Runtime/Preferences.h"
#import "../UI/Assets.h"

#import <objc/message.h>
#import <objc/runtime.h>

static UIViewController *YTKACEControllerForPageID(NSString *pageID) {
    return pageID.length != 0 ? YTKACEMakeSettingsPage(pageID) : nil;
}

static NSArray<NSDictionary *> *YTKACESearchIndex(void) {
    NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
    for (NSDictionary *page in YTKACEAllPageDefinitions()) {
        NSArray *sections = page[@"sections"];
        NSArray *headers = page[@"headers"];
        NSString *pageTitle = YTKACELocalized(page[@"title"]);
        for (NSUInteger section = 0; section < sections.count; section++) {
            NSArray *items = sections[section];
            NSString *header = section < headers.count
                ? YTKACELocalized(headers[section]) : @"";
            for (NSUInteger row = 0; row < items.count; row++) {
                NSDictionary *item = items[row];
                NSString *title = item[@"title"];
                if (![title isKindOfClass:NSString.class] || title.length == 0) continue;
                if ([item[@"type"] isEqualToString:@"text"]) continue;
                NSString *subtitle = [item[@"subtitle"] isKindOfClass:NSString.class]
                    ? item[@"subtitle"] : @"";
                [records addObject:@{
                    @"en": [item[@"en"] isKindOfClass:NSString.class] ? item[@"en"] : @"",
                    @"item": item,
                    @"pageID": page[@"id"],
                    @"pageTitle": pageTitle,
                    @"header": header,
                    @"title": title,
                    @"subtitle": subtitle,
                    @"keywords": [item[@"keywords"] isKindOfClass:NSString.class]
                        ? item[@"keywords"] : @"",
                    @"section": @(section),
                    @"row": @(row)
                }];
            }
        }
    }
    return records;
}

static NSInteger YTKACEMatchScore(NSDictionary *record, NSString *query) {
    NSStringCompareOptions options = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    NSRange inTitle = [record[@"title"] rangeOfString:query options:options];
    if (inTitle.location == 0) return 0;
    if (inTitle.location != NSNotFound) return 1;
    NSRange inEnglish = [record[@"en"] rangeOfString:query options:options];
    if (inEnglish.location == 0) return 1;
    if (inEnglish.location != NSNotFound) return 2;
    if ([record[@"subtitle"] rangeOfString:query options:options].location != NSNotFound) return 2;
    if ([record[@"keywords"] rangeOfString:query options:options].location != NSNotFound) return 2;
    if ([record[@"header"] rangeOfString:query options:options].location != NSNotFound ||
        [record[@"pageTitle"] rangeOfString:query options:options].location != NSNotFound) return 3;
    return NSNotFound;
}

NSArray<NSDictionary *> *YTKACEFilterSettings(NSString *query) {
    NSString *trimmed = [query stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceCharacterSet];
    if (trimmed.length == 0) return @[];
    NSMutableArray<NSDictionary *> *scored = [NSMutableArray array];
    for (NSDictionary *record in YTKACESearchIndex()) {
        NSInteger score = YTKACEMatchScore(record, trimmed);
        if (score == NSNotFound) continue;
        NSMutableDictionary *entry = [record mutableCopy];
        entry[@"score"] = @(score);
        [scored addObject:entry];
    }
    [scored sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult order = [a[@"score"] compare:b[@"score"]];
        return order != NSOrderedSame ? order : [a[@"title"] compare:b[@"title"]];
    }];
    return scored;
}

void YTKACEOpenSettingsRecord(NSDictionary *record, UIViewController *presenter) {
    UIViewController *page = YTKACEControllerForPageID(record[@"pageID"]);
    if (page == nil || presenter == nil) return;
    NSIndexPath *target = [NSIndexPath indexPathForRow:[record[@"row"] integerValue]
                                             inSection:[record[@"section"] integerValue]];
    SEL push = NSSelectorFromString(@"pushViewController:");
    if ([presenter respondsToSelector:push]) {
        ((void (*)(id, SEL, id))objc_msgSend)(presenter, push, page);
    } else if (presenter.navigationController != nil) {
        [presenter.navigationController pushViewController:page animated:YES];
    } else {
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (![page isKindOfClass:UITableViewController.class]) return;
        UITableView *table = ((UITableViewController *)page).tableView;
        if (target.section >= [table numberOfSections] ||
            target.row >= [table numberOfRowsInSection:target.section]) return;
        [table scrollToRowAtIndexPath:target
                     atScrollPosition:UITableViewScrollPositionMiddle
                             animated:YES];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UITableViewCell *cell = [table cellForRowAtIndexPath:target];
            if (cell == nil) return;
            UIColor *original = cell.contentView.backgroundColor;
            cell.contentView.backgroundColor =
                [YTKACEAccentColor() colorWithAlphaComponent:0.28];
            [UIView animateWithDuration:0.9 delay:0.4
                                options:UIViewAnimationOptionCurveEaseOut
                             animations:^{ cell.contentView.backgroundColor = original; }
                             completion:nil];
        });
    });
}

static NSString *const YTKACESearchHistoryKey = @"YTKACE.Preference.Search.History";
static NSUInteger const YTKACESearchHistoryLimit = 15;

NSArray<NSString *> *YTKACESettingsSearchHistory(void) {
    id stored = YTKACEPreferenceObject(YTKACESearchHistoryKey);
    NSMutableArray<NSString *> *history = [NSMutableArray array];
    for (id query in [stored isKindOfClass:NSArray.class] ? stored : @[]) {
        if ([query isKindOfClass:NSString.class] && [query length] != 0) [history addObject:query];
    }
    return history;
}

void YTKACERememberSettingsSearch(NSString *query) {
    NSString *clean = [query stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (clean.length == 0) return;
    NSMutableArray<NSString *> *history = [YTKACESettingsSearchHistory() mutableCopy];
    NSString *latest = history.firstObject;
    // "ア" then "アニメ" is one search typed in steps, not two.
    if (latest != nil && ([clean hasPrefix:latest] || [latest hasPrefix:clean])) {
        [history removeObjectAtIndex:0];
    }
    [history removeObject:clean];
    [history insertObject:clean atIndex:0];
    while (history.count > YTKACESearchHistoryLimit) [history removeLastObject];
    YTKACESetPreferenceObject(YTKACESearchHistoryKey, history);
}

@interface YTKACESearchHistoryTable : UITableView <UITableViewDataSource, UITableViewDelegate>
@property(nonatomic, copy) void (^selectHandler)(NSString *query);
@property(nonatomic, copy) NSArray<NSString *> *queries;
@end

@implementation YTKACESearchHistoryTable

- (NSInteger)numberOfSectionsInTableView:(__unused UITableView *)tableView {
    return self.queries.count == 0 ? 0 : 2;
}

- (NSInteger)tableView:(__unused UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? (NSInteger)self.queries.count : 1;
}

- (NSString *)tableView:(__unused UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? YTKACELocalized(@"RECENT SEARCHES") : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"YTKACESearchHistory"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:@"YTKACESearchHistory"];
    }
    if (indexPath.section == 0) {
        cell.textLabel.text = self.queries[(NSUInteger)indexPath.row];
        cell.textLabel.textColor = UIColor.labelColor;
        cell.textLabel.textAlignment = NSTextAlignmentNatural;
        cell.imageView.image = [UIImage systemImageNamed:@"clock.arrow.circlepath"];
        cell.imageView.tintColor = UIColor.secondaryLabelColor;
    } else {
        cell.textLabel.text = YTKACELocalized(@"Clear Search History");
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.imageView.image = nil;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        YTKACESetPreferenceObject(YTKACESearchHistoryKey, nil);
        YTKACEReloadSearchHistoryView(self);
        self.hidden = YES;
        return;
    }
    NSString *query = self.queries[(NSUInteger)indexPath.row];
    if (self.selectHandler != nil) self.selectHandler(query);
}

@end

UITableView *YTKACEMakeSearchHistoryView(void (^select)(NSString *query)) {
    YTKACESearchHistoryTable *table =
        [[YTKACESearchHistoryTable alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    table.dataSource = table;
    table.delegate = table;
    table.selectHandler = select;
    table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    YTKACEReloadSearchHistoryView(table);
    return table;
}

void YTKACEReloadSearchHistoryView(UITableView *view) {
    if (![view isKindOfClass:YTKACESearchHistoryTable.class]) return;
    YTKACESearchHistoryTable *table = (YTKACESearchHistoryTable *)view;
    table.queries = YTKACESettingsSearchHistory();
    [table reloadData];
}

@interface YTKACESearchOverlayController : UIViewController <UISearchBarDelegate>
@property(nonatomic, weak) UIViewController *hostController;
@property(nonatomic, strong) UISearchBar *searchBar;
@property(nonatomic, strong) UIViewController *results;
@property(nonatomic, strong) UILabel *emptyLabel;
@property(nonatomic, strong) UITableView *historyView;
@end

@implementation YTKACESearchOverlayController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.searchBar = [UISearchBar new];
    self.searchBar.delegate = self;
    self.searchBar.placeholder = YTKACELocalized(@"Search settings");
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.tintColor = YTKACEAccentColor();
    self.searchBar.searchTextField.tintColor = YTKACEAccentColor();
    self.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.searchBar];

    self.results = YTKACEMakeSettingsResultsController(@[], @[]);
    [self addChildViewController:self.results];
    UIView *resultsView = self.results.view;
    resultsView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:resultsView];
    [self.results didMoveToParentViewController:self];
    if ([self.results isKindOfClass:UITableViewController.class]) {
        ((UITableViewController *)self.results).tableView.keyboardDismissMode =
            UIScrollViewKeyboardDismissModeOnDrag;
    }

    self.emptyLabel = [UILabel new];
    self.emptyLabel.text = YTKACELocalized(@"No matching settings");
    self.emptyLabel.textColor = UIColor.secondaryLabelColor;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.hidden = YES;
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.emptyLabel];

    __weak YTKACESearchOverlayController *weakSelf = self;
    self.historyView = YTKACEMakeSearchHistoryView(^(NSString *query) {
        YTKACESearchOverlayController *strongSelf = weakSelf;
        strongSelf.searchBar.text = query;
        [strongSelf searchBar:strongSelf.searchBar textDidChange:query];
        YTKACERememberSettingsSearch(query);
        [strongSelf.searchBar resignFirstResponder];
    });
    self.historyView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.historyView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.historyView.topAnchor constraintEqualToAnchor:self.searchBar.bottomAnchor],
        [self.historyView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.historyView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.historyView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.searchBar.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.searchBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.searchBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [resultsView.topAnchor constraintEqualToAnchor:self.searchBar.bottomAnchor],
        [resultsView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [resultsView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [resultsView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.emptyLabel.topAnchor constraintEqualToAnchor:self.searchBar.bottomAnchor constant:40.0],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20.0],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20.0]
    ]];
    [self updateHistory];
}

- (NSString *)currentQuery {
    return [self.searchBar.text ?: @"" stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceCharacterSet];
}

- (void)updateHistory {
    BOOL show = [self currentQuery].length == 0 && YTKACESettingsSearchHistory().count != 0;
    if (show) YTKACEReloadSearchHistoryView(self.historyView);
    self.historyView.hidden = !show;
}

// Kept once typing pauses on a search that finds something.
- (void)rememberQuery {
    NSString *query = [self currentQuery];
    if (query.length != 0 && YTKACEFilterSettings(query).count != 0) {
        YTKACERememberSettingsSearch(query);
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.searchBar becomeFirstResponder];
}

- (void)dismissOverlay {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(rememberQuery) object:nil];
    [self.searchBar resignFirstResponder];
    [self willMoveToParentViewController:nil];
    [self.view removeFromSuperview];
    [self removeFromParentViewController];
}

- (void)searchBarTextDidBeginEditing:(UISearchBar *)searchBar {
    [searchBar setShowsCancelButton:YES animated:YES];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)text {
    (void)searchBar;
    NSString *query = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSArray<NSString *> *titles = @[];
    NSArray *sections = query.length != 0 ? YTKACESearchResultSections(query, &titles) : @[];
    YTKACEUpdateSettingsResultsController(self.results, sections, titles);
    self.emptyLabel.hidden = query.length == 0 || sections.count != 0;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(rememberQuery) object:nil];
    if (query.length != 0) [self performSelector:@selector(rememberQuery) withObject:nil afterDelay:1.5];
    [self updateHistory];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    [searchBar setShowsCancelButton:NO animated:YES];
    [self dismissOverlay];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [self rememberQuery];
    [searchBar resignFirstResponder];
}

@end

void YTKACEPresentSettingsSearchOverlay(UIViewController *host) {
    if (host == nil || !host.isViewLoaded) return;
    for (UIViewController *child in host.childViewControllers) {
        if ([child isKindOfClass:YTKACESearchOverlayController.class]) return;
    }
    YTKACESearchOverlayController *overlay = [YTKACESearchOverlayController new];
    overlay.hostController = host;
    [host addChildViewController:overlay];
    overlay.view.frame = host.view.bounds;
    overlay.view.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host.view addSubview:overlay.view];
    [overlay didMoveToParentViewController:host];
}

NSArray<NSArray<NSDictionary *> *> *YTKACESearchResultSections(
        NSString *query, NSArray<NSString *> **sectionTitles) {
    NSArray<NSDictionary *> *matches = YTKACEFilterSettings(query);
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSDictionary *> *> *sections =
        [NSMutableArray array];
    for (NSDictionary *record in matches) {
        NSDictionary *item = record[@"item"];
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *page = record[@"pageTitle"] ?: @"";
        NSString *area = record[@"header"] ?: @"";
        NSString *group = area.length != 0
            ? [NSString stringWithFormat:@"%@ › %@", page, area] : page;
        NSUInteger index = [titles indexOfObject:group];
        if (index == NSNotFound) {
            [titles addObject:group];
            [sections addObject:[NSMutableArray array]];
            index = titles.count - 1;
        }
        [sections[index] addObject:item];
    }
    if (sectionTitles != NULL) *sectionTitles = [titles copy];
    return [sections copy];
}

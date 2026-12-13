#import "PlaylistHiddenVideos.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"
#import "../Interface/OpenLink.h"
#import "DownloadLog.h"
#import "WaybackLookup.h"

#import <SafariServices/SafariServices.h>
#import <UIKit/UIKit.h>

// The videos of a playlist that YouTube hides or marks. The playlist is read
// as YouTube normally lists it and again with the hidden entries kept.
// Private and deleted videos come back without a title; other videos only
// the second read has are hidden for another reason (blocked in the region,
// for example). The sheet shows only what those responses say: nothing is
// fetched or played from the videos themselves, not even their thumbnails.

static NSString *YTKACEHiddenWatchLink(NSString *videoID) {
    return [@"https://www.youtube.com/watch?v=" stringByAppendingString:videoID];
}

NSString *YTKACEHiddenStatusName(YTKACEPlaylistEntryStatus status) {
    switch (status) {
        case YTKACEPlaylistEntryPrivate: return YTKACELocalized(@"Private");
        case YTKACEPlaylistEntryDeleted: return YTKACELocalized(@"Deleted");
        case YTKACEPlaylistEntryPrivateOrDeleted: return YTKACELocalized(@"Private or deleted");
        case YTKACEPlaylistEntryUnlisted: return YTKACELocalized(@"Unlisted");
        case YTKACEPlaylistEntryUnavailable: return YTKACELocalized(@"Unavailable");
        case YTKACEPlaylistEntryAvailable: return @"";
    }
    return @"";
}

NSString *YTKACEHiddenStatusSymbol(YTKACEPlaylistEntryStatus status) {
    switch (status) {
        case YTKACEPlaylistEntryPrivate: return @"lock.fill";
        case YTKACEPlaylistEntryDeleted: return @"trash.fill";
        case YTKACEPlaylistEntryPrivateOrDeleted: return @"eye.slash.fill";
        case YTKACEPlaylistEntryUnlisted: return @"link";
        case YTKACEPlaylistEntryUnavailable: return @"exclamationmark.triangle.fill";
        case YTKACEPlaylistEntryAvailable: return @"play.rectangle";
    }
    return @"play.rectangle";
}

UIColor *YTKACEHiddenStatusColor(YTKACEPlaylistEntryStatus status) {
    switch (status) {
        case YTKACEPlaylistEntryPrivate: return UIColor.systemOrangeColor;
        case YTKACEPlaylistEntryDeleted: return UIColor.systemRedColor;
        case YTKACEPlaylistEntryPrivateOrDeleted: return UIColor.systemPinkColor;
        case YTKACEPlaylistEntryUnlisted: return UIColor.systemBlueColor;
        case YTKACEPlaylistEntryUnavailable: return UIColor.systemGrayColor;
        case YTKACEPlaylistEntryAvailable: return UIColor.secondaryLabelColor;
    }
    return UIColor.secondaryLabelColor;
}

static UIViewController *YTKACEHiddenTopController(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) window = candidate;
        }
    }
    UIViewController *controller = window.rootViewController;
    // Not the menu the sheet was picked from, if it's still going away.
    while (controller.presentedViewController != nil &&
           !controller.presentedViewController.isBeingDismissed) {
        controller = controller.presentedViewController;
    }
    return controller;
}

static BOOL YTKACEHiddenArchivable(NSDictionary *entry) {
    YTKACEPlaylistEntryStatus status = (YTKACEPlaylistEntryStatus)[entry[@"status"] integerValue];
    return status == YTKACEPlaylistEntryPrivate || status == YTKACEPlaylistEntryDeleted ||
        status == YTKACEPlaylistEntryPrivateOrDeleted || status == YTKACEPlaylistEntryUnavailable;
}

NSDictionary *YTKACEHiddenArchiveInfo(NSDictionary *entry, dispatch_block_t ready) {
    NSString *videoID = entry[@"videoId"];
    if (videoID.length == 0 || !YTKACEHiddenArchivable(entry)) return nil;
    // An empty answer is a remembered "nothing archived".
    NSDictionary *info = YTKACEWaybackCachedInfo(videoID);
    if (info != nil) return info.count != 0 ? info : nil;
    YTKACEWaybackLookup(videoID, ^(NSDictionary *found) {
        if (found.count != 0 && ready != nil) ready();
    });
    return nil;
}

void YTKACEHiddenArchiveThumbnail(NSString *URLString, void (^done)(UIImage *image)) {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSCache new];
        cache.countLimit = 80;
    });
    UIImage *cached = URLString.length != 0 ? [cache objectForKey:URLString] : nil;
    if (cached != nil) {
        done(cached);
        return;
    }
    NSURL *URL = URLString.length != 0 ? [NSURL URLWithString:URLString] : nil;
    if (URL == nil) return;
    [[NSURLSession.sharedSession dataTaskWithURL:URL
        completionHandler:^(NSData *data, __unused NSURLResponse *response, __unused NSError *error) {
        UIImage *image = data.length != 0 ? [UIImage imageWithData:data] : nil;
        if (image == nil) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [cache setObject:image forKey:URLString];
            done(image);
        });
    }] resume];
}

// A table cell's image: the archived thumbnail at a fixed 16:9 size.
static UIImage *YTKACEHiddenCellThumbnail(UIImage *image) {
    CGSize size = CGSizeMake(64.0, 36.0);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    return [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0.0, 0.0, size.width, size.height)
                                    cornerRadius:6.0] addClip];
        CGFloat scale = MAX(size.width / MAX(image.size.width, 1.0), size.height / MAX(image.size.height, 1.0));
        CGSize drawn = CGSizeMake(image.size.width * scale, image.size.height * scale);
        [image drawInRect:CGRectMake((size.width - drawn.width) / 2.0, (size.height - drawn.height) / 2.0,
                                     drawn.width, drawn.height)];
    }];
}

void YTKACEPresentHiddenVideoActions(NSDictionary *entry, UIViewController *presenter, UIView *anchor,
                                     dispatch_block_t opener) {
    NSString *videoID = entry[@"videoId"];
    if (videoID.length == 0) return;
    if (presenter == nil) presenter = YTKACEHiddenTopController();
    if (presenter == nil) return;
    NSString *link = YTKACEHiddenWatchLink(videoID);
    NSDictionary *archive = YTKACEHiddenArchiveInfo(entry, nil);
    NSString *archivedTitle = archive[@"title"];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[entry[@"titled"] boolValue] ? entry[@"title"] : archivedTitle
                         message:videoID
                  preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Copy Link")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = link;
        YTKACEShowNotice(YTKACELocalized(@"Link copied"));
    }]];
    if (opener != nil) {
        [sheet addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Open")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            opener();
        }]];
    }
    __weak UIViewController *weakPresenter = presenter;
    NSURL *snapshot = [archive[@"snapshotURL"] length] != 0 ? [NSURL URLWithString:archive[@"snapshotURL"]] : nil;
    if (snapshot != nil) {
        [sheet addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Open Archived Page")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            UIViewController *from = weakPresenter ?: YTKACEHiddenTopController();
            if (from == nil) return;
            [from presentViewController:[[SFSafariViewController alloc] initWithURL:snapshot]
                               animated:YES
                             completion:nil];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Search Wayback Machine")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        NSURL *URL = [NSURL URLWithString:[@"https://web.archive.org/web/*/" stringByAppendingString:link]];
        UIViewController *from = weakPresenter ?: YTKACEHiddenTopController();
        if (URL == nil || from == nil) return;
        [from presentViewController:[[SFSafariViewController alloc] initWithURL:URL] animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    UIView *source = anchor.window != nil ? anchor : presenter.view;
    sheet.popoverPresentationController.sourceView = source;
    sheet.popoverPresentationController.sourceRect = source.bounds;
    [presenter presentViewController:sheet animated:YES completion:nil];
}

// Asked between pages off the main queue, so the reads stop once the sheet
// is gone. A plain object: the sheet itself is never touched there.
@interface YTKACEHiddenFetchToken : NSObject
@property(atomic, assign) BOOL cancelled;
@end

@implementation YTKACEHiddenFetchToken
@end

typedef NS_ENUM(NSInteger, YTKACEHiddenLoadState) {
    YTKACEHiddenLoading,
    YTKACEHiddenFailed,
    YTKACEHiddenLoaded
};

@interface YTKACEPlaylistHiddenController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property(nonatomic, copy) NSString *playlistID;
// The videos YouTube normally lists; nil until they're read. Not complete:
// the read was cut short, so videos after the last one it has aren't known.
@property(nonatomic, copy) NSSet<NSString *> *visibleIDs;
@property(nonatomic, assign) BOOL visibleComplete;
@property(nonatomic, weak) UIView *source;
@property(nonatomic, copy) NSArray<NSDictionary *> *entries;
@property(nonatomic, assign) YTKACEHiddenLoadState state;
@property(nonatomic, strong) YTKACEHiddenFetchToken *token;
@property(nonatomic, strong) UITableView *tableView;
@property(nonatomic, strong) UIView *headerView;
@property(nonatomic, strong) UILabel *countsLabel;
@property(nonatomic, strong) UIButton *allLinksButton;
@end

@implementation YTKACEPlaylistHiddenController

- (void)dealloc {
    _token.cancelled = YES;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = YTKACELocalized(@"Hidden videos");
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                             target:self
                             action:@selector(close)];
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds
                                                  style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.view addSubview:self.tableView];
    [self buildHeader];
    self.token = [YTKACEHiddenFetchToken new];
    [self startLoading];
}

- (void)buildHeader {
    self.headerView = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 320.0, 100.0)];
    self.countsLabel = [UILabel new];
    self.countsLabel.numberOfLines = 0;
    self.countsLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.countsLabel.textColor = UIColor.secondaryLabelColor;
    [self.headerView addSubview:self.countsLabel];
    UIButtonConfiguration *configuration = [UIButtonConfiguration filledButtonConfiguration];
    configuration.title = YTKACELocalized(@"Copy All Links");
    configuration.image = [UIImage systemImageNamed:@"doc.on.doc"];
    configuration.imagePadding = 6.0;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    self.allLinksButton = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
    [self.allLinksButton addTarget:self
                            action:@selector(allLinksTapped)
                  forControlEvents:UIControlEventTouchUpInside];
    [self.headerView addSubview:self.allLinksButton];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.tableView.tableHeaderView != self.headerView) return;
    CGFloat width = CGRectGetWidth(self.tableView.bounds);
    CGFloat inset = 20.0;
    CGFloat textWidth = MAX(0.0, width - inset * 2.0);
    CGSize counts = [self.countsLabel sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)];
    self.countsLabel.frame = CGRectMake(inset, 12.0, textWidth, ceil(counts.height));
    CGFloat buttonTop = CGRectGetMaxY(self.countsLabel.frame) + 12.0;
    self.allLinksButton.frame = CGRectMake(inset, buttonTop, textWidth, 44.0);
    CGFloat height = buttonTop + 44.0 + 8.0;
    CGRect frame = self.headerView.frame;
    if (fabs(CGRectGetHeight(frame) - height) > 0.5 || fabs(CGRectGetWidth(frame) - width) > 0.5) {
        self.headerView.frame = CGRectMake(0.0, 0.0, width, height);
        // Set again so the table takes the new height.
        self.tableView.tableHeaderView = self.headerView;
    }
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// The normal list first (unless the playlist menu already read it), then
// the one with the hidden entries kept.
- (void)startLoading {
    self.state = YTKACEHiddenLoading;
    [self render];
    YTKACEHiddenFetchToken *token = self.token;
    BOOL (^cancelled)(void) = ^BOOL {
        return token.cancelled;
    };
    NSString *playlistID = self.playlistID;
    __weak YTKACEPlaylistHiddenController *weakSelf = self;
    void (^readHidden)(void) = ^{
        YTKACEFetchPlaylistEntries(playlistID, YES, cancelled,
                                   ^(NSArray<NSDictionary *> *items, __unused BOOL complete) {
            [weakSelf finishWithItems:items];
        });
    };
    if (self.visibleIDs != nil && self.visibleComplete) {
        readHidden();
        return;
    }
    YTKACEFetchPlaylistEntries(playlistID, NO, cancelled, ^(NSArray<NSDictionary *> *items, BOOL complete) {
        YTKACEPlaylistHiddenController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (items != nil) {
            NSMutableSet<NSString *> *visible = [NSMutableSet set];
            for (NSDictionary *item in items) {
                if ([item[@"videoId"] length] != 0) [visible addObject:item[@"videoId"]];
            }
            strongSelf.visibleIDs = visible;
            strongSelf.visibleComplete = complete;
        }
        readHidden();
    });
}

- (void)finishWithItems:(NSArray<NSDictionary *> *)items {
    if (items == nil) {
        YTKACEDownloadLog(@"playlist", @"hidden read failed for %@", self.playlistID);
        self.state = YTKACEHiddenFailed;
        [self render];
        return;
    }
    // How far the normal list reached: past it, a missing video says nothing.
    NSUInteger reach = 0;
    for (NSUInteger index = 0; index < items.count; index++) {
        if ([self.visibleIDs containsObject:items[index][@"videoId"]]) reach = index + 1;
    }
    if (self.visibleComplete) reach = items.count;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    NSUInteger position = 0;
    for (NSDictionary *item in items) {
        position += 1;
        NSString *videoID = item[@"videoId"];
        if (videoID.length == 0) continue;
        YTKACEPlaylistEntryStatus status = (YTKACEPlaylistEntryStatus)[item[@"status"] integerValue];
        // It looks like any other video, but the normal list leaves it out.
        if (status == YTKACEPlaylistEntryAvailable && self.visibleIDs != nil && position <= reach &&
            ![self.visibleIDs containsObject:videoID]) {
            status = YTKACEPlaylistEntryUnavailable;
        }
        if (status == YTKACEPlaylistEntryAvailable) continue;
        NSMutableDictionary *entry = [item mutableCopy];
        entry[@"status"] = @(status);
        entry[@"position"] = @(position);
        [entries addObject:entry];
    }
    self.entries = entries;
    self.state = YTKACEHiddenLoaded;
    YTKACEDownloadLog(@"playlist", @"hidden %lu of %lu for %@ visible=%ld reach=%lu",
                      (unsigned long)entries.count, (unsigned long)items.count, self.playlistID,
                      self.visibleIDs != nil ? (long)self.visibleIDs.count : -1L, (unsigned long)reach);
    [self render];
}

- (NSString *)countsText {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSNumber *kind in @[@(YTKACEPlaylistEntryPrivate), @(YTKACEPlaylistEntryDeleted),
                             @(YTKACEPlaylistEntryPrivateOrDeleted), @(YTKACEPlaylistEntryUnlisted),
                             @(YTKACEPlaylistEntryUnavailable)]) {
        NSUInteger count = 0;
        for (NSDictionary *entry in self.entries) {
            if ([entry[@"status"] isEqual:kind]) count += 1;
        }
        if (count == 0) continue;
        [parts addObject:[NSString stringWithFormat:@"%@ %lu",
            YTKACEHiddenStatusName((YTKACEPlaylistEntryStatus)kind.integerValue), (unsigned long)count]];
    }
    return [parts componentsJoinedByString:@" · "];
}

// Loading, failed and empty: a message in the middle of the table.
- (UIView *)stateView {
    if (self.state == YTKACEHiddenLoaded && self.entries.count != 0) return nil;
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    if (self.state == YTKACEHiddenLoading) {
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
        [spinner startAnimating];
        [stack addArrangedSubview:spinner];
    }
    UILabel *label = [UILabel new];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.textColor = UIColor.secondaryLabelColor;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    if (self.state == YTKACEHiddenLoading) {
        label.text = YTKACELocalized(@"Loading playlist…");
    } else if (self.state == YTKACEHiddenFailed) {
        label.text = YTKACELocalized(@"Couldn't load this playlist.");
    } else {
        label.text = YTKACELocalized(@"No hidden videos in this playlist.");
    }
    [stack addArrangedSubview:label];
    if (self.state == YTKACEHiddenFailed) {
        UIButton *retry = [UIButton buttonWithType:UIButtonTypeSystem];
        [retry setTitle:YTKACELocalized(@"Try Again") forState:UIControlStateNormal];
        retry.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        [retry addTarget:self action:@selector(startLoading) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:retry];
    }
    UIView *container = [UIView new];
    [container addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:container.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:container.centerYAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:container.leadingAnchor constant:32.0],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:container.trailingAnchor constant:-32.0]
    ]];
    return container;
}

- (void)render {
    BOOL listed = self.state == YTKACEHiddenLoaded && self.entries.count != 0;
    self.tableView.backgroundView = [self stateView];
    self.countsLabel.text = listed ? [self countsText] : nil;
    self.tableView.tableHeaderView = listed ? self.headerView : nil;
    [self.tableView reloadData];
    [self.view setNeedsLayout];
}

- (void)allLinksTapped {
    NSMutableArray<NSString *> *links = [NSMutableArray array];
    for (NSDictionary *entry in self.entries) {
        [links addObject:YTKACEHiddenWatchLink(entry[@"videoId"])];
    }
    if (links.count == 0) return;
    UIPasteboard.generalPasteboard.string = [links componentsJoinedByString:@"\n"];
    YTKACEShowNotice([NSString stringWithFormat:YTKACELocalized(@"%lu links copied"),
        (unsigned long)links.count]);
}

// Opens it in YouTube once the sheet is down, from YouTube's own screen.
- (void)openVideo:(NSString *)videoID {
    NSURL *URL = [NSURL URLWithString:YTKACEHiddenWatchLink(videoID)];
    UIViewController *presenter = self.navigationController.presentingViewController;
    UIView *source = self.source;
    [self dismissViewControllerAnimated:YES completion:^{
        UIView *view = source.window != nil ? source : presenter.viewIfLoaded;
        if (URL != nil && view != nil) YTKACEOpenYouTubeLink(URL, view);
    }];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return self.state == YTKACEHiddenLoaded && self.entries.count != 0 ? 1 : 0;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return (NSInteger)self.entries.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ytkace.hidden"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"ytkace.hidden"];
        cell.textLabel.numberOfLines = 2;
    }
    NSDictionary *entry = self.entries[(NSUInteger)indexPath.row];
    YTKACEPlaylistEntryStatus status = (YTKACEPlaylistEntryStatus)[entry[@"status"] integerValue];
    NSString *videoID = entry[@"videoId"];
    // What the Wayback Machine kept, for one YouTube no longer describes; the
    // row is drawn again when it arrives.
    __weak YTKACEPlaylistHiddenController *weakSelf = self;
    NSDictionary *archive = YTKACEHiddenArchiveInfo(entry, ^{
        [weakSelf reloadEntry:videoID];
    });
    NSString *archivedTitle = [archive[@"title"] length] != 0 ? archive[@"title"] : nil;
    // Without a title from YouTube (or the archive), the video ID takes its place.
    BOOL titled = [entry[@"titled"] boolValue];
    BOOL named = titled || archivedTitle != nil;
    cell.textLabel.text = titled ? entry[@"title"] : (archivedTitle ?: videoID);
    cell.textLabel.font = named ? [UIFont preferredFontForTextStyle:UIFontTextStyleBody]
        : [UIFont monospacedSystemFontOfSize:15.0 weight:UIFontWeightRegular];
    UIColor *color = YTKACEHiddenStatusColor(status);
    NSString *statusText = YTKACEHiddenStatusName(status);
    if (archive != nil) {
        statusText = [NSString stringWithFormat:@"%@ · %@", statusText, YTKACELocalized(@"from Wayback")];
    }
    NSMutableAttributedString *detail = [[NSMutableAttributedString alloc]
        initWithString:statusText
            attributes:@{NSForegroundColorAttributeName: color,
                         NSFontAttributeName: [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold]}];
    NSString *place = named
        ? [NSString stringWithFormat:@"  #%@ · %@", entry[@"position"], videoID]
        : [NSString stringWithFormat:@"  #%@", entry[@"position"]];
    [detail appendAttributedString:[[NSAttributedString alloc] initWithString:place attributes:@{
        NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
        NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightRegular]
    }]];
    cell.detailTextLabel.attributedText = detail;
    cell.imageView.image = [UIImage systemImageNamed:YTKACEHiddenStatusSymbol(status)];
    cell.imageView.tintColor = color;
    NSString *thumbnail = archive[@"thumbnailURL"];
    if (thumbnail.length != 0) {
        __weak UITableViewCell *weakCell = cell;
        YTKACEHiddenArchiveThumbnail(thumbnail, ^(UIImage *image) {
            UITableViewCell *strongCell = weakCell;
            NSIndexPath *shown = strongCell != nil ? [tableView indexPathForCell:strongCell] : nil;
            if (shown == nil || ![self.entries[(NSUInteger)shown.row][@"videoId"] isEqualToString:videoID]) return;
            strongCell.imageView.image = YTKACEHiddenCellThumbnail(image);
            [strongCell setNeedsLayout];
        });
    }
    return cell;
}

// Draws one entry's row again (once the archive answered for it).
- (void)reloadEntry:(NSString *)videoID {
    for (NSIndexPath *path in self.tableView.indexPathsForVisibleRows) {
        if ((NSUInteger)path.row >= self.entries.count) continue;
        if (![self.entries[(NSUInteger)path.row][@"videoId"] isEqualToString:videoID]) continue;
        [self.tableView reloadRowsAtIndexPaths:@[path] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *entry = self.entries[(NSUInteger)indexPath.row];
    NSString *videoID = entry[@"videoId"];
    __weak YTKACEPlaylistHiddenController *weakSelf = self;
    YTKACEPresentHiddenVideoActions(entry, self, [tableView cellForRowAtIndexPath:indexPath], ^{
        [weakSelf openVideo:videoID];
    });
}

@end

void YTKACEPresentPlaylistHiddenVideos(NSString *playlistID, NSArray<NSDictionary *> *visible,
                                       UIView *source) {
    if (playlistID.length == 0) return;
    UIViewController *presenter = YTKACEHiddenTopController();
    if (presenter == nil) return;
    YTKACEPlaylistHiddenController *controller = [YTKACEPlaylistHiddenController new];
    controller.playlistID = playlistID;
    controller.source = source;
    if (visible != nil) {
        NSMutableSet<NSString *> *visibleIDs = [NSMutableSet set];
        for (NSDictionary *item in visible) {
            if ([item[@"videoId"] length] != 0) [visibleIDs addObject:item[@"videoId"]];
        }
        controller.visibleIDs = visibleIDs;
        controller.visibleComplete = YES;
    }
    UINavigationController *navigation = [[UINavigationController alloc]
        initWithRootViewController:controller];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = navigation.sheetPresentationController;
    if (sheet != nil) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                          UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    [presenter presentViewController:navigation animated:YES completion:nil];
}

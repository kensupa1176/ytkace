#import "PlaylistHiddenVideos.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../Interface/OpenLink.h"
#import "DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

// A "Hidden videos" section at the top of YouTube's own playlist screen,
// under the playlist's header and above its first video. YouTube's flow
// layout takes each section's insets from the list's collection controller;
// the first section of videos is given the card's height on top of its own,
// and the card sits in the room that opens, inside the list. So it scrolls
// with the videos, never covers one, and is measured again whenever the list
// lays itself out (a rotation, a reload, more videos). A playlist is read
// once per launch, its first pages only, with the hidden entries kept.

static NSString *const YTKACEHiddenSectionKey = @"YTKACE.Preference.Playlists.HiddenSection";
// About the first thousand videos; the sheet reads the whole playlist.
static NSUInteger const YTKACEHiddenSectionPages = 10;
static NSUInteger const YTKACEHiddenSectionRows = 3;

// Fixed measurements, so the card's height is known before it's laid out.
static CGFloat const YTKACEHiddenOuterTop = 8.0;
static CGFloat const YTKACEHiddenOuterBottom = 12.0;
static CGFloat const YTKACEHiddenSide = 12.0;
static CGFloat const YTKACEHiddenPadding = 12.0;
static CGFloat const YTKACEHiddenHeaderHeight = 38.0;
static CGFloat const YTKACEHiddenRowGap = 10.0;
static CGFloat const YTKACEHiddenThumbWidth = 96.0;
static CGFloat const YTKACEHiddenRowHeight = 54.0;
static CGFloat const YTKACEHiddenPillHeight = 18.0;
static CGFloat const YTKACEHiddenSeeAllHeight = 30.0;

static const void *YTKACEHiddenSectionAssociation = &YTKACEHiddenSectionAssociation;

static IMP OriginalSectionInset;

static NSCache<NSString *, UIImage *> *YTKACEHiddenThumbnails(void) {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSCache new];
        cache.countLimit = 60;
    });
    return cache;
}

// YouTube's own card colour; on pure black pages (OLED) a step above black.
static UIColor *YTKACEHiddenCardColor(void) {
    static UIColor *color;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        color = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
            if (YTKACEOLEDActive(traits)) return [UIColor colorWithWhite:0.1 alpha:1.0];
            return YTKACEInterfaceSurfaceColor(traits);
        }];
    });
    return color;
}

// One hidden video: its thumbnail (or its status symbol), title and status.
@interface YTKACEHiddenSectionRow : UIView
@property(nonatomic, copy) NSDictionary *entry;
@property(nonatomic, strong) UIImageView *thumbnailView;
@property(nonatomic, strong) UIImageView *symbolView;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UIView *pillView;
@property(nonatomic, strong) UIImageView *pillIcon;
@property(nonatomic, strong) UILabel *pillLabel;
@end

@implementation YTKACEHiddenSectionRow

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _thumbnailView = [UIImageView new];
        _thumbnailView.contentMode = UIViewContentModeScaleAspectFill;
        _thumbnailView.clipsToBounds = YES;
        _thumbnailView.layer.cornerRadius = 8.0;
        _thumbnailView.layer.cornerCurve = kCACornerCurveContinuous;
        _thumbnailView.backgroundColor = UIColor.tertiarySystemFillColor;
        [self addSubview:_thumbnailView];
        _symbolView = [UIImageView new];
        _symbolView.contentMode = UIViewContentModeCenter;
        _symbolView.preferredSymbolConfiguration =
            [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightSemibold];
        [_thumbnailView addSubview:_symbolView];
        _titleLabel = [UILabel new];
        _titleLabel.textColor = UIColor.labelColor;
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self addSubview:_titleLabel];
        _pillView = [UIView new];
        _pillView.layer.cornerRadius = YTKACEHiddenPillHeight / 2.0;
        [self addSubview:_pillView];
        _pillIcon = [UIImageView new];
        _pillIcon.contentMode = UIViewContentModeCenter;
        _pillIcon.preferredSymbolConfiguration =
            [UIImageSymbolConfiguration configurationWithPointSize:9.0 weight:UIImageSymbolWeightBold];
        [_pillView addSubview:_pillIcon];
        _pillLabel = [UILabel new];
        _pillLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        [_pillView addSubview:_pillLabel];
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
    }
    return self;
}

- (void)setEntry:(NSDictionary *)entry {
    _entry = [entry copy];
    YTKACEPlaylistEntryStatus status = (YTKACEPlaylistEntryStatus)[entry[@"status"] integerValue];
    NSString *videoID = entry[@"videoId"];
    // Without a title from YouTube, the video ID takes its place.
    BOOL titled = [entry[@"titled"] boolValue];
    self.titleLabel.text = titled ? entry[@"title"] : videoID;
    self.titleLabel.font = titled ? [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium]
        : [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightRegular];
    self.titleLabel.numberOfLines = titled ? 2 : 1;
    UIColor *color = YTKACEHiddenStatusColor(status);
    UIImage *symbol = [UIImage systemImageNamed:YTKACEHiddenStatusSymbol(status)];
    self.pillView.backgroundColor = [color colorWithAlphaComponent:0.16];
    self.pillIcon.image = symbol;
    self.pillIcon.tintColor = color;
    self.pillLabel.text = YTKACEHiddenStatusName(status);
    self.pillLabel.textColor = color;
    self.symbolView.image = symbol;
    self.symbolView.tintColor = color;
    self.symbolView.hidden = NO;
    self.thumbnailView.image = nil;
    self.accessibilityLabel = [NSString stringWithFormat:@"%@, %@",
        self.titleLabel.text ?: @"", self.pillLabel.text ?: @""];
    // Only an unlisted video can still be looked at. Private and deleted ones
    // keep the symbol: nothing is asked of YouTube for them, only of the
    // Wayback Machine, whose title and thumbnail take their place if it kept any.
    if (status == YTKACEPlaylistEntryUnlisted && videoID.length != 0) {
        [self loadThumbnail:videoID];
    } else if (videoID.length != 0) {
        __weak YTKACEHiddenSectionRow *weakSelf = self;
        NSDictionary *archive = YTKACEHiddenArchiveInfo(entry, ^{
            YTKACEHiddenSectionRow *strongSelf = weakSelf;
            NSDictionary *current = strongSelf.entry;
            if ([current[@"videoId"] isEqualToString:videoID]) [strongSelf setEntry:current];
        });
        if (archive != nil) [self showArchive:archive];
    }
    [self setNeedsLayout];
}

- (void)showArchive:(NSDictionary *)archive {
    NSString *videoID = self.entry[@"videoId"];
    NSString *title = archive[@"title"];
    if (title.length != 0 && ![self.entry[@"titled"] boolValue]) {
        self.titleLabel.text = title;
        self.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
        self.titleLabel.numberOfLines = 2;
    }
    self.pillLabel.text = [NSString stringWithFormat:@"%@ · %@", self.pillLabel.text ?: @"",
                           YTKACELocalized(@"from Wayback")];
    self.accessibilityLabel = [NSString stringWithFormat:@"%@, %@",
        self.titleLabel.text ?: @"", self.pillLabel.text ?: @""];
    NSString *thumbnail = archive[@"thumbnailURL"];
    if (thumbnail.length == 0) return;
    __weak YTKACEHiddenSectionRow *weakSelf = self;
    YTKACEHiddenArchiveThumbnail(thumbnail, ^(UIImage *image) {
        YTKACEHiddenSectionRow *strongSelf = weakSelf;
        if ([strongSelf.entry[@"videoId"] isEqualToString:videoID]) [strongSelf showThumbnail:image];
    });
}

- (void)loadThumbnail:(NSString *)videoID {
    UIImage *cached = [YTKACEHiddenThumbnails() objectForKey:videoID];
    if (cached != nil) {
        [self showThumbnail:cached];
        return;
    }
    NSURL *URL = [NSURL URLWithString:
        [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID]];
    if (URL == nil) return;
    __weak YTKACEHiddenSectionRow *weakSelf = self;
    [[NSURLSession.sharedSession dataTaskWithURL:URL
        completionHandler:^(NSData *data, __unused NSURLResponse *response, __unused NSError *error) {
        UIImage *image = data.length != 0 ? [UIImage imageWithData:data] : nil;
        if (image == nil) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [YTKACEHiddenThumbnails() setObject:image forKey:videoID];
            YTKACEHiddenSectionRow *strongSelf = weakSelf;
            if ([strongSelf.entry[@"videoId"] isEqualToString:videoID]) [strongSelf showThumbnail:image];
        });
    }] resume];
}

- (void)showThumbnail:(UIImage *)image {
    self.thumbnailView.image = image;
    self.symbolView.hidden = YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat height = CGRectGetHeight(self.bounds);
    self.thumbnailView.frame = CGRectMake(0.0, 0.0, YTKACEHiddenThumbWidth, height);
    self.symbolView.frame = self.thumbnailView.bounds;
    CGFloat x = YTKACEHiddenThumbWidth + 10.0;
    CGFloat width = MAX(0.0, CGRectGetWidth(self.bounds) - x);
    CGFloat titleRoom = MAX(0.0, height - YTKACEHiddenPillHeight - 4.0);
    CGSize title = [self.titleLabel sizeThatFits:CGSizeMake(width, titleRoom)];
    self.titleLabel.frame = CGRectMake(x, 0.0, width, MIN(ceil(title.height), titleRoom));
    // The pill: symbol and name in the status colour.
    CGFloat lead = 7.0 + 11.0 + 4.0;
    CGSize name = [self.pillLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, YTKACEHiddenPillHeight)];
    CGFloat pillWidth = MIN(width, lead + ceil(name.width) + 8.0);
    self.pillView.frame = CGRectMake(x, CGRectGetMaxY(self.titleLabel.frame) + 4.0,
                                     pillWidth, YTKACEHiddenPillHeight);
    self.pillIcon.frame = CGRectMake(7.0, 0.0, 11.0, YTKACEHiddenPillHeight);
    self.pillLabel.frame = CGRectMake(lead, 0.0, MAX(0.0, pillWidth - lead - 8.0), YTKACEHiddenPillHeight);
}

@end

@class YTKACEHiddenSectionView;

// What a list with the section carries (associated with it, and with the
// browse screen). The inset hook reads it, maybe off the main queue; the
// rest is main-queue only.
@interface YTKACEHiddenSectionState : NSObject
@property(nonatomic, copy) NSString *playlistID;
@property(nonatomic, weak) UICollectionView *collectionView;
@property(nonatomic, weak) id controller;
@property(nonatomic, weak) UIViewController *browse;
@property(nonatomic, strong) YTKACEHiddenSectionView *card;
@property(atomic, assign) CGFloat height;
// The section of videos the room opens above; NSNotFound until there is one.
@property(atomic, assign) NSInteger section;
// That section's insets as YouTube gave them, and whether the layout asked
// for them since the room was last requested.
@property(atomic, assign) UIEdgeInsets baseInsets;
@property(atomic, assign) BOOL applied;
@property(atomic, assign) BOOL refreshQueued;
@end

@implementation YTKACEHiddenSectionState
@end

static void YTKACEHiddenSectionQueueRefresh(YTKACEHiddenSectionState *state);

// The section itself: a rounded card with the header row and up to three
// entries, with room above and below it.
@interface YTKACEHiddenSectionView : UIView
@property(nonatomic, weak) YTKACEHiddenSectionState *state;
@property(nonatomic, copy) NSString *playlistID;
@property(nonatomic, strong) UIView *card;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *summaryLabel;
@property(nonatomic, strong) UILabel *seeAllLabel;
@property(nonatomic, copy) NSArray<YTKACEHiddenSectionRow *> *rows;
@property(nonatomic, assign) CGFloat laidOutWidth;
+ (CGFloat)heightForRowCount:(NSUInteger)rows;
- (void)showEntries:(NSArray<NSDictionary *> *)entries complete:(BOOL)complete;
@end

@implementation YTKACEHiddenSectionView

+ (CGFloat)heightForRowCount:(NSUInteger)rows {
    return YTKACEHiddenOuterTop + YTKACEHiddenPadding * 2.0 + YTKACEHiddenHeaderHeight +
        (CGFloat)rows * (YTKACEHiddenRowGap + YTKACEHiddenRowHeight) + YTKACEHiddenOuterBottom;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        self.accessibilityIdentifier = @"YTKACE Playlist Hidden Videos";
        _card = [UIView new];
        _card.backgroundColor = YTKACEHiddenCardColor();
        _card.layer.cornerRadius = 12.0;
        _card.layer.cornerCurve = kCACornerCurveContinuous;
        [self addSubview:_card];
        _titleLabel = [UILabel new];
        _titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
        _titleLabel.textColor = UIColor.labelColor;
        _titleLabel.accessibilityTraits = UIAccessibilityTraitHeader;
        [_card addSubview:_titleLabel];
        _summaryLabel = [UILabel new];
        _summaryLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
        _summaryLabel.textColor = UIColor.secondaryLabelColor;
        [_card addSubview:_summaryLabel];
        // A label, not a button: a drag that starts on it still scrolls the list.
        _seeAllLabel = [UILabel new];
        _seeAllLabel.text = YTKACELocalized(@"See All");
        _seeAllLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        _seeAllLabel.textColor = UIColor.labelColor;
        _seeAllLabel.textAlignment = NSTextAlignmentCenter;
        _seeAllLabel.backgroundColor = UIColor.tertiarySystemFillColor;
        _seeAllLabel.layer.cornerRadius = YTKACEHiddenSeeAllHeight / 2.0;
        _seeAllLabel.clipsToBounds = YES;
        _seeAllLabel.userInteractionEnabled = YES;
        _seeAllLabel.isAccessibilityElement = YES;
        _seeAllLabel.accessibilityTraits = UIAccessibilityTraitButton;
        [_seeAllLabel addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(seeAllTapped:)]];
        [_card addSubview:_seeAllLabel];
    }
    return self;
}

- (void)showEntries:(NSArray<NSDictionary *> *)entries complete:(BOOL)complete {
    // A read cut at its last page may have missed some.
    NSString *format = complete ? YTKACELocalized(@"Hidden videos (%lu)")
        : YTKACELocalized(@"Hidden videos (%lu+)");
    self.titleLabel.text = [NSString stringWithFormat:format, (unsigned long)entries.count];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSNumber *kind in @[@(YTKACEPlaylistEntryPrivate), @(YTKACEPlaylistEntryDeleted),
                             @(YTKACEPlaylistEntryPrivateOrDeleted), @(YTKACEPlaylistEntryUnlisted)]) {
        NSUInteger count = 0;
        for (NSDictionary *entry in entries) {
            if ([entry[@"status"] isEqual:kind]) count += 1;
        }
        if (count == 0) continue;
        [parts addObject:[NSString stringWithFormat:@"%@ %lu",
            YTKACEHiddenStatusName((YTKACEPlaylistEntryStatus)kind.integerValue), (unsigned long)count]];
    }
    self.summaryLabel.text = [parts componentsJoinedByString:@" · "];
    for (YTKACEHiddenSectionRow *row in self.rows) [row removeFromSuperview];
    NSMutableArray<YTKACEHiddenSectionRow *> *rows = [NSMutableArray array];
    for (NSUInteger index = 0; index < MIN(entries.count, YTKACEHiddenSectionRows); index++) {
        YTKACEHiddenSectionRow *row = [[YTKACEHiddenSectionRow alloc] initWithFrame:CGRectZero];
        row.entry = entries[index];
        [row addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(rowTapped:)]];
        [self.card addSubview:row];
        [rows addObject:row];
    }
    self.rows = rows;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds);
    self.card.frame = CGRectMake(YTKACEHiddenSide, YTKACEHiddenOuterTop,
        MAX(0.0, width - YTKACEHiddenSide * 2.0),
        MAX(0.0, CGRectGetHeight(self.bounds) - YTKACEHiddenOuterTop - YTKACEHiddenOuterBottom));
    CGFloat inner = MAX(0.0, CGRectGetWidth(self.card.bounds) - YTKACEHiddenPadding * 2.0);
    CGSize seeAll = [self.seeAllLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, YTKACEHiddenSeeAllHeight)];
    CGFloat seeAllWidth = MIN(inner, ceil(seeAll.width) + 24.0);
    self.seeAllLabel.frame = CGRectMake(YTKACEHiddenPadding + inner - seeAllWidth,
        YTKACEHiddenPadding + (YTKACEHiddenHeaderHeight - YTKACEHiddenSeeAllHeight) / 2.0,
        seeAllWidth, YTKACEHiddenSeeAllHeight);
    CGFloat textWidth = MAX(0.0, inner - seeAllWidth - 8.0);
    self.titleLabel.frame = CGRectMake(YTKACEHiddenPadding, YTKACEHiddenPadding + 1.0, textWidth, 20.0);
    self.summaryLabel.frame = CGRectMake(YTKACEHiddenPadding, YTKACEHiddenPadding + 22.0, textWidth, 16.0);
    CGFloat y = YTKACEHiddenPadding + YTKACEHiddenHeaderHeight;
    for (YTKACEHiddenSectionRow *row in self.rows) {
        y += YTKACEHiddenRowGap;
        row.frame = CGRectMake(YTKACEHiddenPadding, y, inner, YTKACEHiddenRowHeight);
        y += YTKACEHiddenRowHeight;
    }
    // A new width (the device turned): where the card goes in the list is
    // measured again once the list has laid itself out.
    if (fabs(width - self.laidOutWidth) > 0.5) {
        self.laidOutWidth = width;
        YTKACEHiddenSectionState *state = self.state;
        if (state != nil) YTKACEHiddenSectionQueueRefresh(state);
    }
}

- (void)seeAllTapped:(UITapGestureRecognizer *)gesture {
    (void)gesture;
    if (self.playlistID.length != 0) YTKACEPresentPlaylistHiddenVideos(self.playlistID, nil, self);
}

- (void)rowTapped:(UITapGestureRecognizer *)gesture {
    YTKACEHiddenSectionRow *row = (YTKACEHiddenSectionRow *)gesture.view;
    if (![row isKindOfClass:YTKACEHiddenSectionRow.class]) return;
    NSDictionary *entry = row.entry;
    NSString *videoID = entry[@"videoId"];
    if (videoID.length == 0) return;
    row.alpha = 0.5;
    [UIView animateWithDuration:0.3 animations:^{
        row.alpha = 1.0;
    }];
    // Unlisted videos still play; the others get the sheet's choices.
    if ((YTKACEPlaylistEntryStatus)[entry[@"status"] integerValue] == YTKACEPlaylistEntryUnlisted) {
        NSURL *URL = [NSURL URLWithString:[@"https://www.youtube.com/watch?v=" stringByAppendingString:videoID]];
        if (URL != nil) YTKACEOpenYouTubeLink(URL, self);
        return;
    }
    YTKACEPresentHiddenVideoActions(entry, nil, row, nil);
}

@end

// A playlist read for the section. Asked between pages off the main queue.
@interface YTKACEHiddenSectionFetch : NSObject
@property(atomic, assign) BOOL cancelled;
@property(nonatomic, copy) NSString *playlistID;
@property(nonatomic, weak) UIViewController *browse;
@end

@implementation YTKACEHiddenSectionFetch
@end

// Per playlist ID, for this launch: @{"entries", "complete"}.
static NSMutableDictionary<NSString *, NSDictionary *> *YTKACEHiddenSectionCache;
static NSHashTable<YTKACEHiddenSectionState *> *YTKACEHiddenSectionStates;
static YTKACEHiddenSectionFetch *YTKACEHiddenSectionPending;
// Layouts seen not to ask for section insets: after twice, the card isn't
// tried in those again.
static NSCountedSet<NSString *> *YTKACEHiddenSectionUnsupported;
// The playlist screen on top, and its playlist.
static __weak UIViewController *YTKACEHiddenSectionBrowse;
static NSString *YTKACEHiddenSectionPlaylist;

static BOOL YTKACEHiddenSectionEnabled(void) {
    return OriginalSectionInset != NULL && YTKACEFeatureEnabled(YTKACEHiddenSectionKey);
}

// What one read with the hidden entries kept can tell: private, deleted and
// unlisted videos. Telling the unavailable ones apart needs the normal list
// too, which only the sheet reads.
static NSArray<NSDictionary *> *YTKACEHiddenSectionEntries(NSArray<NSDictionary *> *items) {
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    NSUInteger position = 0;
    for (NSDictionary *item in items) {
        position += 1;
        if ([item[@"videoId"] length] == 0) continue;
        switch ((YTKACEPlaylistEntryStatus)[item[@"status"] integerValue]) {
            case YTKACEPlaylistEntryPrivate:
            case YTKACEPlaylistEntryDeleted:
            case YTKACEPlaylistEntryPrivateOrDeleted:
            case YTKACEPlaylistEntryUnlisted: {
                NSMutableDictionary *entry = [item mutableCopy];
                entry[@"position"] = @(position);
                [entries addObject:entry];
                break;
            }
            case YTKACEPlaylistEntryAvailable:
            case YTKACEPlaylistEntryUnavailable:
                break;
        }
    }
    return entries;
}

static UICollectionView *YTKACEHiddenControllerList(id controller) {
    SEL getter = NSSelectorFromString(@"collectionView");
    if (![controller respondsToSelector:getter]) return nil;
    id list = ((id (*)(id, SEL))objc_msgSend)(controller, getter);
    return [list isKindOfClass:UICollectionView.class] ? list : nil;
}

// The owner of a page-sized vertical list, when it's one of YouTube's
// collection controllers; nil otherwise.
static id YTKACEHiddenListOwner(UICollectionView *list, Class controllerClass) {
    CGSize size = list.bounds.size;
    if (size.width < 200.0 || size.height < 200.0) return nil;
    UICollectionViewLayout *layout = list.collectionViewLayout;
    if ([layout isKindOfClass:UICollectionViewFlowLayout.class] &&
        ((UICollectionViewFlowLayout *)layout).scrollDirection != UICollectionViewScrollDirectionVertical) {
        return nil;
    }
    UIResponder *owner = list.nextResponder;
    while (owner != nil && ![owner isKindOfClass:UIViewController.class]) owner = owner.nextResponder;
    if (![owner isKindOfClass:controllerClass] || YTKACEHiddenControllerList(owner) != list) return nil;
    return owner;
}

// The collection controller that lists the playlist's videos: the one with
// the biggest such list in the screen.
static id YTKACEHiddenListController(UIViewController *browse) {
    UIView *root = browse.viewIfLoaded;
    Class controllerClass = NSClassFromString(@"YTCollectionViewController");
    if (root.window == nil || controllerClass == Nil) return nil;
    id best = nil;
    CGFloat bestArea = 0.0;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    for (NSUInteger visited = 0; queue.count != 0 && visited < 800; visited++) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (view.hidden || view.alpha < 0.01) continue;
        id owner = [view isKindOfClass:UICollectionView.class]
            ? YTKACEHiddenListOwner((UICollectionView *)view, controllerClass) : nil;
        if (owner != nil) {
            CGFloat area = CGRectGetWidth(view.bounds) * CGRectGetHeight(view.bounds);
            if (area > bestArea) {
                best = owner;
                bestArea = area;
            }
            // Lists in its cells (shelves) are never the one.
            continue;
        }
        // Anything else, a pager of pages included, may hold it.
        [queue addObjectsFromArray:view.subviews];
    }
    return best;
}

// The list's first section of videos: not a header, a loading placeholder or
// the status row at the end. NSNotFound while none has items.
static NSInteger YTKACEHiddenTargetSection(id controller, UICollectionView *list) {
    id named = nil;
    SEL getter = NSSelectorFromString(@"sectionControllers");
    if ([controller respondsToSelector:getter]) named = ((id (*)(id, SEL))objc_msgSend)(controller, getter);
    NSArray *sectionControllers = [named isKindOfClass:NSArray.class] ? named : nil;
    @try {
        NSInteger sections = MIN(list.numberOfSections, (NSInteger)8);
        for (NSInteger section = 0; section < sections; section++) {
            if ([list numberOfItemsInSection:section] == 0) continue;
            if ((NSUInteger)section < sectionControllers.count) {
                NSString *name = NSStringFromClass([sectionControllers[(NSUInteger)section] class]);
                if ([name containsString:@"Header"] || [name containsString:@"Ghost"] ||
                    [name containsString:@"Status"]) {
                    continue;
                }
            }
            return section;
        }
    } @catch (__unused NSException *exception) {
    }
    return NSNotFound;
}

// Where the card goes: right above the section's first video, in the room
// its inset opened. NO while that room isn't there.
static BOOL YTKACEHiddenSlot(UICollectionView *list, NSInteger section, CGFloat height, CGFloat *top) {
    @try {
        if (section >= list.numberOfSections || [list numberOfItemsInSection:section] == 0) return NO;
        UICollectionViewLayoutAttributes *first =
            [list layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:section]];
        if (first == nil) return NO;
        // The bottom of what comes before it (the content's top for the first section).
        CGFloat floor = 0.0;
        for (NSInteger before = section - 1; before >= 0; before--) {
            NSInteger count = [list numberOfItemsInSection:before];
            if (count == 0) continue;
            UICollectionViewLayoutAttributes *last =
                [list layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:count - 1 inSection:before]];
            if (last != nil) floor = CGRectGetMaxY(last.frame);
            break;
        }
        if (CGRectGetMinY(first.frame) - floor < height - 0.5) return NO;
        *top = CGRectGetMinY(first.frame) - height;
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static void YTKACEHiddenSectionPlace(YTKACEHiddenSectionState *state) {
    UICollectionView *list = state.collectionView;
    YTKACEHiddenSectionView *card = state.card;
    if (list == nil || card == nil) return;
    CGFloat top = 0.0;
    if (state.section == NSNotFound || !state.applied ||
        !YTKACEHiddenSlot(list, state.section, state.height, &top)) {
        card.hidden = YES;
        return;
    }
    UIEdgeInsets base = state.baseInsets;
    UIEdgeInsets adjusted = list.adjustedContentInset;
    CGFloat width = CGRectGetWidth(list.bounds) - adjusted.left - adjusted.right - base.left - base.right;
    CGRect frame = CGRectMake(base.left, top, MAX(0.0, width), state.height);
    // Under YouTube's own views in the list (a header held over the videos
    // as they scroll), over its background.
    if (card.superview != list) {
        if (list.backgroundView.superview == list) {
            [list insertSubview:card aboveSubview:list.backgroundView];
        } else {
            [list insertSubview:card atIndex:0];
        }
    }
    if (!CGRectEqualToRect(card.frame, frame)) card.frame = frame;
    card.hidden = NO;
}

static void YTKACEHiddenSectionRemove(YTKACEHiddenSectionState *state) {
    if (state == nil) return;
    YTKACEHiddenSectionState *kept = state;
    [YTKACEHiddenSectionStates removeObject:kept];
    [kept.card removeFromSuperview];
    kept.height = 0.0;
    kept.section = NSNotFound;
    UICollectionView *list = kept.collectionView;
    UIViewController *browse = kept.browse;
    if (browse != nil && objc_getAssociatedObject(browse, YTKACEHiddenSectionAssociation) == kept) {
        objc_setAssociatedObject(browse, YTKACEHiddenSectionAssociation, nil, OBJC_ASSOCIATION_RETAIN);
    }
    if (list != nil && objc_getAssociatedObject(list, YTKACEHiddenSectionAssociation) == kept) {
        objc_setAssociatedObject(list, YTKACEHiddenSectionAssociation, nil, OBJC_ASSOCIATION_RETAIN);
        // The room closes again.
        [list.collectionViewLayout invalidateLayout];
    }
}

// Asks the list for its insets again, so the section of videos gets (or
// loses) the card's room, then puts the card in it.
static void YTKACEHiddenSectionRelayout(YTKACEHiddenSectionState *state) {
    UICollectionView *list = state.collectionView;
    if (list == nil) return;
    state.applied = NO;
    state.card.hidden = YES;
    const BOOL atTop = list.contentOffset.y <= -list.adjustedContentInset.top + 1.0;
    // A list scrolled down keeps showing the same videos: the first one in
    // view, and where it is on screen.
    NSIndexPath *anchor = nil;
    CGFloat anchorY = 0.0;
    @try {
        NSArray<NSIndexPath *> *visible = atTop ? nil : list.indexPathsForVisibleItems;
        for (NSIndexPath *path in visible) {
            if (anchor == nil || [path compare:anchor] == NSOrderedAscending) anchor = path;
        }
        UICollectionViewLayoutAttributes *before =
            anchor != nil ? [list layoutAttributesForItemAtIndexPath:anchor] : nil;
        if (before == nil) anchor = nil;
        else anchorY = CGRectGetMinY(before.frame) - list.contentOffset.y;
    } @catch (__unused NSException *exception) {
        anchor = nil;
    }
    [list.collectionViewLayout invalidateLayout];
    [list layoutIfNeeded];
    const CGFloat top = -list.adjustedContentInset.top;
    if (atTop) {
        // A list at its top stays there, so the card shows under the header.
        if (!list.isTracking && !list.isDecelerating && list.contentOffset.y > top + 1.0) {
            list.contentOffset = CGPointMake(list.contentOffset.x, top);
        }
    } else if (anchor != nil) {
        // Also while a finger is down or the list decelerates: setting the
        // property keeps the drag going from the new offset, so the video
        // under the finger stays put.
        @try {
            UICollectionViewLayoutAttributes *after = [list layoutAttributesForItemAtIndexPath:anchor];
            CGFloat moved = after != nil ? CGRectGetMinY(after.frame) - list.contentOffset.y - anchorY : 0.0;
            if (fabs(moved) > 0.5) {
                list.contentOffset = CGPointMake(list.contentOffset.x, MAX(top, list.contentOffset.y + moved));
            }
        } @catch (__unused NSException *exception) {
        }
    }
    YTKACEHiddenSectionPlace(state);
    if (state.section == NSNotFound || state.applied) return;
    // A layout that still hasn't asked for the section's insets a moment
    // later doesn't use them: the card can't make room for itself there.
    __weak YTKACEHiddenSectionState *weakState = state;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        YTKACEHiddenSectionState *strongState = weakState;
        UICollectionView *strongList = strongState.collectionView;
        // Off screen, the list may simply not have laid itself out.
        if (strongState == nil || strongList == nil || strongList.window == nil || strongState.applied ||
            strongState.section == NSNotFound ||
            objc_getAssociatedObject(strongList, YTKACEHiddenSectionAssociation) != strongState) {
            return;
        }
        NSString *layout = NSStringFromClass(strongList.collectionViewLayout.class);
        YTKACEDownloadLog(@"playlist", @"hidden section: %@ ignores section insets", layout);
        [YTKACEHiddenSectionUnsupported addObject:layout];
        YTKACEHiddenSectionRemove(strongState);
    });
}

static void YTKACEHiddenSectionRefresh(YTKACEHiddenSectionState *state) {
    UICollectionView *list = state.collectionView;
    if (list == nil || list.window == nil || state.card == nil || state.height <= 0.0 ||
        objc_getAssociatedObject(list, YTKACEHiddenSectionAssociation) != state) {
        return;
    }
    // The first page arriving, a reload: the videos can move to another section.
    NSInteger target = YTKACEHiddenTargetSection(state.controller, list);
    if (target != state.section) {
        state.section = target;
        YTKACEHiddenSectionRelayout(state);
        return;
    }
    YTKACEHiddenSectionPlace(state);
}

static void YTKACEHiddenSectionQueueRefresh(YTKACEHiddenSectionState *state) {
    if (state.refreshQueued) return;
    state.refreshQueued = YES;
    __weak YTKACEHiddenSectionState *weakState = state;
    dispatch_async(dispatch_get_main_queue(), ^{
        YTKACEHiddenSectionState *strongState = weakState;
        if (strongState == nil) return;
        strongState.refreshQueued = NO;
        YTKACEHiddenSectionRefresh(strongState);
    });
}

// -[YTInnerTubeCollectionViewController collectionView:layout:insetForSectionAtIndex:]:
// the flow layout asks it for every section when it lays the list out.
static UIEdgeInsets YTKACEHiddenSectionInset(id receiver, SEL selector, UICollectionView *collectionView,
                                            UICollectionViewLayout *layout, NSInteger section) {
    UIEdgeInsets insets = ((UIEdgeInsets (*)(id, SEL, id, id, NSInteger))OriginalSectionInset)(
        receiver, selector, collectionView, layout, section);
    YTKACEHiddenSectionState *state = collectionView != nil
        ? objc_getAssociatedObject(collectionView, YTKACEHiddenSectionAssociation) : nil;
    if (state == nil || state.height <= 0.0) return insets;
    if (section == state.section) {
        state.baseInsets = insets;
        state.applied = YES;
        insets.top += state.height;
    }
    // Sections come and go with a new layout: check where the card belongs.
    YTKACEHiddenSectionQueueRefresh(state);
    return insets;
}

// Puts the section in the screen's list, once the playlist's videos are
// there (they can arrive after the screen appears).
static void YTKACEHiddenSectionShow(UIViewController *browse, NSString *playlistID, NSUInteger attempt) {
    if (!YTKACEHiddenSectionEnabled() || browse != YTKACEHiddenSectionBrowse ||
        ![YTKACEHiddenSectionPlaylist isEqualToString:playlistID]) {
        return;
    }
    NSDictionary *found = YTKACEHiddenSectionCache[playlistID];
    NSArray<NSDictionary *> *entries = found[@"entries"];
    YTKACEHiddenSectionState *existing = objc_getAssociatedObject(browse, YTKACEHiddenSectionAssociation);
    if (entries.count == 0) {
        YTKACEHiddenSectionRemove(existing);
        return;
    }
    id controller = YTKACEHiddenListController(browse);
    UICollectionView *list = YTKACEHiddenControllerList(controller);
    if (list != nil &&
        [YTKACEHiddenSectionUnsupported countForObject:NSStringFromClass(list.collectionViewLayout.class)] >= 2) {
        return;
    }
    if (list == nil) {
        if (attempt >= 20) {
            YTKACEDownloadLog(@"playlist", @"hidden section: no list in %@", NSStringFromClass(browse.class));
            return;
        }
        __weak UIViewController *weakBrowse = browse;
        NSString *wanted = [playlistID copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewController *strongBrowse = weakBrowse;
            if (strongBrowse != nil) YTKACEHiddenSectionShow(strongBrowse, wanted, attempt + 1);
        });
        return;
    }
    // Back on a screen that already has it.
    if (existing != nil && existing.collectionView == list && [existing.playlistID isEqualToString:playlistID]) {
        YTKACEHiddenSectionRefresh(existing);
        return;
    }
    YTKACEHiddenSectionRemove(existing);
    YTKACEHiddenSectionRemove(objc_getAssociatedObject(list, YTKACEHiddenSectionAssociation));
    YTKACEHiddenSectionState *state = [YTKACEHiddenSectionState new];
    state.playlistID = playlistID;
    state.collectionView = list;
    state.controller = controller;
    state.browse = browse;
    state.height = [YTKACEHiddenSectionView heightForRowCount:MIN(entries.count, YTKACEHiddenSectionRows)];
    YTKACEHiddenSectionView *card = [[YTKACEHiddenSectionView alloc]
        initWithFrame:CGRectMake(0.0, 0.0, CGRectGetWidth(list.bounds), state.height)];
    card.hidden = YES;
    card.state = state;
    card.playlistID = playlistID;
    [card showEntries:entries complete:[found[@"complete"] boolValue]];
    state.card = card;
    state.section = YTKACEHiddenTargetSection(controller, list);
    objc_setAssociatedObject(list, YTKACEHiddenSectionAssociation, state, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(browse, YTKACEHiddenSectionAssociation, state, OBJC_ASSOCIATION_RETAIN);
    [YTKACEHiddenSectionStates addObject:state];
    YTKACEDownloadLog(@"playlist", @"hidden section %@ entries=%lu section=%ld list=%@ layout=%@",
                      playlistID, (unsigned long)entries.count, (long)state.section,
                      NSStringFromClass(list.class), NSStringFromClass(list.collectionViewLayout.class));
    YTKACEHiddenSectionRelayout(state);
}

void YTKACEPlaylistHiddenSectionAppear(UIViewController *browse, NSString *playlistID) {
    if (browse == nil) return;
    if (playlistID.length == 0 || !YTKACEHiddenSectionEnabled()) {
        // Another page in a reused screen, or the section turned off.
        YTKACEHiddenSectionRemove(objc_getAssociatedObject(browse, YTKACEHiddenSectionAssociation));
        if (YTKACEHiddenSectionBrowse == browse) YTKACEHiddenSectionBrowse = nil;
        return;
    }
    YTKACEHiddenSectionBrowse = browse;
    YTKACEHiddenSectionPlaylist = [playlistID copy];
    // Watch Later and Liked videos are the signed-in account's own: another
    // account may be in use by the next visit, so they're read again.
    BOOL personal = [playlistID isEqualToString:@"WL"] || [playlistID isEqualToString:@"LL"];
    if (personal) [YTKACEHiddenSectionCache removeObjectForKey:playlistID];
    else if (YTKACEHiddenSectionCache[playlistID] != nil) {
        YTKACEHiddenSectionShow(browse, playlistID, 0);
        return;
    }
    // A section left from another playlist this screen showed.
    YTKACEHiddenSectionState *existing = objc_getAssociatedObject(browse, YTKACEHiddenSectionAssociation);
    if (existing != nil && ![existing.playlistID isEqualToString:playlistID]) YTKACEHiddenSectionRemove(existing);
    YTKACEHiddenSectionFetch *pending = YTKACEHiddenSectionPending;
    if (pending != nil && !pending.cancelled && [pending.playlistID isEqualToString:playlistID]) {
        pending.browse = browse;
        return;
    }
    pending.cancelled = YES;
    YTKACEHiddenSectionFetch *fetch = [YTKACEHiddenSectionFetch new];
    fetch.playlistID = playlistID;
    fetch.browse = browse;
    YTKACEHiddenSectionPending = fetch;
    YTKACEFetchPlaylistEntriesLimited(playlistID, YES, YTKACEHiddenSectionPages, ^BOOL {
        return fetch.cancelled;
    }, ^(NSArray<NSDictionary *> *items, BOOL complete) {
        if (YTKACEHiddenSectionPending == fetch) YTKACEHiddenSectionPending = nil;
        // Left before it finished: not kept, so the next visit reads it again.
        if (fetch.cancelled) return;
        if (items == nil) {
            YTKACEDownloadLog(@"playlist", @"hidden section read failed for %@", playlistID);
            return;
        }
        NSArray<NSDictionary *> *entries = YTKACEHiddenSectionEntries(items);
        YTKACEHiddenSectionCache[playlistID] = @{@"entries": entries, @"complete": @(complete)};
        YTKACEDownloadLog(@"playlist", @"hidden section read %lu of %lu for %@ complete=%d",
                          (unsigned long)entries.count, (unsigned long)items.count, playlistID, complete);
        UIViewController *target = fetch.browse;
        if (target != nil) YTKACEHiddenSectionShow(target, playlistID, 0);
    });
}

void YTKACEPlaylistHiddenSectionDisappear(UIViewController *browse) {
    YTKACEHiddenSectionFetch *pending = YTKACEHiddenSectionPending;
    if (pending != nil && pending.browse == browse) {
        // It stops at the next page.
        pending.cancelled = YES;
        YTKACEHiddenSectionPending = nil;
    }
    if (YTKACEHiddenSectionBrowse == browse) YTKACEHiddenSectionBrowse = nil;
}

void YTKACEInstallPlaylistHiddenSection(void) {
    if (YTKACEHiddenSectionCache != nil) return;
    YTKACEHiddenSectionCache = [NSMutableDictionary dictionary];
    YTKACEHiddenSectionStates = [NSHashTable weakObjectsHashTable];
    YTKACEHiddenSectionUnsupported = [NSCountedSet set];
    BOOL inset = YTKACEInstallInstanceHook(@"YTInnerTubeCollectionViewController",
                                           @"collectionView:layout:insetForSectionAtIndex:",
                                           (IMP)YTKACEHiddenSectionInset, &OriginalSectionInset);
    YTKACEDownloadLog(@"playlist", @"hidden section hook=%d", inset && OriginalSectionInset != NULL);
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) {
        if (![note.userInfo[@"key"] isEqual:YTKACEHiddenSectionKey]) return;
        if (!YTKACEHiddenSectionEnabled()) {
            YTKACEHiddenSectionPending.cancelled = YES;
            YTKACEHiddenSectionPending = nil;
            for (YTKACEHiddenSectionState *state in YTKACEHiddenSectionStates.allObjects) {
                YTKACEHiddenSectionRemove(state);
            }
            return;
        }
        UIViewController *browse = YTKACEHiddenSectionBrowse;
        NSString *playlistID = YTKACEHiddenSectionPlaylist;
        if (browse != nil && playlistID.length != 0) YTKACEPlaylistHiddenSectionAppear(browse, playlistID);
    }];
}

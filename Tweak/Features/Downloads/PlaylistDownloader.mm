#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Notice.h"
#import "DownloadCoordinator.h"
#import "DownloadLog.h"
#import "DownloadControl.h"
#import "PlaylistHiddenVideos.h"
#import "PlaylistSync.h"
#import "PlaylistSyncQueue.h"
#import "SABRDownloader.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const YTKACEPlaylistDownloadKey =
    @"YTKACE.Preference.Downloads.PlaylistEnabled";
static NSInteger const YTKACEPlaylistButtonTag = 0x59544B50;

static IMP OriginalPlaylistContents;
static IMP OriginalPlaylistHeaderModel;

static NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *YTKACEPlaylistItems;
static NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *YTKACEPlaylistSeen;
static NSString *YTKACECurrentPlaylistID;
static __weak UIViewController *YTKACEPlaylistBrowseController;
static NSString *YTKACECurrentPlaylistTitle;
// The menu's playlist name: downloads from it go in a folder of that name.
static NSString *YTKACEBatchFolder;
// The playlist the menu was opened over, and its name, carried the same way
// the folder is: a download started from the menu is written down under them,
// so what it gained can be fetched later. Empty for a list that isn't a
// playlist (a queue, a channel), which isn't written down.
static NSString *YTKACEBatchPlaylistID;
static NSString *YTKACEBatchTitle;

// The coordinator replaces the characters a folder name can't hold before it
// writes anything, and what is written down has to name the folder the
// library really holds, not the playlist's title.
@interface YTKACEDownloadCoordinator (YTKACEPlaylistSync)
- (NSString *)safeFilename:(NSString *)filename;
@end

static NSArray<NSDictionary *> *YTKACECurrentPlaylistItems(void);

static BOOL YTKACEPlaylistDownloadEnabled(void) {
    return YTKACEDownloadsEnabled() &&
        YTKACEFeatureEnabled(YTKACEPlaylistDownloadKey);
}

static id YTKACEPlaylistValue(id object, NSString *name) {
    if (object == nil) return nil;
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static NSString *YTKACEPlaylistText(id value) {
    if ([value isKindOfClass:NSString.class]) return value;
    for (NSString *name in @[@"text", @"simpleText", @"string"]) {
        id nested = YTKACEPlaylistValue(value, name);
        if ([nested isKindOfClass:NSString.class]) return nested;
    }
    return nil;
}

static id YTKACEPlaylistVideoRenderer(id entry) {
    id direct = YTKACEPlaylistValue(entry, @"playlistVideoRenderer");
    if (direct != nil) return direct;
    if (YTKACEPlaylistValue(entry, @"videoId") != nil) return entry;
    for (NSString *name in @[@"playlistPanelVideoRenderer", @"videoRenderer",
                             @"compactVideoRenderer", @"gridVideoRenderer"]) {
        id nested = YTKACEPlaylistValue(entry, name);
        if (nested != nil) return nested;
    }
    return nil;
}

static void YTKACERecordPlaylistItem(NSString *playlistID, id renderer) {
    NSString *videoID = YTKACEPlaylistText(YTKACEPlaylistValue(renderer, @"videoId"));
    if (videoID.length == 0) return;
    NSMutableSet<NSString *> *seen = YTKACEPlaylistSeen[playlistID];
    if (seen == nil) {
        seen = [NSMutableSet set];
        YTKACEPlaylistSeen[playlistID] = seen;
        YTKACEPlaylistItems[playlistID] = [NSMutableArray array];
    }
    if ([seen containsObject:videoID]) return;
    [seen addObject:videoID];
    NSString *title = YTKACEPlaylistText(YTKACEPlaylistValue(renderer, @"title"));
    NSString *author = YTKACEPlaylistText(
        YTKACEPlaylistValue(renderer, @"shortBylineText")) ?:
        YTKACEPlaylistText(YTKACEPlaylistValue(renderer, @"longBylineText"));
    [YTKACEPlaylistItems[playlistID] addObject:@{
        @"videoId": videoID,
        @"title": title ?: videoID,
        @"author": author ?: @""
    }];
}

static NSArray *YTKACEPlaylistContents(id receiver, SEL selector) {
    NSArray *items = OriginalPlaylistContents == NULL ? nil :
        ((id (*)(id, SEL))OriginalPlaylistContents)(receiver, selector);
    if (![items isKindOfClass:NSArray.class] || items.count == 0) return items;
    NSString *playlistID = YTKACEPlaylistText(
        YTKACEPlaylistValue(receiver, @"playlistId"));
    if (playlistID.length == 0) playlistID = YTKACECurrentPlaylistID;
    if (playlistID.length == 0) return items;
    NSUInteger before = YTKACEPlaylistItems[playlistID].count;
    for (id entry in items) {
        id renderer = YTKACEPlaylistVideoRenderer(entry);
        if (renderer != nil) YTKACERecordPlaylistItem(playlistID, renderer);
    }
    NSUInteger after = YTKACEPlaylistItems[playlistID].count;
    if (after != before) {
        YTKACECurrentPlaylistID = playlistID;
    }
    return items;
}

static void YTKACEPlaylistHeaderModel(id receiver, SEL selector, id model) {
    if (OriginalPlaylistHeaderModel != NULL) {
        ((void (*)(id, SEL, id))OriginalPlaylistHeaderModel)(receiver, selector, model);
    }
    id renderer = YTKACEPlaylistValue(model, @"playlistHeaderRenderer") ?: model;
    NSString *playlistID = YTKACEPlaylistText(
        YTKACEPlaylistValue(renderer, @"playlistId"));
    if (playlistID.length == 0) return;
    YTKACECurrentPlaylistID = playlistID;
    YTKACECurrentPlaylistTitle =
        YTKACEPlaylistText(YTKACEPlaylistValue(renderer, @"title")) ?: @"";
}

static NSMutableDictionary<NSString *, UIImage *> *YTKACEPlaylistThumbnails;

static UIImage *YTKACEPlaylistPlaceholderImage(void) {
    static UIImage *placeholder;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CGSize size = CGSizeMake(80.0, 45.0);
        UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
        [[UIColor colorWithWhite:0.25 alpha:1.0] setFill];
        UIRectFill(CGRectMake(0.0, 0.0, size.width, size.height));
        placeholder = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    });
    return placeholder;
}

@interface YTKACEPlaylistPickerController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary *> *items;
@property(nonatomic, strong) NSMutableSet<NSString *> *selection;
@property(nonatomic, copy) void (^onDone)(NSSet<NSString *> *selection);
@end

@implementation YTKACEPlaylistPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = YTKACELocalized(@"Select videos");
    self.tableView.allowsMultipleSelection = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:YTKACELocalized(@"Done")
                style:UIBarButtonItemStyleDone
               target:self
               action:@selector(finish)];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:YTKACELocalized(@"Select all")
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(toggleAll)];
}

- (void)finish {
    if (self.onDone != nil) self.onDone(self.selection);
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)toggleAll {
    if (self.selection.count == self.items.count) {
        [self.selection removeAllObjects];
    } else {
        for (NSDictionary *item in self.items) {
            [self.selection addObject:item[@"videoId"]];
        }
    }
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.items.count;
}

- (CGFloat)tableView:(UITableView *)tableView
heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return 64.0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ytkace"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"ytkace"];
    }
    NSDictionary *item = self.items[(NSUInteger)indexPath.row];
    cell.textLabel.text = item[@"title"];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.text = item[@"author"];
    cell.accessoryType = [self.selection containsObject:item[@"videoId"]]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.imageView.image = YTKACEPlaylistPlaceholderImage();
    NSString *thumbnail = item[@"thumbnail"];
    NSString *videoID = item[@"videoId"];
    if (thumbnail.length != 0) {
        UIImage *cached = YTKACEPlaylistThumbnails[videoID];
        if (cached != nil) {
            cell.imageView.image = cached;
        } else {
            __weak UITableView *weakTable = tableView;
            dispatch_async(dispatch_get_global_queue(
                DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                NSData *data = [NSData dataWithContentsOfURL:
                    [NSURL URLWithString:thumbnail]];
                UIImage *image = data != nil ? [UIImage imageWithData:data] : nil;
                if (image == nil) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    YTKACEPlaylistThumbnails[videoID] = image;
                    [weakTable reloadRowsAtIndexPaths:@[indexPath]
                                     withRowAnimation:UITableViewRowAnimationNone];
                });
            });
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = self.items[(NSUInteger)indexPath.row];
    NSString *videoID = item[@"videoId"];
    if ([self.selection containsObject:videoID]) {
        [self.selection removeObject:videoID];
    } else {
        [self.selection addObject:videoID];
    }
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    [tableView reloadRowsAtIndexPaths:@[indexPath]
                     withRowAnimation:UITableViewRowAnimationNone];
}

@end

static UIViewController *YTKACEPlaylistTopController(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) window = candidate;
        }
    }
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController != nil) {
        controller = controller.presentedViewController;
    }
    return controller;
}

static UIViewController *YTKACEOwningController(UIView *view) {
    UIResponder *responder = view;
    for (NSUInteger depth = 0; responder != nil && depth < 24; depth++) {
        if ([responder isKindOfClass:UIViewController.class]) {
            return (UIViewController *)responder;
        }
        responder = responder.nextResponder;
    }
    return nil;
}

static UIView *YTKACESheetAnchorForView(UIView *source) {
    if (source == nil || source.window == nil) return source;
    UIViewController *owner = YTKACEOwningController(source);
    UIViewController *browse = YTKACEPlaylistBrowseController;
    UIView *host = browse.viewIfLoaded ?: owner.viewIfLoaded;
    if (host == nil || host.window == nil) {
        host = YTKACEPlaylistTopController().viewIfLoaded;
    }
    if (host == nil) return source;
    if ([source isDescendantOfView:host]) return source;
    static UIView *anchor;
    if (anchor == nil) {
        anchor = [[UIView alloc] initWithFrame:CGRectZero];
        anchor.userInteractionEnabled = NO;
        anchor.backgroundColor = UIColor.clearColor;
        anchor.accessibilityIdentifier = @"YTKACE Sheet Anchor";
    }
    if (anchor.superview != host) {
        [anchor removeFromSuperview];
        [host addSubview:anchor];
    }
    anchor.frame = [source convertRect:source.bounds toView:host];
    [host sendSubviewToBack:anchor];
    return anchor;
}

static void YTKACEWaitForIdleDownloads(NSUInteger attempt,
                                       dispatch_block_t next) {
    if (YTKACEDownloadsPaused()) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YTKACEWaitForIdleDownloads(attempt, next);
            });
        return;
    }
    NSUInteger active = [YTKACEDownloadCoordinator.sharedCoordinator activeJobCount];
    if (active == 0 || attempt > 1200) {
        if (attempt > 1200) {
            YTKACEDownloadLog(@"playlist", @"idle wait timed out active=%lu",
                (unsigned long)active);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), next);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YTKACEWaitForIdleDownloads(attempt + 1, next);
        });
}

static void YTKACESavePendingBatch(NSArray<NSDictionary *> *queue, NSUInteger index,
                                   NSInteger quality, BOOL audioOnly, BOOL savesToPhotos,
                                   NSString *folder, NSDate *orderBase);

// How a playlist's videos came out. Each download reports back when it ends,
// before the queue moves on; unavailable ones never started.
@interface YTKACEPlaylistTally : NSObject
@property(nonatomic, assign) NSUInteger queued;
@property(nonatomic, assign) NSUInteger saved;
@property(nonatomic, assign) NSUInteger failed;
@property(nonatomic, assign) NSUInteger unavailable;
@property(nonatomic, assign) BOOL outOfStorage;
@end

@implementation YTKACEPlaylistTally
@end

static NSString *YTKACEPlaylistSummary(YTKACEPlaylistTally *tally) {
    NSString *message;
    if (tally.failed != 0 && tally.unavailable != 0) {
        message = [NSString stringWithFormat:
            YTKACELocalized(@"Downloaded %lu videos, %lu failed, %lu unavailable"),
            (unsigned long)tally.saved, (unsigned long)tally.failed,
            (unsigned long)tally.unavailable];
    } else if (tally.failed != 0) {
        message = [NSString stringWithFormat:
            YTKACELocalized(@"Downloaded %lu videos, %lu failed"),
            (unsigned long)tally.saved, (unsigned long)tally.failed];
    } else if (tally.unavailable != 0) {
        message = [NSString stringWithFormat:
            YTKACELocalized(@"Downloaded %lu videos, %lu unavailable"),
            (unsigned long)tally.saved, (unsigned long)tally.unavailable];
    } else {
        message = [NSString stringWithFormat:
            YTKACELocalized(@"Downloaded %lu videos"), (unsigned long)tally.saved];
    }
    if (!tally.outOfStorage) return message;
    return [NSString stringWithFormat:@"%@\n%@", message,
        YTKACELocalized(@"The rest of the playlist was stopped: there isn't enough storage.")];
}

// Goes up when everything is stopped; a queue started before then ends.
static NSUInteger YTKACEPlaylistGeneration;
static NSArray<NSDictionary *> *YTKACEActiveQueue;
static NSUInteger YTKACEActiveQueueIndex;

NSArray<NSDictionary *> *YTKACECurrentPlaylistQueue(NSUInteger *index) {
    if (index != NULL) *index = YTKACEActiveQueueIndex;
    return YTKACEPlaylistDownloadIsRunning() ? YTKACEActiveQueue : nil;
}

void YTKACEStopPlaylistDownload(void) {
    YTKACEPlaylistGeneration += 1;
    YTKACESetPlaylistDownloadRunning(NO);
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"YTKACE.Pending.PlaylistBatch"];
    YTKACELiveActivityBatch(nil, 0, 0, NO);
}

static void YTKACERunPlaylistQueue(NSArray<NSDictionary *> *queue,
                                   NSUInteger index,
                                   NSInteger quality,
                                   BOOL audioOnly,
                                   BOOL savesToPhotos,
                                   BOOL sharesFile,
                                   NSString *folder,
                                   NSDate *orderBase,
                                   YTKACEPlaylistTally *tally,
                                   NSUInteger generation) {
    if (generation != YTKACEPlaylistGeneration) {
        YTKACEDownloadLog(@"playlist", @"queue stopped at %lu/%lu",
            (unsigned long)index, (unsigned long)queue.count);
        return;
    }
    YTKACEActiveQueue = queue;
    YTKACEActiveQueueIndex = index;
    // A video turned down for storage ends the queue: the ones after it
    // would be turned down too.
    if (index >= queue.count || tally.outOfStorage) {
        YTKACESetPlaylistDownloadRunning(NO);
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"YTKACE.Pending.PlaylistBatch"];
        YTKACELiveActivityBatch(folder, MIN(index, queue.count), queue.count, NO);
        YTKACEDownloadLog(@"playlist",
            @"queue finished at %lu/%lu queued=%lu saved=%lu failed=%lu unavailable=%lu storage=%d",
            (unsigned long)index, (unsigned long)queue.count, (unsigned long)tally.queued,
            (unsigned long)tally.saved, (unsigned long)tally.failed,
            (unsigned long)tally.unavailable, tally.outOfStorage);
        NSString *message = YTKACEPlaylistSummary(tally);
        if (tally.queued == 0 && tally.unavailable != 0) {
            YTKACEDiscardRestoredRequest();
            message = YTKACELocalized(
                @"Play any video once to refresh downloads, then try again.");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEShowNotice(message);
            [YTKACEDownloadCoordinator.sharedCoordinator
                flushBatchSharingFromView:nil];
        });
        return;
    }
    if (!sharesFile) {
        YTKACESavePendingBatch(queue, index, quality, audioOnly, savesToPhotos, folder, orderBase);
    }
    YTKACELiveActivityBatch(folder, index, queue.count, YES);
    NSDictionary *item = queue[index];
    NSString *videoID = item[@"videoId"];
    YTKACEResolvePlayerResponse(videoID, ^(id playerResponse, NSError *error) {
        BOOL queued = NO;
        if (generation != YTKACEPlaylistGeneration) return;
        if (playerResponse != nil) {
            queued = [YTKACEDownloadCoordinator.sharedCoordinator
                enqueueDownloadForResponse:playerResponse
                                   quality:quality
                                 audioOnly:audioOnly
                             savesToPhotos:savesToPhotos
                                sharesFile:sharesFile
                                    folder:folder
                               folderIndex:[item[@"position"] integerValue]
                                 orderBase:orderBase
                                 clipStart:0.0
                                   clipEnd:0.0
                                    result:^(YTKACEDownloadOutcome outcome) {
                // The queue reads the tally on the main queue.
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (outcome == YTKACEDownloadOutcomeSaved) {
                        tally.saved += 1;
                    } else if (outcome == YTKACEDownloadOutcomeFailed) {
                        tally.failed += 1;
                    } else if (outcome == YTKACEDownloadOutcomeNoStorage) {
                        tally.outOfStorage = YES;
                    }
                });
            }];
        }
        if (queued) {
            tally.queued += 1;
        } else {
            tally.unavailable += 1;
        }
        YTKACEDownloadLog(@"playlist", @"item %lu/%lu video=%@ queued=%d error=%@",
            (unsigned long)(index + 1), (unsigned long)queue.count, videoID,
            queued, error.localizedDescription ?: @"none");
        YTKACEWaitForIdleDownloads(0, ^{
            YTKACERunPlaylistQueue(queue, index + 1, quality, audioOnly,
                savesToPhotos, sharesFile, folder, orderBase, tally, generation);
        });
    });
}

static NSString *YTKACEPlaylistFolderOnDisk(NSString *folder) {
    if (folder.length == 0) return @"";
    YTKACEDownloadCoordinator *coordinator = YTKACEDownloadCoordinator.sharedCoordinator;
    // The name is worked out inside the coordinator; if that ever moves, the
    // playlist's title is still closer to the truth than nothing.
    if (![coordinator respondsToSelector:@selector(safeFilename:)]) return folder;
    return [coordinator safeFilename:folder] ?: folder;
}

static void YTKACEStartPlaylistDownload(NSArray<NSDictionary *> *items,
                                        NSSet<NSString *> *selection,
                                        NSInteger quality,
                                        BOOL audioOnly,
                                        UIView *source) {
    NSMutableArray<NSDictionary *> *queue = [NSMutableArray array];
    NSMutableArray<NSString *> *videoIDs = [NSMutableArray array];
    // Left out in Select videos. Written down too, or every check after this
    // would call them new.
    NSMutableArray<NSString *> *skippedIDs = [NSMutableArray array];
    for (NSUInteger position = 0; position < items.count; position++) {
        NSDictionary *item = items[position];
        NSString *videoID = item[@"videoId"];
        if (selection == nil || [selection containsObject:videoID]) {
            NSMutableDictionary *entry = [item mutableCopy];
            entry[@"position"] = @(position + 1);
            [queue addObject:entry];
            if (videoID.length != 0) [videoIDs addObject:videoID];
        } else if (videoID.length != 0) {
            [skippedIDs addObject:videoID];
        }
    }
    NSString *folder = YTKACEBatchFolder;
    NSString *playlistID = [YTKACEBatchPlaylistID copy];
    NSString *playlistTitle = YTKACEBatchTitle.length != 0 ? [YTKACEBatchTitle copy] : folder;
    // The tallest height that was allowed, in plain digits; nothing means the
    // best there is. An addition is fetched with the same.
    NSString *qualityText = quality > 0
        ? [NSString stringWithFormat:@"%ld", (long)quality] : nil;
    NSDate *orderBase = NSDate.date;
    if (queue.count == 0) {
        YTKACEShowNotice(YTKACELocalized(@"No videos selected"));
        return;
    }
    if (!YTKACEPlaybackTemplateReady()) {
        YTKACEShowNotice(YTKACELocalized(
            @"Play any video once so YTKACE can prepare downloads, then try again."));
        return;
    }
    YTKACEDownloadLog(@"playlist", @"start count=%lu quality=%ld audioOnly=%d",
        (unsigned long)queue.count, (long)quality, audioOnly);
    [YTKACEDownloadCoordinator.sharedCoordinator
        resolvePlaylistDestinationFromView:source
                                 audioOnly:audioOnly
                                      then:^(BOOL savesToPhotos,
                                             BOOL sharesFile) {
            // Written down only once the destination is known: a playlist
            // that goes to Photos or to the share sheet leaves no folder in
            // the library, so there is nothing to keep up to date.
            if (playlistID.length != 0 && !savesToPhotos && !sharesFile) {
                YTKACERememberSyncedPlaylist(playlistID, playlistTitle,
                                             audioOnly ? @"Audio" : @"Video",
                                             YTKACEPlaylistFolderOnDisk(folder),
                                             videoIDs, skippedIDs, qualityText,
                                             audioOnly, orderBase);
                YTKACEDownloadLog(@"sync",
                                  @"remembered playlist=%@ folder=%@ audioOnly=%d count=%lu",
                                  playlistID, folder, audioOnly,
                                  (unsigned long)videoIDs.count);
            }
            YTKACEShowNotice([NSString stringWithFormat:
                YTKACELocalized(@"Preparing %lu videos"),
                (unsigned long)queue.count]);
            if (sharesFile) {
                [YTKACEDownloadCoordinator.sharedCoordinator beginBatchSharing];
            }
            YTKACESetPlaylistDownloadRunning(YES);
            NSUInteger generation = YTKACEPlaylistGeneration;
            YTKACEWaitForIdleDownloads(0, ^{
                YTKACERunPlaylistQueue(queue, 0, quality, audioOnly,
                                       savesToPhotos, sharesFile, folder, orderBase,
                                       [YTKACEPlaylistTally new], generation);
            });
        }];
}


// What a downloaded playlist gained since: the queue above is run again with
// only the additions, in the folder the playlist already has.

void YTKACERunPlaylistAdditions(NSArray<NSDictionary *> *items, NSString *folder,
                                NSDate *orderBase, NSInteger quality, BOOL audioOnly,
                                BOOL savesToPhotos, BOOL sharesFile) {
    if (items.count == 0) return;
    // From here on everything is the main queue's (the queue waits on the
    // coordinator between videos); a check can report from anywhere.
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACERunPlaylistAdditions(items, folder, orderBase, quality, audioOnly,
                                       savesToPhotos, sharesFile);
        });
        return;
    }
    // There is one queue, one place it has got to and one record of it to
    // offer again: a second run takes all three over, and the videos the
    // first run hasn't reached yet are fetched twice, side by side. Asked
    // here as well as where a check offers its additions, so no later caller
    // can start one over a playlist that is already being downloaded.
    if (YTKACEPlaylistDownloadIsRunning()) {
        YTKACEShowNotice(YTKACELocalized(@"A playlist is already downloading."));
        return;
    }
    if (!YTKACEPlaybackTemplateReady()) {
        YTKACEShowNotice(YTKACELocalized(
            @"Play any video once so YTKACE can prepare downloads, then try again."));
        return;
    }
    NSMutableArray<NSDictionary *> *queue = [NSMutableArray arrayWithCapacity:items.count];
    for (NSDictionary *item in items) {
        if ([item[@"videoId"] length] == 0) continue;
        NSMutableDictionary *entry = [item mutableCopy];
        // Numbered with its place in the playlist, as the first download was.
        if (entry[@"position"] == nil) entry[@"position"] = @0;
        [queue addObject:entry];
    }
    if (queue.count == 0) return;
    // The folder isn't put into YTKACEBatchFolder: that one is only what the
    // menu was opened over, and a run cut off by YouTube closing takes its
    // folder from the batch the queue writes down (YTKACESavePendingBatch).
    YTKACEDownloadLog(@"sync", @"additions folder=%@ count=%lu quality=%ld audioOnly=%d",
                      folder, (unsigned long)queue.count, (long)quality, audioOnly);
    YTKACEShowNotice([NSString stringWithFormat:YTKACELocalized(@"Preparing %lu videos"),
                      (unsigned long)queue.count]);
    if (sharesFile) [YTKACEDownloadCoordinator.sharedCoordinator beginBatchSharing];
    YTKACESetPlaylistDownloadRunning(YES);
    NSUInteger generation = YTKACEPlaylistGeneration;
    YTKACEWaitForIdleDownloads(0, ^{
        YTKACERunPlaylistQueue([queue copy], 0, quality, audioOnly, savesToPhotos,
                               sharesFile, folder, orderBase ?: NSDate.date,
                               [YTKACEPlaylistTally new], generation);
    });
}

// Where a sheet of ours comes up: the screen that asked for it, or whatever
// it has put on top of itself since.
static UIViewController *YTKACESyncPresenter(UIViewController *presenter) {
    UIViewController *host = presenter;
    while (host.presentedViewController != nil) {
        host = host.presentedViewController;
    }
    if (host == nil || host.viewIfLoaded.window == nil) {
        host = YTKACEPlaylistTopController();
    }
    return host;
}

// The playlist as it was written down, whichever of video and audio it is
// held as. The playlist's own screen offers to look for additions only when
// one of them is there.
static YTKACESyncedPlaylist *YTKACESyncedPlaylistForID(NSString *playlistID) {
    if (playlistID.length == 0) return nil;
    for (YTKACESyncedPlaylist *playlist in YTKACESyncedPlaylists()) {
        if ([playlist.playlistID isEqualToString:playlistID]) return playlist;
    }
    return nil;
}

static void YTKACEPickPlaylistAdditions(YTKACESyncedPlaylist *playlist,
                                        NSArray<NSDictionary *> *additions,
                                        UIViewController *presenter) {
    YTKACEPlaylistPickerController *picker = [[YTKACEPlaylistPickerController alloc]
        initWithStyle:UITableViewStylePlain];
    picker.items = additions;
    picker.selection = [NSMutableSet set];
    for (NSDictionary *item in additions) {
        [picker.selection addObject:item[@"videoId"]];
    }
    picker.onDone = ^(NSSet<NSString *> *selection) {
        NSMutableArray<NSDictionary *> *chosen = [NSMutableArray array];
        NSMutableArray<NSString *> *skipped = [NSMutableArray array];
        for (NSDictionary *item in additions) {
            if ([selection containsObject:item[@"videoId"]]) [chosen addObject:item];
            else [skipped addObject:item[@"videoId"]];
        }
        if (chosen.count == 0) {
            YTKACEShowNotice(YTKACELocalized(@"No videos selected"));
            return;
        }
        YTKACESkipPlaylistAdditions(playlist, skipped);
        // The picker is still going away; what the download puts up waits.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YTKACEDownloadPlaylistAdditions(playlist, chosen, presenter);
        });
    };
    UINavigationController *navigation = [[UINavigationController alloc]
        initWithRootViewController:picker];
    [YTKACESyncPresenter(presenter) presentViewController:navigation animated:YES completion:nil];
}

void YTKACEPresentPlaylistUpdate(YTKACESyncedPlaylist *playlist, UIViewController *presenter) {
    // No playlist to look up, so nothing to look for.
    if (playlist.playlistID.length == 0) return;
    // A playlist is already downloading, and there is only one queue to run
    // one in: whatever this found couldn't be fetched until that ends. Said
    // here rather than after the read, so the playlist isn't fetched over the
    // network only to offer something that would be turned down.
    if (YTKACEPlaylistDownloadIsRunning()) {
        YTKACEShowNotice(YTKACELocalized(@"A playlist is already downloading."));
        return;
    }
    YTKACEShowNotice(YTKACELocalized(@"Checking for new videos…"));
    YTKACECheckPlaylistForAdditions(playlist, ^(NSArray<NSDictionary *> *additions,
                                                NSString *error) {
        // nil is "the playlist couldn't be read"; empty is "nothing new".
        if (additions == nil) {
            YTKACEShowNotice(error.length != 0 ? error
                : YTKACELocalized(@"Couldn't load this playlist."));
            return;
        }
        if (additions.count == 0) {
            YTKACEShowNotice(YTKACELocalized(@"No new videos"));
            return;
        }
        NSString *name = playlist.title.length != 0 ? playlist.title : playlist.folder;
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:name
                             message:[NSString stringWithFormat:
                                 YTKACELocalized(@"%lu new videos have been added."),
                                 (unsigned long)additions.count]
                      preferredStyle:UIAlertControllerStyleAlert];
        [sheet addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Download All")
            style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                YTKACEDownloadPlaylistAdditions(playlist, additions, presenter);
            }]];
        [sheet addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Select videos")
            style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                YTKACEPickPlaylistAdditions(playlist, additions, presenter);
            }]];
        [sheet addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Later")
            style:UIAlertActionStyleCancel handler:nil]];
        [YTKACESyncPresenter(presenter) presentViewController:sheet animated:YES completion:nil];
    });
}

void YTKACEAnnouncePlaylistAdditions(NSArray<YTKACESyncedPlaylist *> *playlists) {
    NSMutableArray<YTKACESyncedPlaylist *> *found = [NSMutableArray array];
    NSUInteger total = 0;
    for (YTKACESyncedPlaylist *playlist in playlists) {
        if (playlist.pendingIDs.count == 0) continue;
        [found addObject:playlist];
        total += playlist.pendingIDs.count;
    }
    if (found.count == 0) return;
    YTKACEDownloadLog(@"sync", @"announce playlists=%lu videos=%lu",
                      (unsigned long)found.count, (unsigned long)total);
    // Several at once would be a stack of dialogs: the count is enough, and
    // the library's own folders say which playlists they are.
    if (found.count > 1) {
        YTKACEShowNotice([NSString stringWithFormat:
            YTKACELocalized(@"%lu playlists have new videos"), (unsigned long)found.count]);
        return;
    }
    YTKACESyncedPlaylist *playlist = found.firstObject;
    NSString *name = playlist.title.length != 0 ? playlist.title : playlist.folder;
    NSString *message = [NSString stringWithFormat:
        YTKACELocalized(@"%lu new videos have been added."), (unsigned long)total];
    BOOL asked = YTKACEShowYouTubeConfirmation(name, message, YTKACELocalized(@"Show"), ^{
        YTKACEPresentPlaylistUpdate(playlist, YTKACEPlaylistTopController());
    });
    // Nothing is fetched on its own: without the dialog it is only said.
    if (!asked) YTKACEShowNotice([NSString stringWithFormat:@"%@\n%@", name, message]);
}

// Downloads that were running when YouTube was closed: a playlist batch with
// the place it reached, and single downloads still in progress. Offered once
// on the next launch; the video that was cut off starts again.
static NSString *const YTKACEPendingBatchKey = @"YTKACE.Pending.PlaylistBatch";
static NSString *const YTKACEPendingSinglesKey = @"YTKACE.Pending.Downloads";

static void YTKACESavePendingBatch(NSArray<NSDictionary *> *queue, NSUInteger index,
                                   NSInteger quality, BOOL audioOnly, BOOL savesToPhotos,
                                   NSString *folder, NSDate *orderBase) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray arrayWithCapacity:queue.count];
    for (NSDictionary *item in queue) {
        [items addObject:@{
            @"videoId": item[@"videoId"] ?: @"",
            @"title": item[@"title"] ?: @"",
            @"position": item[@"position"] ?: @0
        }];
    }
    [NSUserDefaults.standardUserDefaults setObject:@{
        @"items": items, @"index": @(index), @"quality": @(quality), @"audioOnly": @(audioOnly),
        @"photos": @(savesToPhotos), @"folder": folder ?: @"", @"base": orderBase ?: NSDate.date
    } forKey:YTKACEPendingBatchKey];
}

void YTKACERememberPendingDownload(NSString *identifier, NSDictionary *entry) {
    if (identifier.length == 0 || entry == nil) return;
    NSMutableDictionary *pending = [[NSUserDefaults.standardUserDefaults
        dictionaryForKey:YTKACEPendingSinglesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    pending[identifier] = entry;
    [NSUserDefaults.standardUserDefaults setObject:pending forKey:YTKACEPendingSinglesKey];
}

void YTKACEPrunePendingDownloads(NSSet<NSString *> *active) {
    NSDictionary *pending = [NSUserDefaults.standardUserDefaults dictionaryForKey:YTKACEPendingSinglesKey];
    if (pending.count == 0) return;
    NSMutableDictionary *kept = [NSMutableDictionary dictionary];
    for (NSString *identifier in pending) {
        if ([active containsObject:identifier]) kept[identifier] = pending[identifier];
    }
    if (kept.count == pending.count) return;
    if (kept.count == 0) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:YTKACEPendingSinglesKey];
    } else {
        [NSUserDefaults.standardUserDefaults setObject:kept forKey:YTKACEPendingSinglesKey];
    }
}

static void YTKACEResumeSingles(NSArray<NSDictionary *> *singles, NSUInteger index) {
    if (index >= singles.count) return;
    NSDictionary *entry = singles[index];
    YTKACEResolvePlayerResponse(entry[@"videoID"], ^(id playerResponse, __unused NSError *error) {
        if (playerResponse != nil) {
            // Pitch it was started with, if any.
            id effect = entry[@"audioEffect"];
            [YTKACEDownloadCoordinator.sharedCoordinator
                enqueueDownloadForResponse:playerResponse
                                   quality:[entry[@"height"] integerValue]
                                 audioOnly:[entry[@"audioOnly"] boolValue]
                             savesToPhotos:[entry[@"photos"] boolValue]
                                sharesFile:NO
                                    folder:nil
                               folderIndex:0
                                 orderBase:nil
                                 clipStart:[entry[@"clipStart"] doubleValue]
                                   clipEnd:[entry[@"clipEnd"] doubleValue]
                                    result:nil
                               audioEffect:[effect isKindOfClass:NSDictionary.class] ? effect : nil];
        }
        YTKACEWaitForIdleDownloads(0, ^{
            YTKACEResumeSingles(singles, index + 1);
        });
    });
}

static void YTKACEResumePendingDownloads(NSDictionary *batch, NSArray<NSDictionary *> *singles) {
    if (batch != nil) {
        NSMutableArray<NSDictionary *> *queue = [NSMutableArray array];
        for (NSDictionary *item in batch[@"items"]) [queue addObject:[item mutableCopy]];
        NSUInteger index = MIN([batch[@"index"] unsignedIntegerValue], queue.count);
        NSString *folder = [batch[@"folder"] length] != 0 ? batch[@"folder"] : nil;
        NSDate *orderBase = [batch[@"base"] isKindOfClass:NSDate.class] ? batch[@"base"] : NSDate.date;
        YTKACEBatchFolder = folder;
        YTKACESetPlaylistDownloadRunning(YES);
        NSUInteger generation = YTKACEPlaylistGeneration;
        YTKACEWaitForIdleDownloads(0, ^{
            YTKACERunPlaylistQueue(queue, index, [batch[@"quality"] integerValue],
                                   [batch[@"audioOnly"] boolValue], [batch[@"photos"] boolValue],
                                   NO, folder, orderBase, [YTKACEPlaylistTally new], generation);
            YTKACEResumeSingles(singles, 0);
        });
        return;
    }
    YTKACEResumeSingles(singles, 0);
}

static void YTKACEOfferResume(NSUInteger attempt) {
    NSDictionary *batch = [NSUserDefaults.standardUserDefaults dictionaryForKey:YTKACEPendingBatchKey];
    NSArray<NSDictionary *> *singles =
        [[NSUserDefaults.standardUserDefaults dictionaryForKey:YTKACEPendingSinglesKey] allValues] ?: @[];
    NSUInteger left = singles.count;
    if (batch != nil) {
        left += [batch[@"items"] count] - MIN([batch[@"index"] unsignedIntegerValue], [batch[@"items"] count]);
    }
    if (left == 0) return;
    // Resolving a video needs the request YouTube's player makes.
    if (!YTKACEPlaybackTemplateReady() && attempt < 40) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YTKACEOfferResume(attempt + 1);
        });
        return;
    }
    [NSUserDefaults.standardUserDefaults removeObjectForKey:YTKACEPendingBatchKey];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:YTKACEPendingSinglesKey];
    dispatch_block_t resume = ^{
        YTKACEShowNotice(YTKACELocalized(@"Resuming downloads"));
        YTKACEResumePendingDownloads(batch, singles);
    };
    BOOL asked = YTKACEShowYouTubeConfirmation(
        YTKACELocalized(@"Resume downloads?"),
        [NSString stringWithFormat:YTKACELocalized(@"Some downloads stopped when YouTube closed (%lu left)."),
            (unsigned long)left],
        YTKACELocalized(@"Resume"), resume);
    if (!asked) resume();
}

void YTKACEInstallDownloadResume(void) {
    __block id observer = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                     queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        observer = nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YTKACEOfferResume(0);
        });
    }];
}

static void YTKACEPresentCustomQualityMenu(UIView *source,
                                           NSArray<NSDictionary *> *items,
                                           NSSet<NSString *> *selection) {
    YTKACEDownloadCoordinator *coordinator =
        YTKACEDownloadCoordinator.sharedCoordinator;
    NSArray<NSArray *> *heights = @[
        @[YTKACELocalized(@"Up to 1080p"), @1080],
        @[YTKACELocalized(@"Up to 720p"), @720],
        @[YTKACELocalized(@"Up to 480p"), @480],
        @[YTKACELocalized(@"Up to 360p"), @360]
    ];
    NSMutableArray *actions = [NSMutableArray array];
    for (NSArray *choice in heights) {
        NSInteger cap = [choice[1] integerValue];
        [actions addObject:[coordinator nativeSheetAction:choice[0]
            icon:@"play" handler:^{
                YTKACEStartPlaylistDownload(items, selection, cap, NO, source);
            }]];
    }
    [coordinator presentPlaylistSheetWithTitle:YTKACELocalized(@"Maximum quality")
                                      subtitle:nil
                                    sourceView:YTKACESheetAnchorForView(source)
                                       actions:actions];
}

static void YTKACEPresentQualityMenu(UIView *source,
                                     NSArray<NSDictionary *> *items,
                                     NSSet<NSString *> *selection) {
    YTKACEDownloadCoordinator *coordinator =
        YTKACEDownloadCoordinator.sharedCoordinator;
    NSMutableArray *actions = [NSMutableArray array];
    [actions addObject:[coordinator nativeSheetAction:
        YTKACELocalized(@"Best available") icon:@"play" handler:^{
            YTKACEStartPlaylistDownload(items, selection, 0, NO, source);
        }]];
    [actions addObject:[coordinator nativeSheetAction:
        YTKACELocalized(@"Custom quality") icon:@"chevron.right" handler:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    YTKACEPresentCustomQualityMenu(source, items, selection);
                });
        }]];
    [actions addObject:[coordinator nativeSheetAction:
        YTKACELocalized(@"Audio only") icon:@"music.note" handler:^{
            YTKACEStartPlaylistDownload(items, selection, 0, YES, source);
        }]];
    [coordinator presentPlaylistSheetWithTitle:YTKACELocalized(@"Download quality")
                                      subtitle:nil
                                    sourceView:YTKACESheetAnchorForView(source)
                                       actions:actions];
}

static NSString *YTKACEPlaylistRunsText(NSDictionary *text) {
    if (![text isKindOfClass:NSDictionary.class]) return nil;
    if ([text[@"simpleText"] isKindOfClass:NSString.class]) return text[@"simpleText"];
    NSMutableString *out = [NSMutableString string];
    for (NSDictionary *run in text[@"runs"]) {
        if ([run isKindOfClass:NSDictionary.class] && [run[@"text"] isKindOfClass:NSString.class]) [out appendString:run[@"text"]];
    }
    return out.length != 0 ? out : nil;
}

static void YTKACEAddPlaylistToken(NSMutableArray<NSString *> *tokens, id token, BOOL inList) {
    if (![token isKindOfClass:NSString.class] || [token length] == 0 || [tokens containsObject:token]) return;
    if (inList) [tokens insertObject:token atIndex:0];
    else [tokens addObject:token];
}

// The value at a path of keys and array indexes, or nil where the JSON has
// another shape.
static id YTKACEPlaylistJSONPath(id node, NSArray *path) {
    for (id step in path) {
        if ([step isKindOfClass:NSString.class] && [node isKindOfClass:NSDictionary.class]) {
            node = ((NSDictionary *)node)[step];
        } else if ([step isKindOfClass:NSNumber.class] && [node isKindOfClass:NSArray.class] &&
                   [step unsignedIntegerValue] < ((NSArray *)node).count) {
            node = ((NSArray *)node)[[step unsignedIntegerValue]];
        } else {
            return nil;
        }
    }
    return node;
}

// A privacy badge on an entry ("unlisted" or "private"). YouTube shows them
// to the playlist's owner. Menus and commands are left out: they name other
// things, like the playlists a video can be saved to.
static NSString *YTKACEPlaylistPrivacyMark(id node, BOOL inBadge, NSUInteger depth) {
    if (depth > 16) return nil;
    if ([node isKindOfClass:NSString.class]) {
        NSString *text = node;
        if ([text isEqualToString:@"PRIVACY_UNLISTED"]) return @"unlisted";
        if ([text isEqualToString:@"PRIVACY_PRIVATE"]) return @"private";
        if (!inBadge) return nil;
        NSString *lower = text.lowercaseString;
        if ([lower isEqualToString:@"unlisted"] || [text isEqualToString:@"限定公開"]) return @"unlisted";
        if ([lower isEqualToString:@"private"] || [text isEqualToString:@"非公開"]) return @"private";
        return nil;
    }
    if ([node isKindOfClass:NSArray.class]) {
        for (id child in (NSArray *)node) {
            NSString *mark = YTKACEPlaylistPrivacyMark(child, inBadge, depth + 1);
            if (mark != nil) return mark;
        }
        return nil;
    }
    if (![node isKindOfClass:NSDictionary.class]) return nil;
    for (id key in (NSDictionary *)node) {
        if (![key isKindOfClass:NSString.class]) continue;
        NSString *name = [key lowercaseString];
        if ([name containsString:@"menu"] || [name containsString:@"command"] ||
            [name containsString:@"endpoint"] || [name containsString:@"ontap"] ||
            [name containsString:@"tracking"] || [name containsString:@"logging"]) {
            continue;
        }
        NSString *mark = YTKACEPlaylistPrivacyMark(((NSDictionary *)node)[key],
            inBadge || [name containsString:@"badge"], depth + 1);
        if (mark != nil) return mark;
    }
    return nil;
}

// What an entry's renderer says about it. Other clients name private and
// deleted videos ("[Private video]") and set isPlayable to false; the iOS
// client leaves their title out. Entries hidden for other reasons can look
// like any other; the sheet finds those by what the normal list leaves out.
static NSDictionary *YTKACEPlaylistEntryState(id title, BOOL unplayable, id thumbnail, id badges) {
    NSString *given = [title isKindOfClass:NSString.class] ? [title stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
    NSString *mark = YTKACEPlaylistPrivacyMark(badges, NO, 0);
    BOOL noThumbnail = [thumbnail isKindOfClass:NSString.class] &&
        [(NSString *)thumbnail containsString:@"no_thumbnail"];
    YTKACEPlaylistEntryStatus status = YTKACEPlaylistEntryAvailable;
    if ([given isEqualToString:@"[Private video]"] || [given isEqualToString:@"[非公開動画]"]) {
        status = YTKACEPlaylistEntryPrivate;
    } else if ([given isEqualToString:@"[Deleted video]"] || [given isEqualToString:@"[削除された動画]"]) {
        status = YTKACEPlaylistEntryDeleted;
    } else if (given.length == 0) {
        status = YTKACEPlaylistEntryPrivateOrDeleted;
    } else if ([mark isEqualToString:@"private"]) {
        status = YTKACEPlaylistEntryPrivate;
    } else if (unplayable || noThumbnail) {
        status = YTKACEPlaylistEntryUnavailable;
    } else if ([mark isEqualToString:@"unlisted"]) {
        status = YTKACEPlaylistEntryUnlisted;
    }
    return @{@"status": @(status), @"titled": @(given.length != 0)};
}

static void YTKACEAddPlaylistItem(NSMutableArray<NSDictionary *> *items, NSString *videoID,
                                  id title, id author, NSDictionary *state) {
    NSMutableDictionary *item = [@{
        @"videoId": videoID,
        @"title": [title isKindOfClass:NSString.class] && [title length] != 0 ? title : videoID,
        @"author": [author isKindOfClass:NSString.class] ? author : @"",
        @"thumbnail": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", videoID]
    } mutableCopy];
    if (state != nil) [item addEntriesFromDictionary:state];
    [items addObject:[item copy]];
}

// `annotate` adds what each entry's renderer says about it (see
// YTKACEPlaylistEntryState).
static void YTKACECollectPlaylistJSON(id node, NSMutableArray<NSDictionary *> *items, NSMutableSet<NSString *> *seen,
                                      NSMutableArray<NSString *> *tokens, BOOL inList, BOOL annotate, NSUInteger depth) {
    if (depth > 40) return;
    if ([node isKindOfClass:NSArray.class]) {
        for (id child in node) YTKACECollectPlaylistJSON(child, items, seen, tokens, inList, annotate, depth + 1);
        return;
    }
    if (![node isKindOfClass:NSDictionary.class]) return;
    if (node[@"compactVideoModel"] != nil) return;
    NSDictionary *context = node[@"videoWithContextModel"];
    if ([context isKindOfClass:NSDictionary.class]) {
        NSDictionary *videoData = YTKACEPlaylistJSONPath(context, @[@"videoWithContextData", @"videoData"]);
        NSDictionary *meta = YTKACEPlaylistJSONPath(videoData, @[@"lockupMetadata", @"lockupMetadataViewModel"]);
        id url = YTKACEPlaylistJSONPath(videoData, @[@"dragAndDropUrl"]);
        id title = YTKACEPlaylistJSONPath(meta, @[@"title", @"content"]);
        id author = YTKACEPlaylistJSONPath(meta, @[@"metadata", @"contentMetadataViewModel", @"metadataRows", @0,
                                                  @"metadataParts", @0, @"text", @"content"]);
        NSString *videoID = nil;
        for (NSURLQueryItem *item in [url isKindOfClass:NSString.class] ? [NSURLComponents componentsWithString:url].queryItems : @[]) {
            if ([item.name isEqualToString:@"v"]) videoID = item.value;
        }
        if (videoID.length == 11 && ![seen containsObject:videoID]) {
            [seen addObject:videoID];
            NSDictionary *state = nil;
            if (annotate) {
                // The lockup's own "can't be played" styling.
                BOOL errorStyle = [YTKACEPlaylistJSONPath(meta, @[@"lockupMetadataPrivate", @"applyErrorStyling"])
                    isEqual:@YES];
                state = YTKACEPlaylistEntryState(title, errorStyle,
                    YTKACEPlaylistJSONPath(videoData, @[@"thumbnail", @"image", @"sources", @0, @"url"]), videoData);
            }
            YTKACEAddPlaylistItem(items, videoID, title, author, state);
        }
        return;
    }
    NSDictionary *nextData = node[@"nextContinuationData"];
    if ([nextData isKindOfClass:NSDictionary.class]) {
        YTKACEAddPlaylistToken(tokens, nextData[@"continuation"], inList);
        return;
    }
    NSDictionary *lockup = node[@"lockupViewModel"];
    if ([lockup isKindOfClass:NSDictionary.class]) {
        NSString *videoID = lockup[@"contentId"];
        if ([lockup[@"contentType"] isEqual:@"LOCKUP_CONTENT_TYPE_VIDEO"] && [videoID isKindOfClass:NSString.class] &&
            ![seen containsObject:videoID]) {
            NSDictionary *meta = YTKACEPlaylistJSONPath(lockup, @[@"metadata", @"lockupMetadataViewModel"]);
            id title = YTKACEPlaylistJSONPath(meta, @[@"title", @"content"]);
            id author = YTKACEPlaylistJSONPath(meta, @[@"metadata", @"contentMetadataViewModel", @"metadataRows", @0,
                                                      @"metadataParts", @0, @"text", @"content"]);
            [seen addObject:videoID];
            NSDictionary *state = nil;
            if (annotate) {
                state = YTKACEPlaylistEntryState(title, NO,
                    YTKACEPlaylistJSONPath(lockup, @[@"contentImage", @"thumbnailViewModel", @"image",
                                                     @"sources", @0, @"url"]),
                    @[lockup[@"contentImage"] ?: @{}, lockup[@"metadata"] ?: @{}]);
            }
            YTKACEAddPlaylistItem(items, videoID, title, author, state);
        }
        return;
    }
    NSDictionary *nextPage = node[@"continuationItemViewModel"];
    if ([nextPage isKindOfClass:NSDictionary.class]) {
        id token = nil;
        @try {
            token = nextPage[@"continuationCommand"][@"innertubeCommand"][@"continuationCommand"][@"token"];
        } @catch (__unused NSException *exception) {
        }
        YTKACEAddPlaylistToken(tokens, token, inList);
        return;
    }
    NSDictionary *video = node[@"playlistVideoRenderer"] ?: node[@"playlistPanelVideoRenderer"];
    if ([video isKindOfClass:NSDictionary.class]) {
        NSString *videoID = video[@"videoId"];
        if ([videoID isKindOfClass:NSString.class] && ![seen containsObject:videoID]) {
            [seen addObject:videoID];
            NSString *title = YTKACEPlaylistRunsText(video[@"title"]);
            NSDictionary *state = nil;
            if (annotate) {
                BOOL unplayable = [video[@"isPlayable"] isEqual:@NO] || video[@"unplayableText"] != nil;
                state = YTKACEPlaylistEntryState(title, unplayable,
                    YTKACEPlaylistJSONPath(video, @[@"thumbnail", @"thumbnails", @0, @"url"]), video);
            }
            YTKACEAddPlaylistItem(items, videoID, title,
                YTKACEPlaylistRunsText(video[@"shortBylineText"]) ?:
                    YTKACEPlaylistRunsText(video[@"longBylineText"]), state);
        }
        return;
    }
    NSDictionary *more = node[@"continuationItemRenderer"];
    if ([more isKindOfClass:NSDictionary.class]) {
        YTKACEAddPlaylistToken(tokens, more[@"continuationEndpoint"][@"continuationCommand"][@"token"], inList);
        return;
    }
    static NSSet<NSString *> *listKeys;
    if (listKeys == nil) listKeys = [NSSet setWithArray:@[@"itemSectionRenderer", @"itemSectionContinuation",
        @"playlistVideoListRenderer", @"playlistVideoListContinuation"]];
    for (NSString *key in (NSDictionary *)node) {
        BOOL childInList = inList || ([key isKindOfClass:NSString.class] && [listKeys containsObject:key]);
        YTKACECollectPlaylistJSON(((NSDictionary *)node)[key], items, seen, tokens, childInList, annotate, depth + 1);
    }
}

extern id YTKACELatestPlayerAuthorization;
extern NSString *YTKACEPlayerOnBehalfOfUser(void);
static id YTKACERequestAuthorization;
static IMP OriginalAuthorizeCompletion;
static IMP OriginalAuthorizeCallback;

static void YTKACENoteAuthorization(id receiver, id request) {
    if (![request isKindOfClass:NSURLRequest.class]) return;
    NSString *host = ((NSURLRequest *)request).URL.host;
    if ([host containsString:@"youtube"]) YTKACERequestAuthorization = receiver;
}

static void YTKACEAuthorizeCompletion(id receiver, SEL selector, id request, id handler) {
    YTKACENoteAuthorization(receiver, request);
    ((void (*)(id, SEL, id, id))OriginalAuthorizeCompletion)(receiver, selector, request, handler);
}

static void YTKACEAuthorizeCallback(id receiver, SEL selector, id request, id callback) {
    YTKACENoteAuthorization(receiver, request);
    ((void (*)(id, SEL, id, id))OriginalAuthorizeCallback)(receiver, selector, request, callback);
}

static NSString *YTKACEPlaylistAuthHeader(void) {
    id auth = YTKACELatestPlayerAuthorization ?: YTKACERequestAuthorization;
    if (auth == nil) return nil;
    for (NSString *selectorName in @[@"accessToken", @"token", @"authToken", @"oauthToken"]) {
        SEL selector = NSSelectorFromString(selectorName);
        if (![auth respondsToSelector:selector]) continue;
        id value = ((id (*)(id, SEL))objc_msgSend)(auth, selector);
        if ([value isKindOfClass:NSString.class] && [value length] != 0)
            return [@"Bearer " stringByAppendingString:value];
    }
    SEL authorize = NSSelectorFromString(@"authorizeRequest:completionHandler:");
    if ([auth respondsToSelector:authorize]) {
        NSMutableURLRequest *probe = [NSMutableURLRequest requestWithURL:
            [NSURL URLWithString:@"https://youtubei.googleapis.com/youtubei/v1/browse"]];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        ((void (*)(id, SEL, NSMutableURLRequest *, void (^)(NSError *)))objc_msgSend)(auth, authorize, probe,
            ^(__unused NSError *error) { dispatch_semaphore_signal(done); });
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
        NSString *header = [probe valueForHTTPHeaderField:@"Authorization"];
        if (header.length != 0) return header;
    }
    return nil;
}

NSString *YTKACEAccountAuthorization(void) {
    return YTKACEPlaylistAuthHeader();
}

NSString *YTKACEAccountPageID(void) {
    return YTKACEPlayerOnBehalfOfUser();
}

// The most pages a read goes through (the download's own cap).
static NSUInteger const YTKACEPlaylistPageCap = 200;

// `hidden` asks for the entries YouTube hides too (yt-dlp's "show unavailable
// videos"): only the first request carries it, the continuations keep it.
// `maxPages` (at most the cap) is how many pages are read.
// `completeOut`: the list ran to its end (not cut by a failure or the cap).
static NSArray<NSDictionary *> *YTKACEFetchPlaylistPages(NSString *playlistID, NSString *authHeader, BOOL hidden,
                                                         NSUInteger maxPages, BOOL (^cancelled)(void),
                                                         NSUInteger *pagesOut, BOOL *completeOut) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *continuation = nil;
    NSMutableArray<NSString *> *fallbacks = [NSMutableArray array];
    NSMutableSet<NSString *> *tried = [NSMutableSet set];
    NSUInteger empty = 0;
    NSString *visitor = nil;
    NSString *pageID = authHeader.length != 0 ? YTKACEPlayerOnBehalfOfUser() : nil;
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"21.40.5";
    NSString *agent = [NSString stringWithFormat:
        @"com.google.ios.youtube/%@ (iPhone16,2; U; CPU iOS 18_6 like Mac OS X; en_US)", version];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.HTTPCookieStorage = nil;
    config.HTTPShouldSetCookies = NO;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    NSUInteger page = 0;
    BOOL complete = NO;
    for (; page < maxPages; page++) {
        if (cancelled != nil && cancelled()) {
            YTKACEDownloadLog(@"playlist", @"page %lu cancelled", (unsigned long)page);
            break;
        }
        NSMutableDictionary *client = [@{@"clientName": @"IOS", @"clientVersion": version, @"deviceMake": @"Apple",
            @"deviceModel": @"iPhone16,2", @"osName": @"iPhone", @"osVersion": @"18.6", @"hl": @"en", @"gl": @"US"} mutableCopy];
        if (visitor.length != 0) client[@"visitorData"] = visitor;
        NSMutableDictionary *context = [@{@"client": client} mutableCopy];
        if (authHeader.length != 0 && pageID.length != 0) context[@"user"] = @{@"onBehalfOfUser": pageID};
        NSMutableDictionary *body = [@{@"context": context} mutableCopy];
        if (page == 0) body[@"browseId"] = [playlistID hasPrefix:@"VL"] ? playlistID : [@"VL" stringByAppendingString:playlistID];
        else body[@"continuation"] = continuation;
        if (page == 0 && hidden) body[@"params"] = @"wgYCCAA=";
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
            [NSURL URLWithString:@"https://youtubei.googleapis.com/youtubei/v1/browse?prettyPrint=false"]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 20.0;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:agent forHTTPHeaderField:@"User-Agent"];
        [request setValue:@"5" forHTTPHeaderField:@"X-Youtube-Client-Name"];
        [request setValue:version forHTTPHeaderField:@"X-Youtube-Client-Version"];
        if (visitor.length != 0) [request setValue:visitor forHTTPHeaderField:@"X-Goog-Visitor-Id"];
        if (authHeader.length != 0) [request setValue:authHeader forHTTPHeaderField:@"Authorization"];
        if (authHeader.length != 0 && pageID.length != 0) [request setValue:pageID forHTTPHeaderField:@"X-Goog-PageId"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSData *data = nil;
        __block NSInteger status = 0;
        [[session dataTaskWithRequest:request
            completionHandler:^(NSData *result, NSURLResponse *response, __unused NSError *error) {
            data = result;
            if ([response isKindOfClass:NSHTTPURLResponse.class]) status = ((NSHTTPURLResponse *)response).statusCode;
            dispatch_semaphore_signal(done);
        }] resume];
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_SEC)));
        id json = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class] || status >= 400) {
            YTKACEDownloadLog(@"playlist", @"page %lu failed status=%ld bytes=%lu auth=%d", (unsigned long)page,
                              (long)status, (unsigned long)data.length, authHeader.length != 0);
            break;
        }
        id newVisitor = json[@"responseContext"][@"visitorData"];
        if ([newVisitor isKindOfClass:NSString.class] && [newVisitor length] != 0) visitor = newVisitor;
        NSUInteger before = items.count;
        NSMutableArray<NSString *> *tokens = [NSMutableArray array];
        YTKACECollectPlaylistJSON(json, items, seen, tokens, NO, hidden, 0);
        BOOL added = items.count != before;
        if (added) [fallbacks removeAllObjects];
        for (NSString *token in tokens.reverseObjectEnumerator) {
            if (![tried containsObject:token]) [fallbacks insertObject:token atIndex:0];
        }
        continuation = fallbacks.firstObject;
        if (continuation != nil) [fallbacks removeObjectAtIndex:0];
        NSString *alert = nil;
        id alerts = json[@"alerts"];
        if ([alerts isKindOfClass:NSArray.class] && [alerts count] != 0 && [[alerts firstObject] isKindOfClass:NSDictionary.class]) {
            NSDictionary *first = [alerts firstObject];
            NSDictionary *renderer = first[@"alertRenderer"] ?: first[@"alertWithButtonRenderer"];
            if ([renderer isKindOfClass:NSDictionary.class])
                alert = YTKACEPlaylistRunsText(renderer[@"text"]) ?: YTKACEPlaylistRunsText(renderer[@"title"]);
        }
        YTKACEDebugLog(@"playlist", @"page %lu auth=%d status=%ld bytes=%lu added=%lu tokens=%lu alert=%@",
                          (unsigned long)page, authHeader.length != 0, (long)status, (unsigned long)data.length,
                          (unsigned long)(items.count - before), (unsigned long)tokens.count, alert ?: @"-");
        empty = added ? 0 : empty + 1;
        if (continuation.length == 0 || empty >= 2) {
            YTKACEDownloadLog(@"playlist", @"page %lu end items=%lu", (unsigned long)page, (unsigned long)items.count);
            page++;
            complete = YES;
            break;
        }
        [tried addObject:continuation];
    }
    [session finishTasksAndInvalidate];
    if (pagesOut != NULL) *pagesOut = page;
    if (completeOut != NULL) *completeOut = complete;
    return items;
}

// `maxPages` 0 reads up to the cap.
// `partialIsFailure`: a read cut short by a failed page (not by maxPages)
// comes back as nil, so a caller that keeps the result doesn't keep half of it.
static void YTKACEFetchFullPlaylist(NSString *playlistID, BOOL hidden, NSUInteger maxPages, BOOL partialIsFailure,
                                    BOOL (^cancelled)(void),
                                    void (^completion)(NSArray<NSDictionary *> *items, BOOL complete)) {
    if (playlistID.length == 0) {
        completion(nil, NO);
        return;
    }
    NSUInteger limit = maxPages == 0 ? YTKACEPlaylistPageCap : MIN(maxPages, YTKACEPlaylistPageCap);
    BOOL personal = [playlistID isEqualToString:@"WL"] || [playlistID isEqualToString:@"LL"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSUInteger pages = 0;
        BOOL complete = NO;
        NSArray<NSDictionary *> *items = personal ? @[] :
            YTKACEFetchPlaylistPages(playlistID, nil, hidden, limit, cancelled, &pages, &complete);
        if (items.count == 0 && !(cancelled != nil && cancelled())) {
            NSString *header = YTKACEPlaylistAuthHeader();
            YTKACEDebugLog(@"playlist", @"auth personal=%d header=%d player=%d request=%d page=%d", personal,
                              header.length != 0, YTKACELatestPlayerAuthorization != nil,
                              YTKACERequestAuthorization != nil, YTKACEPlayerOnBehalfOfUser().length != 0);
            if (header.length != 0) items = YTKACEFetchPlaylistPages(playlistID, header, hidden, limit, cancelled,
                                                                     &pages, &complete);
            else YTKACEDownloadLog(@"playlist", @"no auth header player=%d request=%d",
                                   YTKACELatestPlayerAuthorization != nil, YTKACERequestAuthorization != nil);
        }
        YTKACEDownloadLog(@"playlist", @"fetched %lu items in %lu pages for %@ hidden=%d complete=%d",
                          (unsigned long)items.count, (unsigned long)pages, playlistID, hidden, complete);
        BOOL cut = !complete && pages < limit;
        NSArray<NSDictionary *> *result = items.count == 0 || (partialIsFailure && cut) ? nil : items;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(result, result != nil && complete);
        });
    });
}

void YTKACEFetchPlaylistEntries(NSString *playlistID, BOOL includeHidden, BOOL (^cancelled)(void),
                                void (^completion)(NSArray<NSDictionary *> *items, BOOL complete)) {
    YTKACEFetchFullPlaylist(playlistID, includeHidden, 0, NO, cancelled, completion);
}

void YTKACEFetchPlaylistEntriesLimited(NSString *playlistID, BOOL includeHidden, NSUInteger maxPages,
                                       BOOL (^cancelled)(void),
                                       void (^completion)(NSArray<NSDictionary *> *items, BOOL complete)) {
    YTKACEFetchFullPlaylist(playlistID, includeHidden, maxPages, YES, cancelled, completion);
}

static void YTKACEShowPlaylistMenu(UIView *source, NSArray<NSDictionary *> *items,
                                   NSString *playlistID, NSArray<NSDictionary *> *full);

static void YTKACEPresentPlaylistMenu(UIView *source) {
    NSArray<NSDictionary *> *loaded = YTKACECurrentPlaylistItems();
    NSString *playlistID = [YTKACECurrentPlaylistID copy];
    YTKACEShowNotice(YTKACELocalized(@"Loading playlist…"));
    __weak UIView *weakSource = source;
    YTKACEFetchFullPlaylist(playlistID, NO, 0, NO, nil, ^(NSArray<NSDictionary *> *full, BOOL complete) {
        YTKACEShowPlaylistMenu(weakSource, full.count >= loaded.count ? full : loaded, playlistID,
                               complete ? full : nil);
    });
}

// `playlistID` (playlists only) adds the hidden videos; `full` is the whole
// playlist as YouTube normally lists it, which they're told apart from.
static void YTKACEShowVideoListMenu(UIView *source, NSArray<NSDictionary *> *items,
                                    NSString *title, NSString *name,
                                    NSString *playlistID, NSArray<NSDictionary *> *full) {
    YTKACEBatchFolder = [title copy];
    // Carried alongside the folder so the download can be written down, and
    // cleared for a list that isn't a playlist (playlistID is then nil).
    YTKACEBatchPlaylistID = [playlistID copy];
    YTKACEBatchTitle = [title copy];
    YTKACEDownloadCoordinator *coordinator =
        YTKACEDownloadCoordinator.sharedCoordinator;
    NSMutableArray *actions = [NSMutableArray array];
    [actions addObject:[coordinator nativeSheetAction:
        [NSString stringWithFormat:YTKACELocalized(@"Download all of %@ (%lu)"),
            name, (unsigned long)items.count]
        icon:@"play" handler:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    YTKACEPresentQualityMenu(source, items, nil);
                });
        }]];
    [actions addObject:[coordinator nativeSheetAction:
        YTKACELocalized(@"Select videos") icon:@"doc.on.doc" handler:^{
            YTKACEPlaylistPickerController *picker =
                [[YTKACEPlaylistPickerController alloc]
                    initWithStyle:UITableViewStylePlain];
            picker.items = items;
            picker.selection = [NSMutableSet set];
            for (NSDictionary *item in items) {
                [picker.selection addObject:item[@"videoId"]];
            }
            picker.onDone = ^(NSSet<NSString *> *selection) {
                if (selection.count == 0) {
                    YTKACEShowNotice(YTKACELocalized(@"No videos selected"));
                    return;
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        YTKACEPresentQualityMenu(source, items, selection);
                    });
            };
            UINavigationController *navigation = [[UINavigationController alloc]
                initWithRootViewController:picker];
            [YTKACEPlaylistTopController() presentViewController:navigation
                                                        animated:YES
                                                      completion:nil];
        }]];
    if (playlistID.length != 0) {
        [actions addObject:[coordinator nativeSheetAction:
            YTKACELocalized(@"Hidden videos") icon:@"eye.slash" handler:^{
                YTKACEPresentPlaylistHiddenVideos(playlistID, full, source);
            }]];
    }
    // Only for a playlist that is already downloaded: there is nothing to
    // compare the newest list against otherwise.
    YTKACESyncedPlaylist *synced = YTKACESyncedPlaylistForID(playlistID);
    if (synced != nil) {
        // The screen the sheet came from, while it is still there: the sheet
        // outlives it when YouTube moves on.
        __weak UIViewController *weakOwner = YTKACEOwningController(source);
        [actions addObject:[coordinator nativeSheetAction:
            YTKACELocalized(@"Check for Updates") icon:@"arrow.triangle.2.circlepath" handler:^{
                UIViewController *owner = weakOwner;
                YTKACEPresentPlaylistUpdate(synced, owner ?: YTKACEPlaylistTopController());
            }]];
    }
    [coordinator presentPlaylistSheetWithTitle:title
        subtitle:[NSString stringWithFormat:YTKACELocalized(@"%lu videos"),
            (unsigned long)items.count]
        sourceView:YTKACESheetAnchorForView(source)
        actions:actions];
}

static void YTKACEShowPlaylistMenu(UIView *source, NSArray<NSDictionary *> *items,
                                   NSString *playlistID, NSArray<NSDictionary *> *full) {
    if (items.count == 0) {
        YTKACEShowNotice(YTKACELocalized(
            @"Scroll the playlist once so YTKACE can read it, then try again."));
        return;
    }
    const BOOL named = YTKACECurrentPlaylistTitle.length != 0;
    YTKACEShowVideoListMenu(source, items,
        named ? YTKACECurrentPlaylistTitle : YTKACELocalized(@"Playlist"),
        named ? YTKACECurrentPlaylistTitle : YTKACELocalized(@"playlist"),
        playlistID, full);
}

void YTKACEPresentVideoListDownloadMenu(NSArray<NSDictionary *> *items,
                                        NSString *title, UIView *source) {
    NSMutableArray<NSDictionary *> *list = [NSMutableArray array];
    for (NSDictionary *item in items) {
        NSString *videoID = item[@"videoId"];
        if (videoID.length == 0) continue;
        if ([item[@"thumbnail"] length] != 0) {
            [list addObject:item];
            continue;
        }
        NSMutableDictionary *copy = [item mutableCopy];
        copy[@"thumbnail"] = [NSString stringWithFormat:
            @"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID];
        [list addObject:copy];
    }
    if (list.count == 0) {
        YTKACEShowNotice(YTKACELocalized(@"No videos selected"));
        return;
    }
    YTKACEShowVideoListMenu(source, list, title, title, nil, nil);
}

@interface YTKACEPlaylistButtonTarget : NSObject
+ (instancetype)shared;
- (void)tapped:(UIButton *)sender;
@end

@implementation YTKACEPlaylistButtonTarget

+ (instancetype)shared {
    static YTKACEPlaylistButtonTarget *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ shared = [self new]; });
    return shared;
}

- (void)tapped:(UIButton *)sender {
    YTKACEPresentPlaylistMenu(sender);
}

@end

static NSData *YTKACEDecodeBlob(NSString *line) {
    NSRange marker = [line rangeOfString:@": \""];
    NSString *escaped = marker.location != NSNotFound
        ? [line substringFromIndex:NSMaxRange(marker)] : line;
    NSUInteger length = escaped.length;
    NSMutableData *bytes = [NSMutableData dataWithCapacity:length];
    NSUInteger index = 0;
    while (index < length) {
        unichar c = [escaped characterAtIndex:index];
        if (c != '\\' || index + 1 >= length) {
            if (c < 128) {
                unsigned char raw = (unsigned char)c;
                [bytes appendBytes:&raw length:1];
            } else {
                NSString *piece = [NSString stringWithCharacters:&c length:1];
                [bytes appendData:[piece dataUsingEncoding:NSUTF8StringEncoding]];
            }
            index++;
            continue;
        }
        unichar next = [escaped characterAtIndex:index + 1];
        unsigned char raw = 0;
        if (next == 'n') { raw = '\n'; index += 2; }
        else if (next == 't') { raw = '\t'; index += 2; }
        else if (next == 'r') { raw = '\r'; index += 2; }
        else if (next == '"') { raw = '"'; index += 2; }
        else if (next == '\\') { raw = '\\'; index += 2; }
        else if (next >= '0' && next <= '7') {
            NSUInteger digits = 0;
            int value = 0;
            while (digits < 3 && index + 1 + digits < length) {
                unichar digit = [escaped characterAtIndex:index + 1 + digits];
                if (digit < '0' || digit > '7') break;
                value = value * 8 + (digit - '0');
                digits++;
            }
            if (digits == 0) { raw = '\\'; index++; }
            else { raw = (unsigned char)(value & 0xFF); index += 1 + digits; }
        } else { raw = '\\'; index++; }
        [bytes appendBytes:&raw length:1];
    }
    return bytes;
}

static BOOL YTKACELooksLikeJunk(NSString *run) {
    static NSArray<NSString *> *phrases;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        phrases = @[@"SharePlay", @"Save to", @"Remove from", @"queue",
                    @"Play on", @"Action menu", @"Learn more", @"http", @"|",
                    @"%3D", @" views", @" ago", @"Delete", @"Download",
                    @"ytimg", @"googlevideo", @".eml"];
    });
    for (NSString *phrase in phrases) {
        if ([run containsString:phrase]) return YES;
    }
    return NO;
}

static NSString *YTKACETitleFromBlob(NSData *blob) {
    const unsigned char *bytes = (const unsigned char *)blob.bytes;
    NSUInteger length = blob.length;
    NSMutableDictionary<NSString *, NSNumber *> *counts =
        [NSMutableDictionary dictionary];
    for (NSUInteger index = 0; index + 1 < length; index++) {
        NSUInteger runLength = bytes[index];
        if (runLength < 6 || runLength > 120) continue;
        if (index + 1 + runLength > length) continue;
        NSString *run = [[NSString alloc]
            initWithBytes:bytes + index + 1
                   length:runLength
                 encoding:NSUTF8StringEncoding];
        if (run == nil) continue;
        if ([run rangeOfString:@" "].location == NSNotFound) continue;
        if ([run rangeOfString:@"_"].location != NSNotFound) continue;
        if (![run isEqualToString:[run stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet]]) {
            continue;
        }
        BOOL control = NO;
        for (NSUInteger i = 0; i < run.length; i++) {
            if ([run characterAtIndex:i] < 32) { control = YES; break; }
        }
        if (control || YTKACELooksLikeJunk(run)) continue;
        counts[run] = @(counts[run].integerValue + 1);
    }
    NSString *best = nil;
    for (NSString *run in counts) {
        if (counts[run].integerValue < 2) continue;
        if (run.length > best.length) best = run;
    }
    return best;
}

static NSArray<NSDictionary *> *YTKACEExtractPlaylistItems(id model) {
    if (model == nil) return @[];
    NSString *dump = nil;
    @try {
        dump = [model description];
    } @catch (__unused NSException *exception) {
        return @[];
    }
    if (dump.length == 0) return @[];
    static NSRegularExpression *expression;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        expression = [NSRegularExpression
            regularExpressionWithPattern:@"\\\\n\\\\013([A-Za-z0-9_-]{11})"
                                 options:0
                                   error:NULL];
    });
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *line in [dump componentsSeparatedByString:@"\n"]) {
        NSArray<NSTextCheckingResult *> *matches = [expression
            matchesInString:line options:0 range:NSMakeRange(0, line.length)];
        if (matches.count == 0) continue;
        NSString *videoID = nil;
        for (NSTextCheckingResult *candidate in matches) {
            NSString *identifier =
                [line substringWithRange:[candidate rangeAtIndex:1]];
            if ([line containsString:[NSString stringWithFormat:
                    @"i.ytimg.com/vi/%@", identifier]]) {
                videoID = identifier;
                break;
            }
        }
        if (videoID == nil || [seen containsObject:videoID]) continue;
        [seen addObject:videoID];
        NSString *title = YTKACETitleFromBlob(YTKACEDecodeBlob(line));
        [items addObject:@{
            @"videoId": videoID,
            @"title": title.length != 0 ? title : videoID,
            @"thumbnail": [NSString stringWithFormat:
                @"https://i.ytimg.com/vi/%@/hqdefault.jpg", videoID]
        }];
    }
    static NSRegularExpression *titleExpression;
    static dispatch_once_t titleToken;
    dispatch_once(&titleToken, ^{
        titleExpression = [NSRegularExpression
            regularExpressionWithPattern:@"page_title:\\s*\"([^\"]{1,120})\""
                                 options:0
                                   error:NULL];
    });
    NSTextCheckingResult *titleMatch = [titleExpression
        firstMatchInString:dump options:0 range:NSMakeRange(0, dump.length)];
    if (titleMatch != nil) {
        YTKACECurrentPlaylistTitle =
            [dump substringWithRange:[titleMatch rangeAtIndex:1]];
    }
    return items;
}

static NSArray<NSDictionary *> *YTKACECurrentPlaylistItems(void) {
    NSString *playlistID = YTKACECurrentPlaylistID;
    UIViewController *browse = YTKACEPlaylistBrowseController;
    NSArray<NSDictionary *> *found = nil;
    for (NSString *name in @[@"response", @"model", @"browseResponse"]) {
        id model = YTKACEPlaylistValue(browse, name);
        NSArray<NSDictionary *> *items = YTKACEExtractPlaylistItems(model);
        if (items.count != 0) { found = items; break; }
    }
    if (playlistID.length == 0) return found ?: @[];
    NSMutableArray<NSDictionary *> *cached = YTKACEPlaylistItems[playlistID];
    if (cached == nil) {
        cached = [NSMutableArray array];
        YTKACEPlaylistItems[playlistID] = cached;
        YTKACEPlaylistSeen[playlistID] = [NSMutableSet set];
    }
    NSMutableSet<NSString *> *seen = YTKACEPlaylistSeen[playlistID];
    for (NSDictionary *item in found) {
        NSString *videoID = item[@"videoId"];
        if ([seen containsObject:videoID]) continue;
        [seen addObject:videoID];
        [cached addObject:item];
    }
    return [cached copy];
}

static IMP OriginalBrowseAppear;

static void YTKACERefreshHeaderBars(UIView *root);

static IMP OriginalBrowseDisappear;

static void YTKACEBrowseDisappear(UIViewController *receiver, SEL selector,
                                  BOOL animated) {
    if (OriginalBrowseDisappear != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalBrowseDisappear)(receiver, selector,
                                                            animated);
    }
    YTKACEPlaylistHiddenSectionDisappear(receiver);
    if (YTKACEPlaylistBrowseController != nil &&
        YTKACEPlaylistBrowseController != receiver) {
        return;
    }
    YTKACECurrentPlaylistID = nil;
    YTKACEPlaylistBrowseController = nil;
    YTKACERefreshHeaderBars(receiver.view.window ?: receiver.view);
}

static void YTKACEBrowseAppear(UIViewController *receiver, SEL selector,
                               BOOL animated) {
    if (OriginalBrowseAppear != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalBrowseAppear)(receiver, selector,
                                                        animated);
    }
    id value = YTKACEPlaylistValue(receiver, @"browseIdentifier");
    NSString *browseID = [value isKindOfClass:NSString.class] ? value : nil;
    YTKACEPlaylistHiddenSectionAppear(receiver,
        [browseID hasPrefix:@"VL"] ? [browseID substringFromIndex:2] : nil);
    if (browseID.length == 0) return;
    if ([browseID hasPrefix:@"VL"]) {
        YTKACECurrentPlaylistID = [browseID substringFromIndex:2];
        YTKACEPlaylistBrowseController = receiver;
    } else {
        YTKACECurrentPlaylistID = nil;
        YTKACEPlaylistBrowseController = nil;
    }
    YTKACERefreshHeaderBars(receiver.view.window ?: receiver.view);
}

static IMP OriginalSetRightBarButtonItems;

static UIBarButtonItem *YTKACEPlaylistBarItem(void) {
    static UIBarButtonItem *item;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tag = YTKACEPlaylistButtonTag;
        button.accessibilityIdentifier = @"YTKACE Playlist Download";
        button.accessibilityLabel = YTKACELocalized(@"Download playlist");
        button.tintColor = UIColor.whiteColor;
        button.frame = CGRectMake(0.0, 0.0, 32.0, 32.0);
        [button setImage:YTKACEDownloadGlyphImage() forState:UIControlStateNormal];
        [button addTarget:YTKACEPlaylistButtonTarget.shared
                   action:@selector(tapped:)
         forControlEvents:UIControlEventTouchUpInside];
        item = [[UIBarButtonItem alloc] initWithCustomView:button];
    });
    return item;
}

static void YTKACESetRightBarButtonItems(UIView *receiver, SEL selector,
                                         NSArray *items) {
    NSArray *result = items;
    if (YTKACEPlaylistDownloadEnabled() && YTKACECurrentPlaylistID.length != 0) {
        UIBarButtonItem *ours = YTKACEPlaylistBarItem();
        if (![items containsObject:ours]) {
            NSMutableArray *merged = items != nil
                ? [items mutableCopy] : [NSMutableArray array];
            [merged insertObject:ours atIndex:0];
            result = merged;
        }
    }
    if (OriginalSetRightBarButtonItems != NULL) {
        ((void (*)(id, SEL, id))OriginalSetRightBarButtonItems)(
            receiver, selector, result);
    }
}

static void YTKACERefreshHeaderBars(UIView *root) {
    if (root == nil) return;
    if ([NSStringFromClass(root.class) isEqualToString:@"YTHeaderView"]) {
        SEL getter = NSSelectorFromString(@"rightBarButtonItems");
        SEL setter = NSSelectorFromString(@"setRightBarButtonItems:");
        if ([root respondsToSelector:getter] &&
            [root respondsToSelector:setter]) {
            id current = ((id (*)(id, SEL))objc_msgSend)(root, getter);
            ((void (*)(id, SEL, id))objc_msgSend)(root, setter, current);
        }
        return;
    }
    for (UIView *child in root.subviews) {
        YTKACERefreshHeaderBars(child);
    }
}

void YTKACEInstallPlaylistDownloaderHooks(void) {
    if (YTKACEPlaylistItems == nil) {
        YTKACEPlaylistItems = [NSMutableDictionary dictionary];
        YTKACEPlaylistSeen = [NSMutableDictionary dictionary];
        YTKACEPlaylistThumbnails = [NSMutableDictionary dictionary];
    }
    BOOL contents = YTKACEInstallInstanceHook(@"YTIPlaylistVideoListRenderer",
                                              @"contentsArray",
                                              (IMP)YTKACEPlaylistContents,
                                              &OriginalPlaylistContents);
    BOOL header = YTKACEInstallInstanceHook(@"YTPageHeaderViewController",
                                            @"loadWithModel:",
                                            (IMP)YTKACEPlaylistHeaderModel,
                                            &OriginalPlaylistHeaderModel);
    BOOL layout = YTKACEInstallInstanceHook(@"YTHeaderView",
                                            @"setRightBarButtonItems:",
                                            (IMP)YTKACESetRightBarButtonItems,
                                            &OriginalSetRightBarButtonItems);
    YTKACEDownloadLog(@"playlist",
        @"hooks contents=%d header=%d layout=%d", contents, header, layout);
    YTKACEInstallInstanceHook(@"SSOAuthorizationImpl", @"authorizeRequest:completionHandler:",
                              (IMP)YTKACEAuthorizeCompletion, &OriginalAuthorizeCompletion);
    YTKACEInstallInstanceHook(@"SSOAuthorizationImpl", @"authorizeRequest:callback:",
                              (IMP)YTKACEAuthorizeCallback, &OriginalAuthorizeCallback);
    YTKACEInstallInstanceHook(@"YTBrowseViewController", @"viewDidAppear:",
                              (IMP)YTKACEBrowseAppear, &OriginalBrowseAppear);
    YTKACEInstallInstanceHook(@"YTBrowseViewController", @"viewWillDisappear:",
                              (IMP)YTKACEBrowseDisappear,
                              &OriginalBrowseDisappear);
    YTKACEInstallPlaylistHiddenSection();
    // The once-a-day look for additions rides on YouTube coming to the front,
    // like the resume offer does.
    YTKACEInstallPlaylistSync();
}

#import "PlaylistSync.h"

#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Notice.h"
#import "DownloadLog.h"
#import "DownloadSponsor.h"
#import "PlaylistHiddenVideos.h"
#import "PlaylistSyncQueue.h"
#import "SABRDownloader.h"

// Where the playlists that were downloaded are written down. Deliberately
// not under "YTKACE.Preference.": restoring a backup drops every preference
// key the backup doesn't hold, and Application Support/Cache goes with "clear
// cache", while a record has to outlive both to still describe what is on
// disk. A backup of the library carries the records by themselves (below).
NSString *const YTKACESyncedPlaylistsKey = @"YTKACE.Playlists.Synced";
// When the playlists were last gone through, so this happens once a day.
static NSString *const YTKACESyncCheckedKey = @"YTKACE.Playlists.CheckedAt";
// The switch for the once-a-day check itself (Settings, under Downloads).
static NSString *const YTKACESyncCheckKey =
    @"YTKACE.Preference.Downloads.PlaylistSyncCheck";
// Marks a record whose videoIDs are what was saved. Versions before it wrote
// down all that was asked for, whether it came or not.
static NSString *const YTKACESyncSavedOnly = @"savedOnly";

static NSTimeInterval const YTKACESyncInterval = 24 * 60 * 60;
// When none of them could be read (no connection), or YouTube was closed
// halfway, it's tried again this much later.
static NSTimeInterval const YTKACESyncRetry = 60 * 60;
// One looked at since, by hand or in a round that was cut short, isn't read
// over again.
static NSTimeInterval const YTKACESyncRecent = 12 * 60 * 60;
// YouTube has just come to the front: the offer to resume interrupted
// downloads lands four seconds in and waits up to two minutes for the
// player's request, and the authorization a playlist read needs is picked up
// from YouTube's own requests. The check starts well after all of that, so a
// private playlist doesn't come back empty.
static NSTimeInterval const YTKACESyncDelay = 45.0;
// One playlist at a time, with a pause between: each read is a string of
// requests to YouTube.
static NSTimeInterval const YTKACESyncGap = 4.0;
// How long a record is left alone before a missing folder counts against it;
// a long playlist takes a while to put its first file on disk.
static NSTimeInterval const YTKACESyncGrace = 60 * 60;
// One that nothing was saved of yet never had a folder to lose. Its download may
// have been cut off, or be waiting for the person to say whether to go on.
static NSTimeInterval const YTKACESyncUnsavedGrace = 7 * 24 * 60 * 60;

NSNotificationName const YTKACESyncedPlaylistsDidChangeNotification =
    @"YTKACESyncedPlaylistsDidChangeNotification";

@implementation YTKACESyncedPlaylist
@end

static NSString *YTKACESyncString(id value) {
    return [value isKindOfClass:NSString.class] && [value length] != 0 ? value : nil;
}

static BOOL YTKACESyncFlag(id value) {
    return [value isKindOfClass:NSNumber.class] && [value boolValue];
}

// The check is meant to happen by itself, so a switch nothing has written
// yet counts as on rather than off.
static BOOL YTKACESyncCheckEnabled(void) {
    id value = YTKACEPreferenceObject(YTKACESyncCheckKey);
    return ![value isKindOfClass:NSNumber.class] || [value boolValue];
}

static NSDate *YTKACESyncDate(id value) {
    return [value isKindOfClass:NSDate.class] ? value : nil;
}

static NSArray<NSString *> *YTKACESyncIDList(id value) {
    if (![value isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (id item in (NSArray *)value) {
        NSString *videoID = YTKACESyncString(item);
        if (videoID != nil) [ids addObject:videoID];
    }
    return ids;
}

// The same playlist can be held as both video and audio, in two folders, so
// one playlist ID isn't enough to name a record by.
static NSString *YTKACESyncRecordKey(NSString *playlistID, NSString *category) {
    return [NSString stringWithFormat:@"%@|%@", playlistID,
        category.length != 0 ? category : @"Video"];
}

static NSDictionary<NSString *, NSDictionary *> *YTKACESyncRecords(void) {
    id stored = YTKACEPreferenceObject(YTKACESyncedPlaylistsKey);
    return [stored isKindOfClass:NSDictionary.class] ? stored : @{};
}

static void YTKACEWriteSyncRecords(NSDictionary<NSString *, NSDictionary *> *records) {
    YTKACESetPreferenceObject(YTKACESyncedPlaylistsKey, records.count != 0 ? records : nil);
    // Later rather than now: whoever is listening reads the records, and
    // reading them can write them again.
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:YTKACESyncedPlaylistsDidChangeNotification object:nil];
    });
}

// Downloads/<Video|Audio|Shorts>/<folder>, the path the download itself
// builds a playlist's files into.
static NSURL *YTKACEPlaylistFolderURL(NSString *category, NSString *folder) {
    if (folder.length == 0) return nil;
    NSString *kind = category.length != 0 ? category : @"Video";
    NSURL *downloads = [YTKACEApplicationSupportDirectory()
        URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    return [[downloads URLByAppendingPathComponent:kind isDirectory:YES]
        URLByAppendingPathComponent:folder isDirectory:YES];
}

static BOOL YTKACEPlaylistFolderExists(NSURL *folder) {
    if (folder == nil) return NO;
    BOOL directory = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:folder.path
                                             isDirectory:&directory] && directory;
}

// A name read back from the disk can hold its voiced marks apart from their
// letters ("プ" as two characters); the one written down holds them as one.
static BOOL YTKACESameFolderName(NSString *left, NSString *right) {
    return left != nil && right != nil &&
        [left.precomposedStringWithCanonicalMapping
            isEqualToString:right.precomposedStringWithCanonicalMapping];
}

// The videos and songs in a playlist's folder, without the artwork and
// captions kept beside them.
static NSArray<NSURL *> *YTKACEFolderMediaFiles(NSURL *folder) {
    if (folder == nil) return @[];
    NSSet<NSString *> *extensions = [NSSet setWithArray:@[
        @"mp4", @"m4v", @"mov", @"m4a", @"mp3", @"aac", @"webm"
    ]];
    NSArray<NSURL *> *items = [NSFileManager.defaultManager
        contentsOfDirectoryAtURL:folder includingPropertiesForKeys:nil
                         options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (NSURL *item in items ?: @[]) {
        if ([extensions containsObject:item.pathExtension.lowercaseString]) [files addObject:item];
    }
    return files;
}

// The video IDs of the files in a playlist's folder, read from the attribute
// every download writes (DownloadSponsor). A file without one is simply left
// out: it means the ID isn't known, never that the video isn't held, so the
// record is read alongside this.
static NSSet<NSString *> *YTKACEFolderVideoIDs(NSURL *folder) {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    for (NSURL *item in YTKACEFolderMediaFiles(folder)) {
        NSString *videoID = YTKACEStoredVideoID(item);
        if (videoID.length != 0) [ids addObject:videoID];
    }
    return ids;
}

// The numbers its files begin with ("007 Title.mp4").
static NSIndexSet *YTKACEFolderNumbers(NSURL *folder) {
    NSMutableIndexSet *numbers = [NSMutableIndexSet indexSet];
    for (NSURL *item in YTKACEFolderMediaFiles(folder)) {
        NSString *name = item.lastPathComponent;
        const NSRange space = [name rangeOfString:@" "];
        if (space.location == NSNotFound || space.location < 3) continue;
        NSString *digits = [name substringToIndex:space.location];
        NSCharacterSet *others = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
        if ([digits rangeOfCharacterFromSet:others].location != NSNotFound) continue;
        const NSInteger number = digits.integerValue;
        if (number > 0 && number < NSNotFound - 1) [numbers addIndex:(NSUInteger)number];
    }
    return numbers;
}

static YTKACESyncedPlaylist *YTKACESyncPlaylistFromRecord(id value) {
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *record = value;
    NSString *playlistID = YTKACESyncString(record[@"playlistID"]);
    NSString *folder = YTKACESyncString(record[@"folder"]);
    if (playlistID == nil || folder == nil) return nil;
    YTKACESyncedPlaylist *playlist = [YTKACESyncedPlaylist new];
    playlist.playlistID = playlistID;
    playlist.category = YTKACESyncString(record[@"category"]) ?: @"Video";
    playlist.folder = folder;
    // The title changes; the folder it was downloaded into doesn't.
    playlist.title = YTKACESyncString(record[@"title"]) ?: folder;
    playlist.videoIDs = YTKACESyncIDList(record[@"videoIDs"]);
    playlist.skippedIDs = YTKACESyncIDList(record[@"skippedIDs"]);
    playlist.quality = YTKACESyncString(record[@"quality"]);
    playlist.audioOnly = YTKACESyncFlag(record[@"audioOnly"]);
    playlist.orderBase = YTKACESyncDate(record[@"orderBase"]);
    playlist.checkedAt = YTKACESyncDate(record[@"checkedAt"]);
    NSArray<NSString *> *pending = YTKACESyncIDList(record[@"pendingIDs"]);
    playlist.pendingIDs = pending.count != 0 ? pending : nil;
    // One that was saved or turned down since has nothing left to tell.
    NSMutableArray<NSString *> *untold = [YTKACESyncIDList(record[@"untoldIDs"]) mutableCopy];
    if (untold.count != 0) {
        [untold filterUsingPredicate:[NSPredicate predicateWithFormat:@"SELF IN %@",
                                      [NSSet setWithArray:pending]]];
    }
    playlist.untoldIDs = untold;
    return playlist;
}

// What a playlist is ordered by: when it was downloaded, or when it was last
// looked at for a record written without an order base.
static NSDate *YTKACESyncPlaylistDate(YTKACESyncedPlaylist *playlist) {
    return playlist.orderBase ?: (playlist.checkedAt ?: NSDate.distantPast);
}

static BOOL YTKACESyncNothingSaved(YTKACESyncedPlaylist *playlist) {
    return playlist.videoIDs.count == 0 && playlist.pendingIDs.count != 0;
}

// A record is written down when the download starts, but the folder only
// appears once the first file is moved into it, so a young record without
// one is waiting rather than lost.
static BOOL YTKACESyncRecordIsFresh(YTKACESyncedPlaylist *playlist) {
    NSDate *base = playlist.orderBase;
    if (base == nil) return NO;
    NSTimeInterval age = [NSDate.date timeIntervalSinceDate:base];
    return age < (YTKACESyncNothingSaved(playlist) ? YTKACESyncUnsavedGrace : YTKACESyncGrace);
}

YTKACESyncedPlaylist *YTKACECurrentSyncedPlaylist(NSString *playlistID, NSString *category) {
    if (playlistID.length == 0) return nil;
    return YTKACESyncPlaylistFromRecord(YTKACESyncRecords()[YTKACESyncRecordKey(playlistID, category)]);
}

// Writes back only what a check has to say and leaves the rest of the record
// alone: a check ends long after the record was read, and a download may have
// added to it in the meantime. `untoldIDs` are the `pendingIDs` nobody was told
// of. `heldIDs` are videos found in the folder; once written down, one deleted
// later isn't offered again.
static void YTKACEUpdateSyncRecord(YTKACESyncedPlaylist *playlist,
                                   NSArray<NSString *> *pendingIDs,
                                   NSArray<NSString *> *untoldIDs,
                                   NSSet<NSString *> *heldIDs,
                                   NSDate *checkedAt) {
    if (playlist.playlistID.length == 0) return;
    NSString *key = YTKACESyncRecordKey(playlist.playlistID, playlist.category);
    NSMutableDictionary<NSString *, NSDictionary *> *records = [YTKACESyncRecords() mutableCopy];
    id stored = records[key];
    // The record was forgotten while the check ran (the folder was deleted):
    // nothing to write it back into.
    if (![stored isKindOfClass:NSDictionary.class]) return;
    NSMutableDictionary *record = [(NSDictionary *)stored mutableCopy];
    if (pendingIDs.count != 0) {
        record[@"pendingIDs"] = pendingIDs;
    } else {
        [record removeObjectForKey:@"pendingIDs"];
    }
    if (untoldIDs.count != 0) {
        record[@"untoldIDs"] = untoldIDs;
    } else {
        [record removeObjectForKey:@"untoldIDs"];
    }
    NSMutableSet<NSString *> *unknown = [NSMutableSet setWithSet:heldIDs ?: [NSSet set]];
    NSArray<NSString *> *saved = YTKACESyncIDList(record[@"videoIDs"]);
    [unknown minusSet:[NSSet setWithArray:saved]];
    if (unknown.count != 0) {
        record[@"videoIDs"] = [saved arrayByAddingObjectsFromArray:unknown.allObjects];
    }
    if (checkedAt != nil) record[@"checkedAt"] = checkedAt;
    records[key] = record;
    YTKACEWriteSyncRecords(records);
    playlist.pendingIDs = pendingIDs.count != 0 ? pendingIDs : nil;
    playlist.untoldIDs = untoldIDs ?: @[];
    if (checkedAt != nil) playlist.checkedAt = checkedAt;
}

NSArray<YTKACESyncedPlaylist *> *YTKACESyncedPlaylists(void) {
    NSDictionary<NSString *, NSDictionary *> *records = YTKACESyncRecords();
    NSMutableArray<YTKACESyncedPlaylist *> *playlists = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSDictionary *> *kept =
        [NSMutableDictionary dictionaryWithCapacity:records.count];
    for (NSString *key in records) {
        YTKACESyncedPlaylist *playlist = YTKACESyncPlaylistFromRecord(records[key]);
        if (playlist == nil) continue;
        // No folder: it was deleted or renamed in the library, so the record
        // has nothing left to keep up to date and goes with it. Not while a
        // playlist is being downloaded, and not for a record of one that has
        // only just started, whose folder isn't there yet.
        if (!YTKACEPlaylistFolderExists(YTKACEPlaylistFolderURL(playlist.category,
                                                                playlist.folder)) &&
            !YTKACESyncRecordIsFresh(playlist) && !YTKACEPlaylistDownloadIsRunning()) {
            continue;
        }
        kept[key] = records[key];
        [playlists addObject:playlist];
    }
    if (kept.count != records.count) {
        YTKACEDownloadLog(@"sync", @"dropped %lu records with no folder left",
                          (unsigned long)(records.count - kept.count));
        YTKACEWriteSyncRecords(kept);
    }
    [playlists sortUsingComparator:^NSComparisonResult(YTKACESyncedPlaylist *left,
                                                       YTKACESyncedPlaylist *right) {
        return [YTKACESyncPlaylistDate(right) compare:YTKACESyncPlaylistDate(left)];
    }];
    return playlists;
}

// The list with whatever of `more` isn't in it yet after it.
static NSArray<NSString *> *YTKACESyncUnion(NSArray<NSString *> *list, NSArray<NSString *> *more) {
    NSMutableOrderedSet<NSString *> *all = [NSMutableOrderedSet orderedSetWithArray:list];
    [all addObjectsFromArray:more];
    return [NSArray arrayWithArray:all.array];
}

NSDictionary *YTKACESyncedPlaylistsForBackup(void) {
    NSMutableDictionary<NSString *, NSDictionary *> *records = [NSMutableDictionary dictionary];
    [YTKACESyncRecords() enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value,
                                                             __unused BOOL *stop) {
        YTKACESyncedPlaylist *playlist = YTKACESyncPlaylistFromRecord(value);
        if (playlist == nil) return;
        // Which video a file is isn't kept in the backup's files, so all that
        // the folder holds is named here.
        NSSet<NSString *> *held = YTKACEFolderVideoIDs(
            YTKACEPlaylistFolderURL(playlist.category, playlist.folder));
        NSMutableDictionary *record = [(NSDictionary *)value mutableCopy];
        record[@"videoIDs"] = YTKACESyncUnion(playlist.videoIDs, held.allObjects);
        records[key] = record;
    }];
    return records;
}

void YTKACERestoreSyncedPlaylists(id backup) {
    if (![backup isKindOfClass:NSDictionary.class]) return;
    NSMutableDictionary<NSString *, NSDictionary *> *records = [YTKACESyncRecords() mutableCopy];
    __block NSUInteger added = 0;
    __block NSUInteger joined = 0;
    [(NSDictionary *)backup enumerateKeysAndObjectsUsingBlock:^(__unused id name, id value,
                                                                __unused BOOL *stop) {
        YTKACESyncedPlaylist *restored = YTKACESyncPlaylistFromRecord(value);
        if (restored == nil || !YTKACEPlaylistFolderExists(
                YTKACEPlaylistFolderURL(restored.category, restored.folder))) return;
        NSString *key = YTKACESyncRecordKey(restored.playlistID, restored.category);
        YTKACESyncedPlaylist *current = YTKACESyncPlaylistFromRecord(records[key]);
        if (current == nil) {
            records[key] = value;
            added += 1;
            return;
        }
        // Downloaded again since, into another folder: that one is what a
        // check is for now.
        if (!YTKACESameFolderName(current.folder, restored.folder)) return;
        NSArray<NSString *> *videoIDs = YTKACESyncUnion(current.videoIDs, restored.videoIDs);
        NSMutableArray<NSString *> *skipped =
            [YTKACESyncUnion(current.skippedIDs ?: @[], restored.skippedIDs ?: @[]) mutableCopy];
        NSMutableArray<NSString *> *pending = [current.pendingIDs ?: @[] mutableCopy];
        [skipped removeObjectsInArray:videoIDs];
        [pending removeObjectsInArray:videoIDs];
        // Turned down when the backup was made, and picked since.
        [skipped removeObjectsInArray:pending];
        NSMutableDictionary *record = [records[key] mutableCopy];
        record[@"videoIDs"] = videoIDs;
        record[@"skippedIDs"] = skipped;
        record[@"pendingIDs"] = pending;
        records[key] = record;
        joined += 1;
    }];
    if (added + joined == 0) return;
    YTKACEWriteSyncRecords(records);
    YTKACEDownloadLog(@"sync", @"restored records: %lu added, %lu joined",
                      (unsigned long)added, (unsigned long)joined);
}

YTKACESyncedPlaylist *YTKACESyncedPlaylistForFolder(NSString *folder, NSString *category) {
    if (folder.length == 0) return nil;
    for (YTKACESyncedPlaylist *playlist in YTKACESyncedPlaylists()) {
        if (!YTKACESameFolderName(playlist.folder, folder)) continue;
        // An empty category asks for the folder by name alone.
        if (category.length != 0 && ![playlist.category isEqualToString:category]) continue;
        return playlist;
    }
    return nil;
}

NSArray<YTKACESyncedPlaylist *> *YTKACESyncedPlaylistsWithID(NSString *playlistID, NSString *title,
                                                             NSArray<NSString *> *folders,
                                                             NSArray<NSString *> *videoIDs) {
    NSMutableArray<YTKACESyncedPlaylist *> *found = [NSMutableArray array];
    if (playlistID.length == 0) return found;
    // Also drops the records with no folder left.
    NSArray<YTKACESyncedPlaylist *> *playlists = YTKACESyncedPlaylists();
    NSSet<NSString *> *listed = [NSSet setWithArray:videoIDs];
    for (NSString *category in @[@"Video", @"Audio"]) {
        YTKACESyncedPlaylist *held = nil;
        for (YTKACESyncedPlaylist *playlist in playlists) {
            if ([playlist.playlistID isEqualToString:playlistID] &&
                [playlist.category isEqualToString:category]) held = playlist;
        }
        for (NSString *folder in held == nil ? folders : @[]) {
            NSURL *directory = YTKACEPlaylistFolderURL(category, folder);
            if (!YTKACEPlaylistFolderExists(directory) ||
                YTKACESyncedPlaylistForFolder(folder, category) != nil) continue;
            // The name alone doesn't say whose folder it is; its files do.
            NSSet<NSString *> *saved = YTKACEFolderVideoIDs(directory);
            if (![saved intersectsSet:listed]) continue;
            NSDate *created = nil;
            [directory getResourceValue:&created forKey:NSURLCreationDateKey error:nil];
            held = [YTKACESyncedPlaylist new];
            held.playlistID = playlistID;
            held.category = category;
            held.folder = folder;
            held.title = title.length != 0 ? title : folder;
            held.videoIDs = saved.allObjects;
            held.audioOnly = [category isEqualToString:@"Audio"];
            held.orderBase = created ?: NSDate.date;
            break;
        }
        if (held != nil) [found addObject:held];
    }
    return found;
}

void YTKACEKeepSyncedPlaylist(YTKACESyncedPlaylist *playlist) {
    if (playlist.playlistID.length == 0 || playlist.folder.length == 0) return;
    NSString *key = YTKACESyncRecordKey(playlist.playlistID, playlist.category);
    NSMutableDictionary<NSString *, NSDictionary *> *records = [YTKACESyncRecords() mutableCopy];
    if (records[key] != nil) return;
    records[key] = @{
        @"playlistID": playlist.playlistID,
        @"category": playlist.category,
        @"folder": playlist.folder,
        @"title": playlist.title,
        @"videoIDs": playlist.videoIDs,
        YTKACESyncSavedOnly: @YES,
        @"audioOnly": @(playlist.audioOnly),
        @"orderBase": playlist.orderBase ?: NSDate.date
    };
    YTKACEWriteSyncRecords(records);
    YTKACEDownloadLog(@"sync", @"took up %@ in %@ held=%lu", key, playlist.folder,
                      (unsigned long)playlist.videoIDs.count);
}

NSString *YTKACEPlaylistFolder(NSString *playlistID, NSString *category, NSString *folder) {
    if (folder.length == 0 || playlistID.length == 0) return folder;
    NSArray<YTKACESyncedPlaylist *> *playlists = YTKACESyncedPlaylists();
    for (YTKACESyncedPlaylist *playlist in playlists) {
        if ([playlist.playlistID isEqualToString:playlistID] &&
            [playlist.category isEqualToString:category]) return playlist.folder;
    }
    // Room for the number: a file name is cut at 120 characters.
    NSString *base = folder.length > 110 ? [folder substringToIndex:110] : folder;
    NSString *name = folder;
    for (NSUInteger number = 2; number < 100; number++) {
        BOOL taken = NO;
        for (YTKACESyncedPlaylist *playlist in playlists) {
            if ([playlist.category isEqualToString:category] &&
                YTKACESameFolderName(playlist.folder, name)) taken = YES;
        }
        if (!taken) break;
        name = [NSString stringWithFormat:@"%@ %lu", base, (unsigned long)number];
    }
    return name;
}

NSSet<NSString *> *YTKACEPlaylistFolderVideoIDs(NSString *folder, NSString *category,
                                                NSArray<NSDictionary *> *listing,
                                                NSArray<NSString *> *recorded) {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    // The files that don't say which video they are, by name.
    NSCountedSet<NSString *> *unnamed = [NSCountedSet set];
    for (NSURL *item in YTKACEFolderMediaFiles(YTKACEPlaylistFolderURL(category, folder))) {
        NSString *videoID = YTKACEStoredVideoID(item);
        if (videoID.length != 0) {
            [ids addObject:videoID];
            continue;
        }
        NSString *name = item.lastPathComponent.stringByDeletingPathExtension
            .precomposedStringWithCanonicalMapping;
        const NSRange number = [name rangeOfString:@"^[0-9]{3,} " options:NSRegularExpressionSearch];
        [unnamed addObject:number.location == NSNotFound ? name
            : [name substringFromIndex:NSMaxRange(number)]];
    }
    if (unnamed.count == 0) return ids;
    // Those written down as saved go first: one added since may have the title of
    // one of them, and the file is that one's.
    NSSet<NSString *> *known = [NSSet setWithArray:recorded ?: @[]];
    for (NSUInteger round = 0; round < 2; round++) {
        for (NSDictionary *item in listing) {
            NSString *videoID = YTKACESyncString(item[@"videoId"]);
            NSString *title = YTKACESyncString(item[@"title"]).precomposedStringWithCanonicalMapping;
            if (videoID == nil || title == nil || [ids containsObject:videoID] ||
                [known containsObject:videoID] != (round == 0) ||
                [unnamed countForObject:title] == 0) continue;
            // One file stands for one video.
            [unnamed removeObject:title];
            [ids addObject:videoID];
        }
    }
    if (unnamed.count != 0 && recorded != nil) [ids addObjectsFromArray:recorded];
    return ids;
}

NSArray<NSDictionary *> *YTKACENumberPlaylistItems(NSArray<NSDictionary *> *items, NSString *folder,
                                                   NSString *category) {
    NSMutableIndexSet *taken =
        [YTKACEFolderNumbers(YTKACEPlaylistFolderURL(category, folder)) mutableCopy];
    NSMutableArray<NSDictionary *> *numbered = [NSMutableArray arrayWithCapacity:items.count];
    for (NSDictionary *item in items) {
        if (![item isKindOfClass:NSDictionary.class] ||
            YTKACESyncString(item[@"videoId"]) == nil) continue;
        id place = item[@"position"];
        NSUInteger number = [place isKindOfClass:NSNumber.class] ? [place unsignedIntegerValue] : 0;
        if (number == 0 || [taken containsIndex:number]) {
            number = taken.count != 0 ? taken.lastIndex + 1 : 1;
        }
        [taken addIndex:number];
        NSMutableDictionary *entry = [item mutableCopy];
        entry[@"position"] = @(number);
        [numbered addObject:entry];
    }
    return numbered;
}

void YTKACERememberSyncedPlaylist(NSString *playlistID, NSString *title, NSString *category,
                                  NSString *folder, NSArray<NSString *> *videoIDs,
                                  NSSet<NSString *> *heldIDs, NSArray<NSString *> *skippedIDs,
                                  NSString *quality, BOOL audioOnly, NSDate *orderBase) {
    if (playlistID.length == 0 || folder.length == 0) return;
    NSString *kind = category.length != 0 ? category : (audioOnly ? @"Audio" : @"Video");
    NSString *key = YTKACESyncRecordKey(playlistID, kind);
    NSMutableDictionary<NSString *, NSDictionary *> *records = [YTKACESyncRecords() mutableCopy];
    id value = records[key];
    NSDictionary *stored = [value isKindOfClass:NSDictionary.class] ? value : nil;
    NSString *storedFolder = YTKACESyncString(stored[@"folder"]);
    // A record is added to when the download starting now goes into the very
    // folder it already describes and that folder's files are still there:
    // its video IDs then name files that were saved there. A download into
    // another folder (the playlist was renamed since) or one whose folder is
    // gone starts the record over, because nothing of the old one is left to
    // compare a playlist against.
    BOOL continues = YTKACESameFolderName(storedFolder, folder) &&
        YTKACEPlaylistFolderExists(YTKACEPlaylistFolderURL(kind, folder));
    NSArray<NSString *> *previousIDs = continues && YTKACESyncFlag(stored[YTKACESyncSavedOnly])
        ? YTKACESyncIDList(stored[@"videoIDs"]) : @[];
    NSArray<NSString *> *previousSkipped = continues ? YTKACESyncIDList(stored[@"skippedIDs"]) : @[];
    NSArray<NSString *> *previousPending = continues ? YTKACESyncIDList(stored[@"pendingIDs"]) : @[];
    // In the folder, and there to stay if it's fetched again and that fails.
    NSMutableArray<NSString *> *merged = [heldIDs.allObjects mutableCopy];
    NSMutableSet<NSString *> *seen = [heldIDs mutableCopy];
    // On their way, and waiting until YTKACENoteSyncedVideo writes each one
    // down as saved: one that fails, or that a stopped download never got to,
    // stays waiting instead of passing for one the library holds.
    NSMutableArray<NSString *> *pending = [NSMutableArray array];
    for (NSString *videoID in YTKACESyncIDList(videoIDs)) {
        if ([seen containsObject:videoID]) continue;
        [seen addObject:videoID];
        [pending addObject:videoID];
    }
    for (NSString *videoID in previousIDs) {
        if ([seen containsObject:videoID]) continue;
        [seen addObject:videoID];
        [merged addObject:videoID];
    }
    // Left out this time or an earlier one, and not picked since.
    NSMutableArray<NSString *> *skipped = [NSMutableArray array];
    for (NSString *videoID in [previousSkipped
             arrayByAddingObjectsFromArray:YTKACESyncIDList(skippedIDs)]) {
        if ([seen containsObject:videoID]) continue;
        [seen addObject:videoID];
        [skipped addObject:videoID];
    }
    NSMutableDictionary *record = [NSMutableDictionary dictionary];
    record[@"playlistID"] = playlistID;
    record[@"category"] = kind;
    // What the download starting now will really do, not what an older one
    // did: these are what an addition is fetched with, so they have to name
    // the folder the files land in, the quality they are saved at and the
    // date their order rests on. No quality at all means the best there is,
    // which is why a missing one isn't filled in from the record.
    record[@"folder"] = folder;
    record[@"title"] = YTKACESyncString(title) ?: (YTKACESyncString(stored[@"title"]) ?: folder);
    record[@"videoIDs"] = merged;
    record[YTKACESyncSavedOnly] = @YES;
    if (skipped.count != 0) record[@"skippedIDs"] = skipped;
    record[@"audioOnly"] = @(audioOnly);
    NSString *grade = YTKACESyncString(quality);
    if (grade != nil) record[@"quality"] = grade;
    NSDate *base = orderBase ?: (continues ? YTKACESyncDate(stored[@"orderBase"]) : nil);
    if (base != nil) record[@"orderBase"] = base;
    NSDate *checkedAt = continues ? YTKACESyncDate(stored[@"checkedAt"]) : nil;
    if (checkedAt != nil) record[@"checkedAt"] = checkedAt;
    // Still waiting from before, unless it was left out this time.
    for (NSString *videoID in previousPending) {
        if (![seen containsObject:videoID]) [pending addObject:videoID];
    }
    if (pending.count != 0) record[@"pendingIDs"] = pending;
    records[key] = record;
    YTKACEWriteSyncRecords(records);
    YTKACEDownloadLog(@"sync", @"remembered %@ as %@/%@ held=%lu fetching=%lu skipped=%lu quality=%@ "
                      @"audioOnly=%d", playlistID, kind, record[@"folder"], (unsigned long)merged.count,
                      (unsigned long)videoIDs.count, (unsigned long)skipped.count, grade ?: @"best",
                      audioOnly);
}

void YTKACENoteSyncedVideo(NSString *folder, NSString *category, NSString *videoID) {
    if (folder.length == 0 || videoID.length == 0) return;
    // A download ends on whichever queue ended it; the records are the main
    // queue's.
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACENoteSyncedVideo(folder, category, videoID);
        });
        return;
    }
    NSDictionary<NSString *, NSDictionary *> *stored = YTKACESyncRecords();
    NSMutableDictionary<NSString *, NSDictionary *> *records = [stored mutableCopy];
    BOOL changed = NO;
    // Two playlists of the same name share a folder, and then both hold it.
    for (NSString *key in stored) {
        id value = stored[key];
        if (![value isKindOfClass:NSDictionary.class] ||
            !YTKACESameFolderName(YTKACESyncString(value[@"folder"]), folder) ||
            ![(YTKACESyncString(value[@"category"]) ?: @"Video") isEqualToString:category]) continue;
        NSMutableDictionary *record = [(NSDictionary *)value mutableCopy];
        NSMutableArray<NSString *> *saved = [YTKACESyncIDList(value[@"videoIDs"]) mutableCopy];
        if (![saved containsObject:videoID]) [saved addObject:videoID];
        record[@"videoIDs"] = saved;
        // Not waiting any more, nor turned down: a failed video can be retried
        // from its card after it has been.
        for (NSString *list in @[@"pendingIDs", @"skippedIDs"]) {
            NSMutableArray<NSString *> *ids = [YTKACESyncIDList(value[list]) mutableCopy];
            [ids removeObject:videoID];
            if (ids.count != 0) record[list] = ids;
            else [record removeObjectForKey:list];
        }
        if ([record isEqualToDictionary:value]) continue;
        records[key] = record;
        changed = YES;
    }
    if (changed) YTKACEWriteSyncRecords(records);
}

NSUInteger YTKACESyncedPlaylistFileCount(YTKACESyncedPlaylist *playlist) {
    return YTKACEFolderMediaFiles(YTKACEPlaylistFolderURL(playlist.category, playlist.folder)).count;
}

void YTKACESkipPlaylistAdditions(YTKACESyncedPlaylist *playlist, NSArray<NSString *> *videoIDs) {
    if (playlist.playlistID.length == 0 || videoIDs.count == 0) return;
    NSString *key = YTKACESyncRecordKey(playlist.playlistID, playlist.category);
    NSMutableDictionary<NSString *, NSDictionary *> *records = [YTKACESyncRecords() mutableCopy];
    id stored = records[key];
    if (![stored isKindOfClass:NSDictionary.class]) return;
    NSMutableDictionary *record = [(NSDictionary *)stored mutableCopy];
    NSMutableArray<NSString *> *skipped = [YTKACESyncIDList(record[@"skippedIDs"]) mutableCopy];
    [skipped removeObjectsInArray:videoIDs];
    [skipped addObjectsFromArray:videoIDs];
    record[@"skippedIDs"] = skipped;
    records[key] = record;
    YTKACEWriteSyncRecords(records);
    playlist.skippedIDs = skipped;
    NSMutableArray<NSString *> *pending = [YTKACESyncIDList(record[@"pendingIDs"]) mutableCopy];
    [pending removeObjectsInArray:videoIDs];
    YTKACEUpdateSyncRecord(playlist, pending, nil, nil, nil);
    YTKACEDownloadLog(@"sync", @"left out %lu of %@", (unsigned long)videoIDs.count,
                      playlist.folder);
}

void YTKACEForgetSyncedPlaylist(NSString *playlistID, NSString *category) {
    if (playlistID.length == 0) return;
    NSString *key = YTKACESyncRecordKey(playlistID, category);
    NSMutableDictionary<NSString *, NSDictionary *> *records = [YTKACESyncRecords() mutableCopy];
    if (records[key] == nil) return;
    [records removeObjectForKey:key];
    YTKACEWriteSyncRecords(records);
    YTKACEDownloadLog(@"sync", @"forgot %@", key);
}

void YTKACEForgetPlaylistFolder(NSString *folder, NSString *category) {
    NSDictionary<NSString *, NSDictionary *> *records = YTKACESyncRecords();
    NSMutableDictionary<NSString *, NSDictionary *> *kept = [records mutableCopy];
    // Two playlists of the same name may share one.
    for (NSString *key in records) {
        YTKACESyncedPlaylist *playlist = YTKACESyncPlaylistFromRecord(records[key]);
        if (YTKACESameFolderName(playlist.folder, folder) &&
            [playlist.category isEqualToString:category]) [kept removeObjectForKey:key];
    }
    if (kept.count == records.count) return;
    YTKACEWriteSyncRecords(kept);
    YTKACEDownloadLog(@"sync", @"forgot %@/%@ with its folder", category, folder);
}

// Only a video that can still be played counts as an addition: a private or
// deleted one can't be downloaded, so it would be offered again after every
// check and never arrive. The list this reads is the one the download itself
// reads, which YouTube has already taken its hidden entries out of; the ones
// that slip through carry no title of their own, and an annotated list (a
// read that asked for the hidden entries) says so outright.
static BOOL YTKACEPlaylistEntryIsAddable(NSDictionary *item) {
    id status = item[@"status"];
    if ([status isKindOfClass:NSNumber.class]) {
        YTKACEPlaylistEntryStatus kind = (YTKACEPlaylistEntryStatus)[status integerValue];
        // An unlisted video plays and downloads like any other.
        if (kind != YTKACEPlaylistEntryAvailable && kind != YTKACEPlaylistEntryUnlisted) {
            return NO;
        }
    }
    NSString *videoID = YTKACESyncString(item[@"videoId"]);
    NSString *title = YTKACESyncString(item[@"title"]);
    // No title at all: the read fills the title in with the video ID.
    if (title == nil || [title isEqualToString:videoID]) return NO;
    // Built once: a playlist can run to thousands of entries, and every one
    // of them comes through here.
    static NSSet<NSString *> *marks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        marks = [NSSet setWithArray:@[
            @"[Private video]", @"[Deleted video]", @"[非公開動画]", @"[削除された動画]"
        ]];
    });
    return ![marks containsObject:title];
}

// What a check found is written down, so the library and the settings can show
// it whenever they are opened next. Nothing is said here and nothing is
// fetched: that is up to whoever asked for the check. With `asked` the person
// did, and is told by its answer.
static void YTKACENotePlaylistAdditions(YTKACESyncedPlaylist *playlist,
                                        NSArray<NSDictionary *> *additions,
                                        NSSet<NSString *> *heldIDs, BOOL asked) {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (NSDictionary *addition in additions) {
        if (![addition isKindOfClass:NSDictionary.class]) continue;
        NSString *videoID = YTKACESyncString(addition[@"videoId"]);
        if (videoID != nil) [ids addObject:videoID];
    }
    NSMutableArray<NSString *> *untold = [NSMutableArray array];
    if (!asked) {
        // Waiting already as things are now: found before and left for later,
        // failed, stopped halfway, or on its way by this time. That isn't news,
        // unless the word of it never came.
        YTKACESyncedPlaylist *current = YTKACECurrentSyncedPlaylist(playlist.playlistID, playlist.category);
        NSMutableSet<NSString *> *known = [NSMutableSet setWithArray:current.pendingIDs ?: @[]];
        [known minusSet:[NSSet setWithArray:current.untoldIDs ?: @[]]];
        for (NSString *videoID in ids) {
            if (![known containsObject:videoID]) [untold addObject:videoID];
        }
    }
    YTKACEUpdateSyncRecord(playlist, ids, untold, heldIDs, NSDate.date);
    if (ids.count != 0) {
        YTKACEDownloadLog(@"sync", @"%lu waiting in %@, %lu of them news", (unsigned long)ids.count,
                          playlist.folder, (unsigned long)untold.count);
    }
}

// Takes out of a record from before YTKACESyncSavedOnly what never came, so that
// it's found missing. What was deleted since can't be told from that and is found
// as well, once.
static void YTKACESettleSyncRecord(YTKACESyncedPlaylist *playlist, NSSet<NSString *> *inFolder) {
    NSString *key = YTKACESyncRecordKey(playlist.playlistID, playlist.category);
    NSMutableDictionary<NSString *, NSDictionary *> *records = [YTKACESyncRecords() mutableCopy];
    YTKACESyncedPlaylist *old = YTKACESyncPlaylistFromRecord(records[key]);
    if (old == nil || YTKACESyncFlag(records[key][YTKACESyncSavedOnly])) return;
    NSMutableDictionary *record = [records[key] mutableCopy];
    record[@"videoIDs"] = [old.videoIDs filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"SELF IN %@", inFolder]];
    record[YTKACESyncSavedOnly] = @YES;
    records[key] = record;
    YTKACEWriteSyncRecords(records);
}

static void YTKACELookForAdditions(YTKACESyncedPlaylist *playlist, BOOL asked,
                                   void (^completion)(NSArray<NSDictionary *> *additions,
                                                      NSString *error)) {
    NSString *playlistID = playlist.playlistID;
    if (playlistID.length == 0) {
        completion(nil, YTKACELocalized(@"Couldn't load this playlist."));
        return;
    }
    NSString *category = playlist.category;
    NSString *folder = playlist.folder;
    // Half a list would pass for the whole one, and what is in the other half
    // for videos that were never added.
    YTKACEFetchPlaylistEntriesLimited(playlistID, NO, 0, nil,
                                      ^(NSArray<NSDictionary *> *items, BOOL complete) {
        if (items == nil) {
            YTKACEDownloadLog(@"sync", @"read failed for %@", playlistID);
            completion(nil, YTKACELocalized(@"Couldn't load this playlist."));
            return;
        }
        // Reading an attribute off every file in the folder is disk work.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSURL *directory = YTKACEPlaylistFolderURL(category, folder);
            const BOOL gone = !YTKACEPlaylistFolderExists(directory);
            NSSet<NSString *> *inFolder = YTKACEFolderVideoIDs(directory);
            // Whether every file says which video it is.
            BOOL readable = inFolder.count != 0;
            for (NSURL *file in YTKACEFolderMediaFiles(directory)) {
                if (YTKACEStoredVideoID(file).length == 0) readable = NO;
            }
            const BOOL settles = asked && readable;
            // The ones that don't are told by their names, as when the playlist
            // is downloaded again.
            NSSet<NSString *> *present = inFolder;
            if (!readable && !gone) {
                NSMutableArray<NSDictionary *> *listing = [NSMutableArray arrayWithCapacity:items.count];
                for (NSDictionary *item in items) {
                    if (![item isKindOfClass:NSDictionary.class]) continue;
                    [listing addObject:@{@"videoId": item[@"videoId"] ?: @"",
                                         @"title": YTKACEPlaylistFolderOnDisk(YTKACESyncString(item[@"title"]))}];
                }
                present = YTKACEPlaylistFolderVideoIDs(folder, category, listing, playlist.videoIDs);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (settles && !YTKACEPlaylistIsDownloading(folder, category)) {
                    YTKACESettleSyncRecord(playlist, inFolder);
                }
                // The folder went away: with nothing to compare against,
                // every video would look new. Nothing is reported instead,
                // and the record is dropped the next time they are listed.
                // Not one that never had a folder, as none of it was saved:
                // there every video is still to come.
                if (gone && !YTKACESyncNothingSaved(YTKACECurrentSyncedPlaylist(playlistID, category))) {
                    YTKACEDownloadLog(@"sync", @"folder gone for %@ (%@)", playlistID, folder);
                    YTKACENotePlaylistAdditions(playlist, @[], nil, asked);
                    completion(@[], nil);
                    return;
                }
                // The record as it is now: a video may have been saved, or
                // turned down, since the check began. Both are needed: the
                // attribute covers files the record doesn't know about, and
                // the record covers files whose attribute was lost (a restored
                // backup). What was left out when picking isn't in the
                // library, but it isn't new either.
                YTKACESyncedPlaylist *current = YTKACECurrentSyncedPlaylist(playlistID, category) ?: playlist;
                NSMutableSet<NSString *> *held = [present mutableCopy];
                [held addObjectsFromArray:current.videoIDs ?: @[]];
                [held addObjectsFromArray:current.skippedIDs ?: @[]];
                NSMutableArray<NSDictionary *> *additions = [NSMutableArray array];
                NSUInteger position = 0;
                for (NSDictionary *item in items) {
                    position += 1;
                    if (![item isKindOfClass:NSDictionary.class]) continue;
                    NSString *videoID = YTKACESyncString(item[@"videoId"]);
                    if (videoID == nil || [held containsObject:videoID]) continue;
                    if (!YTKACEPlaylistEntryIsAddable(item)) continue;
                    // A playlist can list the same video twice.
                    [held addObject:videoID];
                    [additions addObject:@{
                        @"videoId": videoID,
                        @"title": YTKACESyncString(item[@"title"]) ?: videoID,
                        // For picking which of them to download.
                        @"author": YTKACESyncString(item[@"author"]) ?: @"",
                        @"thumbnail": YTKACESyncString(item[@"thumbnail"]) ?: @"",
                        // Where it sits in the playlist now: the number its
                        // file is saved under, and its place in the library's
                        // order.
                        @"position": @(position)
                    }];
                }
                YTKACEDownloadLog(@"sync", @"%@ has %lu of %lu new, held=%lu complete=%d",
                                  playlistID, (unsigned long)additions.count,
                                  (unsigned long)items.count, (unsigned long)held.count, complete);
                YTKACENotePlaylistAdditions(playlist, additions, present, asked);
                completion(additions, nil);
            });
        });
    });
}

void YTKACECheckPlaylistForAdditions(YTKACESyncedPlaylist *playlist,
                                     void (^completion)(NSArray<NSDictionary *> *additions,
                                                        NSString *error)) {
    if (completion != nil) YTKACELookForAdditions(playlist, YES, completion);
}

void YTKACEDownloadPlaylistAdditions(YTKACESyncedPlaylist *playlist,
                                     NSArray<NSDictionary *> *additions,
                                     UIViewController *presenter) {
    // Nothing is asked over again, so there is nothing to ask it on: the
    // folder, the quality and the order base are the ones written down. A
    // fresh destination would split the playlist across two folders, and a
    // fresh order base would put the additions above the rest of it in the
    // library's "newest first".
    (void)presenter;
    NSString *folder = playlist.folder;
    if (folder.length == 0 || additions.count == 0) {
        YTKACEDownloadLog(@"sync", @"nothing to fetch for %@", playlist.playlistID);
        return;
    }
    // This very playlist is on its way: the videos it hasn't reached yet would
    // be fetched twice. Another one's download is waited for instead.
    if (YTKACEPlaylistIsDownloading(folder, playlist.category)) {
        YTKACEOfferToStopPlaylist(folder, playlist.category,
            YTKACELocalized(@"This playlist is already downloading or waiting its turn."));
        return;
    }
    // What has come in since the check that found them isn't missing any more.
    NSSet<NSString *> *saved = [NSSet setWithArray:
        YTKACECurrentSyncedPlaylist(playlist.playlistID, playlist.category).videoIDs ?: @[]];
    NSMutableArray<NSDictionary *> *missing = [NSMutableArray array];
    for (NSDictionary *item in additions) {
        if (![saved containsObject:item[@"videoId"] ?: @""]) [missing addObject:item];
    }
    if (missing.count == 0) {
        YTKACEShowNotice(YTKACELocalized(@"No new videos"));
        return;
    }
    NSArray<NSDictionary *> *queue = YTKACENumberPlaylistItems(missing, folder, playlist.category);
    // They stay in the record as waiting, where the check that found them put
    // them. Each leaves as it's saved, so one that fails is still shown.
    if (queue.count == 0) return;
    YTKACEDownloadLog(@"sync", @"fetching %lu additions into %@/%@ quality=%@",
                      (unsigned long)queue.count, playlist.category, folder,
                      playlist.quality ?: @"best");
    // The playlist download's own queue, with the folder and the order base
    // that were written down. Neither goes to Photos nor to the share sheet:
    // a playlist that did was never written down in the first place.
    YTKACERunPlaylistAdditions(queue, folder, playlist.orderBase,
                               playlist.quality.integerValue, playlist.audioOnly, NO, NO);
}

// The playlists with something nobody was told of.
static NSArray<YTKACESyncedPlaylist *> *YTKACEUntoldPlaylists(void) {
    NSMutableArray<YTKACESyncedPlaylist *> *found = [NSMutableArray array];
    for (YTKACESyncedPlaylist *playlist in YTKACESyncedPlaylists()) {
        if (playlist.untoldIDs.count != 0) [found addObject:playlist];
    }
    return found;
}

// Says what the checks found, once a dialog isn't in the way of anything. Until
// it has been said it stays written down: YouTube closed before then says it
// the next time.
static void YTKACETellOfAdditions(void) {
    static BOOL waiting;
    if (waiting || YTKACEUntoldPlaylists().count == 0) return;
    waiting = YES;
    YTKACEWhenOutOfTheWay(^{
        waiting = NO;
        // As things are by now: they may have been downloaded meanwhile, or the
        // check turned off.
        if (!YTKACEDownloadsEnabled() || !YTKACESyncCheckEnabled()) return;
        NSArray<YTKACESyncedPlaylist *> *gained = YTKACEUntoldPlaylists();
        if (gained.count == 0) return;
        NSUInteger videos = 0;
        for (YTKACESyncedPlaylist *playlist in gained) videos += playlist.untoldIDs.count;
        YTKACEAnnouncePlaylistAdditions(gained, videos);
        for (YTKACESyncedPlaylist *playlist in gained) {
            YTKACEUpdateSyncRecord(playlist, playlist.pendingIDs, nil, nil, nil);
        }
    });
}

// One going-through of the playlists.
@interface YTKACESyncRound : NSObject
// Still to be read.
@property(nonatomic, strong) NSMutableArray<YTKACESyncedPlaylist *> *left;
// Couldn't be read, and have had their second try put at the end.
@property(nonatomic, strong) NSMutableSet<YTKACESyncedPlaylist *> *failed;
@property(nonatomic, assign) NSUInteger read;
@end

@implementation YTKACESyncRound
@end

static YTKACESyncRound *YTKACECurrentSyncRound;

static void YTKACEEndSyncRound(YTKACESyncRound *round) {
    YTKACECurrentSyncRound = nil;
    NSDate *checked = NSDate.date;
    if (round.left.count != 0) {
        // Cut short: the rest when YouTube next comes to the front.
        checked = nil;
    } else if (round.read == 0) {
        checked = [NSDate dateWithTimeIntervalSinceNow:YTKACESyncRetry - YTKACESyncInterval];
    }
    YTKACESetPreferenceObject(YTKACESyncCheckedKey, checked);
    YTKACEDownloadLog(@"sync", @"read %lu playlists, %lu left, %lu failed at first",
                      (unsigned long)round.read, (unsigned long)round.left.count,
                      (unsigned long)round.failed.count);
    // Said once, after the last playlist: a dialog between every two reads
    // would be a stack of them.
    YTKACETellOfAdditions();
}

static void YTKACEReadNextPlaylist(YTKACESyncRound *round) {
    // A playlist download has more use for the connection, and what is read in
    // the background stops halfway.
    if (round.left.count == 0 || YTKACEPlaylistDownloadIsRunning() ||
        UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
        YTKACEEndSyncRound(round);
        return;
    }
    YTKACESyncedPlaylist *playlist = round.left.firstObject;
    YTKACELookForAdditions(playlist, NO, ^(NSArray<NSDictionary *> *additions, NSString *error) {
        [round.left removeObjectAtIndex:0];
        if (additions != nil) {
            round.read += 1;
        } else {
            YTKACEDownloadLog(@"sync", @"check failed for %@: %@", playlist.playlistID, error);
            // YouTube may have been left while it was read. One that can't be
            // read at all is tried again tomorrow.
            if (![round.failed containsObject:playlist]) {
                [round.failed addObject:playlist];
                [round.left addObject:playlist];
            }
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(YTKACESyncGap * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YTKACEReadNextPlaylist(round);
            });
    });
}

static void YTKACEBeginPlaylistSweep(void) {
    // Downloads as a whole, and nothing else: the playlist download button's
    // own switch isn't asked, because a playlist already in the library is
    // kept up to date whether or not that button is still on YouTube's screen
    // (the library's own "Check for Updates" doesn't ask either).
    if (!YTKACEDownloadsEnabled()) return;
    // Asked not to look by itself: the folders are still looked at whenever
    // the person asks for one, so only this round is off.
    if (!YTKACESyncCheckEnabled()) return;
    // Found before, and YouTube was closed before it could be said.
    YTKACETellOfAdditions();
    // A playlist download is already running: its own queue is what matters,
    // and these reads would only take bandwidth from it.
    if (YTKACECurrentSyncRound != nil || YTKACEPlaylistDownloadIsRunning()) return;
    // Fetching an addition needs the request YouTube's player makes. Without
    // it there would be nothing to do about what a check finds, so the check
    // waits for the next time quietly instead of saying so every launch.
    if (!YTKACEPlaybackTemplateReady()) {
        YTKACEDebugLog(@"sync", @"skipped: downloads aren't ready yet");
        return;
    }
    // A date in the future (the clock was moved) counts as due.
    NSDate *last = YTKACESyncDate(YTKACEPreferenceObject(YTKACESyncCheckedKey));
    const NSTimeInterval since = last != nil ? [NSDate.date timeIntervalSinceDate:last] : -1.0;
    if (since >= 0.0 && since < YTKACESyncInterval) return;
    YTKACESyncRound *round = [YTKACESyncRound new];
    round.left = [NSMutableArray array];
    round.failed = [NSMutableSet set];
    for (YTKACESyncedPlaylist *playlist in YTKACESyncedPlaylists()) {
        const NSTimeInterval age = playlist.checkedAt != nil
            ? [NSDate.date timeIntervalSinceDate:playlist.checkedAt] : -1.0;
        if (age < 0.0 || age >= YTKACESyncRecent) [round.left addObject:playlist];
    }
    if (round.left.count == 0) return;
    // Until the round ends: YouTube closed halfway goes on with it an hour
    // from now, rather than at every launch.
    YTKACESetPreferenceObject(YTKACESyncCheckedKey,
        [NSDate dateWithTimeIntervalSinceNow:YTKACESyncRetry - YTKACESyncInterval]);
    YTKACEDownloadLog(@"sync", @"checking %lu playlists for additions", (unsigned long)round.left.count);
    YTKACECurrentSyncRound = round;
    YTKACEReadNextPlaylist(round);
}

void YTKACEInstallPlaylistSync(void) {
    // Not a hook: nothing of YouTube's is being changed, and this has to run
    // again every time YouTube comes back to the front. iOS gives a tweak
    // inside YouTube no time of its own, so coming to the front is as close
    // to automatic as a check can get.
    // Goes up each time YouTube comes to the front or leaves it: a check that
    // was put off is only for the time it was put off in.
    static NSUInteger visit;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) { visit += 1; }];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        visit += 1;
        const NSUInteger mine = visit;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(YTKACESyncDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (mine == visit) YTKACEBeginPlaylistSweep();
            });
    }];
}

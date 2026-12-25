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
// disk.
static NSString *const YTKACESyncedKey = @"YTKACE.Playlists.Synced";
// When the playlists were last gone through, so this happens once a day.
static NSString *const YTKACESyncCheckedKey = @"YTKACE.Playlists.CheckedAt";
// The switch for the once-a-day check itself (Settings, under Downloads).
static NSString *const YTKACESyncCheckKey =
    @"YTKACE.Preference.Downloads.PlaylistSyncCheck";

static NSTimeInterval const YTKACESyncInterval = 24 * 60 * 60;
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
    id stored = YTKACEPreferenceObject(YTKACESyncedKey);
    return [stored isKindOfClass:NSDictionary.class] ? stored : @{};
}

static void YTKACEWriteSyncRecords(NSDictionary<NSString *, NSDictionary *> *records) {
    YTKACESetPreferenceObject(YTKACESyncedKey, records.count != 0 ? records : nil);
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
    return playlist;
}

// What a playlist is ordered by: when it was downloaded, or when it was last
// looked at for a record written without an order base.
static NSDate *YTKACESyncPlaylistDate(YTKACESyncedPlaylist *playlist) {
    return playlist.orderBase ?: (playlist.checkedAt ?: NSDate.distantPast);
}

// A record is written down when the download starts, but the folder only
// appears once the first file is moved into it, so a young record without
// one is waiting rather than lost.
static BOOL YTKACESyncRecordIsFresh(YTKACESyncedPlaylist *playlist) {
    NSDate *base = playlist.orderBase;
    if (base == nil) return NO;
    NSTimeInterval age = [NSDate.date timeIntervalSinceDate:base];
    return age < YTKACESyncGrace;
}

// Writes back one record's own two fields and leaves the rest of it alone: a
// check ends long after the record was read, and a download may have added
// to it in the meantime.
static void YTKACEUpdateSyncRecord(YTKACESyncedPlaylist *playlist,
                                   NSArray<NSString *> *pendingIDs,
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
    if (checkedAt != nil) record[@"checkedAt"] = checkedAt;
    records[key] = record;
    YTKACEWriteSyncRecords(records);
    playlist.pendingIDs = pendingIDs.count != 0 ? pendingIDs : nil;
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

YTKACESyncedPlaylist *YTKACESyncedPlaylistForFolder(NSString *folder, NSString *category) {
    if (folder.length == 0) return nil;
    for (YTKACESyncedPlaylist *playlist in YTKACESyncedPlaylists()) {
        if (![playlist.folder isEqualToString:folder]) continue;
        // An empty category asks for the folder by name alone.
        if (category.length != 0 && ![playlist.category isEqualToString:category]) continue;
        return playlist;
    }
    return nil;
}

void YTKACERememberSyncedPlaylist(NSString *playlistID, NSString *title, NSString *category,
                                  NSString *folder, NSArray<NSString *> *videoIDs,
                                  NSArray<NSString *> *skippedIDs, NSString *quality,
                                  BOOL audioOnly, NSDate *orderBase) {
    if (playlistID.length == 0 || folder.length == 0) return;
    NSString *kind = category.length != 0 ? category : (audioOnly ? @"Audio" : @"Video");
    NSString *key = YTKACESyncRecordKey(playlistID, kind);
    NSMutableDictionary<NSString *, NSDictionary *> *records = [YTKACESyncRecords() mutableCopy];
    id value = records[key];
    NSDictionary *stored = [value isKindOfClass:NSDictionary.class] ? value : nil;
    NSString *storedFolder = YTKACESyncString(stored[@"folder"]);
    // A record is added to when the download starting now goes into the very
    // folder it already describes and that folder's files are still there:
    // its video IDs then name files the library really holds. A download into
    // another folder (the playlist was renamed since) or one whose folder is
    // gone starts the record over, because nothing of the old one is left to
    // compare a playlist against.
    BOOL continues = storedFolder != nil && [storedFolder isEqualToString:folder] &&
        YTKACEPlaylistFolderExists(YTKACEPlaylistFolderURL(kind, folder));
    NSArray<NSString *> *previousIDs = continues ? YTKACESyncIDList(stored[@"videoIDs"]) : @[];
    NSArray<NSString *> *previousSkipped = continues ? YTKACESyncIDList(stored[@"skippedIDs"]) : @[];
    NSArray<NSString *> *previousPending = continues ? YTKACESyncIDList(stored[@"pendingIDs"]) : @[];
    NSMutableArray<NSString *> *merged = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *videoID in previousIDs) {
        if ([seen containsObject:videoID]) continue;
        [seen addObject:videoID];
        [merged addObject:videoID];
    }
    for (NSString *videoID in YTKACESyncIDList(videoIDs)) {
        if ([seen containsObject:videoID]) continue;
        [seen addObject:videoID];
        [merged addObject:videoID];
    }
    // Left out this time or an earlier one, and not downloaded since.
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
    if (skipped.count != 0) record[@"skippedIDs"] = skipped;
    record[@"audioOnly"] = @(audioOnly);
    NSString *grade = YTKACESyncString(quality);
    if (grade != nil) record[@"quality"] = grade;
    NSDate *base = orderBase ?: (continues ? YTKACESyncDate(stored[@"orderBase"]) : nil);
    if (base != nil) record[@"orderBase"] = base;
    NSDate *checkedAt = continues ? YTKACESyncDate(stored[@"checkedAt"]) : nil;
    if (checkedAt != nil) record[@"checkedAt"] = checkedAt;
    // Whatever has just been downloaded or left out isn't waiting to be
    // fetched any more.
    NSMutableArray<NSString *> *pending = [NSMutableArray array];
    for (NSString *videoID in previousPending) {
        if (![seen containsObject:videoID]) [pending addObject:videoID];
    }
    if (pending.count != 0) record[@"pendingIDs"] = pending;
    records[key] = record;
    YTKACEWriteSyncRecords(records);
    YTKACEDownloadLog(@"sync", @"remembered %@ as %@/%@ videos=%lu skipped=%lu quality=%@ audioOnly=%d",
                      playlistID, kind, record[@"folder"], (unsigned long)merged.count,
                      (unsigned long)skipped.count, grade ?: @"best", audioOnly);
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
    YTKACEUpdateSyncRecord(playlist, pending, playlist.checkedAt);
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
// fetched: that is up to whoever asked for the check.
static void YTKACENotePlaylistAdditions(YTKACESyncedPlaylist *playlist,
                                        NSArray<NSDictionary *> *additions) {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (NSDictionary *addition in additions) {
        if (![addition isKindOfClass:NSDictionary.class]) continue;
        NSString *videoID = YTKACESyncString(addition[@"videoId"]);
        if (videoID != nil) [ids addObject:videoID];
    }
    YTKACEUpdateSyncRecord(playlist, ids, NSDate.date);
    if (ids.count != 0) {
        YTKACEDownloadLog(@"sync", @"%lu waiting in %@", (unsigned long)ids.count,
                          playlist.folder);
    }
}

void YTKACECheckPlaylistForAdditions(YTKACESyncedPlaylist *playlist,
                                     void (^completion)(NSArray<NSDictionary *> *additions,
                                                        NSString *error)) {
    if (completion == nil) return;
    NSString *playlistID = playlist.playlistID;
    if (playlistID.length == 0) {
        completion(nil, YTKACELocalized(@"Couldn't load this playlist."));
        return;
    }
    NSString *category = playlist.category;
    NSString *folder = playlist.folder;
    // What was left out when picking isn't here, but it isn't new either.
    NSArray<NSString *> *known = [(playlist.videoIDs ?: @[])
        arrayByAddingObjectsFromArray:playlist.skippedIDs ?: @[]];
    YTKACEFetchPlaylistEntries(playlistID, NO, nil,
                               ^(NSArray<NSDictionary *> *items, BOOL complete) {
        if (items == nil) {
            YTKACEDownloadLog(@"sync", @"read failed for %@", playlistID);
            completion(nil, YTKACELocalized(@"Couldn't load this playlist."));
            return;
        }
        // Reading an attribute off every file in the folder is disk work.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSURL *directory = YTKACEPlaylistFolderURL(category, folder);
            if (!YTKACEPlaylistFolderExists(directory)) {
                // The folder went away: with nothing to compare against,
                // every video would look new. Nothing is reported instead,
                // and the record is dropped the next time they are listed.
                YTKACEDownloadLog(@"sync", @"folder gone for %@ (%@)", playlistID, folder);
                dispatch_async(dispatch_get_main_queue(), ^{
                    YTKACENotePlaylistAdditions(playlist, @[]);
                    completion(@[], nil);
                });
                return;
            }
            // Both are needed: the attribute covers files the record doesn't
            // know about, and the record covers files whose attribute was
            // lost (an older download, a restored backup).
            NSMutableSet<NSString *> *held = [NSMutableSet setWithArray:known];
            [held unionSet:YTKACEFolderVideoIDs(directory)];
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
                    // Where it sits in the playlist now: the number its file
                    // is saved under, and its place in the library's order.
                    @"position": @(position)
                }];
            }
            YTKACEDownloadLog(@"sync", @"%@ has %lu of %lu new, held=%lu complete=%d",
                              playlistID, (unsigned long)additions.count,
                              (unsigned long)items.count, (unsigned long)held.count, complete);
            dispatch_async(dispatch_get_main_queue(), ^{
                YTKACENotePlaylistAdditions(playlist, additions);
                completion(additions, nil);
            });
        });
    });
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
    // A playlist is already being downloaded. There is one queue and one
    // record of where it got to, so a second run would take both over, and
    // the videos the first run hasn't reached yet would be fetched twice,
    // side by side. What was found stays waiting to be asked for again.
    if (YTKACEPlaylistDownloadIsRunning()) {
        YTKACEShowNotice(YTKACELocalized(@"A playlist is already downloading."));
        return;
    }
    // Downloading needs the request YouTube's player makes. The queue says so
    // too, but it is asked here first, before what is waiting is cleared.
    if (!YTKACEPlaybackTemplateReady()) {
        YTKACEShowNotice(YTKACELocalized(
            @"Play any video once so YTKACE can prepare downloads, then try again."));
        return;
    }
    NSMutableArray<NSDictionary *> *queue = [NSMutableArray array];
    NSMutableArray<NSString *> *fetching = [NSMutableArray array];
    for (NSDictionary *addition in additions) {
        if (![addition isKindOfClass:NSDictionary.class]) continue;
        NSString *videoID = YTKACESyncString(addition[@"videoId"]);
        if (videoID == nil) continue;
        id position = addition[@"position"];
        [queue addObject:@{
            @"videoId": videoID,
            @"title": YTKACESyncString(addition[@"title"]) ?: videoID,
            @"position": [position isKindOfClass:NSNumber.class] ? position : @0
        }];
        [fetching addObject:videoID];
    }
    if (queue.count == 0) return;
    // These aren't waiting to be told about any more. They are not written
    // into the record as downloaded: the attribute on the file that arrives
    // says that, so a video that fails is found again by the next check.
    NSMutableArray<NSString *> *pending = [playlist.pendingIDs mutableCopy]
        ?: [NSMutableArray array];
    [pending removeObjectsInArray:fetching];
    YTKACEUpdateSyncRecord(playlist, pending, playlist.checkedAt);
    YTKACEDownloadLog(@"sync", @"fetching %lu additions into %@/%@ quality=%@",
                      (unsigned long)queue.count, playlist.category, folder,
                      playlist.quality ?: @"best");
    // The playlist download's own queue, with the folder and the order base
    // that were written down. Neither goes to Photos nor to the share sheet:
    // a playlist that did was never written down in the first place.
    YTKACERunPlaylistAdditions(queue, folder, playlist.orderBase,
                               playlist.quality.integerValue, playlist.audioOnly, NO, NO);
}

static void YTKACESweepPlaylists(NSArray<YTKACESyncedPlaylist *> *playlists, NSUInteger index) {
    if (index >= playlists.count) {
        YTKACEDownloadLog(@"sync", @"went through %lu playlists", (unsigned long)playlists.count);
        // Said once, after the last playlist: a dialog between every two
        // reads would be a stack of them.
        YTKACEAnnouncePlaylistAdditions(playlists);
        return;
    }
    YTKACESyncedPlaylist *playlist = playlists[index];
    YTKACECheckPlaylistForAdditions(playlist, ^(NSArray<NSDictionary *> *additions,
                                                NSString *error) {
        if (additions == nil) {
            // The round counts as done either way, so a playlist that can't
            // be read right now is simply read again tomorrow.
            YTKACEDownloadLog(@"sync", @"check failed for %@: %@", playlist.playlistID, error);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(YTKACESyncGap * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YTKACESweepPlaylists(playlists, index + 1);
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
    // A playlist download is already running: its own queue is what matters,
    // and these reads would only take bandwidth from it.
    if (YTKACEPlaylistDownloadIsRunning()) return;
    // Fetching an addition needs the request YouTube's player makes. Without
    // it there would be nothing to do about what a check finds, so the check
    // waits for the next time quietly instead of saying so every launch.
    if (!YTKACEPlaybackTemplateReady()) {
        YTKACEDebugLog(@"sync", @"skipped: downloads aren't ready yet");
        return;
    }
    NSDate *last = YTKACESyncDate(YTKACEPreferenceObject(YTKACESyncCheckedKey));
    NSTimeInterval since = last != nil ? [NSDate.date timeIntervalSinceDate:last] : 0.0;
    // A date in the future (the clock was moved) counts as due.
    if (last != nil && since >= 0.0 && since < YTKACESyncInterval) return;
    NSArray<YTKACESyncedPlaylist *> *playlists = YTKACESyncedPlaylists();
    if (playlists.count == 0) return;
    // Written down before the first read rather than after the last, so a
    // check that YouTube is closed halfway through isn't started over on
    // every launch.
    YTKACESetPreferenceObject(YTKACESyncCheckedKey, NSDate.date);
    YTKACEDownloadLog(@"sync", @"checking %lu playlists for additions",
                      (unsigned long)playlists.count);
    YTKACESweepPlaylists(playlists, 0);
}

void YTKACEInstallPlaylistSync(void) {
    // Not a hook: nothing of YouTube's is being changed, and this has to run
    // again every time YouTube comes back to the front. iOS gives a tweak
    // inside YouTube no time of its own, so coming to the front is as close
    // to automatic as a check can get.
    [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *note) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(YTKACESyncDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YTKACEBeginPlaylistSweep();
            });
    }];
}
